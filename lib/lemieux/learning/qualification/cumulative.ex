defmodule Lemieux.Learning.Qualification.Cumulative do
  @moduledoc """
  **Experimental.** Not part of the stable public API.

  A six-arm design for the extra value of learning after a common seed.

  Keep each stream's seed and updates private to that stream. Start each
  repetition from the same seed. Only learning tasks can supply new lessons.
  Once confirmation begins, a result cannot influence a later selection.
  Updating and retrieval can see prior lessons. Frozen sees just the seed.
  Disabled, retry and the matched improver without experience see neither.

  The host commits exposure before disclosure and supplies evidence of
  delivery and action from its own request and tool records. The checks here
  bind those attestations to registered settings, cases and earlier lessons.
  They cannot independently authenticate a host or establish causation.
  """
  alias Lemieux.Contract
  alias Lemieux.Learning.Qualification.Paired

  @controls ~w(disabled retrieval retry frozen no_experience)
  @seeded ~w(retrieval frozen updating)
  @policy %{
    "id" => "cumulative_quality_efficiency/v1",
    "controls" => @controls,
    "seeded_arms" => @seeded,
    "minimum_request_saving" => 0.2,
    "minimum_paired_success_fraction" => 0.8,
    "maximum_quality_regression" => 0.1,
    "primary_tests" => 2 * length(@controls)
  }

  @doc "Returns the policy for accumulating evidence across tasks."
  @spec policy() :: map()
  def policy, do: @policy

  @doc "A conservative probability bound for all five quality contrasts under the registered assumptions."
  @spec power(plan :: map()) :: map()
  def power(plan) do
    n = plan["tasks"] |> Enum.map(& &1["cluster"]) |> Enum.uniq() |> length()
    alpha = plan["alpha"] / @policy["primary_tests"]
    result = Paired.power(n, plan["analysis"], alpha)

    result
    |> Map.drop(["both_primary_lower_bound"])
    |> Map.put("method", "exact_multinomial_union_bound_five_quality_tests")
    |> Map.put("all_five_lower_bound", max(0.0, 5 * result["per_comparison"] - 4))
    |> Map.put("alpha_per_test", alpha)
  end

  @doc "Checks whether the registration specifies a cumulative study."
  @spec registered?(attrs :: map()) :: boolean()
  def registered?(attrs) do
    runtime = attrs["runtime"]
    tasks = attrs["tasks"]
    groups = Enum.group_by(tasks, & &1["cluster"])
    targets = tasks |> Enum.filter(&(&1["phase"] == "confirmation")) |> Enum.map(& &1["id"])

    Contract.verify_digest(runtime, "sha256") == :ok and
      match?(%{"endpoints" => @policy}, runtime["research_protocol"]) and
      digest?(runtime["research_protocol"]["registration_sha256"]) and
      configuration?(runtime["configuration"], attrs) and
      runtime["eligible_task_ids"] != [] and
      subset?(runtime["eligible_task_ids"], targets) and
      Enum.all?(groups, fn {_id, rows} -> hd(rows)["phase"] == "learning" end) and
      seeds?(attrs, runtime["seeds"], groups) and thresholds?(attrs)
  end

  defp thresholds?(%{"analysis" => analysis} = attrs) do
    attrs["alpha"] <= 0.05 and analysis["minimum_effect"] >= 0.1 and
      analysis["maximum_regression_rate"] <= 0.1 and analysis["desired_power"] >= 0.8 and
      cost_limit?(attrs) and sufficient?(attrs)
  end

  defp cost_limit?(attrs) do
    case attrs["runtime"]["research_protocol"]["maximum_cost_ratio"] do
      nil -> attrs["claim"] == "development_qualification"
      ratio -> is_number(ratio) and ratio > 0
    end
  end

  # A development run may have no price. Confirmation needs an explicit
  # ceiling and actual charges, including an explicit zero for local inference.
  defp sufficient?(%{"claim" => "development_qualification"}), do: true

  defp sufficient?(attrs) do
    is_number(attrs["allowance"]["cost_usd"]) and
      power(attrs)["all_five_lower_bound"] >= attrs["analysis"]["desired_power"]
  end

  @doc """
  Checks a development sample after the runner has verified every row.

  Require the same host and actual inference route. The host commits the
  build, isolation and selection policy in the runtime digest. This cannot
  authenticate that commitment or detect a case disguised by rewriting it.
  """
  @spec matching_transfer?(attrs :: map(), pilot :: map(), rows :: [map()]) :: boolean()
  def matching_transfer?(attrs, pilot, rows) do
    prior = pilot["runtime"]["research_protocol"]

    inference?(attrs["runtime"]["configuration"]) and execution(attrs) === execution(pilot) and
      not Map.has_key?(prior, "mechanism") and
      prior["registration_sha256"] != attrs["runtime"]["research_protocol"]["registration_sha256"] and
      MapSet.disjoint?(exposures(attrs), exposures(pilot)) and
      MapSet.disjoint?(lessons(attrs, []), lessons(pilot, rows)) and
      Enum.all?(rows, &bound_to_pilot?(&1, pilot)) and
      summaries(pilot, rows)["updating"]["updated_guidance_used"] > 0
  end

  defp inference?(config) do
    config["inference"] in ~w(local hosted) and digest?(config["runtime_sha256"]) and
      digest?(config["route_sha256"])
  end

  # Development permits older observers to omit these bindings. A pilot
  # used to justify another run must supply both on every arm, even a nil
  # inventory for a control that sees no seed.
  defp bound_to_pilot?(row, pilot) do
    row["plan_sha256"] == pilot["sha256"] and Map.has_key?(row, "initial_library_sha256")
  end

  defp execution(plan) do
    runtime =
      plan["runtime"]
      |> Map.drop(~w(sha256 seeds eligible_task_ids))
      |> Map.update!("research_protocol", &Map.drop(&1, ~w(registration_sha256 mechanism)))

    {plan["model"], plan["effort"], plan["allowance"], runtime}
  end

  defp exposures(plan) do
    seeds = plan["runtime"]["seeds"]
    sources = Map.values(seeds) ++ plan["tasks"]

    MapSet.new(
      Enum.map(Map.keys(seeds), &{:cluster, &1}) ++
        Enum.map(Map.values(seeds), &{:library, &1["library_sha256"]}) ++
        Enum.flat_map(sources, &[{:case, &1["id"]}, {:source, &1["source_sha256"]}])
    )
  end

  @doc "Identities unavailable for a new episode, kept separate from the executor's inputs."
  @spec history(plan :: map()) :: %{evidence: MapSet.t(), lessons: MapSet.t()}
  def history(%{"claim" => "independent_confirmation"} = plan) do
    %{"plan" => pilot, "rows" => rows} = plan["runtime"]["research_protocol"]["mechanism"]

    %{
      evidence: MapSet.new(rows, & &1["evidence_sha256"]),
      lessons: MapSet.union(lessons(plan, []), lessons(pilot, rows))
    }
  end

  def history(plan), do: %{evidence: MapSet.new(), lessons: lessons(plan, [])}

  defp lessons(plan, rows) do
    initial = seed_lessons(Map.values(plan["runtime"]["seeds"]))
    MapSet.new(initial ++ Enum.flat_map(rows, & &1["created_lesson_ids"]))
  end

  defp seed_lessons(seeds), do: Enum.flat_map(seeds, & &1["lesson_ids"])

  defp configuration?(settings, attrs) when is_map(settings) do
    settings["model"] == attrs["model"] and settings["effort"] == attrs["effort"] and
      settings["host"] in ~w(headless interactive) and
      Enum.all?(~w(agent_memory system_one cache compaction), &text?(settings[&1])) and
      Enum.all?(~w(tools_sha256 verifier_sha256), &digest?(settings[&1]))
  end

  defp configuration?(_, _), do: false

  defp seeds?(attrs, seeds, groups) when is_map(seeds) do
    Enum.all?(Map.values(seeds), &is_map/1) and matching_seeds?(attrs, seeds, groups)
  end

  defp seeds?(_, _, _), do: false

  defp matching_seeds?(attrs, seeds, groups) do
    all = Map.values(seeds)
    sources = Enum.map(all ++ attrs["tasks"], & &1["source_sha256"])
    inventory = Map.new(seeds, fn {cluster, seed} -> {cluster, seed["library_sha256"]} end)

    Enum.sort(Map.keys(seeds)) == Enum.sort(Map.keys(groups)) and
      Enum.sort(Enum.map(all, & &1["id"])) == Enum.sort(attrs["seed_case_ids"]) and
      Contract.digest(inventory) == attrs["initial_library_sha256"] and
      unique?(sources) and unique?(Map.values(inventory)) and
      Enum.all?(all, &seed?(&1, attrs["allowance"])) and unique?(seed_lessons(all))
  end

  defp seed?(seed, cap) do
    digest?(seed["library_sha256"]) and digest?(seed["source_sha256"]) and
      lessons?(seed["lesson_ids"]) and
      within?(seed["requests"], cap["requests"]) and within?(seed["tokens"], cap["tokens"]) and
      within?(seed["latency_ms"], cap["time_ms"]) and price?(seed["cost_usd"], cap["cost_usd"])
  end

  defp lessons?([_ | _] = ids), do: unique?(ids) and Enum.all?(ids, &text?/1)
  defp lessons?(_), do: false

  defp within?(value, cap), do: is_integer(value) and value > 0 and value <= cap
  defp price?(nil, nil), do: true
  defp price?(value, cap), do: is_number(value) and value >= 0 and (is_nil(cap) or value <= cap)

  @doc "Adds eligible prior observations to this task's study context."
  @spec context(plan :: map(), context :: map(), prior :: [map()]) :: map()
  def context(plan, context, prior) do
    seed = plan["runtime"]["seeds"][context["stream_id"]]
    arm = context["arm"]
    seeded = arm in @seeded
    prior = if arm in ~w(retrieval updating), do: prior, else: []
    cases = if seeded, do: [seed["id"]], else: []
    sources = if seeded, do: Map.new(seed["lesson_ids"], &{&1, seed["id"]}), else: %{}
    lessons = for row <- prior, id <- row["created_lesson_ids"], do: {id, row["task_id"]}

    Map.merge(context, %{
      "claim" => plan["claim"],
      "configuration_sha256" => Contract.digest(plan["runtime"]["configuration"]),
      "initial_library_sha256" => if(seeded, do: seed["library_sha256"]),
      "available_case_ids" => cases ++ Enum.map(prior, & &1["task_id"]),
      "lesson_sources" => Map.merge(sources, Map.new(lessons)),
      "prior_lesson_ids" => Enum.map(lessons, &elem(&1, 0))
    })
  end

  @doc "Checks an observation against the expected cumulative context."
  @spec valid_row?(row :: map(), context :: map()) :: boolean()
  def valid_row?(row, context) do
    bound?(row, context) and row["configuration_sha256"] == context["configuration_sha256"] and
      usage?(row) and
      updates?(row, context) and disclosure?(row, context) and
      subset?(row["used_lesson_ids"], row["delivered_lesson_ids"]) and
      (row["used_lesson_ids"] == [] or digest?(row["action_sha256"]))
  end

  # A development observer may only have recorded the configuration.
  # Confirmation must name the plan and exact seed at the point of use.
  # Reinterpreting development rows under another plan must never qualify it.
  defp bound?(row, context) do
    required = context["claim"] == "independent_confirmation"

    Enum.all?(~w(plan_sha256 initial_library_sha256), fn key ->
      case Map.fetch(row, key) do
        {:ok, value} -> value == context[key]
        :error -> not required
      end
    end)
  end

  defp usage?(%{"qualification_complete" => false}), do: true
  defp usage?(row), do: row["requests"] > 0 and row["latency_ms"] > 0 and row["tokens"] != 0

  defp updates?(row, context) do
    created = row["created_lesson_ids"]
    allowed = context["arm"] in ~w(updating retrieval) and context["task"]["phase"] == "learning"

    (allowed or created == []) and
      Enum.all?(created, &(not Map.has_key?(context["lesson_sources"], &1))) and
      subset?(row["verified_lesson_ids"], created) and
      (context["arm"] == "updating" or row["verified_lesson_ids"] == [])
  end

  defp disclosure?(row, context) do
    delivered = row["delivered_lesson_ids"]
    sources = context["lesson_sources"]

    is_list(delivered) and unique?(delivered) and
      (delivered == [] or digest?(row["delivery_sha256"])) and
      Enum.all?(delivered, &(sources[&1] in row["exposed_case_ids"]))
  end

  @doc "All-task and preregistered eligible counts, with one acquisition charge per seeded stream."
  @spec summaries(plan :: map(), rows :: [map()]) :: map()
  def summaries(plan, rows) do
    groups = Map.new(plan["tasks"], &{&1["id"], &1["cluster"]})
    targets = MapSet.new(Enum.filter(plan["tasks"], &(&1["phase"] == "confirmation")), & &1["id"])
    eligible = MapSet.new(plan["runtime"]["eligible_task_ids"])
    verified = verified_lessons(groups, rows)
    seeds = plan["runtime"]["seeds"]

    Map.new(Enum.group_by(rows, & &1["arm"]), fn {arm, episodes} ->
      acquisition = if arm in @seeded, do: seeds, else: %{}
      billed = episodes ++ Map.values(acquisition)
      later = Enum.filter(episodes, &MapSet.member?(targets, &1["task_id"]))
      selected = Enum.filter(later, &MapSet.member?(eligible, &1["task_id"]))

      {arm,
       %{
         "all" => counts(episodes),
         "confirmation" => counts(later),
         "eligible" => counts(selected),
         "with_delivery" => Enum.count(episodes, &(&1["delivered_lesson_ids"] != [])),
         "with_action" => Enum.count(episodes, &(&1["used_lesson_ids"] != [])),
         "updated_guidance_used" => Enum.count(selected, &updated?(&1, verified, groups)),
         "requests_including_acquisition" => sum(billed, "requests"),
         "tokens_including_acquisition" => sum(billed, "tokens"),
         "cost_usd_including_acquisition" => sum(billed, "cost_usd"),
         "p95_stream_latency_ms" => latency(episodes, acquisition, groups)
       }}
    end)
  end

  defp verified_lessons(groups, rows) do
    for row <- rows,
        id <- row["verified_lesson_ids"],
        into: MapSet.new(),
        do: {groups[row["task_id"]], row["repetition"], row["arm"], id}
  end

  @doc "Paired stream outcomes for interpretation only, outside the primary decision."
  @spec descriptive_pairs(plan :: map(), rows :: [map()]) :: map()
  def descriptive_pairs(plan, rows) do
    groups = Map.new(plan["tasks"], &{&1["id"], &1["cluster"]})
    eligible = MapSet.new(plan["runtime"]["eligible_task_ids"])
    selected = Enum.filter(rows, &MapSet.member?(eligible, &1["task_id"]))
    alpha = plan["alpha"] / @policy["primary_tests"]

    %{
      "all" => pairs(rows, groups, alpha),
      "eligible" => pairs(selected, groups, alpha)
    }
  end

  # Filter before grouping. A stream without an eligible target must
  # contribute no pair, including a vacuous success for both arms.
  defp pairs(rows, groups, alpha) do
    streams =
      rows
      |> Enum.group_by(&groups[&1["task_id"]])
      |> Enum.map(fn {_group, episodes} ->
        Map.new(Enum.group_by(episodes, & &1["arm"]), fn {arm, tasks} ->
          {arm, Enum.all?(tasks, & &1["passed"])}
        end)
      end)

    Map.new(@controls, fn arm ->
      outcomes = Enum.map(streams, &{&1[arm], &1["updating"]})
      {arm, Paired.compare(outcomes, alpha) |> Map.drop(~w(p_value method))}
    end)
  end

  defp updated?(row, verified, groups) do
    row["passed"] and Map.get(row, "qualification_complete", true) and
      Enum.any?(row["used_lesson_ids"], fn id ->
        MapSet.member?(verified, {groups[row["task_id"]], row["repetition"], row["arm"], id})
      end)
  end

  defp counts(rows),
    do: %{"attempts" => length(rows), "passed" => Enum.count(rows, & &1["passed"])}

  defp sum(rows, key) do
    values = Enum.map(rows, & &1[key])
    if Enum.all?(values, &is_number/1), do: Enum.sum(values)
  end

  defp latency(episodes, acquisition, groups) do
    values =
      episodes
      |> Enum.group_by(&groups[&1["task_id"]])
      |> Enum.map(fn {id, rows} ->
        sum(rows, "latency_ms") + (get_in(acquisition, [id, "latency_ms"]) || 0)
      end)
      |> Enum.sort()

    Enum.at(values, ceil(length(values) * 0.95) - 1)
  end

  defp subset?(ids, all), do: is_list(ids) and unique?(ids) and Enum.all?(ids, &(&1 in all))
  defp unique?(values), do: length(values) == MapSet.size(MapSet.new(values))
  defp text?(id), do: is_binary(id) and String.trim(id) != ""
  defp digest?(value), do: is_binary(value) and Regex.match?(~r/\A[a-f0-9]{64}\z/, value)
end
