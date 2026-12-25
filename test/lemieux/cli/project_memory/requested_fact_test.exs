defmodule Lemieux.CLI.ProjectMemory.RequestedFactTest do
  # The word controls enroll 18 separate workspaces. Contending for the
  # file server during enrollment exhausted the test's minute under load.
  use ExUnit.Case, async: false

  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.RequestedFact
  alias Lemieux.Conversation.Command.AgentMemory
  alias LemieuxTest.MemoryQualification
  alias LemieuxTest.RankingFixtures, as: Corpus
  alias LemieuxTest.RecallEvaluation, as: Evaluation
  alias LemieuxTest.RecallFixtures, as: Fixture

  @moduletag :tmp_dir

  setup do
    runtime = :"lmx_detail_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    {:ok, runtime: runtime}
  end

  test "enrolled word controls withhold all four published errors and keep deliberate lookup",
       c do
    regressions = %{
      "fieldnotes" => ~w(code-2),
      "focus-ring" => ~w(code-1),
      "rainbarrel" => ~w(near-8 code-3)
    }

    results =
      for project <- Corpus.projects("final"),
          ids = regressions[project.name],
          aliases <- [false, true],
          mode <- [nil, "off", "search"],
          records =
            Enum.filter(project.records, fn [key, _ | opts] ->
              key in ~w(@compact @hook @calibrate packet.dir) or
                not is_nil(List.first(opts, %{})["alias"])
            end),
          workspace = setup_project(c, %{project | records: records}, aliases, mode),
          question = [id, text, _] <- project.questions,
          id in ids do
        {context, truth} = workspace
        trial = Evaluation.trial(context, project, truth, question)
        action = {:agent_memory_search, "project", text}
        assert {:ok, json} = AgentMemory.manage({:project, context.dir}, action, :json)
        assert [_ | _] = JSON.decode!(json)

        {project.name, id, aliases, mode,
         Map.take(trial, [:delivery, :bytes, :receipt, :outcome])}
      end

    assert length(results) == 24

    assert [] ==
             Enum.reject(results, fn {_, _, _, _, row} ->
               row.delivery == :abstain and row.bytes == 0 and is_nil(row.receipt) and
                 row.outcome == "unsupported"
             end)
  end

  defp setup_project(c, project, aliases, mode) do
    path = Path.join(c.tmp_dir, "#{project.name}-#{aliases}-#{mode}")
    context = Fixture.offline_workspace(path, c.runtime, mode: mode)
    {context, Corpus.seed(context, project, aliases)}
  end

  test "a reviewed name can locate a decision but cannot supply a missing flag", c do
    project = %{
      name: "weld",
      records: [["@kiln", "Use bin/fire to run the kiln.", %{"alias" => "firing kiln options"}]]
    }

    {context, truth} = setup_project(c, project, true, nil)

    assert %{delivery: :abstain, outcome: "unsupported", bytes: 0} =
             Evaluation.trial(context, project, truth, ["flags", "firing kiln options", nil])

    {entry, _, _} = truth["@kiln"]

    edit =
      &ProjectMemory.manage(
        context.dir,
        "@kiln",
        {:agent_memory_alias, "project", "@kiln", entry, &1}
      )

    assert {:ok, _} = edit.("biscuit firing")
    q = ["alias", "biscuit firing", "@kiln"]
    assert %{delivery: :correct} = Evaluation.trial(context, project, truth, q)
    assert {:ok, _} = edit.(nil)

    assert %{delivery: :miss, outcome: "unqualified"} =
             Evaluation.trial(context, project, truth, q)
  end

  test "changing only the evidence changes whether a detail can be quoted", c do
    pairs = [
      {"codec.arg", "Which arguments does encodePageBuffer accept?",
       "encodePageBuffer handles page packing.",
       "encodePageBuffer accepts two arguments, page and width."},
      {"@stitch", "Does mix stitch-assets support a dry run?",
       "Run mix stitch-assets to join bundles.",
       "Run mix stitch-assets --dry-run for dry run support."},
      {"@sync", "What does atlas.sync --verify print?",
       "Use atlas.sync --verify to check the archive.",
       "The atlas.sync --verify command prints the checksum."},
      {"valve.path", "Where do valve export reports go?", "Valve export reports use YAML.",
       "Valve export reports go to logs/valves/."},
      {"@badge", "What is the crew badge template format?",
       "Store crew badge templates in kits/badges/.", "Save crew badge templates in SVG format."},
      {"mirror.flags", "Which flags does paintMirror accept?",
       "The paintMirror flags are documented elsewhere.",
       "The paintMirror function accepts the --flip and --pad flags."}
    ]

    for {key, prompt, missing, supplied} <- pairs,
        mode <- [nil, "auto"],
        {label, text, target} <- [
          {"incomplete", missing, nil},
          {"complete", supplied, key}
        ] do
      project = %{name: key <> label, records: [[key, text]]}
      {context, truth} = setup_project(c, project, false, mode)
      trial = Evaluation.trial(context, project, truth, [label, prompt, target])

      expected = if target, do: {:correct, "selected"}, else: {:abstain, "unsupported"}
      assert {trial.delivery, trial.outcome} == expected, inspect({mode, prompt, text, trial})

      unless String.starts_with?(key, "@") do
        literal = Evaluation.trial(context, project, truth, ["literal", key, key])
        assert literal.delivery == :correct
      end
    end
  end

  test "detail words in a subject are distinct from requesting that detail" do
    assert RequestedFact.covered?("location privacy", "Strip GPS metadata.")
    assert RequestedFact.covered?("Which printing color?", "Use quartz for press exports.")
    assert RequestedFact.covered?("Safety track format?", "The recorder writes FLAC.")
    assert RequestedFact.covered?("Where do bundles come from?", "From the Paris mirror.")
    assert RequestedFact.covered?("Where are results stored?", "In the test summary.")
    refute RequestedFact.covered?("Where do we store the results?", "In the CSV format.")
    refute RequestedFact.covered?("Where do we publish?", "Publish in the next week.")
    refute RequestedFact.covered?("What flags does zipAll take?", "Zip files with zipAll.")

    refute RequestedFact.covered?(
             "What parameters does zipAll need?",
             "zipAll accepts parameters."
           )

    refute RequestedFact.covered?("Where is the zipAll config?", "zipAll runs at midday.")
    refute RequestedFact.covered?("Which date is the cutover?", "Start the cutover at noon.")

    refute RequestedFact.covered?(
             "What does bin/purge -c print?",
             "bin/purge -C prints the cache size."
           )

    refute RequestedFact.covered?(
             "What does bin/purge --all print?",
             "bin/purge --all-safe prints the cache size."
           )
  end

  test "a narrowed or negative request cannot borrow an unqualified action", c do
    project = %{
      name: "sizes",
      records: [["@thumb", "Run make resize to rebuild the preview thumbnails."]]
    }

    queries = [
      ["subset", "How do we rebuild only corrupted preview thumbnails with make resize?", nil],
      ["except", "Rebuild preview thumbnails without resizing?", nil],
      ["negated", "When should we not rebuild the preview thumbnails?", nil],
      ["qualifier", "Must we never use make resize to rebuild preview thumbnails?", nil],
      ["positive", "Rebuild preview thumbnails?", "@thumb"]
    ]

    for mode <- [nil, "off", "search", "auto"] do
      {context, truth} = setup_project(c, project, false, mode)

      for [id, _, target] = question <- queries do
        trial = Evaluation.trial(context, project, truth, question)

        if target do
          assert %{delivery: :correct, outcome: "selected"} = trial
        else
          assert %{delivery: :abstain, bytes: 0, receipt: nil} = trial
          assert trial.outcome in ["unsupported", "unqualified"], inspect({mode, id, trial})
        end
      end
    end
  end

  @tag timeout: :timer.minutes(3)
  test "every unsupported word insertion from the second trial stays out of dispatch", c do
    # The untouched archive is evidence of errors discovered in this run.
    # Once seen, those questions are regressions only.
    projects = Corpus.projects("fresh")

    errors =
      for line <-
            File.stream!(Path.expand("../../../fixtures/memory_recheck/requests.jsonl", __DIR__)),
          record = JSON.decode!(line),
          record["arm"] == "aliases",
          project = Enum.find(projects, &(&1.name == record["project"])),
          row <- MemoryQualification.unpack(record, project),
          row.delivery == :wrong,
          do: {project.name, row.id}

    assert length(errors) == 13

    for project <- projects,
        questions = Enum.filter(project.questions, &({project.name, hd(&1)} in errors)),
        questions != [] do
      {context, truth} = setup_project(c, project, true, nil)

      for [id, text, _] = q <- questions do
        trial = Evaluation.trial(context, project, truth, q)

        assert match?(
                 %{delivery: :abstain, outcome: "unsupported", bytes: 0, receipt: nil},
                 trial
               ),
               inspect({project.name, id, text, trial})
      end
    end
  end

  test "a subject can share the right words while its qualifier or measurement is missing" do
    for {question, missing, present} <- [
          {"Is buildLedger async?", "buildLedger writes a ledger.", "buildLedger is async."},
          {"Can guests use the team dashboard?", "Use the team dashboard for internal reports.",
           "Guests can use the team dashboard."},
          {"How does syncLedger handle invalid pages?", "syncLedger handles pages.",
           "syncLedger handles invalid pages by skipping them."},
          {"How wide should chapter dividers be?", "Draw chapter dividers in teal.",
           "Draw chapter dividers 3 mm wide."},
          {"What dimensions are chapter icons?", "Save chapter icons as SVG.",
           "Draw chapter icons at 24 x 24 pixels."},
          {"What rate do we pay on cash advances?", "Record cash advances in the ledger.",
           "Pay 4.5% on cash advances."},
          {"What is the testing queue name?", "Name the production queue main.",
           "Name the testing queue integration."},
          {"What is the delivery event schema?", "Save delivery events in a log.",
           "The delivery event schema contains id and time."}
        ] do
      row = %{"kind" => "decision", "key" => "opaque"}
      refute RequestedFact.supported?(Map.put(row, "excerpt", missing), question), question
      assert RequestedFact.supported?(Map.put(row, "excerpt", present), question), question
    end
  end
end
