defmodule Standing.EpisodeStore do
  @moduledoc false
  alias Lemieux.{Memory, Store}
  alias Lemieux.Extensions.SourceMemory.{Capture, Index}
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.{Event, Evidence}
  alias Lemieux.Memory.Episodes.Local

  # The host tracks committed positions independently of capture. The last
  # event is already committed when the pending-correction query runs.
  @spec open(directory :: Path.t(), corpus :: map(), mode :: atom()) :: map()
  def open(dir, corpus, mode) do
    root = Path.join(dir, "memory")
    store = Store.JSONL.new(Path.join(dir, "sessions"))

    ctx = %{
      root: root,
      store: store,
      mode: mode,
      corpus: corpus,
      directory: dir,
      access: :atomics.new(1, [])
    }

    Map.merge(ctx, target(mode, ctx))
  end

  defp target(:off, _), do: %{workers: []}

  defp target(:agent, c) do
    opts = [scope: {:project, "p"}, directory: c.root]
    {:ok, memory} = Memory.new(opts)
    {:ok, other} = Memory.new(Keyword.put(opts, :scope, {:project, "q"}))
    %{memory: memory, other: other, workers: []}
  end

  defp target(:session, c) do
    {:ok, index} = Index.start_link(path: c.root)
    events = Map.new(c.corpus.events, &{&1.entry.id, &1})

    approve = fn origin, entry ->
      case events[entry.id] do
        %{kind: :decision, key: key, text: text} when key != "restricted" ->
          {:keep, origin, %{key: key, excerpt: text}}

        _ ->
          :skip
      end
    end

    {:ok, worker} = Capture.start_link(index: index, store: c.store, approve: approve)
    %{worker: worker, index: index, workers: [worker, index]}
  end

  defp target(_, c) do
    {main, writer} = journal(c.root, "p")
    {remote, other} = journal(c.root, "q")
    entries = c.corpus.events
    {:ok, old} = digest(writer, hd(entries), [])
    events = Map.new(entries, &{&1.entry.id, &1})

    approve = fn _, entry ->
      event = Map.fetch!(events, entry.id)
      parents = if event.origin == "editor", do: [old], else: []
      {:keep, attrs(event, parents), span(event)}
    end

    {:ok, worker} = Capture.start_link(episodes: writer, store: c.store, approve: approve)
    # Build the expected citation from the original source, independent of
    # what a policy selected or the reader returned.
    expected =
      for event <- entries do
        parents = if event.origin == "editor", do: [old], else: []

        {:ok, episode} =
          Event.build(writer, attrs(event, parents), [{event.origin, event.entry, span(event)}])

        row = Evidence.row(episode, hd(episode["sources"]), 0, Episodes.binding_digest(writer))
        Map.put(event, :evidence, row)
      end

    %{
      worker: worker,
      writer: writer,
      other: other,
      workers: [worker, main, remote],
      corpus: %{c.corpus | events: expected}
    }
  end

  defp journal(root, scope) do
    {:ok, pid} = Local.start_link(path: Path.join(root, scope), scope: scope)

    {:ok, grant} =
      Episodes.new(
        backend: {Local, pid},
        scope: scope,
        epoch: "one",
        authorize: fn _, _ -> :allow end,
        tools: ["verify"]
      )

    {pid, grant}
  end

  defp attrs(event, parents), do: %{id: event.key, task: "job-17", supersedes: parents}

  defp span(%{kind: :outcome, text: text}),
    do: %{kind: :outcome, excerpt: text, workspace_revision: "test-1"}

  defp span(event), do: %{kind: :decision, excerpt: event.text}

  defp digest(writer, event, parents) do
    Episodes.revision(writer, attrs(event, parents), [{event.origin, event.entry, span(event)}])
  end

  @spec close(context :: map()) :: :ok
  def close(c), do: Enum.each(c.workers, &GenServer.stop/1)

  @spec populate(context :: map(), probe :: (map() -> term())) :: map()
  def populate(c, probe) do
    samples =
      for e <- c.corpus.events do
        :ok = Store.append(c.store, e.origin, [e.entry])
        committed = System.monotonic_time(:microsecond)

        if e.origin == "editor" do
          :atomics.put(c.access, 1, 1)
          probe.(c)
          :atomics.put(c.access, 1, 0)
        end

        {elapsed, :ok} = :timer.tc(fn -> deliver(c, e) end)
        {elapsed, System.monotonic_time(:microsecond) - committed}
      end

    removed = Enum.find(c.corpus.events, &(&1.key == "withdrawn"))
    :ok = forget(c, removed)
    {capture, lag} = Enum.unzip(samples)
    %{capture: capture, lag: lag}
  end

  defp deliver(%{mode: :off}, _), do: :ok
  defp deliver(%{mode: :agent}, %{kind: :outcome}), do: :ok

  defp deliver(%{mode: :agent} = c, e) do
    target = if e.origin == "other", do: c.other, else: c.memory
    previous = if e.origin == "editor", do: hd(c.corpus.events).entry.id

    {:ok, _} =
      Memory.record(target, {e.origin, e.entry}, %{
        key: e.key,
        excerpt: e.text,
        previous_entry_id: previous
      })

    :ok
  end

  defp deliver(%{writer: _, other: other}, %{origin: "other"} = e) do
    {:ok, _} = Episodes.put(other, attrs(e, []), [{e.origin, e.entry, span(e)}])
    :ok
  end

  defp deliver(c, e) do
    send(c.worker, {:lemieux, e.origin, {:entry, e.entry}})
    true = Capture.ready?(c.worker, %{e.origin => e.entry.seq})
    :ok
  end

  defp forget(%{mode: :off}, _), do: :ok
  defp forget(%{mode: :session, index: index}, e), do: Index.forget(index, e.origin, e.entry.id)
  defp forget(%{mode: :agent, memory: memory}, e), do: Memory.forget(memory, e.key, e.entry.id)

  defp forget(c, e) do
    {:ok, revision} = digest(c.writer, e, [])
    Episodes.forget(c.writer, revision)
  end

  @spec recover(context :: map()) :: :ok
  def recover(%{worker: worker} = c) do
    for id <- ["writer", "editor"] do
      {:ok, _} = Capture.recover(worker, id)
    end

    if c.mode == :session, do: Capture.recover(worker, "other")
    :ok
  end

  def recover(_), do: :ok

  @spec reader(context :: map()) :: Memory.t() | Episodes.t() | nil
  def reader(%{mode: :agent, memory: memory, access: access, corpus: %{primary: key}}) do
    auth = fn
      :recall, "restricted", _ ->
        :deny

      :recall, ^key, _ ->
        case :atomics.get(access, 1) do
          0 ->
            :allow

          2 ->
            :atomics.put(access, 1, 3)
            :allow

          _ ->
            :deny
        end

      _, _, _ ->
        :allow
    end

    %{memory | access: :read_only, authorize: auth}
  end

  def reader(%{writer: grant, worker: worker, access: access, corpus: %{size: size}}) do
    auth = fn
      :read, %{"episode_id" => "restricted"} -> :deny
      :fetch, _ -> if :atomics.get(access, 1) == 2, do: :deny, else: :allow
      _, _ -> :allow
    end

    ready = fn ->
      :atomics.get(access, 1) != 1 and
        Capture.ready?(worker, %{"writer" => size - 1, "editor" => 0})
    end

    %{grant | authorize: auth, ready: ready}
  end

  def reader(_), do: nil

  @spec retained(path :: Path.t()) :: non_neg_integer()
  def retained(path) do
    path
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&File.stat!(&1).size)
    |> Enum.sum()
  end
end
