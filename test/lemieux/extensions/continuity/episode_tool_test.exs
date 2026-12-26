defmodule Lemieux.Extensions.Continuity.EpisodeToolTest do
  use ExUnit.Case, async: true
  import LemieuxTest.ContinuityFixtures

  alias Lemieux.{Entry, Harness, Memory, Session, Tool}
  alias Lemieux.Extensions.{Continuity, SourceMemory}
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Memory.Episodes
  alias Lemieux.Providers.Scripted

  @secret "private neighbor"
  @query "export procedure"

  setup :setup_memory_host

  setup c do
    server = start_supervised!({Episodes.Local, scope: c.scope})

    {:ok, history} =
      Episodes.new(
        backend: {Episodes.Local, server},
        scope: c.scope,
        epoch: "v1",
        authorize: fn _, _ -> :allow end
      )

    long = String.duplicate("ordinary context ", 90) <> "export procedure ends with the blue seal"
    sources = [source("step one", 0), source(long, 1), source(@secret, 2)]
    attrs = %{id: "episode", task: "export", related: ["client"], tags: ["manual"]}
    {:ok, rev} = Episodes.put(history, attrs, sources)
    {:ok, [pin]} = Episodes.search(history, %{text: @query})
    %{history: history, long: long, rev: rev, pin: pin, args: Map.take(pin, ~w(key revision))}
  end

  test "only an explicit search sends eligible quotes to the configured encoder", c do
    owner = self()

    encoder =
      Lemieux.Embeddings.new("test", fn
        :query, [text] ->
          send(owner, {:query, text})
          {:ok, [[1, 0]]}

        :document, docs ->
          send(owner, {:docs, docs})
          {:ok, Enum.map(docs, fn doc -> if doc == c.long, do: [1, 0], else: [0, 1] end)}
      end)

    history = %{
      c.history
      | authorize: fn
          :read, %{"offset" => 2} -> :deny
          _, _ -> :allow
        end
    }

    script = [
      Scripted.tool_call("lookup", "episode_search", %{"query" => "shipping workflow"}),
      Scripted.tool_call("fetch", "episode_fetch", c.args),
      Scripted.complete("ok")
    ]

    {session, p} = start(%{c | history: history}, script, mode: :both, embedder: encoder)
    say(session, "Find the packaging details")
    [first, second, last] = Scripted.requests(p)
    assert [] == injected(first)
    assert input(second) =~ c.pin["revision"]
    refute input(second) =~ "blue seal"
    assert input(last) =~ "blue seal"
    refute input(last) =~ @secret
    assert_received {:query, "shipping workflow"}
    assert_received {:docs, ["step one", long]}
    assert long == c.long
    refute_received {:query, _}
  end

  test "read-only tools expand the exact long quote with no new user authority", c do
    calls = [
      Scripted.tool_call("one", "episode_search", %{
        "query" => @query,
        "task" => "export",
        "tags" => ["manual"]
      }),
      Scripted.tool_call("two", "episode_fetch", c.args),
      Scripted.complete("The seal is blue.")
    ]

    {reader, provider} = start(c, calls ++ answers(5))
    say(reader, "Look it up")
    [first, second, last] = Scripted.requests(provider)
    assert Enum.map(first.tools, &Tool.name/1) == ["episode_search", "episode_fetch"]
    assert [] = injected(first)
    assert {:ok, nil} = SourceMemory.receipt(reader, "continuity.recall")
    refute input(second) =~ "blue seal"
    assert input(last) =~ "blue seal"
    refute input(last) =~ @secret
    assert [search, fetch] = results(reader)
    assert %{"call_id" => "one", "error" => false} = search.payload
    assert %{"call_id" => "two", "error" => false} = fetch.payload
    assert %{"matches" => [pin]} = JSON.decode!(search.payload["output"])
    assert pin == c.pin
    assert %{"matches" => [row]} = JSON.decode!(fetch.payload["output"])
    assert row["excerpt"] == c.long and Map.delete(row, "excerpt") == pin

    for result <- [search, fetch] do
      assert result.payload["metadata"]["evidence_origin"] == "derived"
      refute Index.eligible?(result)
      refute JSON.encode!(result.payload["structured_content"]) =~ "blue seal"
      writer = %{c.history | tools: ["episode_fetch", "episode_search"]}

      assert {:error, :invalid_episode} =
               Episodes.put(writer, %{id: "escalation"}, [
                 {"reader", result,
                  %{kind: :observation, excerpt: "export", workspace_revision: "v1"}}
               ])
    end

    assert :ok = Episodes.forget(c.history, c.rev)
    say(reader, "Try another task")
    assert cut(reader) == "ok"

    for request <- Enum.drop(Scripted.requests(provider), 3) do
      refute input(request) =~ "blue seal"
      refute input(request) =~ "The seal is blue."
    end

    assert Enum.at(results(reader), 1).payload["output"] =~ "blue seal"
    GenServer.stop(reader)
  end

  test "a denied neighbor withholds the whole expansion, an allowed radius preserves order", c do
    args = Map.put(c.args, "radius", 1)

    restricted = %{
      c.history
      | authorize: fn
          :read, pin -> if pin["offset"] == 2, do: :deny, else: :allow
          _, _ -> :allow
        end
    }

    script = [Scripted.tool_call("fetch", "episode_fetch", args), Scripted.complete("done")]
    {reader, provider} = start(%{c | history: restricted}, script)
    say(reader, "expand")
    assert [result] = results(reader)
    assert result.payload["error"]
    refute input(List.last(Scripted.requests(provider))) =~ @secret
    refute result.payload["output"] =~ "blue seal"
    GenServer.stop(reader)
    {reader, _} = start(c, script, [], id: "other")
    say(reader, "expand")
    [result] = results(reader)
    assert %{"matches" => rows} = JSON.decode!(result.payload["output"])
    assert Enum.map(rows, & &1["excerpt"]) == ["step one", c.long, @secret]
    GenServer.stop(reader)
  end

  test "caller scope, malformed filters, stale pins and a tiny output limit cannot reveal text",
       c do
    calls = [
      Scripted.tool_call("scope", "episode_search", %{"query" => @query, "scope" => "other"}),
      Scripted.tool_call("bad", "episode_search", %{"kind" => "unknown"}),
      Scripted.tool_call("stale", "episode_fetch", %{
        c.args
        | "revision" => String.duplicate("0", 64)
      }),
      Scripted.tool_call("expand", "episode_fetch", Map.put(c.args, "radius", 7)),
      Scripted.tool_call("tiny", "episode_fetch", c.args),
      Scripted.complete("done")
    ]

    {reader, provider} = start(c, calls, max_bytes: 512)
    say(reader, "look")
    assert length(results(reader)) == 5
    for result <- results(reader), do: assert(result.payload["error"])
    for request <- Scripted.requests(provider), do: refute(input(request) =~ "blue seal")
    GenServer.stop(reader)
  end

  test "tool policy and the final offered catalog both restrict explicit expansion", c do
    deny = fn _, _ -> {:deny, "forbidden"} end
    base = Harness.append_hooks(Harness.new(tools: []), before_tool_call: deny)
    drop = fn request, _ -> {:ok, %{request | tools: []}} end

    for {id, opts} <- [{"denied", [base: base]}, {"hidden", [after_hook: drop]}] do
      script = [Scripted.tool_call("one", "episode_fetch", c.args), Scripted.complete("done")]
      {reader, provider} = start(c, script, [], [id: id] ++ opts)
      say(reader, "look")
      assert [result] = results(reader)
      assert result.payload["error"]
      for request <- Scripted.requests(provider), do: refute(input(request) =~ "blue seal")
      GenServer.stop(reader)
    end
  end

  test "both modes together do not duplicate an expanded source on a tool wave", c do
    script = [Scripted.tool_call("one", "episode_fetch", c.args) | answers(2)]
    {reader, provider} = start(c, script, mode: :both)
    say(reader, @query)
    assert [first, last] = Scripted.requests(provider)
    assert [_] = injected(first)
    assert injected(last) == []
    assert length(:binary.matches(input(last), "blue seal")) == 1
    say(reader, @query)
    visible = List.last(Scripted.requests(provider))
    assert injected(visible) == []
    assert length(:binary.matches(input(visible), "blue seal")) == 1
    assert {:ok, receipt} = SourceMemory.receipt(reader, "continuity.recall")

    assert {:ok, %{"delivered" => true, "outcome" => "already_visible", "added_bytes" => 0}} =
             Memory.receipt(reader, receipt["request_id"], "continuity.recall")

    GenServer.stop(reader)
  end

  defp source(text, seq) do
    entry = Entry.new(:user, %{"text" => text}, seq: seq)
    {"writer", entry, %{kind: :dialogue, excerpt: text}}
  end

  defp results(session),
    do: Enum.filter(Session.snapshot(session).entries, &(&1.type == :tool_result))

  defp start(c, script, opts \\ [], session_opts \\ []) do
    episodes = [mode: Keyword.get(opts, :mode, :tool), reader: fn _ -> {:ok, c.history} end]

    episodes =
      if opts[:embedder], do: Keyword.put(episodes, :embedder, opts[:embedder]), else: episodes

    policy = [
      authorize: fn id -> {:ok, id, "epoch", nil} end,
      episodes: episodes,
      timeout_ms: 5_000,
      max_bytes: Keyword.get(opts, :max_bytes, 8192)
    ]

    open(
      c,
      script,
      Keyword.merge([id: "reader", extensions: [{Continuity, policy}]], session_opts)
    )
  end
end
