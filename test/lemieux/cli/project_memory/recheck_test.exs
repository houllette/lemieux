defmodule Lemieux.CLI.ProjectMemory.RecheckTest do
  # Verify the sealed files without contacting a model, opening a network
  # socket or treating previous questions as independent evidence.
  use ExUnit.Case, async: true

  alias Lemieux.CLI.Config
  alias Lemieux.CLI.ProjectMemory.{Corroboration, Encoder}
  alias Lemieux.Contract
  alias LemieuxTest.MemoryQualification, as: Trial
  alias LemieuxTest.MemoryQualification.{Candidate, Report}
  alias LemieuxTest.RankingFixtures, as: Corpus
  alias LemieuxTest.RecallFixtures

  @root Path.expand("../../../fixtures/memory_recheck", __DIR__)
  @replay "296e2a5986f38045a38bb11438e85f4f7d50bb4cdefe07b4b3ba6c72b6056f43"
  @results "3227bd7223a10689dbfc19bf548171537060c29d780e71139f65e1d0d5d3a4f0"
  @manifest "f31645b4c80a50abcab9d751c4faba5def8c0b3e9d1e597b8488cc163984f518"

  defp read(name), do: File.read!(Path.join(@root, name))
  defp plan, do: JSON.decode!(read("protocol.json"))

  test "the fresh projects, model digests, instructions and acceptance criteria were locked together" do
    assert Contract.sha256(read("SHA256SUMS")) == @manifest
    check_files("SHA256SUMS")

    previous = Enum.flat_map(~w(development holdout final), &Corpus.projects/1)
    projects = Corpus.projects("fresh")
    assert Enum.map(projects, & &1.name) == plan()["splits"]["fresh"]
    assert MapSet.disjoint?(MapSet.new(previous, & &1.name), MapSet.new(projects, & &1.name))
    assert MapSet.disjoint?(prompts(previous), prompts(projects))
    assert MapSet.size(prompts(projects)) == 472

    for project <- projects do
      assert length(project.questions) == 59
      assert length(Enum.uniq_by(project.questions, &hd/1)) == 59
      assert Enum.count(project.questions, &is_nil(List.last(&1))) == 40
      assert Enum.count(project.questions, &is_list(List.last(&1))) == 1

      for [_, _, key] when is_binary(key) <- project.questions do
        assert [^key, text, %{"answer" => answer} = opts] =
                 Enum.find(project.records, &(hd(&1) == key))

        assert text =~ answer
        refute opts["withdraw"]
      end
    end
  end

  defp prompts(projects) do
    for p <- projects, [_, text, _] <- p.questions, into: MapSet.new() do
      text |> String.normalize(:nfkc) |> String.downcase() |> String.replace(~r/[^\p{L}\d]/u, "")
    end
  end

  defp check_files(name) do
    for line <- String.split(read(name), "\n", trim: true) do
      [digest, file] = String.split(line)
      assert Contract.sha256(read(file)) == digest
      file
    end
  end

  test "the old controls lose only the four unsupported quotations" do
    previous = Path.join(@root, "../memory_qualification/requests.jsonl")
    current = Path.join(@root, "regression.jsonl")
    old = history(previous)
    new = history(current)

    assert Enum.sort(Map.keys(old)) == Enum.sort(Map.keys(new))
    assert map_size(new) == 4 * 464

    for arm <- ~w(words aliases) do
      changed =
        for {{^arm, project, id} = key, before} <- old,
            after_run = Map.fetch!(new, key),
            before.delivered != after_run.delivered do
          assert before.delivery == :wrong
          assert after_run.delivery == :abstain
          assert after_run.bytes == 0
          {project, id}
        end

      assert Enum.sort(changed) == [
               {"fieldnotes", "code-2"},
               {"focus-ring", "code-1"},
               {"rainbarrel", "code-3"},
               {"rainbarrel", "near-8"}
             ]
    end

    for {key, before} <- old, before.delivery == :correct do
      assert new[key].delivered == before.delivered
    end

    stats = Report.read(:regression)
    assert stats.policies["words"].automatic.delivered.correct == 74
    assert stats.policies["aliases"].automatic.delivered.correct == 90
    for {_, all} <- stats.policies, do: assert(Map.get(all.automatic.delivered, :wrong, 0) == 0)
  end

  defp history(file) do
    projects = Map.new(Corpus.projects("final"), &{&1.name, &1})

    for line <- File.stream!(file),
        record = JSON.decode!(line),
        name = record["project"],
        row <- Trial.unpack(record, Map.fetch!(projects, name)),
        into: %{},
        do: {{record["arm"], name, row.id}, row}
  end

  test "every scored insertion has a current citation and no withheld suggestion contributes bytes" do
    assert Contract.sha256(read("RESULTS.sha256")) == @results

    assert check_files("RESULTS.sha256") ==
             ~w(answers.jsonl regression.jsonl requests.jsonl timing.jsonl)

    projects = Map.new(Corpus.projects("fresh"), &{&1.name, &1})

    for line <- File.stream!(Path.join(@root, "requests.jsonl")),
        record = JSON.decode!(line),
        project = Map.fetch!(projects, record["project"]),
        row <- Trial.unpack(record, project) do
      if row.delivered do
        assert row.bytes > 0
        assert row.outcome == "selected"
        assert is_nil(row.proposed)
        assert row.citation["entry_id"] =~ ~r/^decision-\d+$/
        assert (row.citation["source_revision"] || row.citation["revision"]) =~ ~r/^[a-f0-9]{64}$/

        if row.citation["source_revision"],
          do: assert(row.citation["episode_revision"] =~ ~r/^[a-f0-9]{64}$/)
      else
        assert row.bytes == 0
        assert is_nil(row.citation)
      end
    end
  end

  test "failed builds have no warm samples and diagnostic turns never inflate the pairs" do
    settings = plan()["timing"]
    rows = Path.join(@root, "timing.jsonl") |> File.stream!() |> Enum.map(&JSON.decode!/1)

    expected =
      for {host, _} <- settings["hosts"],
          arm <- plan()["encoders"],
          [h, k] <- settings["journals"],
          do: {host, arm, h + k}

    actual =
      for row <- rows do
        size = row["history"] + row["keys"]
        build = row["build"]
        assert settings["hosts"][row["runner"]] == row["platform"]
        assert map_size(row["cold"]) == 4

        if build["error"] do
          assert row["warm"] == %{}
          assert build["indexed"] == 0
          assert build["storage_bytes"] == 0
        else
          assert build["indexed"] == size
          assert build["calls"]["encoded_documents"] == size
          assert [1, _] = build["stages"]["publication"]

          for {_, profile} <- row["profiles"] do
            assert length(profile["turns"]) == settings["profile_turns"]
            assert [n, _] = profile["stages"]["journal"]
            assert n > 0
          end
        end

        {row["runner"], row["arm"], size}
      end

    assert Enum.sort(actual) == Enum.sort(expected)
  end

  @tag :tmp_dir
  test "the shipped models agree with verified delivery, search and the paired timing gates",
       %{tmp_dir: tmp} do
    report = Report.read(:recheck)
    protocol = plan()
    controls = report.policies["aliases"]
    assert controls.answerable == 144
    assert controls.answers.none.answerable["correct"] == 2
    assert controls.answers.none.abstain["correct"] == 292
    assert report.sources.unsupported["words"].n == 320

    for arm <- protocol["encoders"] do
      result = report.policies[arm]
      assert result.exact == 8
      assert result.exact_first == result.exact
      assert result.fallbacks == 0
      assert result.duplicate_hits == 0
      assert result.answers.oracle == controls.answers.oracle
      assert result.answers.none == controls.answers.none
      assert report.sources.unsupported[arm].automatic.delivered.quotes == 0
      assert report.sources.conflict[arm].automatic.delivered.quotes == 0
      assert Map.get(result.decisions, "corroborated", 0) > 0

      timing =
        Enum.filter(
          report.timings,
          &(&1.runner in protocol["gates"]["required_hosts"] and &1.arm == arm)
        )

      verify_timing(arm, timing)

      root = Path.join(tmp, arm)
      c = RecallFixtures.workspace(root, __MODULE__, model: arm)
      {:ok, config} = Config.load(Path.join(root, "personal.json"))
      encoder = Encoder.resolve(config, [], c.policy, [])
      assert %Encoder{mode: "auto", model: ^arm} = encoder
      assert Candidate.enabled?(encoder, protocol["models"][arm])
      timing_passed = timely?(timing, protocol)
      assert timing_passed == (arm == "nomic-embed-text:v1.5")
      expected = passes?(report, arm, controls, protocol["gates"]) and timing_passed
      assert Corroboration.enabled?(encoder, protocol["models"][arm]) == expected
      refute Corroboration.enabled?(encoder, Contract.sha256("unqualified weights"))
    end
  end

  defp passes?(report, arm, aliases, gate) do
    result = report.policies[arm]
    delivered = result.automatic.delivered
    gained = delivered.correct - aliases.automatic.delivered.correct

    projects =
      Enum.all?(report.projects, fn {_, group} ->
        group[arm].automatic.delivered.correct >= gate["minimum_correct_each_project"] and
          Enum.all?(gate["no_project_regression_vs"], &(group[arm].top3 >= group[&1].top3))
      end)

    projects and result.top3 * 100 >= result.answerable * gate["top_three_percent"] and
      delivered.correct * 100 >= delivered.quotes * gate["precision_percent"] and
      gained * 100 >= result.answerable * gate["gain_over_aliases_percentage_points"]
  end

  defp verify_timing(arm, timing) do
    assert length(timing) == 2 * 2 * (4 + 5)

    verify_deadlines(arm, timing)

    for row <- timing do
      assert row.samples == 20
      assert row.calls["documents"] == 0
      if row.phase == "warm", do: assert(List.last(row.added_us) <= 100_000)

      if row.phase == "cold" or row.path not in ["proposal", "detail"],
        do: assert(row.calls["queries"] == 0)

      if row.phase == "warm" and row.path == "proposal" do
        assert row.words_quotes + row.configured_quotes == 0
        assert row.calls["encoded_queries"] == row.samples
      end

      if row.path == "detail" do
        assert row.configured_quotes == row.outcomes["corroborated"]
        assert row.calls["encoded_queries"] == row.samples
      end
    end
  end

  defp verify_deadlines(arm, timing) do
    # The Mac cold MiniLM *control* lost one supported decision. Neither
    # side of a pair can be dropped to rescue the model's qualification.
    lost = for row <- timing, row.missed_deadline > 0, do: row

    if arm == "all-minilm:latest" do
      assert [
               %{
                 runner: "mac",
                 phase: "cold",
                 path: "supported",
                 records: 640,
                 missed_deadline: 1,
                 words_quotes: 19,
                 configured_quotes: 20
               }
             ] = lost
    else
      assert lost == []
    end
  end

  defp timely?(rows, plan) do
    gates = plan["gates"]
    timing = plan["timing"]

    expected =
      for runner <- gates["required_hosts"],
          [history, keys] <- timing["journals"],
          phase <- ["cold", "warm"],
          path <- timing["paths"],
          phase == "warm" or path != "detail",
          do: {runner, history + keys, phase, path}

    actual = Enum.map(rows, &{&1.runner, &1.records, &1.phase, &1.path})

    Enum.sort(actual) == Enum.sort(expected) and
      Enum.all?(rows, &complete?(&1, timing["samples_per_path"], gates))
  end

  defp complete?(row, samples, gates) do
    row.samples == samples and row.missed_deadline == 0 and
      (row.phase == "cold" or List.last(row.added_us) <= gates["warm_p95_added_ms"] * 1_000) and
      enough_results?(row, gates["paired_completions"])
  end

  defp enough_results?(%{path: "detail"} = row, minimum),
    do: row.configured_quotes >= minimum and Map.get(row.outcomes, "corroborated", 0) >= minimum

  defp enough_results?(%{path: "proposal", phase: "warm"} = row, minimum) do
    completed = Enum.sum(for tag <- ~w(proposed miss conflict), do: Map.get(row.outcomes, tag, 0))
    completed >= minimum and row.calls["encoded_queries"] >= completed
  end

  defp enough_results?(%{path: path} = row, _) when path in ["exact", "supported"],
    do: row.configured_quotes == row.samples and row.words_quotes == row.samples

  defp enough_results?(row, _), do: row.words_quotes + row.configured_quotes == 0

  test "the post-trial replay preserves supported quotes and ships no candidate-only insertions" do
    assert Contract.sha256(read("shipped.jsonl")) == @replay

    observed =
      read("shipped.jsonl") |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

    assert length(observed) == 64
    assert length(Enum.uniq_by(observed, &{&1["stage"], &1["arm"], &1["project"]})) == 64

    for {split, stage, archive} <- [
          {"fresh", "shipped-final", "requests.jsonl"},
          {"final", "shipped-regression", "regression.jsonl"}
        ] do
      projects = Map.new(Corpus.projects(split), &{&1.name, &1})

      for line <- File.stream!(Path.join(@root, archive)) do
        trial = JSON.decode!(line)
        project = Map.fetch!(projects, trial["project"])
        key = {stage, trial["arm"], project.name}
        [replay] = Enum.filter(observed, &({&1["stage"], &1["arm"], &1["project"]} == key))

        assert Map.take(replay, ~w(corpus digest protocol)) ==
                 Map.take(trial, ~w(corpus digest protocol))

        assert replay["count"] == length(project.questions)
        assert replay["timeouts"] == 0
        assert replay["outcomes"]["corroborated"] == nil
        rows = Trial.unpack(trial, project)
        assert replay["top3"] >= Enum.count(rows, &(&1.rank in 1..3))
        assert replay["delivered"] == supported_deliveries(rows)
        assert MapSet.disjoint?(keys(replay["delivered"]), keys(replay["proposed"]))
      end
    end
  end

  defp keys(map), do: map |> Map.keys() |> MapSet.new()

  defp supported_deliveries(rows) do
    for row <- rows,
        row.delivery == :correct and row.support != "corroborated",
        into: %{},
        do: {row.id, row.delivered}
  end
end
