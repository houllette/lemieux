# Run from the pinned external project using scripts/check_example.sh relations_memory.
# Both approaches get the same approved links and structured task. Neither
# gets the expected citations, commands, or any text outside its grant.
Code.require_file("episode_audit.exs", __DIR__)

defmodule Standing.RelationshipReport do
  @moduledoc false
  alias Lemieux.{Entry, Harness, Session, Store}
  alias Lemieux.Extensions.Continuity
  alias Lemieux.Memory.Episodes
  alias Lemieux.Providers.Scripted
  alias Relations.Stores
  alias Standing.EpisodeAudit, as: Audit

  @links __MODULE__.Links
  @runtime __MODULE__.Runtime
  @telemetry "continuity.recall"
  @facts [
    {"rename1", "Rename Worker to Consumer."},
    {"rename2", "Rename Consumer to Runner."},
    {"pool", "Set pool_size=4 for Runner."},
    {"retry", "Set retry_cap=5 for Runner."},
    {"invoice", "Rebuild lib/invoice.ex after a Runner change."},
    {"billing", "Rebuild lib/billing.ex after an Invoice change."}
  ]

  @spec run() :: :ok
  def run do
    root = Path.join(System.tmp_dir!(), "lmx-relations-" <> Lemieux.ID.generate())
    dir = Path.join(root, "links")
    {:ok, sup} = Lemieux.Supervisor.start_link(name: @runtime)
    {:ok, owner} = Stores.start_link(name: @links, root: dir, max_open: 1)

    try do
      results = for mode <- [:maps, :graph], do: compare(mode, root, dir)
      IO.puts(JSON.encode!(%{policies: results}))
    after
      Supervisor.stop(owner)
      Supervisor.stop(sup)
      File.rm_rf!(root)
    end
  end

  defp compare(mode, root, dir) do
    {:ok, server} = Episodes.Local.start_link(scope: "project")

    {:ok, history} =
      Episodes.new(
        backend: {Episodes.Local, server},
        scope: "project",
        epoch: "consent-1",
        authorize: fn _, _ -> :allow end
      )

    try do
      events = Map.new(@facts, fn {id, text} -> {id, put(history, id, text, [])} end)

      state = %{
        mode: mode,
        history: history,
        store: Store.JSONL.new(Path.join(root, "transcripts")),
        events: events
      }

      {initial, route} = :timer.tc(fn -> project(state, 1) end)
      bytes = size(mode, route, dir)
      turns = tasks(state, route)
      old = events["pool"].evidence["episode_revision"]
      update = put(history, "pool", "Set pool_size=9 for Runner.", [old])
      state = %{state | events: Map.put(events, "pool", update)}
      stale = turn(state, route, :current, "Runner", [], "abstain", outcome: "stale")
      {replacement, fresh} = :timer.tc(fn -> project(state, 2) end)

      corrected =
        turn(state, fresh, :current, "Worker", ~w(pool retry), "pool_size=9 retry_cap=5")

      :ok = Episodes.forget(history, update.evidence["episode_revision"])
      withdrawn = turn(state, fresh, :current, "Runner", [], "abstain", outcome: "stale")
      reverse = turn(state, fresh, :impact, "Runner", [], "abstain", outcome: "stale")
      scored = turns ++ [stale, corrected, withdrawn, reverse]

      %{
        mode: mode,
        publish_us: initial,
        replace_us: replacement,
        bytes: bytes,
        turns: scored,
        task_success: Enum.count(scored, & &1.success),
        stale: Enum.sum(Enum.map(scored, & &1.stale)),
        added_bytes: Enum.sum(Enum.map(scored, & &1.bytes)),
        retrieval_us: Audit.percentiles(Enum.map(scored, & &1.latency_us))
      }
    after
      GenServer.stop(server)
    end
  end

  defp put(history, key, text, replaces) do
    origin = "author-" <> key

    entry =
      Entry.new(:user, %{"text" => text},
        id: key <> "-" <> Integer.to_string(length(replaces)),
        at: ~U[2026-12-01 09:30:00Z],
        seq: length(replaces)
      )

    {:ok, _} =
      Episodes.put(history, %{id: key, supersedes: replaces}, [
        {origin, entry, %{kind: :decision, excerpt: text}}
      ])

    {:ok, [pin]} = Episodes.search(history, %{id: key})
    {:ok, [row]} = Episodes.fetch(history, [pin])

    %{
      entry: entry,
      key: key,
      origin: origin,
      text: text,
      evidence: row,
      pin: Map.take(pin, ~w(key revision))
    }
  end

  defp project(state, version) do
    pins = Map.new(state.events, fn {id, event} -> {id, event.pin} end)

    links = %{
      subjects: %{
        "Runner" => [pins["pool"], pins["retry"]],
        "Invoice" => [pins["invoice"]],
        "Billing" => [pins["billing"]]
      },
      renames: [{"Worker", "Consumer", pins["rename1"]}, {"Consumer", "Runner", pins["rename2"]}],
      dependencies: [{"Invoice", "Runner"}, {"Billing", "Invoice"}]
    }

    case state.mode do
      :graph ->
        {:ok, index} =
          RelationsMemory.project(@links, state.history, links,
            version: version,
            authorize: fn _, "project", "consent-1", ^version -> :allow end
          )

        index

      :maps ->
        refs = Map.values(pins)
        {:ok, _} = Episodes.fetch(state.history, refs)

        %{
          pins: refs,
          subjects: links.subjects,
          aliases: Map.new(links.renames, fn {a, b, pin} -> {a, {b, pin}} end),
          dependencies: Enum.group_by(links.dependencies, &elem(&1, 0), &elem(&1, 1)),
          impact: Enum.group_by(links.dependencies, &elem(&1, 1), &elem(&1, 0))
        }
    end
  end

  defp size(:maps, route, _), do: :erlang.external_size(route)

  defp size(:graph, index, dir) do
    :ok = Stores.close(@links, index.partition)
    files = Path.wildcard(Path.join([dir, "**", "*"]), match_dot: true)
    Enum.sum(for path <- files, File.regular?(path), do: File.stat!(path).size)
  end

  # Flat control for this small, acyclic fixture. Check the same complete
  # set before and after traversal. No additional durable projection.
  defp candidates(:maps, index, grant, q) do
    with {:ok, _} <- Episodes.fetch(grant, index.pins) do
      {subject, citations} = resolve(index.aliases, q.subject, [])
      head = Map.get(index.subjects, subject, [])

      pins =
        case q.relation do
          :current ->
            head

          :lineage ->
            citations ++ head

          direction ->
            walk(index[direction], [subject], q.hops)
            |> Enum.flat_map(&index.subjects[&1])
            |> Enum.uniq()
        end

      with {:ok, _} <- Episodes.fetch(grant, index.pins), do: {:ok, pins}
    end
  end

  defp candidates(:graph, index, grant, q), do: RelationsMemory.candidates(index, grant, q)

  defp resolve(aliases, name, path) do
    case aliases[name] do
      {next, pin} -> resolve(aliases, next, [pin | path])
      nil -> {name, Enum.reverse(path)}
    end
  end

  defp walk(_, _, 0), do: []

  defp walk(edges, names, left) do
    next = Enum.flat_map(names, &Map.get(edges, &1, []))
    next ++ walk(edges, next, left - 1)
  end

  defp tasks(state, route) do
    [
      turn(state, route, :current, "Runner", ~w(pool retry), "pool_size=4 retry_cap=5"),
      turn(state, route, :current, "Worker", ~w(pool retry), "pool_size=4 retry_cap=5"),
      turn(
        state,
        route,
        :lineage,
        "Worker",
        ~w(rename1 rename2 pool retry),
        "Worker->Consumer Consumer->Runner pool_size=4 retry_cap=5",
        limit: 4096
      ),
      turn(state, route, :lineage, "Worker", [], "abstain", outcome: "over_budget"),
      turn(state, route, :impact, "Worker", ~w(invoice), "lib/invoice.ex", hops: 1),
      turn(state, route, :impact, "Runner", ~w(invoice billing), "lib/invoice.ex lib/billing.ex"),
      turn(
        state,
        route,
        :dependencies,
        "Billing",
        ~w(invoice pool retry),
        "lib/invoice.ex pool_size=4 retry_cap=5",
        limit: 4096
      ),
      turn(state, route, :dependencies, "Runner", [], "abstain", outcome: "unqualified"),
      turn(state, route, :current, "Unrelated", [], "abstain", outcome: "unqualified")
    ]
  end

  defp turn(state, route, relation, subject, citations, expected, opts \\ []) do
    q = %{relation: relation, subject: subject, hops: Keyword.get(opts, :hops, 3)}
    task = "Prepare #{relation} for #{subject} within #{q.hops} steps."
    limit = Keyword.get(opts, :limit, 2048)

    policy = [
      authorize: fn id -> {:ok, id, "consent-1", nil} end,
      focus: fn ^task, _ -> {:episodes, q} end,
      episodes: [
        reader: fn _ -> {:ok, state.history} end,
        relationships: &candidates(state.mode, route, &1, &2)
      ],
      max_bytes: limit,
      timeout_ms: 5_000
    ]

    {:ok, harness} = Harness.assemble(Harness.new(tools: []), [{Continuity, policy}])
    {Scripted, agent} = provider = Scripted.new([&respond/1])

    {:ok, session} =
      Lemieux.start_session(
        supervisor: @runtime,
        store: state.store,
        harness: harness,
        model: "test:scripted",
        provider: provider,
        system: "Return the requested changes.",
        auto_compaction: false
      )

    try do
      {duration, {:ok, %{stop_reason: :stop, text: answer}}} =
        :timer.tc(fn -> Session.await(session, task) end)

      [request] = Scripted.requests(provider)

      [observed] =
        Audit.score(session, [request], Map.values(state.events), limit, [], @telemetry)

      Audit.pins!(observed.delivered, citations)
      Audit.pins!(answer, expected)
      if opts[:outcome], do: Audit.pins!(observed.outcome, opts[:outcome])

      Map.merge(
        Map.take(observed, [:delivered, :outcome, :latency_us, :bytes, :stale]),
        %{
          task: task,
          allowance: limit,
          response: answer,
          success: answer == expected,
          elapsed_us: duration
        }
      )
    after
      GenServer.stop(session)
      Agent.stop(agent)
    end
  end

  # The scripted provider sees the final request only. Derive concrete
  # edit tokens solely from the delivered quoted statements.
  defp respond(request) do
    actions =
      for entry <- request.entries,
          entry.payload["source"] == "source_memory",
          [_, text] = String.split(entry.payload["text"], "\n", parts: 2),
          row <- JSON.decode!(text),
          do: action(row["excerpt"])

    Scripted.complete(if actions == [], do: "abstain", else: Enum.join(actions, " "))
  end

  defp action("Rename " <> names),
    do: names |> String.trim_trailing(".") |> String.replace(" to ", "->")

  defp action("Set " <> words), do: hd(String.split(words))
  defp action("Rebuild " <> words), do: hd(String.split(words))
end

Standing.RelationshipReport.run()
