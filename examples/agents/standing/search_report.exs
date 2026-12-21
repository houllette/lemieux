# Run with mix run examples/agents/standing/search_report.exs
# For a local comparison add --local all-minilm:22m [--port 11434].
# For frozen cross-session histories add --episodes [--compare] [--compact] [--output FILE].
Code.require_file("retrieval.exs", __DIR__)

defmodule Standing.SearchReport do
  @moduledoc """
  Offline retrieval comparison using the shipped extension, real request
  snapshots, and synthetic project decisions. The scripted provider echoes
  nothing. Correctness is computed from the cited evidence that reached it.
  """
  alias Lemieux.{Embeddings, Entry, Harness, Memory, Store}
  alias Lemieux.Extensions.{AgentMemory, SourceMemory}
  alias Lemieux.Providers.Scripted
  alias Standing.Retrieval

  @legacy %{"quartz" => "print.format", "verify" => "test.command", "jitter" => "queue.delay"}
  @coding [
    {"Which database runs our integration tests?", "integration.database"},
    {"Where do we run the browser suite?", "browser.runner"},
    {"Which package manager installs frontend dependencies?", "frontend.install"},
    {"How do we check formatting?", "format.command"},
    {"Which directory stores the migration scripts?", "schema.migrations"},
    {"Which branch gets production releases?", "deploy.branch"},
    {"Which tool should the web UI use for dependencies?", "frontend.install"},
    {"Where are database changes kept?", "schema.migrations"},
    {"What should I execute to catch whitespace issues?", "format.command"},
    {"What's the target ref when going live?", "deploy.branch"},
    {"Which service is used for end-to-end web checks?", "browser.runner"},
    {"Do tests rely on a relational server?", "integration.database"},
    {"How many integration tests failed last night?", nil},
    {"Who owns the browser suite?", nil},
    {"When was the last production release?", nil},
    {"Can I remove unused dependencies?", nil},
    {"Why did formatting fail today?", nil},
    {"Which directory stores the reports?", nil},
    {"Reviews for the new database driver", nil},
    {"Compare the formatting and migration scripts", nil},
    {"Calculate the area of a triangle", nil},
    {"What is three plus two?", nil}
  ]

  # Separate validation corpus. Keep these questions out of threshold selection.
  @validation [
    {"What is our invoice currency?", "invoice.currency"},
    {"Who signs the purchase orders?", "purchases.approval"},
    {"Where do we send incident alerts?", "incident.alerts"},
    {"What time do we send the weekly report?", "report.schedule"},
    {"Which timezone for team meetings?", "meetings.timezone"},
    {"How do we transport the samples?", "shipping.method"},
    {"What money do we bill in?", "invoice.currency"},
    {"Whose signature do expenses require?", "purchases.approval"},
    {"Which channel do we page during outages?", "incident.alerts"},
    {"When does the digest go out?", "report.schedule"},
    {"What zone should I put on the calendar?", "meetings.timezone"},
    {"How do the specimens get to the lab?", "shipping.method"},
    {"Count this month's invoices", nil},
    {"Summarize last week's report", nil},
    {"Has the team meeting been cancelled?", nil},
    {"Who attended the incident review?", nil},
    {"Why were the purchase orders rejected?", nil},
    {"Where are the missing samples?", nil},
    {"Draft a packet of example alerts", nil},
    {"Is there a lab near me?", nil},
    {"Convert the timezone for a flight", nil},
    {"Write a haiku about winter", nil}
  ]

  @spec main([String.t()]) :: :ok
  def main(args) do
    {opts, []} = OptionParser.parse!(args, strict: [local: :string, port: :integer])
    encoder = if model = opts[:local], do: Embeddings.local(model, opts[:port] || 11434)

    dir =
      Path.join(
        Lemieux.Extensions.Workspace.Containment.real_path(System.tmp_dir!()),
        "lemieux-retrieval-" <> Lemieux.ID.generate()
      )

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    {:ok, supervisor} = Lemieux.Supervisor.start_link(name: __MODULE__)

    try do
      frozen = for {q, answer} <- Retrieval.questions(), do: {q, @legacy[answer]}
      store = Store.JSONL.new(Path.join(dir, "sessions"))

      for {name, questions} <- [{:frozen, frozen}, {:coding, @coding}, {:validation, @validation}] do
        memory = seed(dir, name)
        measure(name, questions, memory, store, :exact, nil)
        measure(name, questions, memory, store, :lexical, nil)
        if encoder, do: measure(name, questions, memory, store, :hybrid, encoder)
      end

      :ok
    after
      Supervisor.stop(supervisor)
      File.rm_rf!(dir)
    end
  end

  defp seed(dir, name) do
    options = [scope: {:project, Atom.to_string(name)}, directory: dir]
    {:ok, writer} = Memory.new(options)
    save(writer, "private", "forbidden")
    populate(writer, name)

    policy = fn
      :recall, "private", _ -> :deny
      _, _, _ -> :allow
    end

    {:ok, reader} = Memory.new(options ++ [authorize: policy, access: :read_only])
    reader
  end

  defp populate(m, :frozen) do
    old = save(m, "print.format", "Press exports use amber")
    save(m, "print.format", "Press exports use quartz", old["entry_id"])
    save(m, "test.command", "Run checks with verify")
    save(m, "queue.delay", "Retry backoff uses jitter")
  end

  defp populate(m, :validation) do
    save(m, "invoice.currency", "Invoice customers in Canadian dollars.")
    save(m, "purchases.approval", "The finance director signs purchase orders.")
    save(m, "incident.alerts", "Send incident alerts to the on-call channel.")
    save(m, "report.schedule", "Send the weekly report at noon on Monday.")
    save(m, "meetings.timezone", "Use UTC for all team meetings.")
    save(m, "shipping.method", "Transport laboratory samples by courier.")
  end

  defp populate(m, :coding) do
    save(m, "integration.database", "Integration tests use PostgreSQL 17.")
    save(m, "browser.runner", "Run the browser suite on Playwright in Docker.")
    save(m, "frontend.install", "Use pnpm to install frontend dependencies.")
    save(m, "format.command", "Check formatting with mix format --check-formatted.")
    save(m, "schema.migrations", "Store database migration scripts in priv/repo/migrations.")
    save(m, "deploy.branch", "Cut production releases from the stable branch.")
  end

  defp save(memory, key, excerpt, previous \\ nil) do
    entry = Entry.new(:user, %{"text" => excerpt})

    {:ok, row} =
      Memory.record(memory, {"source", entry}, %{
        key: key,
        excerpt: excerpt,
        previous_entry_id: previous
      })

    row
  end

  defp measure(name, questions, memory, store, strategy, encoder) do
    extension =
      if strategy == :exact do
        {SourceMemory, Retrieval.policy(memory, :exact)}
      else
        {AgentMemory,
         mode: :project,
         memory: memory,
         embedder: encoder,
         automatic_recall: true,
         timeout_ms: 10000}
      end

    {:ok, h} = Harness.assemble(Harness.new(tools: []), [extension])

    observations =
      for {query, expected} <- questions do
        result = observe(query, store, h)

        explicit =
          if strategy != :exact and expected do
            {:ok, hits} = Memory.search(memory, query, embedder: encoder, timeout_ms: 10000)
            assert_clean!(hits)
            Enum.any?(hits, &(&1["key"] == expected))
          end

        Map.merge(result, %{expected: expected, explicit: explicit})
      end

    times = Enum.sort(Enum.map(observations, & &1.latency))
    count = length(times)

    IO.puts(
      JSON.encode!(%{
        corpus: name,
        strategy: strategy,
        model: encoder && encoder.id,
        count: count,
        answerable: Enum.count(observations, & &1.expected),
        correct: Enum.count(observations, &(&1.actual == &1.expected)),
        false_injections:
          Enum.count(observations, &(&1.actual != nil and &1.actual != &1.expected)),
        explicit_hits_at_3: if(strategy != :exact, do: Enum.count(observations, & &1.explicit)),
        added_bytes: Enum.sum(Enum.map(observations, & &1.bytes)),
        p50_us: Enum.at(times, ceil(count * 0.50) - 1),
        p95_us: Enum.at(times, ceil(count * 0.95) - 1)
      })
    )
  end

  defp observe(query, store, harness) do
    provider = Scripted.new([Scripted.complete("done")])

    {:ok, %{stop_reason: :stop, entries: entries}} =
      Lemieux.run(query,
        supervisor: __MODULE__,
        store: store,
        provider: provider,
        harness: harness,
        model: "test:scripted"
      )

    [request] = Scripted.requests(provider)
    assert_clean!(request.entries)

    [%{"value" => receipt}] =
      for e <- entries,
          e.type == :extension_state,
          e.payload["namespace"] in ["agent_memory.recall", "retrieval"],
          do: e.payload

    [snapshot] = for e <- entries, e.type == :request, do: e.payload

    actual =
      case receipt["outcome"] do
        "selected" ->
          true = SourceMemory.delivered?(receipt, snapshot)
          hd(receipt["keys"])

        "unqualified" ->
          nil

        other ->
          raise "invalid qualification outcome: #{other}"
      end

    %{actual: actual, latency: receipt["latency_us"], bytes: receipt["added_bytes"]}
  end

  defp assert_clean!(rows) do
    if inspect(rows) =~ ~r/forbidden|amber/, do: raise("ineligible evidence reached retrieval")
  end
end

case System.argv() do
  ["--episodes" | args] ->
    Code.require_file("episode_report.exs", __DIR__)
    Standing.EpisodeReport.main(args)

  args ->
    Standing.SearchReport.main(args)
end
