Code.require_file("../eval/inference/routes.exs", __DIR__)
Code.require_file("../eval/inference/trial.exs", __DIR__)

Code.require_file("../eval/inference/clairic.exs", __DIR__)

defmodule InferenceCampaign do
  @moduledoc false
  alias InferenceTrial.{Fixtures, Routes, Tier}

  @switches [
    dry_run: :boolean,
    model: :string,
    patches: :boolean,
    tier_models: :string,
    scorer: :string,
    port: :integer,
    local_timeout_ms: :integer,
    clairic_model: :string,
    clairic_python: :string,
    clairic_weights: :string,
    arms: :string,
    cases: :string,
    variants: :string,
    order: :integer,
    from_tag: :integer,
    history: :boolean,
    corpus: :boolean,
    catalogs: :boolean,
    holdout: :boolean,
    variable: :boolean,
    ci: :boolean,
    workflow: :boolean,
    output: :string,
    codex_requests: :integer,
    jev_requests: :integer
  ]
  @arms ~w(baseline fixed index deterministic adaptive batched always shadow low high discovery tree wide lexical staged effort evidence stub projection forecast lenient guarded plain_plan plan plan_adaptive plan_always focused focused_plan rules extract narrow cascade verify guided recheck review_gate parallel_plan lexical_join lexical_check tree_join checked_join tree_low tree_high tree_once tree_batch tree_each lexical_ordered ordered_join scored_join hybrid_join wide_plan wide_ordered wide_parts wide_terms wide_fill)a

  @spec run(args :: [String.t()]) :: :ok
  def run(args) do
    {opts, [], []} = OptionParser.parse(args, strict: @switches)
    rows = schedule(opts)
    tiers = Tier.models!(Enum.map(rows, &elem(&1, 1)), opts)
    opts = Keyword.put(opts, :tier_models, tiers)

    if opts[:dry_run] do
      # Resolve fixture names, policy order and restart tags without
      # touching an account, provider, model worker or output file.
      Enum.each(rows, fn {f, arm, tag} ->
        IO.puts(JSON.encode!(%{tag: tag, case: f.name, variant: f.variant, arm: arm}))
      end)
    else
      run_trials(opts, rows)
    end
  end

  defp run_trials(opts, rows) do
    needs_extract =
      Enum.any?(rows, fn {_, arm, _} -> arm in [:extract, :narrow, :cascade, :verify] end)

    configured = is_binary(opts[:clairic_python]) and is_binary(opts[:clairic_weights])

    if needs_extract != configured,
      do: raise("Supply a local Clairic interpreter and weights only for extraction trials")

    InferenceTrial.Clairic.with_worker(opts, fn extract -> execute(opts, rows, extract) end)
  end

  defp execute(opts, rows, extract) do
    {provider, params} =
      if opts[:model] == "probe" and opts[:catalogs], do: {nil, []}, else: Routes.provider(opts)

    scorer = Routes.scorer(opts)
    {:ok, _} = Lemieux.Supervisor.start_link(name: InferenceCampaign.Runtime)

    cfg = %{
      runtime: InferenceCampaign.Runtime,
      extract: extract,
      extract_model: opts[:clairic_model] || "clairic-flash",
      model: opts[:model],
      tier_models: opts[:tier_models],
      label: opts[:scorer],
      scorer: scorer,
      provider: provider,
      params: params
    }

    budgets = {Keyword.get(opts, :codex_requests, 0), Keyword.get(opts, :jev_requests, 0)}

    File.open!(Keyword.fetch!(opts, :output), [:write, :exclusive], fn file ->
      Enum.reduce(rows, budgets, fn {f, arm, tag}, {codex, jev} ->
        hosted = String.starts_with?(opts[:model], "openai_codex:")

        scored =
          opts[:scorer] == "jev" and
            arm not in [
              :fixed,
              :index,
              :lexical,
              :lexical_join,
              :lexical_ordered,
              :stub,
              :baseline,
              :deterministic,
              :low,
              :high,
              :plan,
              :guided,
              :recheck,
              :plain_plan,
              :cascade,
              :narrow,
              :extract,
              :rules
            ]

        if hosted and codex < if(f.name == "reuse", do: 15, else: f[:cap] || 5),
          do: raise("Codex request allowance exhausted")

        if scored and jev < 14, do: raise("Jev request allowance exhausted")
        row = InferenceTrial.run(f, arm, Map.put(cfg, :tag, tag))
        IO.puts(file, JSON.encode!(row))

        IO.puts(
          "#{tag} #{f.name} #{arm} #{row["status"]} pass=#{row["pass"]} ms=#{row["ms"]} requests=#{row["requests"]} decisions=#{length(row["decisions"])}"
        )

        if scored and is_nil(row["decision_usage"]["cost_usd"]),
          do: raise("Unknown hosted decision cost")

        if hosted and not row["complete"] do
          raise "Incomplete subscription usage at #{tag} (#{row["failure"] || "unknown"}, HTTP #{row["http_status"] || "unknown"})"
        end

        if row["kind"] != "selection" and row["requests"] == 0 and row["direct"] != 1,
          do: raise("No generation request was recorded")

        {if(hosted,
           do: codex - row["requests"] - (get_in(row, ["history", "warmup_requests"]) || 0),
           else: codex
         ), if(scored, do: jev - length(row["decisions"]), else: jev)}
      end)
    end)

    :ok
  end

  defp schedule(opts) do
    arms =
      String.split(Keyword.fetch!(opts, :arms), ",")
      |> Enum.map(fn name ->
        Enum.find(@arms ++ Tier.arms(), &(Atom.to_string(&1) == name)) || raise("Unknown arm")
      end)

    variants =
      String.split(Keyword.fetch!(opts, :variants), ",") |> Enum.map(&String.to_integer/1)

    true = Enum.all?(variants, &(&1 in 0..4 or (&1 in [5, 6] and opts[:workflow] == true)))
    cases = if opts[:cases], do: String.split(opts[:cases], ",")

    true =
      Enum.count(
        [
          opts[:history],
          opts[:patches],
          opts[:holdout],
          opts[:corpus],
          opts[:catalogs],
          opts[:variable],
          opts[:workflow],
          opts[:ci]
        ],
        & &1
      ) <= 1

    source =
      if opts[:history] do
        true =
          Enum.all?(arms, &(&1 in [:baseline, :stub, :projection, :forecast, :lenient, :guarded]))

        InferenceTrial.History
      else
        false = Enum.any?(arms, &(&1 in [:stub, :projection, :forecast, :lenient, :guarded]))

        cond do
          opts[:patches] -> InferenceTrial.Patches
          opts[:workflow] -> InferenceTrial.Workflow
          opts[:ci] -> InferenceTrial.CI
          opts[:variable] -> InferenceTrial.Variable
          opts[:holdout] -> InferenceTrial.Holdout
          opts[:corpus] -> InferenceTrial.Corpus
          opts[:catalogs] -> InferenceTrial.Catalogs
          true -> Fixtures
        end
      end

    order = Keyword.get(opts, :order, 0)

    workflows = [:tree_low, :tree_high, :tree_once, :tree_batch, :tree_each]

    if Enum.any?(arms, &(&1 in workflows or InferenceTrial.Directory.planned?(&1))) and
         source != InferenceTrial.Workflow,
       do: raise("Directory plans and tree effort controls require --workflow")

    if Enum.any?(arms, &(&1 in [:guided, :recheck, :review_gate])) and
         source not in [InferenceTrial.Holdout, InferenceTrial.Variable],
       do: raise("Draft checks require a holdout or variable log task")

    schedule =
      for v <- variants,
          {f, i} <- Enum.with_index(source.cases(v)),
          is_nil(cases) or f.name in cases,
          selected =
            Enum.reject(
              arms,
              &((&1 in [:fixed, :index, :discovery, :tree, :wide, :lexical, :staged] and
                   f.catalog == []) or
                  (&1 == :focused_plan and f.kind not in ["logs", "workflow"]) or
                  (&1 in [
                     :evidence,
                     :plain_plan,
                     :plan,
                     :guided,
                     :recheck,
                     :review_gate,
                     :plan_adaptive,
                     :plan_always,
                     :rules,
                     :narrow,
                     :extract,
                     :cascade,
                     :verify
                   ] and
                     f.kind != "logs"))
            ),
          selected != [],
          index <- 0..(length(selected) - 1) do
        arm = Enum.at(selected, Integer.mod(index + i + v + order, length(selected)))
        {f, arm, 10_000 + 1_000 * order + 200 * v + 10 * i + index}
      end

    tags = Enum.map(schedule, &elem(&1, 2))

    if length(tags) != length(Enum.uniq(tags)),
      do: raise("Overlapping trial tags, split this run")

    if cases &&
         Enum.any?(cases, fn name -> not Enum.any?(schedule, &(elem(&1, 0).name == name)) end),
       do: raise("No matching trials for one or more case names")

    start = Keyword.get(opts, :from_tag, 0)
    schedule = Enum.drop_while(schedule, fn {_, _, tag} -> tag < start end)
    if schedule == [], do: raise("No cases selected")
    schedule
  end
end

InferenceCampaign.run(System.argv())
