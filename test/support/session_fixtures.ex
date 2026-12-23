defmodule LemieuxTest.SessionFixtures do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL

  @spec runtime(context :: map()) :: map()
  def runtime(%{tmp_dir: tmp_dir}) do
    runtime = :"lemieux_session_test_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

    %{runtime: runtime, store: JSONL.new(tmp_dir)}
  end

  @spec start_session(context :: map(), script :: list(), opts :: keyword()) ::
          {pid(), Lemieux.Provider.t()}
  def start_session(context, script, opts \\ []) do
    {estimated_cost_usd, opts} = Keyword.pop(opts, :estimated_cost_usd)
    provider = Scripted.new(script, estimated_cost_usd: estimated_cost_usd)

    {:ok, session} =
      Lemieux.start_session(
        [
          supervisor: context.runtime,
          provider: provider,
          store: context.store,
          model: "test:model",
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
end
