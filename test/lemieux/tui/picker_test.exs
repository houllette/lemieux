defmodule Lemieux.TUI.PickerTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias Lemieux.Clock.Manual
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.Tools.Read
  alias Lemieux.TUI
  alias LemieuxTest.Sync

  defmodule Catalog do
    @moduledoc false
    @behaviour Lemieux.Provider

    @impl true
    def available_models(owner, opts) do
      send(owner, :listed)

      if opts[:require][:tools],
        do: ["local:one", "cloud:two"],
        else: ["local:one", "cloud:one", "cloud:two"]
    end

    @impl true
    def model_metadata(owner) do
      send(owner, :metadata)
      %{}
    end

    @impl true
    def reasoning_efforts(owner, model) do
      send(owner, {:efforts, model})
      if model == "cloud:two", do: ["default", "high"], else: ["default"]
    end

    @impl true
    def context_window(_owner, "local:one"), do: 64_000

    def context_window(owner, model) do
      send(owner, {:lookup, model, self()})

      receive do
        {:window, tokens} -> tokens
      after
        :timer.minutes(1) -> exit(:fixture_was_not_released)
      end
    end

    @impl true
    def run(owner, request, emit) do
      send(owner, {:request, request.model})
      emit.({:text_delta, "done"})
      emit.({:done, :stop})
      :ok
    end
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})
    clock = start_supervised!(Manual)

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        store: JSONL.new(tmp_dir),
        provider: {Catalog, self()},
        model: "local:one",
        tools: [],
        subscriber: self(),
        clock: clock
      )

    %{session: session, clock: clock}
  end

  test "one catalog serves all three pickers while slow window lookups are outstanding", %{
    session: session
  } do
    app = screen_with_session(session)
    assert state(app).catalog.models == ["local:one"]
    assert_received :listed
    assert_received :metadata
    refute_received :listed

    provider = select(app, "/provider cloud")
    assert typed(provider) == "/model "
    assert provider.conversation.model == "cloud:one"
    assert is_nil(provider.conversation.context.window)
    assert provider.catalog.models == ["cloud:one", "cloud:two"]
    assert_receive {:lookup, "cloud:one", first}
    first_monitor = Process.monitor(first)

    model = select(app, "two")
    assert typed(model) == "/effort "
    assert model.conversation.model == "cloud:two"
    assert model.catalog.efforts == ["default", "high"]
    assert_receive {:DOWN, ^first_monitor, :process, ^first, _}
    assert_receive {:lookup, "cloud:two", second}
    assert_received {:efforts, "cloud:two"}
    refute_received {:efforts, "cloud:two"}

    effort = select(app, "high")
    assert typed(effort) == ""
    assert effort.conversation.reasoning_effort == "high"
    # Validation reads the supported efforts once. Neither the command's
    # acknowledgement nor the session's event needs to read them again.
    assert_received {:efforts, "cloud:two"}
    refute_received {:efforts, "cloud:two"}
    refute_received :listed
    refute_received :metadata

    assert :ok = Session.prompt(session, "go")
    assert Session.snapshot(session).status == :busy
    assert {:error, :busy} = Session.set_model(session, "local:one")
    refute_received {:request, _}
    send(second, {:window, 32_000})
    assert_receive {:request, "cloud:two"}
    assert_receive {:lemieux, _, {:finished, :stop}}
    assert Session.snapshot(session).context.window == 32_000
  end

  test "a timed-out lookup releases a waiting request using the unknown-window policy", ctx do
    assert {:ok, "cloud:one"} = Session.set_model(ctx.session, "cloud:one")
    assert_receive {:lookup, "cloud:one", worker}
    monitor = Process.monitor(worker)
    assert :ok = Session.prompt(ctx.session, "go")
    Manual.advance(ctx.clock, 5_000, settle: ctx.session)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    assert_receive {:lemieux, _, {:context_window_unknown, %{model: "cloud:one"}}}
    assert_receive {:request, "cloud:one"}
    assert_receive {:lemieux, _, {:finished, :stop}}
  end

  test "a late window never restarts a cancelled prompt", %{session: session} do
    assert {:ok, "cloud:one"} = Session.set_model(session, "cloud:one")
    assert_receive {:lookup, "cloud:one", worker}
    assert :ok = Session.prompt(session, "go")
    assert :ok = Session.cancel(session)
    assert_receive {:lemieux, _, {:finished, :cancelled}}
    send(worker, {:window, 20_000})
    assert_receive {:lemieux, _, {:context, %{window: 20_000}}}
    assert Session.snapshot(session).status == :idle
    refute_received {:request, _}
  end

  test "killing the session stops the outstanding metadata request", %{session: session} do
    assert {:ok, "cloud:one"} = Session.set_model(session, "cloud:one")
    assert_receive {:lookup, "cloud:one", worker}
    on_exit(fn -> Process.exit(worker, :kill) end)
    monitor = Process.monitor(worker)
    Process.exit(session, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}
  end

  test "a superseded reply cannot set the window after switching away and back", %{
    session: session
  } do
    assert {:ok, "cloud:one"} = Session.set_model(session, "cloud:one")
    assert_receive {:lookup, "cloud:one", first}
    old_ref = :sys.get_state(session).window_lookup.task.ref
    assert {:ok, "cloud:two"} = Session.set_model(session, "cloud:two")
    assert {:ok, "cloud:one"} = Session.set_model(session, "cloud:one")
    assert_receive {:lookup, "cloud:one", current}
    refute first == current
    send(session, {old_ref, 12_345})
    send(session, {:window_timeout, old_ref})
    assert Session.snapshot(session).context.window == nil
    send(current, {:window, 32_000})
    assert_receive {:lemieux, _, {:context, %{window: 32_000}}}
    assert Session.snapshot(session).context.window == 32_000
  end

  test "adding tools replaces the chat-only catalog before a provider switch", %{session: session} do
    app = screen_with_session(session)
    assert state(app).catalog.models_by_provider["cloud"] == ["cloud:one", "cloud:two"]
    assert_received :listed
    assert_received :metadata
    assert {:ok, ["read"]} = Session.set_tools(session, [Read])
    :ok = Sync.state(app, &(&1.user_state.catalog.models_by_provider["cloud"] == ["cloud:two"]))
    assert_received :listed
    assert select(app, "/provider cloud").conversation.model == "cloud:two"
    assert_receive {:lookup, "cloud:two", worker}
    send(worker, {:window, 40_000})
    assert_receive {:lemieux, _, {:context, %{window: 40_000}}}
    refute_received :listed
    refute_received :metadata
  end

  defp screen_with_session(session) do
    start = fn ->
      :ok = Session.subscribe(session, self())
      {:ok, session}
    end

    start_supervised!({TUI, test_mode: {80, 24}, name: nil, start: start})
  end

  defp state(app), do: :sys.get_state(app).user_state

  defp select(app, text) do
    for code <- String.graphemes(text) ++ ["enter"] do
      ExRatatui.Runtime.inject_event(app, key(code))
    end

    state(app)
  end
end
