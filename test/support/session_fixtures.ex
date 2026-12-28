defmodule LemieuxTest.SessionFixtures do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL

  @spec runtime(context_or_dir :: %{tmp_dir: Path.t()} | Path.t()) ::
          %{runtime: atom(), store: Lemieux.Store.t()}
  def runtime(%{tmp_dir: dir}), do: runtime(dir)
  def runtime(dir) when is_binary(dir), do: %{runtime: new_runtime(), store: JSONL.new(dir)}

  @spec start_session(context :: map(), script :: list(), opts :: keyword()) ::
          {pid(), Lemieux.Provider.t()}
  def start_session(context, script, opts \\ []) do
    {estimate, opts} = Keyword.pop(opts, :estimated_cost_usd)
    {provider_module, opts} = Keyword.pop(opts, :scripted_provider, Scripted)
    {Scripted, state} = scripted = Scripted.new(script, estimated_cost_usd: estimate)

    session = start_with_provider(context, {provider_module, state}, opts)
    {session, scripted}
  end

  @spec start_with_provider(context :: map(), provider :: Lemieux.Provider.t(), opts :: keyword()) ::
          pid()
  def start_with_provider(context, provider, opts) do
    opts =
      context
      |> session_options(provider, opts)
      |> Keyword.put_new(:model, "test:model")

    {:ok, session} = Lemieux.start_session(opts)
    session
  end

  @doc "Asserts the session failed to start with an argument error and returns its message."
  @spec start_error(context :: map(), opts :: keyword()) :: String.t()
  def start_error(context, opts) do
    defaults = [
      supervisor: context.runtime,
      provider: Scripted.new([]),
      store: context.store,
      model: "test:model"
    ]

    assert {:error, {%ArgumentError{message: message}, _stack}} =
             Lemieux.start_session(Keyword.merge(defaults, opts))

    message
  end

  @spec start_compacting(context :: map(), script :: list(), opts :: keyword()) ::
          {pid(), Lemieux.Provider.t()}
  def start_compacting(context, script, opts \\ []) do
    start_session(context, script, Keyword.put_new(opts, :tools, []))
  end

  defp session_options(context, provider, opts) do
    Keyword.merge(
      [supervisor: context.runtime, provider: provider, store: context.store, subscriber: self()],
      opts
    )
  end

  # A turn that answers with some text and reports how much of the window the
  # request took.
  @spec answer(text :: String.t(), input_tokens :: non_neg_integer()) :: list()
  def answer(text, input_tokens) do
    Scripted.complete(text, usage: %{"input_tokens" => input_tokens, "output_tokens" => 0})
  end

  # The fourth answer fills the window, so the fifth prompt is the first
  # with both enough pressure and a turn boundary to compact at.
  @spec four_roomy_turns() :: list()
  def four_roomy_turns do
    [answer("ok", 1_000), answer("ok", 1_000), answer("ok", 1_000), answer("ok", 9_000)]
  end

  @doc "Plays four scripted turns to reach the first compaction boundary."
  @spec before_compaction(context :: map(), script :: list(), opts :: keyword()) ::
          {pid(), Lemieux.Provider.t()}
  def before_compaction(context, script, opts \\ []) do
    opts = Keyword.merge([context_window: 10_000, compact_at: 0.8], opts)
    {session, provider} = start_compacting(context, script, opts)
    for n <- 1..4, do: say(session, "prompt #{n}")
    {session, provider}
  end

  @spec say(session :: pid(), text :: String.t()) :: tuple()
  def say(session, text) do
    id = begin_turn(session, text)
    assert_receive {:lemieux, ^id, {:finished, _reason}}
  end

  @doc "Prompts a subscribed session and returns its matching finish reason."
  @spec prompt_and_wait(session :: pid(), text :: String.t()) :: atom() | tuple()
  def prompt_and_wait(session, text) do
    {:lemieux, _, {:finished, reason}} = say(session, text)
    reason
  end

  @spec begin_turn(session :: pid(), text :: String.t()) :: String.t()
  def begin_turn(session, text) do
    id = Session.id(session)
    assert :ok = Session.prompt(session, text)
    id
  end

  @doc "Returns the first tool result sent back to the model on the second of two requests."
  @spec tool_result(provider :: Lemieux.Provider.t()) :: map()
  def tool_result(provider) do
    assert [_first, %Lemieux.Request{entries: entries}] = Scripted.requests(provider)
    assert %Lemieux.Entry{payload: payload} = Enum.find(entries, &(&1.type == :tool_result))
    payload
  end

  @spec await_stop(session :: pid()) :: String.t()
  def await_stop(session) do
    id = Session.id(session)
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    id
  end

  @spec assert_finished(id :: String.t(), reason :: atom(), provider :: Lemieux.Provider.t(),
          requests: non_neg_integer()
        ) :: true
  def assert_finished(id, reason, provider, requests: expected) do
    assert_receive {:lemieux, ^id, {:finished, ^reason}}
    assert length(Scripted.requests(provider)) == expected
  end

  @spec cancel_turn(session :: pid(), id :: String.t()) :: tuple()
  def cancel_turn(session, id) do
    assert :ok = Session.cancel(session)
    assert_receive {:lemieux, ^id, {:finished, :cancelled}}
  end

  @spec cancel_and_await_down(session :: pid(), worker :: pid()) :: tuple()
  def cancel_and_await_down(session, worker) do
    monitor = Process.monitor(worker)
    assert :ok = Session.cancel(session)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}
  end

  @doc "Starts a unique runtime under the test supervisor and returns its name."
  @spec new_runtime() :: atom()
  def new_runtime do
    runtime = :"lemieux_session_test_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    runtime
  end

  @spec parent_setup(context :: map()) :: map()
  def parent_setup(context) do
    prepared = runtime(context)
    provider = Scripted.new([Scripted.complete("parent")], estimated_cost_usd: 0.01)
    parent = parent(Map.merge(context, prepared), provider)
    Map.put(prepared, :parent, parent)
  end

  @spec parent(context :: map(), provider :: Lemieux.Provider.t()) :: pid()
  def parent(context, provider) do
    {:ok, parent} =
      Lemieux.start_session(
        supervisor: context.runtime,
        provider: provider,
        store: context.store,
        model: "test:parent",
        tools: [],
        cwd: context.tmp_dir,
        subscriber: self()
      )

    parent
  end

  @spec resume(context :: map(), id :: String.t(), opts :: keyword()) ::
          {pid(), Lemieux.Provider.t()}
  def resume(context, id, opts \\ []) do
    {script, opts} = Keyword.pop(opts, :script, [[{:done, :stop}]])
    {provider, opts} = Keyword.pop_lazy(opts, :provider, fn -> Scripted.new(script) end)
    options = session_options(context, provider, Keyword.put(opts, :resume, id))
    {:ok, session} = Lemieux.resume_session(options)

    {session, provider}
  end

  @doc "Terminates a supervised session and waits for its id to be available for resume."
  @spec stop(context :: map(), session :: pid()) :: String.t()
  def stop(context, session) do
    id = Session.id(session)

    :ok =
      DynamicSupervisor.terminate_child(
        Lemieux.Supervisor.session_supervisor(context.runtime),
        session
      )

    # Termination returns before the registry processes the exit. Resuming
    # under the same id can collide until it sees that message.
    LemieuxTest.Sync.unregistered(Lemieux.Supervisor.registry(context.runtime), id)

    id
  end

  @spec stop_and_return_id(session :: pid()) :: String.t()
  def stop_and_return_id(session) do
    id = Session.id(session)
    :ok = GenServer.stop(session)
    id
  end
end
