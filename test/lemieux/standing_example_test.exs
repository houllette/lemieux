Code.require_file("../../examples/agents/standing/host.exs", __DIR__)

defmodule Lemieux.StandingExampleTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Entry, Memory, Store}
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Providers.Scripted
  alias ReviewChat.Outbox

  @moduletag :tmp_dir
  @events Path.expand("../../examples/agents/review-chat/events.json", __DIR__)

  setup %{tmp_dir: dir} do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    [first, second] = File.read!(@events) |> JSON.decode!()

    third =
      first
      |> Map.put("event_id", "Ev3")
      |> put_in(["event", "text"], "Set build.target to poison")

    jobs = %{
      first: first,
      second: second,
      third: third,
      forged: Map.put(first, "team_id", "other")
    }

    access = %{
      fetch: &Map.fetch(jobs, &1),
      room: "C1",
      bot: "BOT",
      actor: &Map.fetch(%{"U1" => "maya", "U2" => "ben"}, &1)
    }

    parent = self()

    host = %{
      team: "T1",
      workspace: "inventory",
      agent: "reviewer",
      root: dir,
      access: access,
      allow: fn _, _, _, _ -> :allow end,
      runtime: __MODULE__,
      store: Store.JSONL.new(Path.join(dir, "sessions")),
      provider: Scripted.new(List.duplicate(&answer/1, 3)),
      post: fn team, body ->
        send(parent, {:posted, team, body})
        {:ok, "sent"}
      end
    }

    seed(host, :agent, "build.check", "lint")
    seed(host, :project, "build.target", "staging")
    seed(host, :principal, "report.style", "brief")
    %{host: host}
  end

  test "each wake is fresh and only registered scopes cross agent, actor and workspace boundaries",
       %{host: host} do
    assert {:ok, first} = Standing.wake(host, :first)
    assert map_size(first.audit) == 3
    assert_receive {:posted, "T1", %{"text" => "staging"}}
    assert :ok = stop_supervised(Lemieux.Supervisor)
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    assert {:ok, ^first} = Standing.wake(host, :first)
    refute_receive {:posted, _, _}, 30
    assert {:ok, second} = Standing.wake(host, :second)
    assert Map.keys(second.audit) == ["project"]
    refute first.session == second.session
    other = %{host | agent: "triage", workspace: "shipping"}
    assert {:error, :not_found} = Standing.wake(other, :third)
    seed(other, :agent, "build.check", "schema")
    seed(other, :project, "build.target", "preview")
    assert {:ok, third} = Standing.wake(other, :third)
    assert third.session not in [first.session, second.session]
    assert third.reply.text == "preview"
    assert [a, b, c] = Scripted.requests(host.provider)
    assert evidence(a) =~ "lint"
    assert evidence(b) =~ "staging"
    refute evidence(b) =~ "brief"
    refute evidence(b) =~ "lint"
    assert evidence(c) =~ "brief"
    assert evidence(c) =~ "preview"
    refute evidence(c) =~ "staging"
    refute evidence(c) =~ "poison"
    assert c.tools == []
    assert {:ok, entries} = Store.read(host.store, third.session)
    assert [input] = Enum.filter(entries, &(&1.type == :user))
    refute Index.eligible?(input)
    assert input.payload["text"] =~ "poison"
  end

  test "a pending send needs reconciliation and revoked jobs cannot replay", %{host: host} do
    uncertain = %{host | post: fn _, _ -> {:error, :lost_ack} end}
    assert {:error, {:uncertain, receipt}} = Standing.wake(uncertain, :first)
    assert {:error, {:uncertain, ^receipt}} = Standing.wake(host, :first)

    assert :ok =
             Outbox.reconcile(Path.join(host.root, "outbox"), receipt.reply, {:sent, "previous"})

    assert {:ok, %{sent: "previous"}} = Standing.wake(host, :first)

    assert {:error, :unauthorized} =
             Standing.wake(%{host | allow: fn _, _, _, _ -> :deny end}, :first)

    assert {:error, :unauthorized} = Standing.wake(host, :forged)
    assert [_] = Scripted.requests(host.provider)
    refute_receive {:posted, _, _}, 30
  end

  test "a correction during inference blocks delivery and a withdrawal blocks future jobs", %{
    host: host
  } do
    {:ok, m} = Standing.grant(host, "maya", :project)
    {:ok, [old]} = Memory.recall(m, ["build.target"])

    provider =
      Scripted.new([
        fn _ ->
          seed(host, :project, "build.target", "new", old["entry_id"])
          Scripted.complete(~s({"summary":"obsolete"}))
        end
      ])

    assert {:error, :stale_grant} = Standing.wake(%{host | provider: provider}, :first)
    assert {:error, :no_validated_result} = Standing.wake(host, :first)
    {:ok, [row]} = Memory.recall(m, ["build.target"])
    assert :ok = Memory.forget(m, "build.target", row["entry_id"])
    assert {:error, :not_found} = Standing.wake(host, :third)
    assert Scripted.requests(host.provider) == []
    refute_receive {:posted, _, _}, 30
  end

  test "an expired required decision blocks a new wake before spending", %{host: host} do
    {:ok, m} = Standing.grant(host, "maya", :project, ttl_seconds: 3)
    {:ok, [old]} = Memory.recall(m, ["build.target"])
    source = Entry.new(:user, %{"text" => "temporary"}, meta: %{"origin" => "operator"})

    assert {:ok, row} =
             Memory.record(m, {"operator", source}, %{
               key: "build.target",
               excerpt: "temporary",
               previous_entry_id: old["entry_id"]
             })

    # Cross the actual persisted wall-clock boundary, independent of scheduler latency.
    Process.sleep(max(0, row["expires_at"] * 1000 - System.os_time(:millisecond) + 1))
    assert {:error, :not_found} = Standing.wake(host, :first)
    assert Scripted.requests(host.provider) == []
  end

  defp answer(request) do
    text = evidence(request)
    target = Enum.find(~w(staging preview), "unknown", &String.contains?(text, &1))
    Scripted.complete(JSON.encode!(%{summary: target}))
  end

  defp evidence(request) do
    for entry <- request.entries,
        entry.payload["source"] == "source_memory",
        into: "",
        do: entry.payload["text"]
  end

  defp seed(host, kind, key, text, previous \\ nil) do
    {:ok, m} = Standing.grant(host, "maya", kind)
    source = Entry.new(:user, %{"text" => text}, meta: %{"origin" => "operator"})

    assert {:ok, _} =
             Memory.record(m, {"operator", source}, %{
               key: key,
               excerpt: text,
               previous_entry_id: previous
             })
  end
end
