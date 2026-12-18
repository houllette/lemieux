defmodule Lemieux.Benchmark.Investigators.Verdict do
  @moduledoc """
  **Experimental.** Not part of the stable public API.
  Compare investigator strategies on matched attempts.

  Each task family contributes one observation to the uncertainty calculation.
  The numerical rollout criteria and statistical evidence are separate. A
  small smoke run or a run missing either side of a pair cannot clear the gate.
  An optional light model is compared with optional same-model delegation.
  """

  alias Lemieux.Benchmark.Investigators.Facts
  alias Lemieux.Contract
  alias Lemieux.Experiment.{Decision, Plan}

  @control "parent-only"
  @light "parent-optional-light"
  @variants ~w(parent-optional parent-forced parent-review parent-optional-light)
  @minimum_families 6

  @doc "Combines distinct attempts from compatible reports, refusing duplicate keys."
  @spec build!(reports :: [map()], facts :: map()) :: map()
  def build!(reports, facts) do
    Enum.each(reports, &validate!(&1, facts))
    rows = Enum.flat_map(reports, & &1["results"])
    model = unique!(rows, &model/1, "parent model")
    budget = unique!(rows, &limits/1, "job budget")
    light = light_model!(rows, model)
    # Use the final report's clock for a repeatable analysis of this sample.
    recorded_at = reports |> Enum.map(& &1["generated_at"]) |> Enum.max(fn -> nil end)
    by_arm = Enum.group_by(rows, & &1["runtime"], &Facts.score(&1, facts))
    arms = Map.new(by_arm, fn {name, scores} -> {name, index!(scores)} end)
    complete = Enum.all?(reports, &complete?/1)

    comparisons =
      for name <- @variants, Map.has_key?(arms, name), into: %{} do
        base = if name == @light, do: "parent-optional", else: @control
        left = Map.get(arms, base, %{})
        right = Map.fetch!(arms, name)
        matched = Map.keys(left) |> Enum.filter(&Map.has_key?(right, &1)) |> Enum.sort()
        pairs = Enum.map(matched, &{Map.fetch!(left, &1), Map.fetch!(right, &1)})
        unmatched = map_size(left) + map_size(right) - 2 * length(pairs)

        context = %{
          base: base,
          name: name,
          model: model,
          light: if(name == @light, do: light),
          recorded_at: recorded_at,
          budget: budget,
          complete?: complete,
          unmatched: unmatched
        }

        {name, compare(pairs, context)}
      end

    %{
      "model" => model,
      "scout_light_model" => light,
      "job_limits" => budget,
      "complete" => complete,
      "comparisons" => comparisons
    }
  end

  defp validate!(report, facts) do
    unless get_in(report, ["manifest", "metadata", "report_format"]) == "source-facts-v1",
      do: raise(ArgumentError, "historical token reports use a different rubric")

    for task <- report["manifest"]["tasks"] do
      if Map.fetch!(facts, task["id"]).prompt != task["prompt"],
        do: raise(ArgumentError, "investigator prompt differs for #{task["id"]}")
    end

    for row <- report["results"] do
      if row["runtime"] not in [@control | @variants] or row["retries"] not in [nil, []],
        do: raise(ArgumentError, "unknown or retried investigator arm")
    end
  end

  defp light_model!(rows, parent) do
    rows
    |> Enum.flat_map(fn row ->
      for %{"type" => "subagent_spawn", "payload" => scout} <-
            get_in(row, ["observation", "transcript"]) || [] do
        checked_route!(row["runtime"], scout, parent)
      end
    end)
    |> unique!(&Function.identity/1, "light model")
  end

  defp checked_route!(
         @light,
         %{"route" => %{"source" => "scout_light_model"}, "model" => model},
         parent
       )
       when is_binary(model) and model != parent, do: model

  defp checked_route!(arm, %{"model" => parent, "route" => %{"source" => "parent"}}, parent)
       when arm != @control, do: nil

  defp checked_route!(_arm, _scout, _parent),
    do: raise(ArgumentError, "unexpected scout model for the assigned strategy")

  defp model(row) do
    Enum.find_value(get_in(row, ["observation", "transcript"]) || [], fn
      %{"type" => "session", "payload" => payload} -> payload["model"]
      _entry -> nil
    end)
  end

  defp limits(row) do
    Enum.find_value(get_in(row, ["observation", "transcript"]) || [], fn
      %{
        "type" => "extension_state",
        "payload" => %{"namespace" => "lemieux.job_budget", "value" => value}
      } ->
        Map.take(value, ~w(max_requests max_cost_usd))

      _entry ->
        nil
    end)
  end

  defp unique!(rows, reader, label) do
    case rows |> Enum.map(reader) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [one] -> one
      [] -> nil
      _mixed -> raise ArgumentError, "cannot combine different #{label} values"
    end
  end

  defp complete?(report) do
    execution = report["execution"]

    execution["aborted"] == false and execution["planned"] == length(report["results"]) and
      Enum.all?(report["results"], &(is_binary(model(&1)) and is_map(limits(&1))))
  end

  defp index!(scores) do
    index = Map.new(scores, &{{&1["id"], &1["attempt"]}, &1})

    if map_size(index) != length(scores),
      do: raise(ArgumentError, "duplicate investigator attempt")

    index
  end

  defp compare(pairs, ctx) do
    {left, right} = Enum.unzip(pairs)
    c = summarize(left)
    v = summarize(right)
    by_family = pairs |> Enum.group_by(fn {row, _} -> row["family"] end) |> Enum.sort()
    clusters = Enum.map(by_family, &cluster/1)
    gate = gate(c, v, clusters, ctx)

    %{
      "control" => ctx.base,
      "matched" => length(pairs),
      "unmatched" => ctx.unmatched,
      "baseline" => c,
      "variant" => v,
      "families" => clusters,
      "per_case" =>
        Enum.map(pairs, fn {before_row, after_row} ->
          %{"control" => before_row, "variant" => after_row}
        end),
      "gate" => gate,
      "decision" => decision(clusters, pairs, ctx, gate)
    }
  end

  defp cluster({family, members}) do
    {left, right} = Enum.unzip(members)

    %{
      "family" => family,
      "attempts" => length(members),
      "control" => count(left, "grounded") / length(left),
      "variant" => count(right, "grounded") / length(right),
      "recall_gain" => mean(right, "recall") - mean(left, "recall")
    }
  end

  defp summarize(rows) do
    times = rows |> Enum.map(& &1["wall_ms"]) |> Enum.filter(&is_number/1) |> Enum.sort()

    %{
      "runs" => length(rows),
      "grounded" => count(rows, "grounded"),
      "children" => sum(rows, "children"),
      "delegated" => count(rows, "delegated"),
      "light_lookups" => sum(rows, "light_lookups"),
      "reviews" => sum(rows, "reviews"),
      "simple" => count(rows, "simple"),
      "simple_delegated" => Enum.count(rows, &(&1["simple"] and &1["delegated"])),
      "lost_runs" => Enum.count(rows, &(&1["lost"] != [])),
      "lost_facts" => Enum.sum_by(rows, &length(&1["lost"])),
      "retained_facts" => Enum.sum_by(rows, &length(&1["inherited"])),
      "false_claims" => sum(rows, "false_claims"),
      "stale" => sum(rows, "stale"),
      "defects" =>
        rows |> Enum.map(& &1["defect"]) |> Enum.reject(&is_nil/1) |> Enum.frequencies(),
      "repeated_reads" => sum(rows, "repeated_reads"),
      "reread_after_child" => sum(rows, "reread_after_child"),
      "unreported" => count(rows, "unreported"),
      "writes" => sum(rows, "writes"),
      "workspace_unchanged" => Enum.all?(rows, & &1["workspace_unchanged"]),
      "errors" => count(rows, "error"),
      "mean_wall_ms" => mean(rows, "wall_ms"),
      "median_wall_ms" => median(times),
      "p95_wall_ms" => percentile(times, 0.95),
      "requests" => sum(rows, "requests"),
      "cost_usd" => sum(rows, "cost_usd"),
      "total_tokens" => sum(rows, "total_tokens"),
      "delegated_tokens" => sum(rows, "delegated_tokens"),
      "parent_input_tokens" => sum(rows, "parent_input_tokens")
    }
  end

  defp sum(rows, key) do
    values = Enum.map(rows, & &1[key])
    if Enum.all?(values, &is_number/1), do: Enum.sum(values)
  end

  defp count(rows, key), do: Enum.count(rows, & &1[key])
  defp mean(rows, key), do: ratio(sum(rows, key), length(rows))
  defp ratio(x, y) when is_number(x) and is_number(y) and y > 0, do: x / y
  defp ratio(_x, _y), do: nil
  defp median([]), do: nil

  defp median(values) do
    n = length(values)
    (Enum.at(values, div(n - 1, 2)) + Enum.at(values, div(n, 2))) / 2
  end

  defp percentile([], _p), do: nil
  defp percentile(times, p), do: Enum.at(times, ceil(length(times) * p) - 1)

  defp gate(c, v, clusters, ctx) do
    gain = if clusters != [], do: mean(clusters, "variant") - mean(clusters, "control")
    recall = mean(clusters, "recall_gain")
    time = ratio(v["mean_wall_ms"], c["mean_wall_ms"])
    tokens = ratio(v["total_tokens"], c["total_tokens"])
    loss = ratio(v["lost_runs"], v["delegated"])
    saved = ratio(v["parent_input_tokens"], c["parent_input_tokens"])

    quality = improved?(gain, recall)
    faster = faster?(time, gain, recall)
    costs = within?(tokens, 3)
    safe = c["workspace_unchanged"] and v["workspace_unchanged"]
    preserved = retained?(loss, v)
    scope = paired?(ctx, clusters)
    measured = measured?(c, v, ctx.budget)
    applied = adopted?(ctx.name, v)

    %{
      "grounded_gain" => gain,
      "recall_gain" => recall,
      "quality_met" => quality,
      "wall_time_ratio" => time,
      "wall_time_met" => faster,
      "token_ratio" => tokens,
      "tokens_met" => costs,
      "parent_input_saved" => if(saved, do: 1 - saved),
      "writes_met" => safe,
      "lost_run_share" => loss,
      "fact_loss_met" => preserved,
      "paired" => scope,
      "measured" => measured,
      "adopted" => applied,
      "met" => Enum.all?([scope, measured, applied, quality or faster, costs, safe, preserved])
    }
  end

  defp within?(ratio, bound), do: is_number(ratio) and ratio <= bound
  defp improved?(nil, _recall), do: false
  defp improved?(gain, recall), do: gain >= 0.15 or recall >= 0.15
  defp faster?(time, gain, recall), do: within?(time, 0.70) and gain >= 0 and recall >= 0

  defp retained?(loss, v),
    do: is_number(loss) and loss < 0.05 and v["retained_facts"] > 0

  defp paired?(ctx, clusters),
    do: ctx.complete? and ctx.unmatched == 0 and length(clusters) >= @minimum_families

  defp measured?(c, v, limits) do
    metered = is_number(limits["max_cost_usd"])

    Enum.all?([c, v], fn stats ->
      stats["unreported"] == 0 and stats["errors"] == 0 and is_number(stats["mean_wall_ms"]) and
        (not metered or is_number(stats["cost_usd"]))
    end)
  end

  defp adopted?(@light, v), do: v["light_lookups"] > 0
  defp adopted?("parent-forced", v), do: v["delegated"] == v["runs"] and v["runs"] > 0
  defp adopted?("parent-review", v), do: v["reviews"] == v["runs"] and v["runs"] > 0
  defp adopted?(_optional, v), do: v["delegated"] > 0

  defp decision([], _, _, _), do: %{"verdict" => "inconclusive", "reason" => "no_pairs"}

  defp decision(clusters, pairs, ctx, gate) do
    ids = Enum.map(pairs, fn {row, _} -> row["id"] end) |> Enum.uniq()

    {:ok, plan} =
      Plan.new(%{
        "id" => "investigators-" <> ctx.name,
        "created_at" => ctx.recorded_at,
        "hypothesis" => "Delegation improves mean family grounded correctness by at least 0.15.",
        "control" => %{"digest" => Contract.digest(%{"arm" => ctx.base, "model" => ctx.model})},
        "variant" => %{
          "digest" =>
            Contract.digest(%{
              "arm" => ctx.name,
              "model" => ctx.model,
              "scout_light_model" => ctx.light
            }),
          "changes" => [ctx.name]
        },
        "metric" => %{
          "kind" => "continuous",
          "minimum_effect" => 0.15,
          "unit" => "family_grounded_rate"
        },
        "sample" => %{
          "development_case_ids" => ["report-effective-timeout"],
          "holdout_case_ids" => ids,
          "clusters" => Enum.map(clusters, & &1["family"])
        },
        "stopping_rule" => %{
          "kind" => "e_process",
          "alpha" => 0.05,
          "minimum_pairs" => @minimum_families,
          "range" => [-1, 1]
        },
        "budget" => budget(ctx.budget, length(pairs) * 2),
        "provenance" => %{"model" => ctx.model, "scout_light_model" => ctx.light}
      })

    {:ok, result} =
      Decision.evaluate(plan, %{
        "holdout" => Enum.map(clusters, &Map.take(&1, ["control", "variant"])),
        "safety_failures" =>
          if(gate["writes_met"], do: [], else: ["unverified or unsafe workspace"])
      })

    %{
      "verdict" => to_string(result.verdict),
      "reason" => to_string(result.reason),
      "holdout" => result.holdout,
      "plan_sha256" => plan.sha256
    }
  end

  defp budget(%{"max_cost_usd" => cost}, n) when is_number(cost),
    do: %{"maximum_cost_usd" => n * cost}

  defp budget(limits, n),
    do: %{
      "usage_mode" => "quota",
      "maximum_requests" => n * ((limits || %{})["max_requests"] || 32)
    }
end
