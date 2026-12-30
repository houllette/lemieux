defmodule LemieuxPackageConsumer do
  @moduledoc false

  @spec version() :: String.t()
  def version, do: Lemieux.version()

  alias Lemieux.A2A.{Card, GRPC}
  alias Lemieux.Benchmark.Corpus.Exposure
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.CLI.Runtime.Evaluation, as: CLI
  alias Lemieux.CodexPooler
  alias Lemieux.Contract
  alias Lemieux.Extensions.A2UI
  alias Lemieux.Extensions.A2UI.Diagram
  alias Lemieux.Harness
  alias Lemieux.Learning.Experience.Bundle
  alias Lemieux.Learning.Experience.Lesson
  alias Lemieux.Learning.Experience.Lessons
  alias Lemieux.Learning.Experience.Lessons.File, as: LessonFiles
  alias Lemieux.Learning.Experience.Retrieval
  alias Lemieux.Providers.ReqLLM, as: Adapter
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Store.JSONL
  alias Lemieux.Tool
  alias LemieuxPackageConsumer.Audit
  alias LemieuxPackageConsumer.Environment

  @doc "Runs one phase in a fresh VM using only the packaged public library."
  @spec verify(phase :: String.t(), directory :: Path.t()) :: :ok
  def verify(phase, directory) when phase in ["seed", "resume", "tighten"] do
    # Recording is the contributor's toolchain, never an embedder's dependency.
    false = Code.ensure_loaded?(Temper.Formatter)
    false = Code.ensure_loaded?(Plumbline)
    false = Code.ensure_loaded?(Doctor.Config)
    false = Code.ensure_loaded?(ExRatatui)
    false = Code.ensure_loaded?(Protobuf)
    :ok = verify_a2a()
    false = Code.ensure_loaded?(:hex_core)
    false = Code.ensure_loaded?(LemieuxSystemOneCompaction)
    false = Code.ensure_loaded?(Ascii)
    false = Diagram.available?()

    :error =
      Diagram.prepare(%{
        "component" => "MermaidDiagram",
        "source" => "flowchart LR\nA --> B"
      })

    [] = A2UI.apply(Harness.new(tools: []), []).tools

    # An embedded route requires its own pool key even when a direct key is set.
    pool = CodexPooler.provider(base_url: "https://pool.example.com/v1")
    {:error, {:missing_api_key, "codex_pooler", _}} = Adapter.prepare(pool, "codex_pooler:demo")

    true = Application.spec(:lemieux, :mod) in [nil, []]
    {:ok, supervisor} = Lemieux.Supervisor.start_link(name: __MODULE__.Supervisor)
    store = JSONL.new(directory)
    File.mkdir_p!(directory)
    # Config saves must also work on the oldest supported OTP release.
    config = Path.join(directory, "settings.json")
    :ok = Lemieux.CLI.Config.update(config, &Map.put(&1, "providers", %{}))
    settings = File.read!(config)
    true = settings =~ ~s(\n  "providers": {})
    %{"providers" => %{}} = JSON.decode!(settings)

    :ok = verify_lessons(phase, directory)
    :ok = verify_cli_evaluation(directory)
    {:ok, harness} = Harness.assemble(Harness.new(tools: []), [Audit])

    script =
      if phase == "tighten",
        do: [Scripted.complete("done")],
        else: [
          Scripted.tool_call("query-#{phase}", "scoped_query", %{}),
          Scripted.complete("done")
        ]

    script =
      if phase == "resume", do: script ++ [Scripted.complete("Packaged summary")], else: script

    provider = Scripted.new(script)

    options = [
      supervisor: __MODULE__.Supervisor,
      provider: provider,
      store: store,
      subscriber: self(),
      model: "test:model",
      harness: harness,
      # Request ceilings include historical requests on resume.
      max_requests: %{"seed" => 2, "resume" => 5, "tighten" => 6}[phase],
      tools: [],
      environment: Environment,
      cwd: "/",
      keep: 0.5,
      compact_at: nil
    ]

    options = if phase == "tighten", do: Keyword.put(options, :host_tools, []), else: options
    {:ok, session} = open(phase, directory, options)
    id = Session.id(session)
    File.write!(Path.join(directory, "session-id"), id)
    :ok = Session.prompt(session, "Report the scoped count")
    :ok = finished(id, :stop)

    # A superseded annotation must leave the next foreground request's
    # budget and the durable transcript untouched, even without the TUI.
    {:error, :conflict} =
      Session.generate_document(
        session,
        "annotation",
        0,
        Lemieux.Request.new("test:model", system: "Label this turn"),
        fn _ -> %{} end,
        if_current: {"test:model", "stale"},
        yield_to_input: true
      )

    requests = Scripted.requests(provider)
    expected = if phase == "tighten", do: [], else: ["scoped_query"]
    true = Enum.all?(requests, &(Enum.map(&1.tools, fn tool -> Tool.name(tool) end) == expected))
    {:ok, entries} = Store.read(store, id)

    if phase != "tighten" do
      true =
        Enum.any?(
          entries,
          &(&1.type == :tool_result and &1.payload["output"] == "rows: 2 [audited]")
        )

      2 = length(requests)
    end

    if phase == "resume" do
      {:ok, _} = Session.compact(session)
      summary_request = provider |> Scripted.requests() |> List.last()
      true = summary_request.system =~ "Preserve unanswered analysis questions."
      {:ok, compacted} = Store.read(store, id)
      ^entries = Enum.take(compacted, length(entries))
    end

    if phase == "tighten", do: true = hd(requests).system =~ "Packaged summary"

    GenServer.stop(session)
    :ok = verify_host_limit(harness, store)

    [] =
      DynamicSupervisor.which_children(
        Lemieux.Supervisor.session_supervisor(__MODULE__.Supervisor)
      )

    Supervisor.stop(supervisor)
    IO.puts("verified packaged #{phase}: #{length(entries)} entries")
    :ok
  end

  # The descriptor table also drives JSON parsing. It must work when the
  # embedder has opted out of generating any binary message modules.
  defp verify_a2a do
    false = GRPC.available?()
    {:error, :unavailable} = GRPC.encode(:get_task, :input, %{"id" => "task"})

    card = %Card{
      name: "Packaged agent",
      interfaces: [{:grpc, "https://example.org"}, {:http_json, "https://example.org/a2a"}]
    }

    {:ok, decoded} = Card.from_json(Card.to_json(card))
    {:ok, "https://example.org/a2a", opts} = Card.select(decoded)
    :http_json = opts[:binding]
    :ok
  end

  defp verify_lessons(phase, directory) do
    # macOS mktemp uses the /var alias. This host resolves its own scratch
    # root; the adapter still refuses arbitrary symlinked ancestors.
    directory = File.cd!(directory, &File.cwd!/0)
    scope = %{"id" => "package-consumer/project"}

    {:ok, bundle} =
      Bundle.new(%{
        "id" => "package-experience",
        "scope" => scope,
        "plan" => %{"id" => "package-plan", "sha256" => Contract.sha256("plan"), "scope" => scope},
        "seeds" => [],
        "candidates" => [],
        "evaluations" => [],
        "raw" => [%{"id" => "observation", "scope" => scope, "case_id" => "package-case"}],
        "derived" => [],
        "exposures" => [],
        "artifacts" => []
      })

    context = %{
      "model" => "test:model",
      "repository" => "package-consumer",
      "tools_sha256" => Contract.sha256("tools"),
      "environment_sha256" => Contract.sha256("environment")
    }

    {:ok, lesson} =
      Lesson.new(bundle, %{}, %{
        "key" => "package-lesson",
        "kind" => "proposer_lesson",
        "outcome" => "rejected",
        "qualification" => "unconfirmed",
        "applicability" => ["package fixture"],
        "mechanism" => "Retain negative evidence without activating it.",
        "supporting" => ["observation"],
        "contradicting" => [],
        "candidate_ids" => [],
        "binding" => context,
        "provenance" => %{"actor" => "package-host"},
        "created_at" => "2026-10-17T00:00:00Z",
        "expires_at" => nil,
        "supersedes" => []
      })

    store = LessonFiles.new(Path.join(directory, "lessons"), scope)
    if phase == "seed", do: :ok = Lessons.append(store, lesson)
    {:ok, ^lesson} = Lessons.read(store, lesson.id)

    consumer = %{
      "id" => "package-release",
      "consumer_id" => "package-improver",
      "consumer_role" => "proposer",
      "at" => "2026-10-17T00:00:00Z"
    }

    commit = fn ^scope, exposure ->
      ["package-case"] = exposure.source_case_ids
      File.write(Path.join(directory, "lesson-exposure.json"), Exposure.encode!(exposure))
    end

    {:ok, [^lesson], _exposure} =
      Lessons.recall(store, context, consumer, commit, now: ~U[2026-10-17 00:00:00Z])

    {:ok, library} = Retrieval.freeze(store, scope)
    query = %{"task" => "package fixture"}
    options = [now: ~U[2026-10-17 00:00:00Z]]
    {:ok, receipt} = Retrieval.inspect(store, library, query, context, options)

    retrieval_commit = fn ^scope, exposure ->
      ["package-case"] = exposure.source_case_ids
      File.write(Path.join(directory, "retrieval-exposure.json"), Exposure.encode!(exposure))
    end

    {:ok, result} =
      Retrieval.retrieve(
        store,
        library,
        query,
        context,
        Map.put(consumer, "id", "package-retrieval"),
        retrieval_commit,
        options
      )

    ^receipt = result.receipt
    [note] = result.notes
    true = note["id"] == lesson.id
    "counterexample" = note["use"]
    true = Map.has_key?(result.evidence, lesson.id <> ".json")

    if phase == "tighten" do
      :ok = Lessons.prune(store, lesson.id, "package-retention", ~U[2026-10-18 00:00:00Z])

      {:error, :pruned} =
        Lessons.read(LessonFiles.new(Path.join(directory, "lessons"), scope), lesson.id)
    end

    :ok
  end

  defp open("seed", _directory, options), do: Lemieux.start_session(options)

  defp open(_phase, directory, options),
    do:
      Lemieux.resume_session([resume: File.read!(Path.join(directory, "session-id"))] ++ options)

  defp verify_host_limit(harness, store) do
    provider =
      Scripted.new([
        Scripted.tool_call("denied", "scoped_query", %{}),
        Scripted.complete("unreachable")
      ])

    {:ok, session} =
      Lemieux.start_session(
        supervisor: __MODULE__.Supervisor,
        provider: provider,
        store: store,
        model: "test:model",
        subscriber: self(),
        harness: harness,
        tools: [],
        max_requests: 1,
        environment: Environment,
        hooks: [before_tool_call: fn _, _ -> {:deny, "host policy"} end]
      )

    id = Session.id(session)
    :ok = Session.prompt(session, "query")

    receive do
      {:lemieux, ^id, {:finished, {:budget, %{kind: :requests}}}} -> :ok
    after
      5_000 -> raise "host request limit did not terminate the session"
    end

    1 = length(Scripted.requests(provider))
    {:ok, entries} = Store.read(store, id)

    true =
      Enum.any?(entries, &(&1.type == :tool_result and &1.payload["output"] =~ "host policy"))

    GenServer.stop(session)
    :ok
  end

  defp verify_cli_evaluation(directory) do
    {:ok, options} =
      Options.parse([
        "--config",
        "none",
        "--bare",
        "--no-delegate",
        "--permission-mode",
        "off",
        "--model",
        "test:model"
      ])

    host = [cwd: directory, provider: Scripted.new([]), store: JSONL.new(directory)]
    {:ok, ordinary} = Runtime.prepare(options, host)
    {:ok, control} = CLI.prepare(options, host, surface: ["system_suffix"])
    true = control.harness == ordinary.harness
    :ok = CLI.verify(control.qualification)

    {:ok, candidate} =
      CLI.prepare(options, host,
        surface: ["system_suffix"],
        changes: %{"system_suffix" => "Packaged candidate"}
      )

    true = candidate.harness.system =~ "Packaged candidate"

    false =
      candidate.qualification["effective"]["sha256"] ==
        control.qualification["effective"]["sha256"]

    :ok
  end

  defp finished(id, reason) do
    receive do
      {:lemieux, ^id, {:finished, ^reason}} -> :ok
      {:lemieux, ^id, {:finished, other}} -> raise "unexpected finish: #{inspect(other)}"
    after
      5_000 -> raise "packaged consumer did not finish"
    end
  end
end
