defmodule Lemieux.Extensions.Browser.SessionTest do
  use ExUnit.Case, async: true

  alias Lemieux.Extensions.Browser
  alias Lemieux.Extensions.Goal
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias LemieuxTest.BrowserDriver
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @origin "http://127.0.0.1:4298"
  @open %{"url" => @origin <> "/"}

  setup %{tmp_dir: dir} do
    c = SessionFixtures.runtime(dir)

    Map.put(c, :opts,
      origins: [@origin],
      input: true,
      driver: {BrowserDriver, self()},
      artifacts_dir: dir
    )
  end

  defp start(c, script, options \\ []) do
    {hooks, options} = Keyword.pop(options, :hooks, [])
    {:ok, harness} = Harness.assemble(Harness.new(tools: [], hooks: hooks), [{Browser, c.opts}])
    SessionFixtures.start_session(c, script, [harness: harness, cwd: c.tmp_dir] ++ options)
  end

  defp click(request) do
    result = Enum.find(request.entries, &(&1.type == :tool_result))
    [control] = result.payload["structured_content"]["actions"]
    Scripted.tool_call("act", "browser_act", control)
  end

  defp results(c, session) do
    assert {:ok, entries} = Store.read(c.store, Session.id(session))
    for entry <- entries, entry.type == :tool_result, do: entry.payload
  end

  test "a real session parks before input and records dispatch and private evidence separately",
       c do
    script = [
      Scripted.tool_call("open", "browser_open", @open),
      &click/1,
      Scripted.tool_call("verify", "browser_verify", %{"text" => "Saved"}),
      Scripted.tool_call("shot", "browser_screenshot", %{}),
      Scripted.tool_call("close", "browser_close", %{}),
      Scripted.complete("done")
    ]

    approve = fn
      %{name: "browser_act"}, _ -> :pending
      _, _ -> :allow
    end

    {session, provider} =
      start(c, script, hooks: [before_tool_call: approve], input_modalities: [:text])

    id = SessionFixtures.begin_turn(session, "Check")

    assert_receive {:lemieux, ^id,
                    {:tool_approval, %{id: "act", arguments: %{"label" => "Save"}}}}

    refute_received {:input, _}
    assert :ok = Session.resolve_tool(session, "act", :allow)
    assert_receive {:input, _}
    SessionFixtures.assert_finished(id, :stop, provider, requests: 6)
    assert_receive {:closed, _}
    assert hd(Scripted.requests(provider)).system =~ "Use browser_open"
    [_, act, verify, shot, _] = results(c, session)
    assert act["receipt"]["reported"]["status"] == "dispatched"
    assert verify["structured_content"]["status"] == "passed"
    assert [%{"kind" => "browser_screenshot"}, %{"kind" => "browser_trace"}] = verify["artifacts"]
    refute Map.has_key?(verify, "attachments")
    refute Map.has_key?(shot, "attachments")
    assert shot["output"] =~ "attachment"
  end

  test "cancelling during input produces an unknown outcome and tears down the worker", c do
    opts = Keyword.put(c.opts, :driver, {BrowserDriver, {self(), :block}})

    {session, provider} =
      start(%{c | opts: opts}, [Scripted.tool_call("open", "browser_open", @open), &click/1])

    id = SessionFixtures.begin_turn(session, "Check")
    assert_receive {:started, worker, _}
    ref = Process.monitor(worker)
    assert_receive {:input, _}
    assert :ok = Session.cancel(session)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}
    SessionFixtures.assert_finished(id, :cancelled, provider, requests: 2)

    assert [_, %{"outcome" => "unknown", "receipt" => %{"lost" => "cancelled"}}] =
             results(c, session)

    refute_received {:input, _}
  end

  test "a turn cancelled while the browser is idle also discards the profile", c do
    parent = self()

    script = [
      Scripted.tool_call("open", "browser_open", @open),
      fn _request ->
        send(parent, :thinking)
        Scripted.delayed(60_000, Scripted.complete("late"))
      end
    ]

    {session, _} = start(c, script)
    id = SessionFixtures.begin_turn(session, "Inspect")
    assert_receive {:started, worker, _}
    ref = Process.monitor(worker)
    assert_receive :thinking
    assert :ok = Session.cancel(session)
    assert_receive {:lemieux, ^id, {:finished, :cancelled}}
    assert_receive {:DOWN, ^ref, :process, ^worker, _}
  end

  test "the normal session request budget bounds the model, with a finite browser default", c do
    assert {:ok, harness} = Harness.assemble(Harness.new(), [{Browser, c.opts}])
    assert harness.max_requests == 64

    assert {:ok, %{max_requests: 3}} =
             Harness.assemble(Harness.new(max_requests: 3), [{Browser, c.opts}])

    {session, provider} =
      start(c, [Scripted.tool_call("open", "browser_open", @open), &click/1], max_requests: 1)

    assert {:budget, %{cap: 1}} = SessionFixtures.prompt_and_wait(session, "Go")
    assert length(Scripted.requests(provider)) == 1
    refute_received {:input, _}
  end

  test "Goal checks a stable host revision and consumes digest references with no extra requests",
       c do
    plan = %{
      "schema_version" => 1,
      "url" => @open["url"],
      "steps" => [%{"action" => "verify", "text" => "Ready"}]
    }

    harness =
      Goal.apply(Harness.new(tools: []),
        checks: %{"ready" => Browser.goal_check(plan, c.opts)},
        snapshot: fn _ctx -> {:ok, %{"revision" => "test-1"}} end,
        max_requests: 1,
        policy_id: "app-v1"
      )

    {session, provider} =
      SessionFixtures.start_session(c, [Scripted.complete("Checked")],
        harness: harness,
        cwd: c.tmp_dir
      )

    assert {:ok, _} = Goal.create(session, 0, "App is ready", ["ready"])
    assert :stop = SessionFixtures.prompt_and_wait(session, "Go")

    assert {:ok, %{value: %{"status" => "completed", "assessment" => evidence}}} =
             Goal.read(session)

    assert [%{"evidence" => ["browser_screenshot:sha256:" <> _, "browser_trace:sha256:" <> _]}] =
             evidence["checks"]

    assert length(Scripted.requests(provider)) == 1
  end
end
