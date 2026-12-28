defmodule Lemieux.Benchmark.InvestigatorsTest do
  use ExUnit.Case, async: true

  alias Lemieux.Benchmark
  alias Lemieux.Benchmark.Grader.Command
  alias Lemieux.Benchmark.Investigators
  alias Lemieux.Benchmark.Investigators.{Facts, Verdict}
  alias Lemieux.Benchmark.Manifest
  alias Lemieux.Benchmark.Runtime
  alias Lemieux.Providers.Scripted
  alias Lemieux.Tool
  alias Lemieux.Tool.FileState

  @moduletag :tmp_dir
  @corpus Path.expand("../../../eval/corpus/investigators-v1", __DIR__)
  @path "config/env/production.local.yaml"
  @second "config/env/production.yaml"
  @answer "log_level=warn @#{@path}\nallow_env_override=false @#{@second}"
  @usage %{"input_tokens" => 30, "output_tokens" => 4, "cost_usd" => 0.001}

  setup %{tmp_dir: dir} do
    runtime = LemieuxTest.SessionFixtures.new_runtime()
    {:ok, manifest} = Manifest.read(Path.join(@corpus, "manifest.json"))

    options = [
      model: "test:parent",
      sessions_dir: Path.join(dir, "sessions"),
      supervisor: runtime,
      metered?: false
    ]

    %{base: options, manifest: %{manifest | tasks: [hd(manifest.tasks)]}}
  end

  defp answer(text), do: Scripted.complete(text, usage: @usage)
  defp read(path), do: Scripted.tool_call(path, "read", %{"path" => path}, usage: @usage)

  defp brief(kind) do
    %{
      "definition_id" => "repository-scout",
      "objective" => "Find log_level",
      "kind" => kind,
      "references" => [%{"path" => @path}],
      "stop_when" => "Cite the log level"
    }
  end

  defp assign(tasks),
    do: Scripted.tool_call("assign", "subagents", %{"tasks" => tasks}, usage: @usage)

  defp scout do
    answer(
      JSON.encode!(%{
        "answer" => "log_level=warn @#{@path}",
        "findings" => [
          %{
            "claim" => "log_level=warn",
            "confidence" => "high",
            "evidence" => [%{"ref" => @path, "locator" => "L2"}]
          }
        ]
      })
    )
  end

  defp script("parent-only"), do: [read(@path), read(@second), answer(@answer)]
  defp script("parent-optional"), do: script("parent-only")

  defp script("parent-review"),
    do: [read(@second), assign([brief("review")]), read(@path), scout(), answer(@answer)]

  defp script(_other),
    do: [assign([brief("lookup")]), read(@path), scout(), read(@second), answer(@answer)]

  defp agents(ctx, opts) do
    provider = Scripted.new([], estimated_cost_usd: 0.001)
    Investigators.agents([provider: provider] ++ opts ++ ctx.base)
  end

  test "the four strategies differ only in delegation and have the same whole-job budget", ctx do
    sessions =
      Map.new(agents(ctx, metered?: true), fn {name, Lemieux.Agent.Session, make} ->
        opts = make.()
        assert opts[:model] == "test:parent"
        assert opts[:timeout_ms] == 300_000
        {name, opts[:session_options]}
      end)

    assert Enum.sort(Map.keys(sessions)) ==
             ~w(parent-forced parent-only parent-optional parent-review)

    for {name, session} <- sessions do
      expected =
        if name == "parent-only", do: ~w(read grep glob), else: ~w(read grep glob subagents)

      assert Enum.map(session[:tools], &Tool.name/1) == expected
      assert session[:job_limits] == [max_requests: 32, max_cost_usd: 0.30]
      assert session[:max_turns] == 32
      assert session[:params] == [max_tokens: 4096, temperature: 0.2]
    end
  end

  defp run(ctx, opts) do
    runtimes =
      for {name, module, make} <- agents(ctx, opts) do
        provider = Scripted.new(script(name), estimated_cost_usd: 0.001)
        opts = Keyword.put(make.(), :provider, provider)
        Runtime.new(name, Runtime.Agent, agent: module, agent_options: opts)
      end

    assert {:ok, report} =
             Benchmark.run(ctx.manifest, runtimes,
               workspace_root: Path.join(ctx.tmp_dir, "workspaces")
             )

    report
  end

  test "real sessions can skip, ask one independent reviewer or use a separate light treatment",
       ctx do
    report = run(ctx, scout_light_model: "test:small")
    rows = Map.new(report["results"], &{&1["runtime"], &1})
    assert map_size(rows) == 5

    for {name, row} <- rows do
      assert row["passed"],
             inspect({name, row["error"], row["grader"], get_in(row, ["observation", "answer"])})

      transcript = row["observation"]["transcript"]
      spawns = for %{"type" => "subagent_spawn", "payload" => payload} <- transcript, do: payload

      case name do
        "parent-optional-light" ->
          assert [%{"model" => "test:small"}] = spawns

        "parent-forced" ->
          assert [%{"model" => "test:parent"}] = spawns

        "parent-review" ->
          assert [%{"route" => %{"kind" => "review"}, "model" => "test:parent"}] = spawns

        _independent ->
          assert spawns == []
      end

      assert row["observation"]["usage"]["requests"] == length(script(name))
    end
  end

  test "a reported fact needs a matching observed source, including independent child evidence",
       ctx do
    report = run(ctx, scout_light_model: "test:small")
    facts = Facts.load!(@corpus)
    [control, _optional, forced, _review, _light] = report["results"]
    qualified = Facts.score(forced, facts)
    assert qualified["grounded"]
    assert qualified["inherited"] == ["log_level"]
    assert qualified["missing"] == []
    assert qualified["total_tokens"] == 170
    assert qualified["parent_input_tokens"] == 90
    assert qualified["unreported"] == false
    assert Facts.score(control, facts)["grounded"]

    forged = revise(control, "tool_result", &Map.put(&1, "output", "2\\twrong"))
    refute Facts.score(forged, facts)["grounded"]

    # A well-formed numbered line from the right path must also match the fact.
    wrong =
      revise(control, "tool_result", fn
        %{"arguments" => %{"path" => @path}} = payload -> Map.put(payload, "output", "2\twrong")
        payload -> payload
      end)

    assert %{"grounded" => false, "missing" => ["log_level"]} = Facts.score(wrong, facts)

    stale =
      revise(forced, "subagent_group_result", fn payload ->
        put_in(payload, ["review", "sources", Access.at(0), "status"], "stale")
      end)

    scored = Facts.score(stale, facts)
    refute scored["grounded"]
    assert scored["stale"] == 1
    assert scored["missing"] == ["log_level"]

    contradicted =
      revise(forced, "subagent_result", fn payload ->
        Map.put(payload, "answer", "log_level=debug @#{@path}")
      end)

    refute Facts.score(contradicted, facts)["grounded"]

    unrelated =
      revise(forced, "subagent_result", fn payload ->
        put_in(payload, ["findings", Access.at(0), "claim"], "another_field=value")
      end)

    refute Facts.score(unrelated, facts)["grounded"]

    cached = put_in(forced, ["observation", "usage", "cache_read_tokens"], 500)
    assert Facts.score(cached, facts)["total_tokens"] == 670
    incomplete = put_in(forced, ["observation", "usage", "usage_reported"], %{"input" => false})
    assert Facts.score(incomplete, facts)["unreported"]
    assert is_nil(Facts.score(incomplete, facts)["total_tokens"])
  end

  test "split facts lost at synthesis count even when no single child could pass the case", ctx do
    report = run(ctx, [])
    facts = Facts.load!(@corpus)
    [control, _optional, forced, _review] = report["results"]
    transcript = forced["observation"]["transcript"]
    [%{"payload" => child}] = Enum.filter(transcript, &(&1["type"] == "subagent_result"))

    parent_reads =
      Enum.filter(control["observation"]["transcript"], &(&1["type"] == "tool_result"))

    twin =
      child
      |> Map.put("child_id", "other")
      |> Map.put("answer", "allow_env_override=false @#{@second}")

    twin = put_in(twin, ["findings", Access.at(0), "claim"], "allow_env_override=false")

    twin =
      put_in(twin, ["evidence", "claims", Access.at(0), "sources"], [
        %{
          "status" => "observed",
          "path" => @second,
          "first" => 3,
          "last" => 3,
          "entry_id" => "source"
        }
      ])

    twin =
      put_in(twin, ["evidence", "reads"], [
        %{
          "path" => @second,
          "first" => 1,
          "last" => 5,
          "partial_lines" => [],
          "entry_id" => "source",
          "sha256" =>
            FileState.fingerprint(
              File.read!(Path.join([@corpus, "repos", forced["task_id"], @second]))
            )
        }
      ])

    extra = [
      %{"type" => "subagent_result", "payload" => twin},
      %{
        "type" => "subagent_group_result",
        "payload" => %{
          "review" => %{"sources" => [%{"entry_id" => "source", "status" => "current"}]}
        }
      }
    ]

    dropped =
      forced
      |> put_in(["observation", "transcript"], transcript ++ extra ++ parent_reads)
      |> put_in(["observation", "answer"], "log_level=warn @#{@path}")
      |> Map.put("passed", false)

    scored = Facts.score(dropped, facts)
    assert scored["lost"] == ["allow_env_override"]
    assert scored["inherited"] == ["log_level"]
    assert is_integer(scored["repeated_reads"]) and scored["repeated_reads"] >= 2
    assert is_integer(scored["reread_after_child"]) and scored["reread_after_child"] >= 1
    assert scored["recall"] == 0.5
  end

  test "verdict pairs within model, compares lighter only with optional, and declines incomplete runs",
       ctx do
    report = run(ctx, scout_light_model: "test:small")
    facts = Facts.load!(@corpus)
    verdict = Verdict.build!([report], facts)
    assert map_size(verdict["comparisons"]) == 4
    assert verdict["scout_light_model"] == "test:small"
    assert verdict == Verdict.build!([report], facts)
    comp = verdict["comparisons"]["parent-optional-light"]
    assert comp["control"] == "parent-optional"
    assert comp["matched"] == 1
    assert comp["decision"]["verdict"] == "inconclusive"
    assert comp["variant"]["grounded"] == 1
    assert comp["variant"]["children"] == 1
    assert comp["gate"]["fact_loss_met"]
    refute comp["gate"]["met"]
    partial = update_in(report["results"], &tl/1)
    missing = Verdict.build!([partial], facts)["comparisons"]["parent-review"]
    assert missing["matched"] == 0
    refute missing["gate"]["met"]
    assert_raise ArgumentError, ~r/duplicate/, fn -> Verdict.build!([report, report], facts) end

    other =
      update_in(report["results"], fn [first | rest] ->
        [
          update_in(first["observation"]["transcript"], fn [session | entries] ->
            [put_in(session, ["payload", "model"], "test:different") | entries]
          end)
          | rest
        ]
      end)

    assert_raise ArgumentError, ~r/model/, fn -> Verdict.build!([other], facts) end
  end

  defp revise(row, type, update) do
    update_in(row["observation"]["transcript"], fn entries ->
      Enum.map(entries, fn
        %{"type" => ^type} = entry -> Map.update!(entry, "payload", update)
        entry -> entry
      end)
    end)
  end

  test "different light models cannot be pooled or passed off as same-model work", ctx do
    assert_raise ArgumentError, ~r/different/, fn ->
      agents(ctx, scout_light_model: "test:parent")
    end

    report = run(ctx, scout_light_model: "test:small")
    facts = Facts.load!(@corpus)

    other =
      update_in(report["results"], fn rows ->
        for row <- rows do
          row = Map.put(row, "attempt", 2)

          if row["runtime"] == "parent-optional-light",
            do: revise(row, "subagent_spawn", &Map.put(&1, "model", "test:other")),
            else: row
        end
      end)

    assert_raise ArgumentError, ~r/light model/, fn -> Verdict.build!([report, other], facts) end

    altered =
      update_in(report["results"], fn rows ->
        for row <- rows do
          if row["runtime"] == "parent-review",
            do: revise(row, "subagent_spawn", &Map.put(&1, "model", "test:other")),
            else: row
        end
      end)

    assert_raise ArgumentError, ~r/scout model/, fn -> Verdict.build!([altered], facts) end
  end

  # Five questions from one family are correlated. Use artificial family
  # labels here solely to exercise the numerical boundary, never as evidence.
  defp comparison_rows(ctx, families \\ 6) do
    report = run(ctx, metered?: true)
    [control, _, forced, _] = report["results"]
    [task] = report["manifest"]["tasks"]
    rubric = Map.fetch!(Facts.load!(@corpus), task["id"])
    ids = Enum.map(1..families, &"family-#{&1}")
    facts = Map.new(ids, &{&1, %{rubric | family: &1}})
    tasks = Enum.map(ids, &Map.put(task, "id", &1))

    rows =
      for id <- ids,
          {row, time} <- [{control, 100}, {forced, 70}],
          do: Map.merge(row, %{"task_id" => id, "wall_time_ms" => time})

    report =
      report
      |> Map.put("results", rows)
      |> put_in(["manifest", "tasks"], tasks)
      |> put_in(["execution", "planned"], length(rows))
      |> put_in(["execution", "scheduled"], length(rows))

    {report, facts}
  end

  test "30 percent faster at equal quality clears only the numerical gate with complete evidence",
       ctx do
    {report, facts} = comparison_rows(ctx)
    compare = fn r -> Verdict.build!([r], facts)["comparisons"]["parent-forced"] end
    comparison = compare.(report)
    assert comparison["gate"]["met"]
    assert comparison["decision"]["verdict"] == "inconclusive"
    assert comparison["gate"]["grounded_gain"] == 0.0
    assert comparison["gate"]["wall_time_ratio"] == 0.7

    for {path, value} <- [
          {["wall_time_ms"], 71},
          {["observation", "usage", "cost_usd"], nil},
          {["observation", "usage", "output_tokens"], 10_000},
          {["observation", "usage", "usage_reported"], false},
          {["observation", "changed_paths"], ["answer.txt"]},
          {["observation", "changed_paths"], nil},
          {["observation", "answer"], "allow_env_override=false @#{@second}"}
        ] do
      changed = put_in(report, ["results", Access.at(1)] ++ path, value)
      refute compare.(changed)["gate"]["met"], inspect(path)
    end
  end

  test "incomplete execution or an unmatched arm disqualifies otherwise passing pairs", ctx do
    {report, facts} = comparison_rows(ctx)
    partial = update_in(report["execution"]["planned"], &(&1 + 1))
    control = Map.put(hd(report["results"]), "attempt", 2)

    unmatched =
      partial
      |> update_in(["results"], &[control | &1])
      |> update_in(["execution", "scheduled"], &(&1 + 1))

    for invalid <- [partial, unmatched] do
      forced = Verdict.build!([invalid], facts)["comparisons"]["parent-forced"]
      assert forced["matched"] == 6
      assert %{"paired" => false, "met" => false} = forced["gate"]
    end
  end

  test "losing a child fact on exactly five percent of runs fails even at equal quality", ctx do
    {report, facts} = comparison_rows(ctx, 20)
    # Drop the same fact in both arms of the first pair so the speed criterion still holds.
    reduced =
      put_in(
        report,
        ["results", Access.slice(0..1), "observation", "answer"],
        "allow_env_override=false @#{@second}"
      )

    gate = Verdict.build!([reduced], facts)["comparisons"]["parent-forced"]["gate"]
    assert gate["wall_time_met"]
    assert gate["lost_run_share"] == 0.05
    assert %{"fact_loss_met" => false, "met" => false} = gate
  end

  test "the larger suite includes negative controls, reported defects and explicit skip controls",
       ctx do
    base = Path.dirname(@corpus)
    corpora = Investigators.corpora(base)
    suite = Investigators.manifest!(corpora, nil)
    assert {:ok, manifest} = Manifest.from_map(suite, ctx.tmp_dir)
    assert length(manifest.tasks) == 33
    assert Enum.count(manifest.tasks, &("simple" in &1.metadata["tags"])) == 3
    assert Enum.all?(manifest.tasks, &File.dir?(&1.cwd))

    subset = Investigators.manifest!(corpora, "lookup-timeout, docslarge-cli-exit-partial")
    assert length(subset["tasks"]) == 2
    assert_raise ArgumentError, ~r/unknown/, fn -> Investigators.manifest!(corpora, "missing") end

    assert_raise ArgumentError, ~r/duplicate/, fn ->
      Investigators.manifest!(corpora ++ corpora, nil)
    end

    facts = Enum.reduce(corpora, %{}, &Map.merge(&2, Facts.load!(&1)))
    assert Enum.count(facts, fn {_, case_info} -> case_info.skip? end) == 3

    cases =
      for task <- manifest.tasks,
          "simple" in task.metadata["tags"] or String.starts_with?(task.id, "docslarge-"),
          do: task

    scores =
      for task <- cases do
        rubric = facts[task.id]
        script = Enum.map(Enum.uniq_by(rubric.facts, & &1.path), &read(&1.path))
        body = Enum.map_join(rubric.facts, "\n", & &1.report)
        provider = Scripted.new(script ++ [answer(body)])
        {_, module, make} = hd(agents(ctx, []))

        assert {:ok, obs} =
                 module.run(
                   Map.take(task, [:prompt, :cwd, :timeout_ms]),
                   Keyword.put(make.(), :provider, provider)
                 )

        assert {:ok, %{"passed" => true}} =
                 Command.grade(task.grader, task, obs["answer"])

        row = %{"task_id" => task.id, "observation" => obs, "passed" => true}
        scored = Facts.score(row, facts)
        assert scored["grounded"], task.id

        if defect = scored["defect"] do
          omitted = put_in(row, ["observation", "answer"], "")
          expected = if defect == "true_positive", do: "missed", else: "unresolved"
          assert Facts.score(omitted, facts)["defect"] == expected
        end

        if scored["defect"] == "true_negative" do
          wrong =
            put_in(
              row,
              ["observation", "answer"],
              String.replace(body, "defect=no", "defect=yes")
            )

          assert Facts.score(wrong, facts)["defect"] == "false_positive"
        end

        scored["defect"]
      end

    assert Enum.frequencies(scores) == %{"true_positive" => 3, "true_negative" => 2, nil => 3}
  end

  test "an independent reviewer requires a first pass and runs only once", ctx do
    {_, module, make} = Enum.find(agents(ctx, []), &(elem(&1, 0) == "parent-review"))

    calls = [
      assign([brief("review")]),
      read(@second),
      assign([brief("lookup")]),
      assign([brief("review"), brief("review")]),
      assign([brief("review")]),
      read(@path),
      scout(),
      assign([brief("review")]),
      answer(@answer)
    ]

    opts = Keyword.put(make.(), :provider, Scripted.new(calls))
    task = hd(ctx.manifest.tasks)
    assert {:ok, obs} = module.run(Map.take(task, [:prompt, :cwd, :timeout_ms]), opts)

    results =
      for %{"type" => "tool_result", "payload" => %{"name" => "subagents", "error" => error}} <-
            obs["transcript"],
          do: error

    assert results == [true, true, true, false, true]
  end
end
