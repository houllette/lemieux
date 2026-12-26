defmodule Lemieux.Session.BudgetTest do
  # What a session reports of the bounds a host set on it: spend, requests and
  # time. A model is never told about those bounds unless something reads them
  # (#35), and `Lemieux.Extensions.Budget` reads them here.
  use ExUnit.Case, async: true

  alias Lemieux.Clock.Manual
  alias Lemieux.Entry
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir

  defmodule UnreportedPaid do
    @moduledoc false
    @behaviour Lemieux.Tool

    @impl true
    def name, do: "unreported_paid"
    @impl true
    def description, do: "Declares external cost without reporting actual spend."
    @impl true
    def schema, do: %{"type" => "object"}
    @impl true
    def metadata, do: %{"effects" => %{"external_cost" => %{"maximum_usd" => 0.4}}}
    @impl true
    def run(_args, _context), do: {:ok, "completed without cost"}
  end

  defmodule CrashingPaid do
    @moduledoc false
    @behaviour Lemieux.Tool

    @impl true
    def name, do: "crashing_paid"
    @impl true
    def description, do: "Declares external cost and crashes."
    @impl true
    def schema, do: %{"type" => "object"}
    @impl true
    def metadata, do: %{"effects" => %{"external_cost" => %{"maximum_usd" => 0.4}}}
    @impl true
    def run(_args, _context), do: raise("paid tool crashed")
  end

  setup %{tmp_dir: dir} do
    runtime = :"session_budget_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    %{runtime: runtime, store: JSONL.new(dir)}
  end

  defp start(ctx, provider, opts) do
    {:ok, session} =
      Lemieux.start_session(
        [
          supervisor: ctx.runtime,
          provider: provider,
          store: ctx.store,
          model: "test:model",
          subscriber: self()
        ] ++ opts
      )

    session
  end

  test "a session with no bounds reports none", ctx do
    session = start(ctx, Scripted.new([]), [])

    assert Session.budget(session) == %{
             spent_usd: 0.0,
             max_cost_usd: nil,
             requests: 0,
             max_requests: nil,
             job: nil,
             deadline_ms: nil,
             time_left_ms: nil
           }
  end

  test "the time left is measured on the session's clock from its start", ctx do
    clock = Manual.new()
    session = start(ctx, Scripted.new([]), clock: clock, deadline_ms: 60_000)

    assert %{deadline_ms: 60_000, time_left_ms: 60_000} = Session.budget(session)

    Manual.advance(clock, 15_000)
    assert %{time_left_ms: 45_000} = Session.budget(session)

    # Past it, nothing is left; the session does not stop on its own, since
    # the host that set the deadline enforces it.
    Manual.advance(clock, 50_000)
    assert %{time_left_ms: 0} = Session.budget(session)
    assert Session.info(session).status == :idle
  end

  test "requests are counted against max_requests", ctx do
    session =
      start(ctx, Scripted.new([Scripted.complete("Done.")]), max_requests: 5)

    id = Session.id(session)
    :ok = Session.prompt(session, "work")
    assert_receive {:lemieux, ^id, {:finished, :stop}}

    assert %{requests: 1, max_requests: 5} = Session.budget(session)
  end

  test "the deadline is recorded with the run's other limits", ctx do
    session =
      start(ctx, Scripted.new([Scripted.complete("Done.")]),
        deadline_ms: 900_000,
        max_requests: 40
      )

    id = Session.id(session)
    :ok = Session.prompt(session, "work")
    assert_receive {:lemieux, ^id, {:finished, :stop}}

    assert %Entry{payload: %{"context_limits" => limits}} =
             session |> Session.snapshot() |> Map.fetch!(:entries) |> Enum.find(&harness?/1)

    assert %{"deadline_ms" => 900_000, "max_requests" => 40} = limits
  end

  test "a deadline must be a positive number of milliseconds", ctx do
    Process.flag(:trap_exit, true)

    for invalid <- [0, -1, 1.5, "60000"] do
      assert {:error, {%ArgumentError{message: message}, _stack}} =
               Lemieux.start_session(
                 supervisor: ctx.runtime,
                 provider: Scripted.new([]),
                 store: ctx.store,
                 model: "test:model",
                 deadline_ms: invalid
               )

      assert message =~ "deadline_ms"
    end
  end

  @tag :capture_log
  test "unreported and crashing paid tools fail closed under max_cost_usd live and on resume",
       ctx do
    for tool <- [UnreportedPaid, CrashingPaid] do
      provider =
        Scripted.new(
          [
            Scripted.tool_call("paid-1", tool.name(), %{},
              usage: %{"input_tokens" => 10, "output_tokens" => 2, "cost_usd" => 0.1}
            ),
            Scripted.complete("must not run",
              usage: %{"input_tokens" => 10, "output_tokens" => 2, "cost_usd" => 0.1}
            )
          ],
          estimated_cost_usd: 0.1
        )

      session = start(ctx, provider, tools: [tool], max_cost_usd: 1.0)
      id = Session.id(session)
      :ok = Session.prompt(session, "call paid tool")

      assert_receive {:lemieux, ^id, {:finished, {:budget, %{spent: nil, cap: 1.0}}}}
      assert Session.budget(session).spent_usd == nil

      result_entry =
        session
        |> Session.snapshot()
        |> Map.fetch!(:entries)
        |> Enum.find(&(&1.type == :tool_result))

      assert result_entry.payload["cost"] == %{"usd" => nil}

      GenServer.stop(session)

      resumed_provider =
        Scripted.new([Scripted.complete("must not run after resume")], estimated_cost_usd: 0.1)

      {:ok, resumed} =
        Lemieux.resume_session(
          supervisor: ctx.runtime,
          store: ctx.store,
          provider: resumed_provider,
          resume: id,
          tools: [tool],
          max_cost_usd: 1.0
        )

      assert Session.budget(resumed).spent_usd == nil

      assert {:ok, %{stop_reason: {:budget, %{spent: nil, cap: 1.0}}}} =
               Session.await(resumed, "next")

      assert Scripted.requests(resumed_provider) == []
    end
  end

  test "cancelling a paid tool fails closed under max_cost_usd live and after resume", ctx do
    observer = self()

    hold = fn _call, _context ->
      send(observer, {:paid_waiting, self()})
      Process.sleep(:timer.minutes(1))
      :allow
    end

    provider =
      Scripted.new(
        [
          Scripted.tool_call("paid-cancel", UnreportedPaid.name(), %{},
            usage: %{"input_tokens" => 10, "output_tokens" => 2, "cost_usd" => 0.1}
          )
        ],
        estimated_cost_usd: 0.1
      )

    session =
      start(ctx, provider,
        tools: [UnreportedPaid],
        hooks: [before_tool_call: hold],
        max_cost_usd: 1.0
      )

    id = Session.id(session)
    :ok = Session.prompt(session, "begin")
    assert_receive {:paid_waiting, worker}
    monitor = Process.monitor(worker)
    :ok = Session.cancel(session)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}
    assert_receive {:lemieux, ^id, {:finished, :cancelled}}

    assert Session.budget(session).spent_usd == nil

    result_entry =
      session
      |> Session.snapshot()
      |> Map.fetch!(:entries)
      |> Enum.find(&(&1.type == :tool_result))

    assert result_entry.payload["cost"] == %{"usd" => nil}

    GenServer.stop(session)

    resumed_provider =
      Scripted.new([Scripted.complete("must not run")], estimated_cost_usd: 0.1)

    {:ok, resumed} =
      Lemieux.resume_session(
        supervisor: ctx.runtime,
        store: ctx.store,
        provider: resumed_provider,
        resume: id,
        tools: [UnreportedPaid],
        max_cost_usd: 1.0
      )

    assert Session.budget(resumed).spent_usd == nil

    assert {:ok, %{stop_reason: {:budget, %{spent: nil, cap: 1.0}}}} =
             Session.await(resumed, "next")

    assert Scripted.requests(resumed_provider) == []
  end

  defp harness?(%Entry{type: :harness_snapshot}), do: true
  defp harness?(_entry), do: false
end
