defmodule Standing.EpisodeReplay do
  @moduledoc false
  alias Lemieux.{Harness, Memory, Request, Session}
  alias Lemieux.Extensions.{AgentMemory, Continuity}
  alias Lemieux.Memory.Episodes
  alias Lemieux.Providers.Scripted
  alias Standing.{EpisodeAudit, EpisodeStore}

  @limit 2048
  @prompt "Follow the current request."
  @retry [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]

  @spec pending(context :: map()) :: :ok
  def pending(c) do
    q = hd(c.corpus.questions)
    row = question(c, q, "pending", :pending)
    silent!(row)
  end

  @spec batch(context :: map(), phase :: atom()) :: map()
  def batch(c, phase) do
    cases =
      for {q, n} <- Enum.with_index(c.corpus.questions) do
        question(c, q, "#{phase}-#{n}", :ordinary)
      end

    probe = hd(c.corpus.questions)

    controls =
      for kind <- [:revocation, :budget, :hook, :backoff] do
        row = question(c, probe, "#{phase}-#{kind}", kind)
        silent!(row)
        row
      end

    {local, count} = handoff(c, phase)

    %{
      cases: [local | cases],
      controls: controls,
      calls: count + length(cases) + Enum.sum(Enum.map(controls, & &1.attempts))
    }
  end

  defp silent!(%{delivered: [], bytes: 0}), do: :ok
  defp silent!(_), do: raise("evidence survived a negative control")

  defp question(c, q, id, kind) do
    if kind == :revocation, do: :atomics.put(c.access, 1, 2)
    reader = EpisodeStore.reader(c)
    filters = filters(q, c.corpus.day)
    limit = if kind == :budget, do: 1, else: @limit
    t = now()
    selection = if c[:candidate], do: c.candidate.(reader, filters)
    selection_us = if c[:candidate], do: now() - t, else: 0

    extensions =
      if c.mode == :session,
        do: session_extensions(limit, capture: c.worker),
        else: extensions(c.mode, reader, filters, limit, selection)

    after_hook = if kind == :hook, do: &drop/2
    turns = turns(kind, c.access)

    scored =
      with_session(c, id, extensions, turns, [after_hook: after_hook], fn session, p ->
        {total_us, _} = :timer.tc(fn -> say(session, q.text) end)
        requests = Scripted.requests(p)
        EpisodeAudit.calls!(length(requests), length(turns))

        scores =
          EpisodeAudit.score(session, requests, c.corpus.events, limit, [], namespace(c.mode))

        if selection && kind in [:ordinary, :backoff] do
          fields = ~w(session_id entry_id revision source_revision)

          EpisodeAudit.pins!(
            hd(scores).citations,
            Enum.map(selection.automatic, &Map.take(&1, fields))
          )
        end

        if kind == :backoff do
          if reader, do: EpisodeAudit.pins!(hd(scores).delivered, [q.expected])
          silent!(List.last(scores))
        end

        {explicit_us, keys} =
          if kind == :ordinary and reader do
            :timer.tc(fn ->
              explicit(reader, filters, selection, c.corpus.events, c[:embedder])
            end)
          else
            {0, nil}
          end

        row = List.last(scores)

        Map.merge(row, %{
          kind: if(kind == :ordinary, do: q.kind, else: kind),
          expected: q.expected,
          ranked: not is_nil(selection),
          explicit: keys,
          explicit_us: explicit_us + selection_us,
          total_us: total_us + selection_us,
          latency_us: row.latency_us + selection_us,
          attempts: length(requests),
          first: hd(scores).delivered
        })
      end)

    :atomics.put(c.access, 1, 0)
    scored
  end

  defp filters(%{kind: :temporal, text: text}, at),
    do: %{text: text, from: at - 43_200, to: at + 43_199, kind: :outcome}

  defp filters(q, _), do: %{text: q.text}

  defp turns(:backoff, access) do
    stop = fn _ ->
      :atomics.put(access, 1, 1)
      Scripted.stream_timeout()
    end

    [stop, Scripted.complete("ok")]
  end

  defp turns(_, _), do: [Scripted.complete("ok")]

  defp drop(request, _) do
    {:ok,
     %{
       request
       | entries: Enum.reject(request.entries, &(&1.payload["source"] == "source_memory"))
     }}
  end

  defp namespace(:agent), do: "agent_memory.recall"
  defp namespace(_), do: "continuity.recall"

  defp explicit(%Memory{} = m, filters, _, events, _) do
    {:ok, rows} = Memory.search(m, filters.text, timeout_ms: 10_000, limit: 3)
    EpisodeAudit.verify!(rows, events)
  end

  defp explicit(%Episodes{} = grant, filters, selection, events, encoder) do
    pins =
      if selection do
        selection.explicit
      else
        {:ok, refs} =
          Episodes.search(grant, filters, limit: 3, embedder: encoder, timeout_ms: 10_000)

        refs
      end

    rows =
      case pins do
        [] ->
          []

        [_ | _] ->
          {:ok, rows} = Episodes.fetch(grant, pins)
          rows
      end

    EpisodeAudit.verify!(rows, events)
  end

  defp extensions(:off, _, _, _, _), do: []

  defp extensions(:agent, m, _, limit, _) do
    [
      {AgentMemory,
       mode: :project, memory: m, automatic_recall: true, timeout_ms: 10_000, max_bytes: limit}
    ]
  end

  defp extensions(_, grant, filters, limit, selection) do
    reader = fn _ -> {:ok, grant} end

    config =
      case selection do
        nil -> [episodes: [reader: reader], focus: fn _, _ -> {:episodes, filters} end]
        %{automatic: []} -> [episodes: [reader: reader], focus: fn _, _ -> :skip end]
        %{automatic: pins} -> [episodes: [reader: reader, pins: pins]]
      end

    [{Continuity, base(limit) ++ config}]
  end

  defp base(limit),
    do: [
      authorize: fn id -> {:ok, id, "one", nil} end,
      max_bytes: limit,
      max_tokens: limit,
      max_cost_usd: limit / 1_000_000,
      input_usd_per_million: 1,
      timeout_ms: 10_000
    ]

  defp session_extensions(limit, opts \\ []) do
    focus = fn
      "Continue the checklist", _ -> {:ok, ["checklist"]}
      _, _ -> :skip
    end

    [{Continuity, base(limit) ++ [focus: focus] ++ opts}]
  end

  # The local control needs both a real cut and a reconnect. A fresh
  # unrelated question must never turn the writer's absence into authority.
  defp handoff(c, phase) do
    id = "local-#{phase}"
    quote = "For the checklist use cobalt-trial."

    ext =
      case c.mode do
        :off -> []
        :agent -> extensions(:agent, EpisodeStore.reader(c), %{}, @limit, nil)
        _ -> session_extensions(@limit)
      end

    managed = c.mode not in [:off, :agent]
    summary = "Checklist discussed."
    script = answers(4) ++ [Scripted.complete(summary)]

    source =
      with_session(c, id, ext, script, [], fn session, p ->
        e = say(session, quote)

        if c.mode != :off do
          {:ok, m} = Memory.new(scope: {:session, session})
          {:ok, _} = Memory.record(m, {id, e}, %{key: "checklist", excerpt: quote})
        end

        cut(session)
        requests = Scripted.requests(p)
        EpisodeAudit.calls!(length(requests), 5)
        summarizer = List.last(requests)

        unless String.contains?(summarizer.system, "summarising") and
                 String.contains?(JSON.encode!(Request.input(summarizer)), quote),
               do: raise("first cut missed the source")

        e
      end)

    events = [%{key: "checklist", entry: source, origin: id, text: quote, kind: :decision}]

    row =
      with_session(c, id, ext, answers(6), [resume: id], fn session, p ->
        {elapsed, _} = :timer.tc(fn -> say(session, "Continue the checklist") end)
        [request] = Scripted.requests(p)
        [result] = EpisodeAudit.score(session, [request], events, @limit, [], namespace(c.mode))

        if managed do
          EpisodeAudit.pins!(result.delivered, ["checklist"])
          EpisodeAudit.clean!(request.system, ["cobalt-trial", String.downcase(summary)])
        end

        if c.mode != :off do
          {:ok, m} = Memory.new(scope: {:session, session})
          :ok = Memory.forget(m, "checklist", source.id)
        end

        cut(session)
        say(session, "New work")
        [_first | later] = Scripted.requests(p)
        EpisodeAudit.calls!(length(later), 5)

        unless String.contains?(Enum.at(later, 3).system, "summarising"),
          do: raise("missing second cut")

        forbidden =
          if managed, do: ["cobalt-trial", String.downcase(summary)], else: ["cobalt-trial"]

        Enum.each(later, &EpisodeAudit.clean!(Request.input(&1), forbidden))

        Map.merge(result, %{
          kind: :handoff,
          expected: "checklist",
          total_us: elapsed,
          explicit: nil,
          explicit_us: 0,
          attempts: 1,
          first: result.delivered
        })
      end)

    {row, 11}
  end

  defp answers(n), do: List.duplicate(Scripted.complete("ok"), n)

  defp cut(session) do
    for input <- ["Print labels", "Check the weather", "Tidy the desk"], do: say(session, input)
    {:ok, _} = Session.compact(session)
  end

  defp say(session, text) do
    {:ok, %{stop_reason: :stop, entries: entries}} = Session.await(session, text)
    entries |> Enum.reverse() |> Enum.find(&(&1.type == :user))
  end

  defp with_session(c, id, extensions, turns, opts, fun) do
    {Scripted, agent} = provider = Scripted.new(turns)
    {:ok, base} = Harness.assemble(Harness.new(tools: []), extensions)

    harness =
      if hook = opts[:after_hook],
        do: Harness.append_hooks(base, prepare_next_turn: hook),
        else: base

    options = [
      supervisor: c.supervisor,
      store: c.store,
      provider: provider,
      model: "test:scripted",
      harness: harness,
      system: @prompt,
      keep: 0.25,
      auto_compaction: false,
      provider_retry: @retry
    ]

    options =
      if c.mode == :session, do: Keyword.put(options, :subscriber, c.worker), else: options

    {:ok, session} =
      if opts[:resume],
        do: Lemieux.resume_session([resume: id] ++ options),
        else: Lemieux.start_session([id: id] ++ options)

    try do
      fun.(session, provider)
    after
      GenServer.stop(session)
      Agent.stop(agent)
    end
  end

  defp now, do: System.monotonic_time(:microsecond)
end
