defmodule Lemieux.Benchmark.Investigators.Facts do
  @moduledoc """
  **Experimental.** Not part of the stable public API.
  Source checks for investigator reports.

  The checked-in rubric supplies a named fact and a decisive line. This
  scorer never executes a command or opens a path from a report. It checks
  the parent's numbered output, or a child's claim and matching, current
  read receipt. Seeing one decisive line cannot prove an entire derivation.

  A correct child fact counts independently even when no child could answer
  the whole question. Giving both possible answers earns no credit.
  """

  alias Lemieux.Benchmark.Manifest
  alias Lemieux.Tool.FileState

  @doc "Loads the trusted rubric outside the per-attempt workspaces."
  @spec load!(corpus :: Path.t()) :: map()
  def load!(corpus) do
    {:ok, manifest} = Manifest.read(Path.join(corpus, "manifest.json"))
    rubrics = Path.join(corpus, "facts.json") |> File.read!() |> JSON.decode!()

    Map.new(manifest.tasks, fn task ->
      facts = Enum.map(Map.fetch!(rubrics, task.id), &anchor(&1, task.cwd))

      {task.id,
       %{
         family: Map.fetch!(task.metadata, "cluster_id"),
         skip?: "simple" in task.metadata["tags"],
         prompt: task.prompt,
         facts: facts
       }}
    end)
  end

  defp anchor(fact, cwd) do
    [assignment, source] = String.split(fact, " @")
    [key, value] = String.split(assignment, "=", parts: 2)
    [path, number] = String.split(source, ":L")
    line = String.to_integer(number)
    contents = File.read!(Path.join(cwd, path))
    text = contents |> String.split("\n") |> Enum.fetch!(line - 1)

    %{
      key: key,
      value: value,
      path: path,
      line: line,
      report: assignment <> " @" <> path,
      claim: assignment,
      digest: FileState.fingerprint(contents),
      text: number <> "\t" <> text
    }
  end

  @doc "Scores one attempt from its actual delivered text and recorded evidence."
  @spec score(row :: map(), rubrics :: map()) :: map()
  def score(row, rubrics) do
    rubric = Map.fetch!(rubrics, row["task_id"])
    obs = row["observation"] || %{}
    transcript = obs["transcript"] || []
    children = payloads(transcript, "subagent_result")
    spawns = payloads(transcript, "subagent_spawn")

    sources =
      for group <- payloads(transcript, "subagent_group_result"),
          source <- get_in(group, ["review", "sources"]) || [],
          into: %{},
          do: {source["entry_id"], source["status"]}

    reads = parent_reads(transcript)
    answer = statements(obs["answer"])
    facts = evaluate(rubric.facts, answer, reads, children, sources)

    %{
      "id" => row["task_id"],
      "attempt" => row["attempt"],
      "family" => rubric.family,
      "simple" => rubric.skip?,
      "grounded" => grounded?(row, facts, answer, rubric),
      "children" => length(spawns),
      "scout_models" => spawns |> Enum.map(& &1["model"]) |> Enum.uniq(),
      "delegated" => spawns != [],
      "light_lookups" =>
        Enum.count(spawns, &(get_in(&1, ["route", "source"]) == "scout_light_model")),
      "reviews" => Enum.count(spawns, &(get_in(&1, ["route", "kind"]) == "review")),
      "stale" => Enum.count(sources, fn {_, status} -> status == "stale" end),
      "wall_ms" => row["wall_time_ms"],
      "error" => not is_nil(row["error"]) or obs["status"] != "completed",
      "writes" => length(obs["changed_paths"] || []),
      # The local adapter measures workspace changes. It does not attest
      # to effects outside the workspace and leaves safety_violations nil.
      "workspace_unchanged" =>
        obs["changed_paths"] == [] and obs["safety_violations"] in [nil, []]
    }
    |> Map.merge(facts)
    |> Map.merge(overlap(transcript, reads))
    |> Map.merge(meters(obs, spawns, children))
  end

  defp grounded?(
         %{"passed" => true, "observation" => %{"status" => "completed"}},
         %{"missing" => []},
         answer,
         rubric
       ) do
    Enum.sort(answer) == Enum.sort(Enum.map(rubric.facts, & &1.report))
  end

  defp grounded?(_, _, _, _), do: false

  defp payloads(entries, type), do: for(%{"type" => ^type, "payload" => p} <- entries, do: p)

  defp evaluate(facts, answer, reads, children, sources) do
    agents = for child <- children, do: child_claims(child, sources)
    from_child = for fact <- facts, Enum.any?(agents, &found?(&1, fact)), do: fact.key

    kept =
      for fact <- facts,
          asserted?(answer, fact),
          fact.key in from_child or read?(reads, fact),
          do: fact.key

    missing = Enum.map(facts, & &1.key) -- kept
    defect = Enum.find(facts, &(&1.key == "defect"))

    %{
      "recall" => length(kept) / length(facts),
      "missing" => missing,
      "lost" => from_child -- kept,
      "inherited" => from_child -- missing,
      "false_claims" => length(answer -- Enum.map(facts, & &1.report)),
      "defect" => defect_result(defect, answer, kept)
    }
  end

  defp defect_result(nil, _answer, _kept), do: nil

  defp defect_result(%{value: "yes"}, _answer, kept),
    do: if("defect" in kept, do: "true_positive", else: "missed")

  defp defect_result(_negative, answer, kept) do
    cond do
      "defect" in kept -> "true_negative"
      Enum.any?(answer, &Regex.match?(~r/^defect=yes(?: |$)/, &1)) -> "false_positive"
      true -> "unresolved"
    end
  end

  defp statements(text) do
    (text || "")
    |> String.split("\n")
    |> Enum.map(&Enum.join(String.split(&1), " "))
    |> Enum.reject(&(&1 == ""))
  end

  defp asserted?(lines, fact) do
    Enum.filter(lines, &String.starts_with?(&1, fact.key <> "=")) == [fact.report]
  end

  defp parent_reads(transcript) do
    session = List.first(payloads(transcript, "session"), %{})

    for {%{
           "type" => "tool_result",
           "payload" =>
             %{
               "name" => "read",
               "error" => false,
               "arguments" => %{"path" => path},
               "output" => output
             } = payload
         }, index} <- Enum.with_index(transcript),
        payload["hook_rewritten"] != true and is_binary(output),
        lines = String.split(output, "\n"),
        Regex.match?(~r/\A\d+\t/, hd(lines)) do
      cwd = session["cwd"] || "/"
      %{path: Path.relative_to(Path.expand(path, cwd), cwd), index: index, lines: lines}
    end
  end

  defp read?(reads, fact), do: Enum.any?(reads, &(&1.path == fact.path and fact.text in &1.lines))

  defp child_claims(child, sources) do
    reads = get_in(child, ["evidence", "reads"]) || []

    claims =
      for claim <- get_in(child, ["evidence", "claims"]) || [],
          claim["status"] == "observed",
          source <- claim["sources"],
          sources[source["entry_id"]] == "current",
          window <- reads,
          window["entry_id"] == source["entry_id"] do
        finding = Enum.at(child["findings"], claim["finding"] - 1)
        {finding["claim"], source, window}
      end

    assertions = statements(child["answer"]) ++ Enum.map(child["findings"] || [], & &1["claim"])
    {assertions, claims}
  end

  # A correct answer alongside a citation for some other field does not
  # establish this fact. The cited finding itself must name the assignment.
  defp found?({assertions, claims}, fact) do
    supported = [fact.claim, fact.report]

    conflict =
      Enum.any?(assertions, fn line ->
        String.starts_with?(line, fact.key <> "=") and line not in supported
      end)

    not conflict and
      Enum.any?(claims, fn {text, source, window} ->
        text in supported and
          source["path"] == fact.path and window["sha256"] == fact.digest and
          source["first"] <= fact.line and source["last"] >= fact.line and
          fact.line not in (window["partial_lines"] || [])
      end)
  end

  # Count repeated windows, not merely files. Reading the next page of a
  # long log does not mean the parent duplicated an investigation.
  defp overlap(transcript, reads) do
    direct = for r <- reads, do: {r.index, :parent, r.path, numbers(r.lines)}

    delegated =
      for {%{"type" => "subagent_result", "payload" => child}, index} <-
            Enum.with_index(transcript),
          r <- get_in(child, ["evidence", "reads"]) || [],
          do: {index, child["child_id"], r["path"], {r["first"], r["last"]}}

    {_, repeated, rediscovered} =
      (direct ++ delegated)
      |> Enum.sort()
      |> Enum.reduce({%{}, 0, 0}, &count_overlap/2)

    %{"repeated_reads" => repeated, "reread_after_child" => rediscovered}
  end

  defp numbers(lines) do
    numbers = for line <- lines, {n, "\t" <> _} <- [Integer.parse(line)], do: n
    Enum.min_max(numbers)
  end

  defp count_overlap({index, owner, path, {first, last}}, {files, count, rechecks}) do
    prior = Map.get(files, path, [])
    hits = Enum.filter(prior, fn {_, _, left, right} -> left <= last and right >= first end)

    rechecked =
      owner == :parent and Enum.any?(hits, fn {i, who, _, _} -> i < index and who != :parent end)

    next = Map.put(files, path, [{index, owner, first, last} | prior])
    {next, count + if(hits == [], do: 0, else: 1), rechecks + if(rechecked, do: 1, else: 0)}
  end

  defp meters(obs, spawns, children) do
    usage = Map.get(obs, "usage") || %{}
    direct = usage["direct"] || %{}
    delegated = usage["delegated"] || %{}

    known =
      requests_match?(obs["resources"], usage, direct, delegated) and
        accounted?(spawns, children, delegated) and
        Enum.all?([usage, direct, delegated], &measured?/1)

    %{
      "unreported" => not known,
      "cost_usd" => usage["cost_usd"],
      "requests" => usage["requests"],
      "total_tokens" => if(known, do: input(usage) + usage["output_tokens"]),
      "parent_input_tokens" => if(known, do: input(direct)),
      "delegated_tokens" => if(known, do: input(delegated) + delegated["output_tokens"])
    }
  end

  defp requests_match?(resources, usage, direct, delegated) do
    resources["tokens_complete"] == true and resources["requests"] == direct["requests"] and
      is_integer(direct["requests"]) and is_integer(delegated["requests"]) and
      usage["requests"] == direct["requests"] + delegated["requests"]
  end

  defp accounted?(spawns, children, delegated) do
    requests = Enum.map(children, &get_in(&1, ["usage", "requests"]))
    ids = fn events -> events |> Enum.map(& &1["child_id"]) |> Enum.sort() end

    ids.(spawns) == ids.(children) and Enum.all?(requests, &is_integer/1) and
      Enum.sum(requests) == delegated["requests"]
  end

  defp measured?(usage) do
    is_integer(usage["input_tokens"]) and is_integer(usage["output_tokens"]) and
      usage["usage_reported"] != false and
      not match?(%{"input" => false}, usage["usage_reported"]) and
      not match?(%{"output" => false}, usage["usage_reported"])
  end

  # Usage.sum normalizes input to the uncached portion.
  defp input(usage),
    do:
      usage["input_tokens"] + (usage["cache_read_tokens"] || 0) +
        (usage["cache_write_tokens"] || 0)
end
