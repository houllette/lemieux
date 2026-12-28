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
    {model, opts} = Keyword.pop(opts, :model, "test:model")
    {estimated_cost_usd, opts} = Keyword.pop(opts, :estimated_cost_usd)
    provider = Scripted.new(script, estimated_cost_usd: estimated_cost_usd)

    {:ok, session} =
      Lemieux.start_session(
        [
          supervisor: context.runtime,
          provider: provider,
          store: context.store,
          model: model,
          subscriber: self()
        ] ++ opts
      )

    {session, provider}
  end

  @spec start_compacting(context :: map(), script :: list(), opts :: keyword()) ::
          {pid(), Lemieux.Provider.t()}
  def start_compacting(context, script, opts \\ []) do
    {Scripted, script_state} = provider = Scripted.new(script)
    {provider_module, opts} = Keyword.pop(opts, :scripted_provider, Scripted)

    {:ok, session} =
      Lemieux.start_session(
        Keyword.merge(
          [
            supervisor: context.runtime,
            provider: {provider_module, script_state},
            store: context.store,
            model: "test:model",
            subscriber: self(),
            tools: []
          ],
          opts
        )
      )

    {session, provider}
  end

  # A turn that answers with some text and reports how much of the window the
  # request took.
  @spec answer(text :: String.t(), input_tokens :: non_neg_integer()) :: list()
  def answer(text, input_tokens) do
    [
      {:text_delta, text},
      {:usage, %{"input_tokens" => input_tokens, "output_tokens" => 0}},
      {:done, :stop}
    ]
  end

  # Four turns that leave the window comfortable, and a fourth answer that
  # fills it — so compaction is due for the fifth prompt exactly, and not
  # before. The transcript is nine entries by then, which is the first point
  # there is a turn boundary to cut at.
  @spec four_roomy_turns() :: list()
  def four_roomy_turns do
    [answer("ok", 1_000), answer("ok", 1_000), answer("ok", 1_000), answer("ok", 9_000)]
  end

  @spec say(session :: pid(), text :: String.t()) :: tuple()
  def say(session, text) do
    :ok = Session.prompt(session, text)
    assert_receive {:lemieux, _id, {:finished, _reason}}
  end

  @spec begin_turn(session :: pid(), text :: String.t()) :: String.t()
  def begin_turn(session, text) do
    id = Session.id(session)
    assert :ok = Session.prompt(session, text)
    id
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
    provider = Keyword.get_lazy(opts, :provider, fn -> Scripted.new(script) end)

    {:ok, session} =
      Lemieux.resume_session(
        [
          supervisor: context.runtime,
          provider: provider,
          store: context.store,
          subscriber: self(),
          resume: id
        ]
        |> Keyword.merge(opts)
      )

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
