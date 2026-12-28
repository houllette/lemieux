defmodule Lemieux.CLI.ProjectMemorySearchTest do
  # stderr is a named device shared by the VM. An unrelated CLI refusal
  # once landed inside the exact operator fallback warning under test.
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  import LemieuxTest.ContinuityFixtures, only: [say: 2, input: 1, injected: 1, requests_after: 3]
  import LemieuxTest.ProjectMemoryFixtures

  alias Lemieux.CLI
  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.Indexer
  alias Lemieux.CLI.ProjectMemory.Vectors
  alias Lemieux.Conversation.Command.AgentMemory, as: Command
  alias Lemieux.Embeddings
  alias Lemieux.Entry
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Memory.Episodes
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tool
  alias LemieuxTest.ProjectMemoryFixtures.Narrow
  alias LemieuxTest.ProjectSearchFixtures, as: Fixture

  @moduletag :tmp_dir
  @decision "For parcel labels use letter paper."

  setup {LemieuxTest.ProjectMemoryFixtures, :project}

  test "configured search works once across the operator, slash and both authorized tools", c do
    command(c, ["enable"])
    command(c, ["set", "label.paper", @decision])
    {writer, _} = start(c, [Scripted.complete("ok")])
    source = say(writer, "Project decision: Use quartz for press exports.")
    GenServer.stop(writer)

    c = configured(c)

    assert %{
             "memory_search" => %{
               "mode" => "auto",
               "effective" => "words",
               "state" => "missing",
               "automatic" => "supported",
               "semantic" => "review_only",
               "model" => "fixture:local"
             }
           } =
             command(c, ["status"])

    refute_received {:document, _}
    assert [%{"entry_id" => id}] = command(c, ["search", "printing color"])
    assert id == source.id
    assert_receive {:document, docs}
    assert Enum.sort(docs) == ["Use quartz for press exports.", "label.paper " <> @decision]
    assert_receive {:query, ["printing color"]}

    script = [
      Scripted.complete("ok"),
      Scripted.tool_call("past", "episode_search", %{"query" => "printing color"}),
      Scripted.tool_call("key", "agent_memory", %{
        "lifetime" => "project",
        "action" => "search",
        "query" => "sheet dimensions"
      }),
      Scripted.complete("ok")
    ]

    {session, provider} = start(c, script, ~w(--permission-mode full_auto))
    assert slash(session, "status project") =~ "fixture:local"
    assert slash(session, "status project") =~ "semantic matches for local review"
    assert slash(session, "search project printing color") =~ "Use quartz"
    assert_receive {:query, ["printing color"]}
    assert slash(session, "search project sheet dimensions") =~ @decision
    assert_receive {:query, ["sheet dimensions"]}
    assert slash(session, "search project label.paper") =~ @decision
    assert slash(session, "search session sheet dimensions") =~ "No matching"
    say(session, "What printing color?")
    assert_received {:query, ["What printing color?"]}
    why = slash(session, "why")
    assert why =~ "0 bytes"
    assert why =~ "/agent-memory search project"
    refute why =~ "printing color"
    refute why =~ "quartz"
    refute_received {:query, _}
    assert [] = injected(hd(Scripted.requests(provider)))
    say(session, "Check the previous choices")
    assert_received {:query, ["Check the previous choices"]}
    [_, _, history, keys] = Scripted.requests(provider)
    assert input(history) =~ source.id
    refute input(history) =~ "Use quartz"
    assert input(keys) =~ @decision
    assert_received {:query, ["printing color"]}
    assert_received {:query, ["sheet dimensions"]}
    refute_received {:document, _}

    command(c, ["disable"])
    assert slash(session, "search project printing color") =~ "disabled"
    assert [] = command(c, ["search", "printing color"])
    assert [%{"entry_id" => ^id}] = command(c, ["search", "quartz"])
    refute_received {:query, _}
  end

  @tag :disk_transcript
  test "personal encoder choices never grant a new lifetime or start implicit searches elsewhere",
       c do
    c = configured(c)
    command(c, ["set", "paper", @decision])
    {original, _} = start(c, [])
    id = LemieuxTest.SessionFixtures.stop_and_return_id(original)
    assert [] == command(c, ["search", "sheet dimensions"])
    command(c, ["enable"])
    assert [] == command(c, ~w(search sheet dimensions --no-memory-search))

    for {flags, host} <- [
          {~w(--no-memory-search), :tui},
          {~w(--agent-memory session), :tui},
          {~w(--agent-memory project), :tui},
          {~w(--agent-memory off), :tui},
          {["--resume", id], :tui},
          {[], :run},
          {~w(--agent-memory project), :run}
        ] do
      {session, _} = start(c, [], flags, host)
      refute Enum.any?(Session.tools(session), &match?(%{controls: %{encoder: %{}}}, &1))
      GenServer.stop(session)
    end

    {override, _} = start(c, [], ~w(--memory-embedder other))
    tool = Enum.find(Session.tools(override), &(Tool.name(&1) == "agent_memory"))
    assert tool.search[:embedder].id == "local:11434:other"
    refute tool.controls[:encoder]
    GenServer.stop(override)
    refute_received {:query, _}
    refute_received {:document, _}
  end

  test "a replacement catalog, disabled tools and --config none leave no indexing job", c do
    c = configured(c)
    command(c, ["enable"])
    command(c, ["set", "label.paper", @decision])

    for settings <- [:none, :catalog, "project_memory", "agent_memory"] do
      config =
        if is_binary(settings),
          do: Map.put(Fixture.settings(), "disabled_extensions", [settings]),
          else: Fixture.settings()

      File.write!(c.config, JSON.encode!(config))

      ctx =
        case settings do
          :none -> %{c | config: "none"}
          :catalog -> %{c | runtime: Keyword.put(c.runtime, :tools, [])}
          _ -> c
        end

      {session, _} = start(ctx, [])
      refute "episode_search" in names(session)
      assert :none = Indexer.find(c.runtime[:supervisor], session)
      GenServer.stop(session)
    end

    refute_received {:document, _}
    assert :missing = Vectors.read(c.dir)
  end

  test "removing fetch from the final request withholds model queries from the encoder", c do
    c = configured(c)
    command(c, ["enable"])
    assert {:ok, policy} = ProjectMemory.operator(c.dir)
    assert {:ok, grant} = ProjectMemory.grant(policy, :operator, true)

    assert {:ok, _} =
             Episodes.put(grant, %{id: "withheld-press-color"}, [Fixture.source("Use quartz.")])

    c = %{c | runtime: Keyword.put(c.runtime, :extensions, [Narrow])}

    script = [
      Scripted.tool_call("history", "episode_search", %{"query" => "printing color"}),
      Scripted.complete("ok")
    ]

    {session, provider} = start(c, script, ~w(--permission-mode full_auto))
    assert_receive {:document, ["Use quartz."]}
    await_rows(c, session, 1)
    [request, result] = requests_after(session, provider, "Check my past decisions.")
    refute Enum.any?(request.tools, &(Tool.name(&1) == "episode_fetch"))
    refute_received {:query, _}
    assert input(result) =~ "[Historical evidence withheld]"
    refute input(result) =~ "withheld-press-color"
  end

  test "search-only mode respects a narrowed catalog and never rewrites automatic matching", c do
    c = configured(c)
    config = put_in(Fixture.settings(), ["memory_search", "mode"], "search")
    File.write!(c.config, JSON.encode!(Map.put(config, "capture", false)))
    command(c, ["enable"])
    command(c, ["set", "label.paper", @decision])
    {session, provider} = start(c, [Scripted.complete("ok")])
    assert_receive {:document, ["label.paper " <> @decision]}
    await_rows(c, session, 1)

    assert %{"memory_search" => %{"mode" => "search", "automatic" => "words"}} =
             command(c, ["status"])

    assert slash(session, "search project sheet dimensions") =~ @decision
    assert_received {:query, ["sheet dimensions"]}
    say(session, "Which sheet dimensions?")
    assert [] = injected(hd(Scripted.requests(provider)))
    assert {:ok, _} = Session.disable_tools(session, ["episode_fetch"])
    assert slash(session, "status project") =~ "explicit words"
    assert slash(session, "search project sheet dimensions") =~ "word search"
    assert slash(session, "search project parcel") =~ @decision
    refute_received {:query, _}
  end

  test "operator JSON stays an array with a separate redacted fallback notice", c do
    c = configured(c)
    command(c, ["enable"])
    command(c, ["set", "letter", @decision])

    factory = fn _ ->
      {Embeddings.new("broken", fn _, _ -> raise "private text" end),
       fn -> {:error, :offline} end}
    end

    c = %{c | runtime: Keyword.put(c.runtime, :memory_encoder, factory)}

    warning =
      capture_io(:stderr, fn ->
        assert [%{"excerpt" => @decision}] = command(c, ["search", "parcel labels"])
      end)

    assert warning == "lmx: Using word search (unavailable).\n"

    assert "" =
             capture_io(:stderr, fn ->
               assert [%{"excerpt" => @decision}] =
                        command(c, ["search", "parcel", "--no-memory-search"])
             end)

    assert %{"memory_search" => %{"effective" => "words"}} =
             command(c, ["status", "--no-memory-search"])
  end

  test "an enrolled terminal indexes after commit and cancels work on exit without holding the store",
       c do
    c = configured(c)
    owner = self()

    factory = fn model ->
      {base, digest} = Fixture.factory(owner).(model)

      hold =
        Embeddings.new(base.id, fn intent, texts ->
          send(owner, {:encoding, self(), intent, texts})

          receive do
            :resume -> base.encode.(intent, texts)
          after
            :timer.minutes(1) -> {:error, :timeout}
          end
        end)

      {hold, digest}
    end

    c = %{c | runtime: Keyword.put(c.runtime, :memory_encoder, factory)}
    command(c, ["enable"])
    command(c, ["set", "paper", @decision])
    {session, p} = start(c, [Scripted.complete("ok"), Scripted.complete("ok")])
    assert_receive {:encoding, worker, :document, ["paper " <> @decision]}
    assert {:ok, indexer} = Indexer.find(c.runtime[:supervisor], session)
    ref = Process.monitor(indexer)
    text = slash(session, "search project parcel")
    assert text =~ @decision
    assert text =~ "word search"
    say(session, "Continue our work")
    assert injected(hd(Scripted.requests(p))) == []
    send(worker, :resume)
    assert_receive {:document, _}
    await_rows(c, session, 1)

    say(session, "Project decision: Use quartz for press exports.")
    assert_receive {:encoding, pending, :document, ["Use quartz for press exports."]}
    monitor = Process.monitor(pending)

    assert [%{"excerpt" => "Use quartz for press exports."}] =
             command(c, ~w(search quartz --no-memory-search))

    GenServer.stop(session)
    assert_receive {:DOWN, ^ref, :process, ^indexer, _}
    assert_receive {:DOWN, ^monitor, :process, ^pending, _}
    assert {:ok, %{rows: rows}} = Vectors.read(c.dir)
    assert map_size(rows) == 1

    {next, _} = start(c, [])
    assert_receive {:encoding, resumed, :document, ["Use quartz for press exports."]}
    send(resumed, :resume)
    await_rows(c, next, 2)
    GenServer.stop(next)
  end

  defp await_rows(c, session, count) do
    # An encoder reports the input before the indexer publishes the result.
    # Wait for that session to acknowledge the snapshot, then check the file.
    assert {:ok, indexer} = Indexer.find(c.runtime[:supervisor], session)
    LemieuxTest.Sync.state(indexer, &match?(%{stamp: %{count: ^count}}, &1))
    assert {:ok, %{rows: rows}} = Vectors.read(c.dir)
    assert map_size(rows) == count
  end

  test "a configured encoder is available to deliberate searches only in enrolled sessions", c do
    command(c, ["enable"])
    {session, _} = start(c, [], ~w(--memory-embedder demo-local))
    search = Enum.find(Session.tools(session), &(Tool.name(&1) == "episode_search"))
    assert search.config.embedder.id == "local:11434:demo-local"

    assert capture_io(:stderr, fn ->
             assert {:error, 2} =
                      CLI.run(
                        ["agent-memory", "search", "sample", "--memory-embedder", "remote:cloud"],
                        c.runtime
                      )
           end) =~ "agent-memory"
  end

  test "explicit operator search encodes only the current approved project decision", c do
    command(c, ["enable"])
    {session, _} = start(c, [Scripted.complete("ok")])
    say(session, "Project decision: #{@decision}")
    [ref] = command(c, ["list"])
    key = ref["key"]
    corrected = command(c, ["set", key, "Use A4.", "--if-entry", ref["entry_id"]])
    command(c, ["alias", key, corrected["entry_id"], "internal alias"])

    owner = self()

    encoder =
      Embeddings.new("test", fn intent, texts ->
        send(owner, {intent, texts})
        {:ok, Enum.map(texts, fn _ -> [1, 0] end)}
      end)

    query = "shipping dimensions"
    assert [] = command(c, ["search", query])
    action = {:agent_memory_search, "project", query, [embedder: encoder, timeout_ms: 1000]}
    assert {:ok, json} = Command.manage({:project, c.dir}, action, :json)
    assert [%{"key" => ^key, "excerpt" => "Use A4."}] = JSON.decode!(json)
    assert_received {:query, [^query]}
    assert_received {:document, ["Use A4."]}
    command(c, ["forget", key, corrected["entry_id"]])
    assert {:ok, "[]"} = Command.manage({:project, c.dir}, action, :json)
    refute_received {:document, _}
  end

  test "disabling or re-enabling invalidates open readers and writers", c do
    command(c, ["enable"])
    assert {:ok, policy} = ProjectMemory.enrollment(c.dir)
    assert {:ok, writer} = ProjectMemory.grant(policy, :capture)
    source = Entry.new(:user, %{"text" => @decision})
    sources = [{"old", source, %{kind: :decision, excerpt: @decision}}]
    assert {:ok, _} = Episodes.put(writer, %{id: "label"}, sources)
    assert {:ok, reader} = ProjectMemory.grant(policy, :read)
    assert {:ok, [ref]} = Episodes.search(reader, %{id: "label"})
    assert {:error, :unauthorized} = Episodes.forget(reader, ref["episode_revision"])
    assert %{"enabled" => false} = command(c, ["disable"])
    assert {:error, :unauthorized} = Episodes.fetch(reader, [ref])
    command(c, ["enable"])
    assert {:error, :unauthorized} = Episodes.search(reader, %{id: "label"})
    assert {:error, :unauthorized} = Episodes.put(writer, %{id: "late"}, sources)
    assert {:ok, current} = ProjectMemory.enrollment(c.dir)
    assert {:ok, fresh} = ProjectMemory.grant(current, :read)
    assert {:error, :stale} = Episodes.fetch(fresh, [ref])
    assert {:ok, [_]} = Episodes.search(fresh, %{id: "label"})
  end

  test "status counts only current eligible decisions and never asks the model to embed", c do
    assert %{"enabled" => false, "memory_search" => %{"state" => "disabled"}} =
             command(c, ["status"])

    command(c, ["enable"])

    assert %{"memory_search" => %{"mode" => "off", "effective" => "words"}} =
             command(c, ["status"])

    command(c, ["set", "label.paper", @decision])
    command(c, ["set", "private", "An example password is not a public decision."])
    c = configured(c)

    assert %{
             "state" => "missing",
             "effective" => "words",
             "model" => "fixture:local",
             "eligible" => 1,
             "indexed" => 0,
             "pending" => 1
           } = command(c, ["status"])["memory_search"]

    refute_received {:document, _}
    refute_received {:query, _}
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert_received {:document, ["label.paper " <> @decision]}

    assert %{"state" => "ready", "effective" => "search", "indexed" => 1, "pending" => 0} =
             command(c, ["status"])["memory_search"]

    command(c, ["set", "other", "Use quartz for press exports."])

    assert %{"state" => "stale", "eligible" => 2, "indexed" => 1, "pending" => 1} =
             command(c, ["status"])["memory_search"]

    text =
      capture_io(fn ->
        assert :ok = CLI.run(["agent-memory", "--config", c.config, "status"], c.runtime)
      end)

    assert text =~ "1 of 2"
    assert text =~ "reindex"
    refute text =~ @decision
    refute text =~ "label.paper"
    refute text =~ c.dir
    refute text =~ "quartz"
    refute_received {:document, _}
    refute_received {:query, _}
    assert %{"reindexed" => 2} = command(c, ["reindex"])
    assert_received {:document, docs}
    assert Enum.sort(docs) == ["label.paper " <> @decision, "other Use quartz for press exports."]
    assert %{"reindexed" => 2} = command(c, ["reindex"])
    assert_received {:document, again}
    assert Enum.sort(again) == Enum.sort(docs)
  end

  test "changed model identity, unavailable metadata and damaged vectors have separate safe actions",
       c do
    c = configured(c)
    command(c, ["enable"])
    command(c, ["set", "paper", @decision])
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert_received {:document, [_]}
    path = Vectors.path(c.dir)
    published = File.read!(path)

    with_digest = fn result ->
      factory = fn model ->
        {encoder, _} = c.runtime[:memory_encoder].(model)
        {encoder, fn -> result end}
      end

      %{c | runtime: Keyword.put(c.runtime, :memory_encoder, factory)}
    end

    revised = with_digest.({:ok, Lemieux.Contract.sha256("new weights")})

    digest = Lemieux.Contract.sha256("new weights")

    assert %{
             "state" => "stale",
             "fallback" => "model_changed",
             "indexed" => 0,
             "model_digest" => ^digest
           } =
             command(revised, ["status"])["memory_search"]

    offline = with_digest.({:error, {:missing, c.dir, "private cause"}})
    status = command(offline, ["status"])

    assert %{"state" => "unavailable", "effective" => "words", "eligible" => 1} =
             status["memory_search"]

    refute inspect(status) =~ "private cause"
    refute inspect(status) =~ c.dir

    message =
      capture_io(:stderr, fn ->
        assert {:error, 1} =
                 CLI.run(["agent-memory", "reindex", "--config", c.config], offline.runtime)
      end)

    assert message =~ "local model"
    refute message =~ c.dir
    refute message =~ "private cause"
    assert File.read!(path) == published
    refute_received {:document, _}

    File.write!(path, "corrupt vector data")

    assert %{"state" => "invalid", "indexed" => 0, "pending" => 1} =
             command(c, ["status"])["memory_search"]

    assert File.read!(path) == "corrupt vector data"
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert {:ok, _} = Vectors.read(c.dir)
    assert %{"excerpt" => @decision} = command(c, ["show", "paper"])
    command(c, ["disable"])
    assert %{"state" => "disabled", "indexed" => 0} = command(c, ["status"])["memory_search"]
    assert %{"excerpt" => @decision} = command(c, ["show", "paper"])
    refute_received {:query, _}
  end

  test "manual repair runs off the screen, can be cancelled and leaves the previous generation searchable",
       c do
    c = configured(c)
    command(c, ["enable"])
    command(c, ["set", "paper", @decision])
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert_received {:document, [_]}
    saved = File.read!(Vectors.path(c.dir))
    owner = self()

    factory = fn model ->
      {base, digest} = Fixture.factory(owner).(model)

      held =
        Embeddings.new(base.id, fn
          :document, batch ->
            send(owner, {:rebuilding, self()})

            receive do
              :release -> base.encode.(:document, batch)
            after
              :timer.minutes(1) -> {:error, :timeout}
            end

          :query, batch ->
            base.encode.(:query, batch)
        end)

      {held, digest}
    end

    {s, p} = start(%{c | runtime: Keyword.put(c.runtime, :memory_encoder, factory)}, [])
    assert slash(s, "reindex cancel") =~ "No manual rebuild"
    task = Task.async(fn -> slash(s, "reindex") end)
    assert_receive {:rebuilding, worker}
    monitor = Process.monitor(worker)
    assert slash(s, "status project") =~ "indexing"

    assert %{"state" => "indexing", "effective" => "search", "indexed" => 1} =
             command(c, ["status"])["memory_search"]

    assert slash(s, "search project sheet dimensions") =~ @decision
    assert slash(s, "reindex") =~ "already running"
    assert slash(s, "reindex cancel") =~ "cancel"
    assert Task.await(task) =~ "cancel"
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    assert File.read!(Vectors.path(c.dir)) == saved
    assert %{"excerpt" => @decision} = command(c, ["show", "paper"])
    assert [] == Scripted.requests(p)
    GenServer.stop(s)
  end

  test "repair cannot widen a read-only or disabled terminal", c do
    c = configured(c)
    command(c, ["enable"])
    {reader, _} = start(c, [], ["--memory-access", "read-only"])
    assert slash(reader, "reindex") =~ "read-only"
    {plain, _} = start(c, [], ["--no-memory-search"])
    assert slash(plain, "reindex") =~ "configured local model"
    {enrolled, _} = start(c, [])
    command(c, ["disable"])
    assert slash(enrolled, "reindex") =~ "disabled"
    refute_received {:document, _}
    refute_received {:query, _}
  end

  test "why counts the dispatched payload and never reports an unmatched proposal as delivered",
       c do
    command(c, ["enable"])
    key = command(c, ["set", "labels.paper", @decision])
    {reader, provider} = start(c, [Scripted.complete("ok")])
    assert why(reader)["outcome"] == "not_requested"
    [request] = requests_after(reader, provider, "Parcel labels paper?")

    [body] =
      for %{payload: %{"source" => "source_memory"} = payload} <- request.entries, do: payload

    expected = byte_size(JSON.encode!(%{"type" => "user", "payload" => body})) + 1

    assert %{
             "delivered" => true,
             "outcome" => "selected",
             "added_bytes" => ^expected,
             "sources" => [source]
           } = report = why(reader)

    assert report["why"] =~ "Delivered"
    assert source["key"] == "labels.paper"
    assert source["entry_id"] == key["entry_id"]
    refute JSON.encode!(report) =~ @decision
    refute JSON.encode!(report) =~ c.dir

    stale = %{
      "outcome" => "selected",
      "request_id" => "absent",
      "added_bytes" => 900,
      "sources" => [%{"path" => c.dir, "key" => "private"}]
    }

    put_receipt(reader, stale)

    assert %{"delivered" => false, "outcome" => "withheld", "added_bytes" => 0, "sources" => []} =
             why(reader)

    assert slash(reader, "why") =~ "0 bytes"
    refute slash(reader, "why") =~ "private"

    for {outcome, semantic, hint} <- [
          {"unauthorized", "skipped", "access"},
          {"ambiguous", "conflict", "compare"},
          {"timeout", nil, "deadline"},
          {"miss", "timeout", "timed out"},
          {"miss", "indexing", "status"},
          {"retry_withheld", nil, "retry"},
          {"unsupported", "skipped", "skipped"},
          {c.dir, @decision, "unavailable"}
        ] do
      put_receipt(reader, %{"outcome" => outcome, "semantic" => semantic})
      report = why(reader)
      assert report["why"] =~ hint
      refute report["delivered"]
      assert report["added_bytes"] == 0
      refute JSON.encode!(report) =~ @decision
      refute JSON.encode!(report) =~ c.dir
    end

    assert [^request] = Scripted.requests(provider)
  end

  test "a local suggestion must still name one approved active source, and never approves its own alias",
       c do
    command(c, ["enable"])
    {writer, _} = start(c, [Scripted.complete("ok")])
    entry = say(writer, "Project decision: " <> @decision)
    key = "@" <> entry.id
    row = command(c, ["show", key])
    c = configured(c)
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    {reader, p} = start(c, [])
    assert slash(reader, "suggestion") =~ "No current suggestion"
    put_suggestion(reader, row)
    assert why(reader)["semantic"] == "proposed"
    assert slash(reader, "why") =~ "/agent-memory suggestion"
    refute slash(reader, "why") =~ key
    refute slash(reader, "why") =~ @decision
    shown = slash(reader, "suggestion")
    assert shown =~ key
    assert shown =~ entry.id
    assert shown =~ @decision
    assert shown =~ "alias project"
    refute command(c, ["show", key])["alias"]
    assert slash(reader, "alias project #{key} #{entry.id} waybill size") =~ "Saved"
    assert slash(reader, "suggestion") =~ @decision
    assert slash(reader, "unalias project #{key} #{entry.id}") =~ "Removed"
    assert slash(reader, "replace project #{key} #{entry.id} Use A4 paper.") =~ "Saved"
    assert slash(reader, "suggestion") =~ "No current suggestion"
    assert slash(reader, "alias project #{key} #{entry.id} wrong alias") =~ "changed"
    replacement = command(c, ["show", key])
    refute replacement["alias"]
    put_suggestion(reader, replacement)
    assert slash(reader, "suggestion") =~ "Use A4 paper."
    assert slash(reader, "forget project #{key} #{replacement["entry_id"]}") =~ "Forgot"
    assert slash(reader, "suggestion") =~ "No current suggestion"

    command(c, ["set", "label", @decision])
    {:ok, active} = Storage.recall({:project, c.dir}, "label")
    put_suggestion(reader, active)
    assert slash(reader, "suggestion") =~ @decision
    refute slash(reader, "suggestion") =~ "alias project"
    command(c, ["disable"])
    command(c, ["enable"])
    assert slash(reader, "suggestion") =~ "disabled"
    refute slash(reader, "suggestion") =~ @decision
    assert slash(reader, "forget project label #{active["entry_id"]}") =~ "disabled"
    assert %{"excerpt" => @decision} = command(c, ["show", "label"])
    assert [] == Scripted.requests(p)
    refute_received {:query, _}
  end

  defp put_suggestion(session, row) do
    digest =
      Lemieux.Contract.sha256(
        JSON.encode!([row["entry_id"], row["source_revision"] || row["revision"]])
      )

    put_receipt(session, %{
      "outcome" => "review",
      "semantic" => "proposed",
      "proposal_sha256" => digest
    })
  end

  defp put_receipt(session, value) do
    ns = "continuity.recall"
    {:ok, doc} = Session.document(session, ns)
    assert {:ok, _} = Session.put_document(session, ns, doc.revision, value)
  end

  defp why(session) do
    {:ok, json} = Command.manage({:session, session}, {:agent_memory_why, "session"}, :json)
    JSON.decode!(json)
  end

  test "keyboard navigation on a narrow screen reaches status, why and cancel without running a prompt",
       c do
    alias Lemieux.TUI
    alias Lemieux.TUI.TestSupport, as: UI
    c = configured(c)
    command(c, ["enable"])
    command(c, ["set", "paper", @decision])
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert_received {:document, [_]}
    {s, p} = start(c, [])
    frame = %ExRatatui.Frame{width: 36, height: 16}
    screen = UI.tui(commands: [Command], session: s, test_mode: {36, 16})
    menu = UI.type(screen, "/agent-memory st")
    assert UI.suggestions(menu).items == ["status project", "status session"]
    assert length(TUI.render(menu, frame)) > 3
    selected = menu |> UI.press("down") |> UI.press("up") |> UI.press("tab")
    assert UI.typed(selected) == "/agent-memory status project"
    pending = UI.press(selected, "enter")
    assert_receive {:said, status} = response
    assert status =~ "1 of 1 indexed"
    refute status =~ c.dir
    refute status =~ @decision
    assert {:noreply, active} = TUI.handle_info(response, pending)
    assert UI.screen(active) =~ "1 of 1 indexed"
    assert [{%ExRatatui.Widgets.Paragraph{text: lines}, rect} | _] = TUI.render(active, frame)
    assert rect.width <= frame.width
    visible = Enum.map_join(lines, "\n", fn line -> Enum.map_join(line.spans, & &1.content) end)
    assert visible =~ "1 of 1 indexed"
    refute visible =~ @decision
    stage = UI.type(active, "/agent-memory rei")
    assert UI.suggestions(stage).items == ["reindex", "reindex cancel"]
    cancel = stage |> UI.press("down") |> UI.press("tab")
    assert UI.typed(cancel) == "/agent-memory reindex cancel"
    waiting = UI.press(cancel, "enter")
    assert_receive {:said, "No manual rebuild" <> _} = stopped
    assert {:noreply, next} = TUI.handle_info(stopped, waiting)
    next |> UI.type("/agent-memory wh") |> UI.press("enter")
    assert_receive {:said, "No recall attempted." <> _}
    refute_received {:document, _}
    refute_received {:query, _}
    assert [] == Scripted.requests(p)
    GenServer.stop(s)
  end

  test "a grant rotated between inspection and publication cannot approve a review in the new epoch",
       c do
    command(c, ["enable"])
    {writer, _} = start(c, [Scripted.complete("ok")])
    entry = say(writer, "Project decision: " <> @decision)
    history = "@" <> entry.id
    named = command(c, ["set", "paper", @decision])
    {:ok, policy} = ProjectMemory.enrollment(c.dir)
    command(c, ["disable"])
    command(c, ["enable"])

    actions = [
      {:agent_memory_alias, "project", history, entry.id, "press size"},
      {:agent_memory_show, "project", history},
      {:agent_memory_set, "project", history, "Use A4.", entry.id, nil},
      {:agent_memory_forget, "project", history, entry.id},
      {:agent_memory_set, "project", "paper", "Use A4.", named["entry_id"], nil},
      {:agent_memory_forget, "project", "paper", named["entry_id"]}
    ]

    for action <- actions do
      assert {:error, :unauthorized} = ProjectMemory.edit_current(policy, action)
    end

    assert %{"excerpt" => @decision} = record = command(c, ["show", history])
    refute record["alias"]
    assert %{"excerpt" => @decision} = command(c, ["show", "paper"])
  end

  test "rolling back auto to search, words and disable keeps the reviewed and withdrawn decisions",
       c do
    command(c, ["enable"])
    {writer, _} = start(c, [Scripted.complete("ok"), Scripted.complete("ok")])
    saved = say(writer, "Project decision: " <> @decision)
    retired = say(writer, "Project decision: Use quartz for press exports.")
    GenServer.stop(writer)
    key = "@" <> saved.id
    command(c, ["alias", key, saved.id, "dispatch stationery"])
    command(c, ["forget", "@" <> retired.id, retired.id])
    old = command(c, ["set", "previous", "Use sage."])
    command(c, ["forget", "previous", old["entry_id"]])

    c = configured(c)
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert_received {:document, [@decision]}
    {auto, _} = start(c, [])

    for mode <- ["search", "off"] do
      settings = put_in(Fixture.settings(), ["memory_search", "mode"], mode)
      File.write!(c.config, JSON.encode!(settings))
      assert slash(auto, "status project") =~ "explicit words"

      assert %{"memory_search" => %{"mode" => ^mode}, "history" => 1, "withdrawn" => 1} =
               command(c, ["status"])

      {s, p} = start(c, [Scripted.complete("ok")])
      say(s, "How should we paint the office?")
      assert [] = injected(hd(Scripted.requests(p)))
      assert slash(s, "search project dispatch stationery") =~ @decision
      if mode == "search", do: assert_received({:query, ["dispatch stationery"]})
      GenServer.stop(s)
      assert File.regular?(Vectors.path(c.dir))
      refute_received {:query, _}
      refute_received {:document, _}
    end

    command(c, ["disable"])
    assert :missing = Vectors.read(c.dir)
    assert %{"excerpt" => @decision, "alias" => "dispatch stationery"} = command(c, ["show", key])
    assert [] = command(c, ["search", "quartz"])

    assert %{"enabled" => false, "history" => 1, "history_used" => 2, "withdrawn" => 1} =
             command(c, ["status"])

    command(c, ["enable"])
    c = configured(c)
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert_received {:document, [@decision]}
    assert %{"history" => 1, "history_used" => 2, "withdrawn" => 1} = command(c, ["status"])
  end

  test "status and repair errors do not echo arbitrary configuration names", c do
    File.write!(
      c.config,
      JSON.encode!(%{
        "version" => 1,
        "memory_search" => %{
          "provider" => "ollama",
          (c.dir <> "/private-name") => "private value"
        }
      })
    )

    for verb <- ["status", "reindex"] do
      error =
        capture_io(:stderr, fn ->
          assert {:error, 1} = CLI.run(["agent-memory", "--config", c.config, verb], c.runtime)
        end)

      assert error =~ "config"
      refute error =~ "private-name"
      refute error =~ c.dir
      refute error =~ "private value"
    end
  end
end
