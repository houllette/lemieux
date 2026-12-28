defmodule LemieuxTest.ContinuityFixtures do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias Lemieux.{Entry, Harness, Memory, Request, Session, Store}
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Memory.Episodes
  alias Lemieux.Providers.Scripted

  @spec setup_host(map()) :: map()
  def setup_host(%{tmp_dir: dir}), do: host(Store.JSONL.new(dir))

  # Exercise the same session and transcript protocol without a file
  # round trip for every tool call on an in-memory episode grant.
  @spec setup_memory_host(context :: map()) :: map()
  def setup_memory_host(_) do
    {:ok, store} = Store.Memory.new()
    host(store)
  end

  defp host(store) do
    runtime = :"continuity_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

    %{
      runtime: runtime,
      store: store,
      id: "conversation-a",
      other_id: "conversation-b",
      scope: "tenant-1/project-a/conversation-a",
      other: "tenant-1/project-b/conversation-a",
      key: "job.17.format",
      original: "For job 17 use amber",
      other_constraint: "For job 17 use indigo",
      corrected: "For job 17 use quartz",
      observation: "Job 17 exported 3 files",
      summary: "The decision still stands. For job 17 use amber",
      task: "Finish the export",
      unrelated: "How many seats are available?"
    }
  end

  @spec open(map(), [Scripted.turn()], keyword()) :: {pid(), Lemieux.Provider.t()}
  def open(c, script, opts \\ []) do
    provider = Scripted.new(script)
    {extensions, opts} = Keyword.pop(opts, :extensions, [])
    {base, opts} = Keyword.pop(opts, :base, Harness.new(tools: []))
    {after_hook, opts} = Keyword.pop(opts, :after_hook)
    {:ok, harness} = Harness.assemble(base, extensions)

    harness =
      if after_hook,
        do: Harness.append_hooks(harness, prepare_next_turn: after_hook),
        else: harness

    options =
      Keyword.merge(
        [
          supervisor: c.runtime,
          store: c.store,
          harness: harness,
          provider: provider,
          model: "test:scripted",
          system: "Follow the current request.",
          keep: 0.25,
          auto_compaction: false
        ],
        opts
      )

    {:ok, session} =
      if options[:resume],
        do: Lemieux.resume_session(options),
        else: Lemieux.start_session(Keyword.put_new(options, :id, c.id))

    {session, provider}
  end

  @spec answers(pos_integer()) :: [Scripted.turn()]
  def answers(n), do: List.duplicate(Scripted.complete("ok"), n)

  @spec say(pid(), String.t(), keyword()) :: Entry.t()
  def say(session, text, opts \\ []) do
    assert {:ok, %{stop_reason: :stop, entries: entries}} = Session.await(session, text, opts)
    Enum.find(Enum.reverse(entries), &(&1.type == :user))
  end

  @spec cut(pid()) :: String.t()
  def cut(session) do
    for prompt <- ["Print labels", "Water the plants", "Rotate logs"], do: say(session, prompt)
    assert {:ok, %{summary: summary}} = Session.compact(session)
    summary
  end

  @spec delayed_summary(id :: String.t(), summary :: String.t()) :: Scripted.turn()
  def delayed_summary(id, summary) do
    owner = self()

    fn request ->
      send(owner, {:summarizing, id, self(), input(request)})

      receive do
        :finish -> Scripted.complete(summary)
      after
        :timer.minutes(1) -> Scripted.error(:abandoned)
      end
    end
  end

  @spec begin_second_cut(session :: pid(), original :: String.t()) ::
          %{session: pid(), worker: pid(), work: Task.t()}
  def begin_second_cut(session, original) do
    for prompt <- ~w(one two three), do: say(session, prompt)
    id = Session.id(session)
    work = Task.async(fn -> Session.compact(session) end)
    assert_receive {:summarizing, ^id, worker, prompt}
    assert prompt =~ original
    %{session: session, worker: worker, work: work}
  end

  @spec episode_grant(
          server :: pid(),
          scope :: String.t(),
          epoch :: String.t(),
          tools :: [String.t()]
        ) ::
          Episodes.t()
  def episode_grant(server, scope, epoch, tools \\ []) do
    {:ok, grant} =
      Episodes.new(
        backend: {Episodes.Local, server},
        scope: scope,
        epoch: epoch,
        tools: tools,
        authorize: fn _, _ -> :allow end
      )

    grant
  end

  @spec grant(pid()) :: Memory.t()
  def grant(session) do
    {:ok, grant} = Memory.new(scope: {:session, session})
    grant
  end

  @spec record(map(), pid(), Entry.t()) :: map()
  def record(c, session, entry) do
    {:ok, row} =
      Memory.record(grant(session), {c.id, entry}, %{key: c.key, excerpt: c.original})

    row
  end

  @spec withdraw(map(), pid(), Entry.t()) :: :ok
  def withdraw(c, session, entry), do: Memory.forget(grant(session), c.key, entry.id)

  @spec injected(Request.t()) :: [String.t()]
  def injected(request) do
    for %{type: :user, payload: %{"source" => "source_memory", "text" => text}} <-
          request.entries,
        do: text
  end

  @spec input(Request.t()) :: String.t()
  def input(request), do: request |> Request.input() |> JSON.encode!()

  @spec verified(session :: pid()) :: map()
  def verified(session) do
    {:ok, receipt} = SourceMemory.receipt(session, "continuity.recall")
    assert {:ok, verified} = Memory.receipt(session, receipt["request_id"], "continuity.recall")
    verified
  end

  @spec assert_withheld_after(
          session :: pid(),
          provider :: Lemieux.Provider.t(),
          prompt :: String.t(),
          text :: String.t(),
          outcome :: String.t()
        ) :: map()
  def assert_withheld_after(session, provider, prompt, text, outcome) do
    say(session, prompt)
    assert_withheld(session, provider, text, outcome)
  end

  # Every refusal produces the same empty injection. Check the decision
  # for the actual dispatch, including when a previous turn had a quote.
  @spec assert_withheld(
          session :: pid(),
          provider :: Lemieux.Provider.t(),
          text :: String.t(),
          outcome :: String.t()
        ) :: map()
  def assert_withheld(session, provider, text, outcome) do
    request = List.last(Scripted.requests(provider))
    assert [] = injected(request)
    refute input(request) =~ text

    assert {:ok,
            %{"outcome" => ^outcome, "delivered" => false, "added_bytes" => 0, "sources" => []} =
              receipt} = Memory.receipt(session, request.context.request_id, "continuity.recall")

    receipt
  end

  @spec requests_after(session :: pid(), provider :: Lemieux.Provider.t(), text :: String.t()) ::
          [Request.t()]
  def requests_after(session, provider, text) do
    say(session, text)
    Scripted.requests(provider)
  end

  @spec last_request_after(session :: pid(), provider :: Lemieux.Provider.t(), text :: String.t()) ::
          Request.t()
  def last_request_after(session, provider, text),
    do: List.last(requests_after(session, provider, text))
end
