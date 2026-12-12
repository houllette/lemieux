Code.require_file("fixtures.exs", __DIR__)
Code.require_file("ci.exs", __DIR__)
Code.require_file("corpus.exs", __DIR__)
Code.require_file("catalogs.exs", __DIR__)
Code.require_file("holdout.exs", __DIR__)
Code.require_file("variable.exs", __DIR__)
Code.require_file("workflow.exs", __DIR__)
Code.require_file("history.exs", __DIR__)
Code.require_file("alignment.exs", __DIR__)
Code.require_file("directory.exs", __DIR__)
Code.require_file("read_plan.exs", __DIR__)
Code.require_file("extract.exs", __DIR__)
Code.require_file("review.exs", __DIR__)
Code.require_file("tier.exs", __DIR__)
Code.require_file("patches.exs", __DIR__)

defmodule InferenceTrial do
  @moduledoc """
  Bounded sessions on fresh synthetic workspaces. Only the files declared
  by each fixture, the in-memory MCP catalog and explicitly allowed
  text edits are available. No shell, subprocess tool or personal
  sessions. Store only measurements and answer digests in the report.
  """
  alias InferenceTrial.{
    Catalogs,
    Corpus,
    Directory,
    Extract,
    Fixtures,
    History,
    ReadPlan,
    Review,
    Tier
  }

  alias Lemieux.{Harness, Session, Usage}
  alias Lemieux.Extensions.MCPDiscovery
  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL
  alias Lemieux.Tools.{Edit, Glob, Grep, Read}
  alias LemieuxSystemOneInference, as: Inference

  @spec run(fixture :: map(), arm :: atom(), settings :: map()) :: map()
  def run(%{kind: "mcp"} = fixture, arm, %{model: "probe"} = settings) do
    # One scripted turn captures only the offered catalog. No generation
    # provider sees a prompt, and this row cannot count as a solved task.
    turn = Scripted.complete("", usage: %{"input_tokens" => 0, "output_tokens" => 0})
    provider = Scripted.new([turn])

    try do
      row = run(fixture, arm, %{settings | model: "test:selection", provider: provider})
      %{row | "pass" => row["initial_hit"], "kind" => "selection", "requests" => 0}
    after
      Agent.stop(elem(provider, 1))
    end
  end

  def run(fixture, arm, settings) do
    if Directory.planned?(arm) and fixture.kind != "workflow",
      do: raise(ArgumentError, "Directory plans require the operations fixture")

    root = Path.join(System.tmp_dir!(), "lmx-inference-" <> Lemieux.ID.generate())
    :ok = File.mkdir(root)
    :ok = File.chmod(root, 0o700)

    try do
      cwd = Path.join(root, "work")
      File.mkdir!(cwd)

      Enum.each(fixture.files, fn {name, text} ->
        path = Path.join(cwd, name)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, text)
      end)

      mcp = server(root, fixture.catalog)

      harness =
        harness(fixture, if(arm in Tier.arms(), do: :focused, else: arm), settings.scorer)
        |> Directory.attach(arm, settings.scorer)
        |> Extract.attach(fixture.name, arm, settings)
        |> Review.attach(arm, settings.scorer)

      start = System.monotonic_time(:millisecond)

      prompt = "Trial #{settings.tag}. " <> Review.prompt(fixture.prompt, arm)

      provider =
        if Directory.planned?(arm) or
             arm in [
               :plan,
               :guided,
               :recheck,
               :review_gate,
               :plan_adaptive,
               :plan_always,
               :focused_plan,
               :plain_plan,
               :rules,
               :extract,
               :narrow,
               :cascade,
               :verify
             ],
           do:
             ReadPlan.wrap(
               settings.provider,
               prompt,
               Map.keys(fixture.files) |> Enum.sort(),
               Directory.planned?(arm)
             ),
           else: settings.provider

      options = [
        supervisor: settings.runtime,
        provider: provider,
        model: settings.model,
        harness: harness,
        cwd: cwd,
        store: JSONL.new(Path.join(root, "sessions")),
        compact_at: nil,
        context_window: if(fixture.kind == "corpus", do: 96_000, else: 32_768),
        provider_retry: false,
        system:
          "Use the tools needed to solve the task. Follow the requested output format exactly, without markdown.",
        max_requests: fixture[:cap] || 5,
        max_turns: fixture[:cap] || 5,
        params: params(arm, settings),
        mcp_servers: mcp
      ]

      {s, prior, start} =
        if fixture.kind == "history" do
          {:ok, s, prior} = History.start(options, fixture, arm, settings)
          {s, prior, System.monotonic_time(:millisecond)}
        else
          {:ok, s} = Lemieux.start_session(options)
          {s, %{}, start}
        end

      try do
        settings = Tier.prepare(s, fixture.prompt, arm, settings)
        run_prompt(s, fixture, arm, cwd, start, Map.put(settings, :prior, prior))
      after
        DynamicSupervisor.terminate_child(
          Lemieux.Supervisor.session_supervisor(settings.runtime),
          s
        )
      end
    after
      File.rm_rf!(root)
    end
  end

  defp server(_, []), do: []

  defp server(root, catalog) do
    path = Path.join(root, "catalog.json")
    File.write!(path, JSON.encode!(catalog))

    [
      %{
        "name" => "ops",
        "transport" => "stdio",
        "command" => "python3",
        "args" => [Path.join(__DIR__, "catalog.py"), path]
      }
    ]
  end

  defp params(:tree_low, settings), do: params(:low, settings)
  defp params(:tree_high, settings), do: params(:high, settings)

  defp params(arm, settings) when arm in [:low, :high] do
    effort = Atom.to_string(arm)
    true = effort in Lemieux.Provider.reasoning_efforts(settings.provider, settings.model)
    Keyword.put(settings.params, :reasoning_effort, effort)
  end

  defp params(_, settings), do: settings.params

  defp harness(fixture, arm, scorer) do
    tools =
      cond do
        fixture.name in ["patch", "change"] or fixture.kind == "patch" -> [Read, Edit]
        fixture.kind == "mcp" -> []
        fixture.kind == "corpus" -> [Read, Glob, Grep]
        true -> [Read]
      end

    guard = fn call, _ ->
      if allowed?(call, fixture), do: :allow, else: {:deny, "Outside the fixture."}
    end

    base = Harness.new(tools: tools, hooks: [before_tool_call: guard])

    {mode, features} =
      case arm do
        a when a in [:lexical_join, :lexical_check, :lexical_ordered] ->
          {:deterministic, [:log_runs, :discovery]}

        a when a in [:wide_plan, :wide_ordered, :wide_parts, :wide_terms, :wide_fill] ->
          {:batched, [:log_runs, :wide_discovery]}

        a
        when a in [
               :focused,
               :focused_plan,
               :parallel_plan,
               :tree_join,
               :checked_join,
               :ordered_join,
               :scored_join,
               :hybrid_join
             ] ->
          {:always, [:log_runs, :discovery]}

        a
        when a in [
               :plan,
               :guided,
               :recheck,
               :review_gate,
               :rules,
               :extract,
               :narrow,
               :cascade,
               :verify
             ] ->
          {:deterministic, [:evidence]}

        :plan_adaptive ->
          {:adaptive, [:evidence]}

        :plan_always ->
          {:always, [:evidence]}

        :effort ->
          {:adaptive, [:effort]}

        :evidence ->
          {:adaptive, [:evidence]}

        :wide ->
          {:batched, [:wide_discovery]}

        :discovery ->
          {:adaptive, [:discovery]}

        a when a in [:tree, :tree_low, :tree_high] ->
          {:always, [:discovery]}

        :tree_once ->
          {:adaptive, [:effort]}

        :tree_batch ->
          {:batched, [:effort]}

        :tree_each ->
          {:always, [:effort]}

        _ ->
          {arm, [:discovery, :evidence, :effort]}
      end

    opts = Keyword.merge(scorer, mode: mode, features: features)

    extensions =
      if arm in [
           :baseline,
           :fixed,
           :index,
           :staged,
           :lexical,
           :low,
           :high,
           :stub,
           :forecast,
           :projection,
           :lenient,
           :guarded,
           :plain_plan
         ],
         do: [],
         else: [{Inference, opts}]

    selector =
      cond do
        arm == :staged ->
          InferenceTrial.Catalogs.staged(scorer)

        arm == :lexical ->
          InferenceTrial.Catalogs.lexical()

        # Fix the group screen and shortlist in the effort comparison.
        # Passing the effort mode to discovery would also change which
        # tools the generator sees, confounding the two decisions.
        arm in [:tree_once, :tree_batch, :tree_each] ->
          Inference.selector(Keyword.merge(scorer, mode: :always, features: [:discovery]))

        extensions != [] ->
          Inference.selector(opts)

        true ->
          nil
      end

    discovery =
      if fixture.catalog != [] and arm != :fixed,
        do: [
          {MCPDiscovery, [selector: selector, mode: if(fixture[:holdout], do: :auto, else: :on)]}
        ],
        else: []

    {:ok, harness} = Harness.assemble(base, discovery ++ extensions)
    harness
  end

  defp allowed?(%{name: tool}, %{kind: "corpus"}) when tool in ~w(read glob grep), do: true
  defp allowed?(%{name: "read", arguments: %{"path" => "."}}, _f), do: true
  defp allowed?(%{name: "read", arguments: %{"path" => path}}, f), do: Map.has_key?(f.files, path)

  defp allowed?(%{name: "edit", arguments: %{"path" => path}}, %{kind: "patch"} = f),
    do: Map.has_key?(f.files, path)

  defp allowed?(%{name: "edit", arguments: %{"path" => "limits.txt"}}, f),
    do: f.name in ["patch", "change"]

  defp allowed?(%{name: "mcp_discover"}, f), do: f.catalog != []
  defp allowed?(%{name: "ops__" <> name}, f), do: Enum.any?(f.catalog, &(&1["name"] == name))
  defp allowed?(_, _), do: false

  defp run_prompt(s, fixture, arm, cwd, start, settings) do
    first = :atomics.new(1, [])

    event = fn
      {type, _} when type in [:text_delta, :tool_call, :thinking_delta] ->
        :atomics.compare_exchange(first, 1, 0, System.monotonic_time(:millisecond) - start)

      _ ->
        :ok
    end

    # Break identical cross-arm prefix hits with an equal-width, irrelevant run tag.
    body = if arm == :index, do: Catalogs.index(fixture), else: fixture.prompt
    prompt = "Trial #{settings.tag}. " <> Review.prompt(body, arm)
    result = Session.await(s, prompt, timeout: 180_000, on_event: event)
    elapsed = System.monotonic_time(:millisecond) - start
    {category, http_status} = failure(result)

    {status, text} =
      case result do
        {:ok, %{stop_reason: {reason, _}}} ->
          {to_string(reason), ""}

        {:ok, r} ->
          {to_string(r.stop_reason), r.text}

        {:error, :timeout} ->
          Session.cancel(s)
          {"timeout", ""}

        {:error, _} ->
          {"error", ""}
      end

    entries = Enum.drop(Session.snapshot(s).entries, Map.get(settings.prior, "seed_entries", 0))
    results = Enum.filter(entries, &(&1.type == :tool_result))
    successful = Enum.filter(results, &(&1.payload["error"] == false))
    names = Enum.map(successful, & &1.payload["name"])

    files_read =
      for e <- successful, e.payload["name"] == "read", do: e.payload["arguments"]["path"]

    requests = for e <- entries, e.type == :request, do: e.payload
    main = for e <- entries, e.type in [:assistant, :error], is_map(e.usage), do: e.usage
    planned = Enum.count(main, &(&1["source"] == "fixture_plan"))
    direct = Enum.count(main, &(&1["source"] == "fixture_answer"))

    decision_usage =
      for e <- entries,
          e.type == :extension_state,
          is_map(e.usage),
          e.usage["source"] != "systemone_inference.extraction",
          do: e.usage

    decisions =
      for e <- entries,
          e.type == :extension_state,
          is_map(e.usage),
          d = List.first(e.payload["value"]["decisions"] || []),
          is_map(d),
          do: [d["stage"], d["status"], d["latency_ms"]]

    {history, decisions} =
      if fixture.kind == "history" do
        report = History.report(s)

        events =
          for _ <- decision_usage, do: ["compaction", report["outcome"], report["latency_ms"]]

        {Map.merge(settings.prior, report), events}
      else
        {nil, decisions}
      end

    projections =
      for e <- entries,
          e.type == :extension_state,
          e.payload["namespace"] == "systemone_inference.view",
          v = e.payload["value"],
          v["applied"],
          view <- v["views"],
          do: view

    paths = Map.new(successful, &{&1.id, &1.payload["arguments"]["path"]})

    missing = fn row ->
      required =
        if is_map(fixture.lines),
          do: Map.fetch!(fixture.lines, Map.fetch!(paths, row["id"])),
          else: fixture.lines

      Enum.any?(required, fn n ->
        not Enum.any?(row["ranges"], fn [i, j] -> n in i..j end)
      end)
    end

    offered =
      case requests do
        [first | _] -> Enum.map(first["tools"], & &1["name"])
        [] -> []
      end

    exposed = Enum.filter(offered, &String.starts_with?(&1, "ops__"))

    initial_hit =
      if fixture.kind == "mcp" and fixture.required_tools == [],
        do: exposed == [],
        else: Enum.all?(fixture.required_tools, &(&1 in offered))

    intended =
      for e <- entries,
          e.type == :extension_state,
          e.payload["namespace"] == "systemone_inference.view",
          not e.payload["value"]["applied"],
          view <- e.payload["value"]["views"],
          do: view

    corpus = Corpus.grade(fixture, text, successful)

    grade =
      if corpus do
        status == "stop" and corpus["exact"] and corpus["sources"] and
          corpus["seen"] == corpus["required"] and "read" in names and
          Enum.all?(fixture.required_tools, &(&1 in names)) and
          Fixtures.intact?(fixture, cwd)
      else
        status == "stop" and Fixtures.grade(fixture, text, names, cwd) and
          (fixture.kind == "history" or Enum.all?(Map.keys(fixture.files), &(&1 in files_read)))
      end

    %{
      "case" => fixture.name,
      "variant" => fixture.variant,
      "kind" => fixture.kind,
      "arm" => to_string(arm),
      "tag" => settings.tag,
      "model" => settings.model,
      "scorer" => settings.label,
      "ms" => elapsed,
      "first_ms" => :atomics.get(first, 1),
      "status" => status,
      "failure" => category,
      "http_status" => http_status,
      "shadow_views" => length(intended),
      "shadow_hit" => shadow_hit(entries, fixture),
      "shadow_missing" => Enum.any?(intended, missing),
      "request_cap" => fixture[:cap] || 5,
      "corpus" => corpus,
      "catalog" => Catalogs.report(fixture, requests, successful),
      "pass" => grade,
      "answer_sha256" => hash(text),
      "main" => usage(main),
      "complete" => length(main) == length(requests) and main != [],
      "requests" => length(requests) - planned - direct,
      "direct" => direct,
      "typed" => Extract.report(s, fixture.answer),
      "review" => Review.report(s, arm, fixture.answer),
      "planned" => planned,
      "bytes" => Enum.sum(Enum.map(requests, & &1["input_bytes"])),
      "effort" => Enum.map(requests, & &1["params"]["reasoning_effort"]),
      "decision_usage" => usage(decision_usage),
      "decisions" => decisions,
      "tool_errors" => length(results) - length(names),
      "tools" => names,
      "max_wave" =>
        Enum.max(
          for(e <- entries, e.type == :assistant, do: length(e.payload["tool_calls"] || [])),
          fn -> 0 end
        ),
      "initial_hit" => initial_hit,
      "exposed" => length(exposed),
      "unneeded" => length(exposed -- fixture.required_tools),
      "required" => length(fixture.required_tools),
      "compressed" => Enum.sum(Enum.map(projections, & &1["compressed_lines"])),
      "recovery_reads" =>
        if(fixture.kind == "history",
          do: length(files_read),
          else: length(files_read) - length(Enum.uniq(files_read))
        ),
      "omitted" => Enum.sum(Enum.map(projections, & &1["omitted_lines"])),
      "critical_omission" =>
        Enum.any?(projections, missing) or
          (fixture.name == "needed" and history["outcome"] in ["applied", "stubbed"]),
      "history" => history
    }
  end

  defp shadow_hit(entries, fixture) do
    case Enum.find(
           entries,
           &(&1.type == :extension_state and
               &1.payload["namespace"] == "systemone_inference.discovery")
         ) do
      nil ->
        nil

      row ->
        suggestions = row.payload["value"]["suggestions"]

        if fixture.required_tools == [],
          do: suggestions == [],
          else:
            Enum.all?(
              fixture.required_tools,
              &(LemieuxSystemOneInference.Decision.digest(&1) in suggestions)
            )
    end
  end

  # An interruption may consume several responses first. Keep enough
  # information to decide whether to resume, never the response itself.
  defp failure({:ok, %{error: reason}}) when not is_nil(reason) do
    {to_string(ProviderError.category(reason)), ProviderError.http_status(reason)}
  end

  defp failure(_), do: {nil, nil}

  defp usage(values) do
    values
    |> Usage.sum()
    |> Map.take(
      ~w(input_tokens output_tokens cache_read_tokens cache_write_tokens cost_usd cost_basis)
    )
  end

  defp hash(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
end
