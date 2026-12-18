defmodule Lemieux.Session.CycleReviewTest do
  use ExUnit.Case, async: true

  alias Lemieux.Clock.Manual
  alias Lemieux.Providers.ReqLLM, as: Adapter
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.Tools.Read
  alias Lemieux.Tools.Write

  @moduletag :tmp_dir
  @namespace "lemieux.progress_guard"
  @usage %{"input_tokens" => 32, "output_tokens" => 8, "cost_usd" => 0.01}

  setup %{tmp_dir: dir} do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})
    File.write!(Path.join(dir, "spec"), "Create three files")
    File.write!(Path.join(dir, "other"), "Some more facts")
    %{runtime: runtime, clock: start_supervised!(Manual)}
  end

  test "repeated reads interleaved with successful writes earn a bounded continuation", ctx do
    script =
      productive() ++
        [review("progressing", "Three new files were created."), answer("finished")]

    {session, provider} = start(ctx, script)
    :ok = Session.prompt(session, "Implement the spec")
    assert_receive {:lemieux, _, {:finished, :stop}}

    requests = Scripted.requests(provider)
    assert length(requests) == 10
    [check, resumed] = Enum.drop(requests, 8)
    assert check.tools == []
    assert check.model == "test:model"
    assert check.params[:max_tokens] == 512
    assert check.context.single_use
    assert [%{type: :user, payload: %{"text" => evidence}}] = check.entries
    assert evidence =~ "Implement the spec"
    assert evidence =~ "write"
    assert evidence =~ "read"
    assert evidence =~ "third.txt"
    assert evidence =~ "success"
    assert evidence =~ "repeat"
    assert byte_size(evidence) < 8_192
    assert Enum.count(resumed.entries, &(&1.type == :user)) == 1
    assert Enum.count(resumed.entries, &(&1.type == :tool_result)) == 8
    # Scripted records all entries, including audit metadata. Compare the
    # messages the provider actually receives with the same conversation
    # without either of the review's side entries.
    conversation = Enum.filter(resumed.entries, &(&1.type in [:user, :assistant, :tool_result]))
    assert Adapter.context(resumed) == Adapter.context(%{resumed | entries: conversation})

    assert %{
             "trigger" => "cycling",
             "repeated" => [3, 5, 7, 8],
             "verdict" => "progressing",
             "decision" => "continue",
             "reason" => "Three new files were created.",
             "until_turn" => 12
           } = record(session)

    info = Session.info(session)
    assert info.requests == 10
    assert info.turns_taken == 10
    assert_in_delta info.spent_usd, 0.10, 0.00001

    assert %{payload: %{"kind" => "progress_review", "auxiliary" => true, "tools" => []}} =
             Session.snapshot(session).entries
             |> Enum.filter(&(&1.type == :request))
             |> Enum.at(8)

    for name <- ~w(first second third) do
      assert File.read!(Path.join(ctx.tmp_dir, "#{name}.txt")) == "new"
    end
  end

  test "a genuinely alternating loop stops with the reviewer's reason", ctx do
    {session, provider} =
      start(ctx, alternating(6) ++ [review("stalled", "The same two files are unchanged.")])

    :ok = Session.prompt(session, "Find the problem")
    assert_receive {:lemieux, _, {:finished, :no_progress}}
    assert length(Scripted.requests(provider)) == 7

    assert %{"decision" => "stop", "verdict" => "stalled", "repeated" => [3, 4, 5, 6]} =
             record(session)

    assert stop_reason(session) =~ "The same two files are unchanged."
  end

  test "a slow review leaves the session responsive and times out on its clock", ctx do
    {session, provider} = start(ctx, alternating(6) ++ [held(self())])
    :ok = Session.prompt(session, "go")
    assert_receive {:reviewing, pid}
    monitor = Process.monitor(pid)
    assert Session.info(session).status == :busy
    assert {:error, :busy} = Session.prompt(session, "no overlap")
    Manual.advance(ctx.clock, 10_000, settle: session)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}
    assert_receive {:lemieux, _, {:finished, :no_progress}}
    assert %{"decision" => "stop", "verdict" => "timeout"} = record(session)
    assert Session.info(session).status == :idle
    assert Session.info(session).spent_usd == nil
    assert length(Scripted.requests(provider)) == 7
  end

  test "cancelling the review cancels the turn exactly once", ctx do
    {session, provider} = start(ctx, alternating(6) ++ [held(self()), answer("fresh")])
    :ok = Session.prompt(session, "go")
    assert_receive {:reviewing, pid}
    monitor = Process.monitor(pid)
    :ok = Session.cancel(session)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}
    assert_receive {:lemieux, _, {:finished, :cancelled}}
    assert %{"decision" => "cancelled"} = record(session)
    :ok = Session.prompt(session, "next prompt")
    assert_receive {:lemieux, _, {:finished, :stop}}
    Manual.advance(ctx.clock, 10_000, settle: session)
    refute_received {:lemieux, _, {:finished, _}}
    assert length(Scripted.requests(provider)) == 8
  end

  test "only one review and three more requests while the same cycle persists", ctx do
    script =
      alternating(6) ++ [review("progressing", "Checking a patch.")] ++ alternating(5)

    {session, provider} = start(ctx, script)
    :ok = Session.prompt(session, "try a patch")
    assert_receive {:lemieux, _, {:finished, :no_progress}}
    requests = Scripted.requests(provider)
    assert length(requests) == 10
    assert Enum.count(requests, &(&1.tools == [])) == 1
    assert %{"decision" => "stop", "verdict" => "limit"} = record(session)
  end

  test "a review cannot spend the last turn, exceed a session or job limit or buy an expensive call",
       ctx do
    for opts <- [
          [max_turns: 7],
          [max_requests: 6],
          [job_limits: [max_requests: 6]],
          [job_limits: [max_requests: 7]],
          [max_cost_usd: 0.065],
          [job_limits: [max_cost_usd: 0.065]],
          [estimate: 1.0],
          [estimate: nil]
        ] do
      {session, provider} = start(ctx, alternating(6) ++ [review("progressing", "patch")], opts)
      id = Session.id(session)
      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, ^id, {:finished, :no_progress}}
      assert length(Scripted.requests(provider)) == 6

      assert %{"trigger" => "cycling", "decision" => "stop", "verdict" => "unavailable"} =
               record(session)

      GenServer.stop(session)
    end
  end

  test "a continuation cannot waive the host turn limit", ctx do
    script = alternating(6) ++ [review("progressing", "New observation.")] ++ alternating(4)
    {session, provider} = start(ctx, script, max_turns: 8)
    :ok = Session.prompt(session, "go")
    assert_receive {:lemieux, _, {:finished, :no_progress}}
    assert length(Scripted.requests(provider)) == 8
    assert Session.info(session).turns_taken == 8
  end

  test "uncertain, malformed, failed and tool-using reviews all stop safely", ctx do
    for reply <- [
          review("inconclusive", "Unsure."),
          review("progressing", ""),
          answer("definitely not progressing"),
          Scripted.error("offline"),
          Scripted.error(:cancelled),
          Scripted.tool_call("side", "write", %{"path" => "forbidden", "content" => "bad"})
        ] do
      {session, provider} = start(ctx, alternating(6) ++ [reply])
      id = Session.id(session)
      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, ^id, {:finished, :no_progress}}
      assert %{"decision" => "stop", "verdict" => verdict} = record(session)
      assert verdict in ["inconclusive", "unavailable"]
      refute File.exists?(Path.join(ctx.tmp_dir, "forbidden"))
      assert length(Scripted.requests(provider)) == 7
      GenServer.stop(session)
    end
  end

  test "a new prompt gets its own review with only its own bounded evidence", ctx do
    script =
      alternating(6) ++
        [review("progressing", "New evidence."), answer("done")] ++
        alternating(6) ++ [review("stalled", "Nothing changed.")]

    {session, provider} = start(ctx, script)
    :ok = Session.prompt(session, "private earlier task")
    assert_receive {:lemieux, _, {:finished, :stop}}
    :ok = Session.prompt(session, "next task " <> String.duplicate("🐾", 5_000) <> " end goal")
    assert_receive {:lemieux, _, {:finished, :no_progress}}
    assert %{"decision" => "stop", "verdict" => "stalled"} = record(session)
    requests = Scripted.requests(provider)
    assert [_, check] = Enum.filter(requests, &(&1.tools == []))
    assert [%{payload: %{"text" => evidence}}] = check.entries
    refute evidence =~ "private earlier task"
    assert evidence =~ "next task"
    assert evidence =~ "end goal"
    assert String.valid?(evidence)
    assert byte_size(evidence) < 8_192
  end

  test "the three identical waves rule still stops without a review", ctx do
    script = for n <- 1..3, do: read("spec", n)
    {session, provider} = start(ctx, script)
    :ok = Session.prompt(session, "go")
    assert_receive {:lemieux, _, {:finished, :no_progress}}
    assert length(Scripted.requests(provider)) == 3
    assert {:ok, %{value: nil}} = Session.document(session, @namespace)
    assert stop_reason(session) =~ "same thing"
  end

  test "a review and the continuation are charged once against the session ceiling", ctx do
    script = alternating(6) ++ [review("progressing", "New evidence.")] ++ alternating(3)
    {session, provider} = start(ctx, script, max_requests: 8)
    :ok = Session.prompt(session, "go")
    assert_receive {:lemieux, _, {:finished, {:budget, %{kind: :requests}}}}
    assert length(Scripted.requests(provider)) == 8
    assert Session.info(session).requests == 8
    assert_in_delta Session.info(session).spent_usd, 0.08, 0.00001
  end

  defp start(ctx, script, opts \\ []) do
    {estimate, opts} = Keyword.pop(opts, :estimate, 0.01)
    provider = Scripted.new(script, estimated_cost_usd: estimate)

    {:ok, session} =
      Lemieux.start_session(
        [
          supervisor: ctx.runtime,
          clock: ctx.clock,
          provider: provider,
          store: JSONL.new(ctx.tmp_dir),
          model: "test:model",
          cwd: ctx.tmp_dir,
          tools: [Read, Write],
          subscriber: self()
        ] ++ opts
      )

    {session, provider}
  end

  defp productive do
    ["spec", "first", "spec", "second", "spec", "third", "spec", "spec"]
    |> Enum.with_index(1)
    |> Enum.map(fn
      {"spec", n} ->
        read("spec", n)

      {file, n} ->
        Scripted.tool_call("w#{n}", "write", %{"path" => file <> ".txt", "content" => "new"},
          usage: @usage
        )
    end)
  end

  defp alternating(count) do
    for n <- 1..count do
      read(if(rem(n, 2) == 0, do: "spec", else: "other"), n)
    end
  end

  defp read(path, n),
    do: Scripted.tool_call("r#{n}", "read", %{"path" => path}, usage: @usage)

  defp answer(text), do: Scripted.complete(text, usage: @usage)

  defp review(verdict, reason),
    do: answer(JSON.encode!(%{"verdict" => verdict, "reason" => reason}))

  defp held(owner) do
    fn _request ->
      send(owner, {:reviewing, self()})
      Scripted.delayed(:timer.minutes(1), review("progressing", "Too late"))
    end
  end

  defp record(session) do
    assert {:ok, %{value: %{} = record}} = Session.document(session, @namespace)
    record
  end

  defp stop_reason(session) do
    Session.snapshot(session).entries
    |> Enum.find(&(&1.type == :error))
    |> Map.fetch!(:payload)
    |> Map.fetch!("reason")
  end
end
