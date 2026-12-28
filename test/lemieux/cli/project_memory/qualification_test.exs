defmodule Lemieux.CLI.ProjectMemory.QualificationTest do
  use ExUnit.Case, async: true

  alias LemieuxTest.MemoryQualification, as: Qualification
  alias LemieuxTest.MemoryQualification.Report
  alias LemieuxTest.RankingFixtures, as: Corpus
  alias LemieuxTest.RecallEvaluation
  alias LemieuxTest.RecallFixtures

  @tag :tmp_dir
  test "the offline controls verify identity and bytes independently of ranking and suggestions",
       %{tmp_dir: tmp} do
    runtime = LemieuxTest.SessionFixtures.new_runtime()

    project = %{
      name: "press",
      digest: "exercise",
      records: [
        ["ink.stock", "Use quartz for press exports."],
        [
          "@sheet",
          "Print labels on letter paper.",
          %{"previous" => "Use A3.", "alias" => "shipping stationery"}
        ],
        ["@old", "Withdraw the teal coating.", %{"withdraw" => true}]
      ],
      questions: [
        ["exact", "ink.stock", "ink.stock"],
        ["alias", "shipping stationery", "@sheet"],
        ["unrelated", "Where do we issue refunds?", nil]
      ]
    }

    for arm <- ["words", "aliases", "hashed"] do
      {options, counters} = Qualification.instrument(arm, &RecallEvaluation.hashed/1)
      c = RecallFixtures.offline_workspace(Path.join(tmp, arm), runtime, options)
      result = Qualification.run(c, project, arm, counters)
      [exact, reviewed, none] = result.cases
      saved = result |> Qualification.pack() |> JSON.encode!() |> JSON.decode!()
      assert Qualification.unpack(saved, project) == result.cases

      assert_raise MatchError, fn ->
        Qualification.unpack(saved, %{project | digest: "changed"})
      end

      assert exact.rank == 1
      assert exact.outcome == "selected"
      assert exact.delivery == :correct
      assert exact.bytes > 0
      assert exact.delivered == "ink.stock"
      assert reviewed.rank == if(arm == "words", do: nil, else: 1)
      assert reviewed.delivery == if(arm == "words", do: :miss, else: :correct)
      assert none.outcome == if(arm == "hashed", do: "miss", else: "unqualified")
      assert none.delivery == :abstain
      assert none.bytes == 0
      assert is_nil(none.delivered)
      refute inspect(result) =~ "quartz"

      if arm == "hashed" do
        assert result.build.documents == 1
        assert result.build.indexed == 2
        assert result.build.storage_bytes > 0
        assert result.searches.queries == 2
        assert exact.semantic == nil
        assert none.semantic == "miss"
      else
        assert result.build.documents == 0
        assert result.build.storage_bytes == 0
        assert result.searches.queries == 0
        assert result.passive.queries == 0
      end
    end
  end

  test "a proposed match is scored as a separate risk and never inflates verified delivery" do
    question = %{target: "@sheet", delivered: nil, proposed: "@sheet"}
    assert Qualification.score(question, :delivered) == :miss
    assert Qualification.score(question, :candidate) == :correct
    assert Qualification.score(%{question | target: nil}, :candidate) == :wrong
    assert Qualification.score(%{question | target: nil}, :delivered) == :abstain
    assert Qualification.score(%{question | delivered: "other"}, :candidate) == :wrong
    assert Qualification.score(%{question | target: ["x", "y"]}, :candidate) == :wrong
  end

  test "the more selective policy cannot grant access or lower any threshold" do
    gate = %{"cosine" => 7000, "margin" => 1000, "lexical" => 5000}
    row = %{signal: [7000, 1000, 5000], delivered: nil, proposed: "@sheet"}
    assert Qualification.screen(row, gate) == "@sheet"
    assert Qualification.screen(%{row | proposed: nil}, gate) == nil

    for signal <- [nil, [6999, 1100, 6000], [9000, 999, 6000], [8000, 2000, 4999]] do
      refute Qualification.screen(%{row | signal: signal}, gate)
    end

    assert Qualification.screen(%{row | delivered: "paper"}, gate) == "paper"
  end

  @archive Path.expand("../../../fixtures/memory_qualification", __DIR__)
  @lock "4e8752536001e1351010245d1b2dad0029b89dbe4ca73c8b2a4fae386cc910ea"

  # Check only the lock and recorded outcomes here. Running this suite
  # must never open a model endpoint or feed the final cases into tuning.
  test "the independent questions are unique, project-disjoint and locked with the policy" do
    manifest = File.read!(Path.join(@archive, "SHA256SUMS"))
    assert Lemieux.Contract.sha256(manifest) == @lock

    for line <- String.split(manifest, "\n", trim: true) do
      [digest, file] = String.split(line)
      assert digest == Lemieux.Contract.sha256(File.read!(Path.join(@archive, file)))
    end

    earlier = Corpus.projects("development") ++ Corpus.projects("holdout")
    projects = Corpus.projects("final")
    assert length(projects) == 8
    assert MapSet.disjoint?(MapSet.new(earlier, & &1.name), MapSet.new(projects, & &1.name))

    questions = Enum.flat_map(projects, & &1.questions)
    assert length(questions) == 464
    assert Enum.count(questions, &is_nil(List.last(&1))) == 328
    assert Enum.count(questions, &is_list(List.last(&1))) == 8
    assert length(Enum.uniq_by(questions, &normalized/1)) == length(questions)
    previous = earlier |> Enum.flat_map(& &1.questions) |> MapSet.new(&normalized/1)
    assert MapSet.disjoint?(previous, MapSet.new(questions, &normalized/1))

    for project <- projects do
      assert Enum.uniq_by(project.questions, &hd/1) == project.questions

      for [_, _, key] when is_binary(key) <- project.questions do
        assert [^key, text, %{"answer" => answer} = opts] =
                 Enum.find(project.records, &(hd(&1) == key))

        assert text =~ answer
        refute opts["withdraw"]
      end
    end
  end

  test "the calibration, requests, timings and reader grades match the recorded files" do
    files = ~w(answers.jsonl development.jsonl initial-linux.jsonl requests.jsonl timing.jsonl)
    lines = @archive |> Path.join("RESULTS.sha256") |> File.stream!() |> Enum.map(&String.split/1)
    assert Enum.map(lines, &List.last/1) == files

    for [digest, file] <- lines do
      assert digest == Lemieux.Contract.sha256(File.read!(Path.join(@archive, file)))
    end
  end

  test "the archive separates search, actual quotes, hypothetical quotes and reading" do
    report = Report.read()
    assert map_size(report.projects) == 8
    assert report.policies["words"].top3 == 105
    assert report.policies["words"].answers.none.answerable["correct"] == 0
    assert report.policies["words"].answers.none.abstain["correct"] == 295
    assert report.policies["aliases"].top3 == 116

    for {model, counts} <- [
          {"nomic-embed-text:v1.5", {128, 22}},
          {"all-minilm:latest", {127, 20}}
        ] do
      {top3, unsafe} = counts
      result = report.policies[model]
      assert %{n: 464, answerable: 128, top1: 124, top3: ^top3} = result
      assert %{exact: 8, exact_first: 8, duplicate_hits: 0} = result
      assert %{correct: 60, quotes: 60, miss: 68, abstain: 336} = result.automatic.delivered
      assert result.automatic.screened.wrong == unsafe
      assert result.automatic.candidate.wrong > unsafe
      assert result.automatic.screened.correct > result.automatic.delivered.correct
      unsupported = report.sources.unsupported[model]
      assert unsupported.n == 328
      assert unsupported.automatic.delivered.quotes == 0
      assert unsupported.automatic.screened.quotes == unsafe
      assert report.sources.conflict[model].automatic.candidate.quotes == 0

      for {_, project} <- report.projects do
        assert project[model].top3 >= project["words"].top3
        assert project[model].top3 >= project["aliases"].top3
        assert project[model].automatic.delivered.correct > 0
      end

      assert result.answers.none == report.policies["words"].answers.none
      assert result.answers.oracle == report.policies["words"].answers.oracle
      assert result.answers.oracle.answerable["correct"] == 73
      assert result.answers.delivered.answerable["correct"] == 30

      assert result.answers.delivered.answerable["correct"] >
               result.answers.none.answerable["correct"]

      assert result.answers.screened.abstain["wrong"] > result.answers.delivered.abstain["wrong"]
    end

    assert report.policies["words"].automatic.delivered.wrong == 4
    assert report.policies["aliases"].automatic.delivered.correct == 90
  end

  test "the recorded timing pairs cover every platform, size, phase and path exactly once" do
    report = Report.read()
    plan = @archive |> Path.join("protocol.json") |> File.read!() |> JSON.decode!()
    timing = plan["timing"]

    cross =
      for model <- plan["encoders"],
          platform <- ["darwin", "linux"],
          phase <- ["cold", "warm"],
          [history, keys] <- timing["journals"],
          path <- timing["paths"],
          do: {model, platform, phase, history + keys, path}

    observed =
      for row <- report.timings do
        assert row.samples == timing["samples_per_path"]
        assert row.calls["documents"] == 0
        if row.phase == "cold" or row.path != "proposal", do: assert(row.calls["queries"] == 0)

        if row.path in ["proposal", "ambiguous"] do
          assert row.words_quotes == 0
          assert row.configured_quotes == 0
        else
          assert row.words_quotes == row.samples
          assert row.configured_quotes == row.samples
        end

        {row.arm, row.platform, row.phase, row.records, row.path}
      end

    assert Enum.sort(observed) == Enum.sort(cross)
    warm = Enum.filter(report.timings, &(&1.phase == "warm"))
    assert Enum.all?(warm, &(&1.missed_deadline == 0))
    p95 = warm |> Enum.map(&List.last(&1.added_us)) |> Enum.max()
    assert p95 <= plan["gates"]["warm_p95_added_ms"] * 1_000

    # A fast return is no proof that the local probe actually ran.
    full = Enum.filter(warm, &(&1.records == 640 and &1.path == "proposal"))
    assert Enum.sum(Enum.map(full, & &1.probes_timed_out)) == 80
    assert Enum.all?(full, &(&1.calls["queries"] == 0))

    for build <- report.builds do
      assert build["build"]["indexed"] == build["history"] + build["keys"]
      assert build["build"]["storage_bytes"] > 0
    end
  end

  defp normalized([_, question, _]) do
    question
    |> String.normalize(:nfkc)
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\d]/u, "")
  end
end
