Code.require_file("../../../examples/agents/standing/episode_report.exs", __DIR__)

defmodule Lemieux.Memory.EpisodeReportTest do
  # The example starts its own named Lemieux supervisor.
  use ExUnit.Case, async: false
  alias Standing.{EpisodeAudit, EpisodeCorpus, EpisodeReport}

  @moduletag :tmp_dir

  test "the validation questions and labels are disjoint from development" do
    a = EpisodeCorpus.build(:development, 12)
    b = EpisodeCorpus.build(:validation, 12)
    assert a == EpisodeCorpus.build(:development, 12)
    assert length(a.events) == length(b.events)

    assert MapSet.disjoint?(
             MapSet.new(a.questions, & &1.text),
             MapSet.new(b.questions, & &1.text)
           )

    assert a.digest != b.digest
    assert length(EpisodeCorpus.build(:development, 24).events) == length(a.events) + 12
  end

  @tag capture_log: true
  @tag timeout: :timer.minutes(3)
  test "offline cold and warm runs inspect final dispatches and keep misses in the denominator",
       c do
    report = EpisodeReport.run(c.tmp_dir, sizes: [12], splits: [:validation])
    assert report.seed == 315
    assert length(report.runs) == 8
    assert Enum.uniq_by(report.runs, & &1.chronology) |> length() == 1
    assert Enum.all?(report.runs, &(&1.calls.hosted == 0 and &1.calls.background == 0))
    assert Enum.all?(report.runs, &(&1.quality.answerable > 0 and &1.quality.negative > 0))

    for phase <- [:cold, :warm] do
      runs = for run <- report.runs, run.phase == phase, into: %{}, do: {run.mode, run}
      assert runs.off.quality.hits == 0
      assert runs.off.quality.abstentions == runs.off.quality.negative
      assert runs.agent.quality.hits > 0
      assert runs.session.quality.hits > 0
      assert runs.episodes.quality.hits > runs.session.quality.hits
      assert runs.episodes.quality.top3_hits >= runs.episodes.quality.hits - 1
      assert runs.episodes.quality.stale == 0
      assert runs.episodes.quality.false_recalls == 0
      assert runs.episodes.quality.abstentions == runs.episodes.quality.negative
      assert runs.episodes.quality.hits >= 8
      assert runs.episodes.quality.correction_hits == 2
      assert Enum.find(runs.episodes.controls, &(&1.kind == :backoff)).first == ["parcel"]
      assert Enum.all?(runs.episodes.controls, &(&1.delivered == []))
      assert runs.episodes.quality.citations == runs.episodes.quality.verified
      assert runs.episodes.context.bytes > 0
      assert runs.episodes.resources.store_bytes > 0
      assert runs.episodes.timings.retrieval_us.p95 >= runs.episodes.timings.retrieval_us.p50
    end

    assert {:ok, %{"runs" => [_ | _]}} = JSON.decode(JSON.encode!(report))
  end

  @tag capture_log: true, timeout: :timer.minutes(3)
  test "the optional comparison charges only approved jobs, once, and verifies dispatched pins",
       c do
    report = EpisodeReport.run(c.tmp_dir, sizes: [12], splits: [:validation], compare: true)
    assert length(report.runs) == 12

    for mode <- [:ranking, :extraction] do
      [cold, warm] = Enum.filter(report.runs, &(&1.mode == mode))
      assert cold.background.calls == if(mode == :ranking, do: 29, else: 10)
      assert cold.background.reasons == %{ok: cold.background.calls}
      assert cold.background.cache_bytes > 0
      assert cold.background.cost_usd == 0
      assert cold.background.unknown_tokens == cold.background.calls
      assert warm.background.calls == 0
      assert cold.quality == warm.quality
      assert cold.quality.hits > 0
      assert cold.quality.correction_hits == 2
      assert cold.quality.verified == cold.quality.citations
      assert cold.quality.top3_hits > 0
      assert cold.background.ranked_questions == 19
      assert Enum.all?(cold.controls, &(&1.delivered == []))
    end
  end

  @tag capture_log: true, timeout: :timer.minutes(3)
  test "absent results use the unchanged lexical policy with no extra inference", c do
    r =
      EpisodeReport.run(c.tmp_dir,
        sizes: [12],
        splits: [:development],
        modes: [:episodes, :ranking, :extraction],
        background: :offline
      )

    [baseline, _, rank, _, extract, _] = r.runs

    for run <- [rank, extract] do
      assert run.quality == baseline.quality
      assert run.calls == baseline.calls
      assert run.controls == baseline.controls

      # The live local checkpoint gets a new entry ID on every run.
      # All frozen cross-session citations must be byte-for-byte equal.
      assert tl(run.outcomes) == tl(baseline.outcomes)

      assert Map.delete(hd(run.outcomes), :citations) ==
               Map.delete(hd(baseline.outcomes), :citations)

      assert run.background.ranked_questions == 0
    end
  end

  @tag capture_log: true, timeout: :timer.minutes(3)
  test "coding recall uses reviewed aliases only for discovery and withholds wrong overloads and projects",
       c do
    report =
      EpisodeReport.run(c.tmp_dir,
        sizes: [12],
        splits: [:coding],
        modes: [:episodes, :aliases],
        prepare: &EpisodeCorpus.approve_aliases/1
      )

    [cold, warm, reviewed, reopened] = report.runs
    assert cold.quality == warm.quality
    assert reviewed.quality == reopened.quality
    assert cold.quality.hits >= 8
    assert cold.quality.top3_hits >= 9
    assert reviewed.quality.hits >= 10

    for run <- report.runs do
      assert run.quality.abstentions == 8
      assert run.quality.false_recalls == 0
      assert run.quality.correction_hits == 2
      assert run.quality.citations == run.quality.verified
      assert run.quality.stale == 0
      assert run.calls.hosted == 0
    end

    assert for(%{kind: :alias} = row <- reviewed.outcomes, do: row.delivered) == [
             ["ledger"],
             ["decoder"]
           ]

    assert %{"runs" => [first | _]} =
             report |> EpisodeReport.compact() |> IO.iodata_to_binary() |> JSON.decode!()

    refute Map.has_key?(first, "outcomes")
  end

  test "a forged, withdrawn or superseded source cannot earn credit" do
    %{events: events} = EpisodeCorpus.build(:validation, 12)
    old = hd(events)
    corrected = List.last(events)
    row = decision(corrected)
    assert EpisodeAudit.verify!([row], events) == ["parcel"]

    for key <- ~w(entry_id session_id revision key excerpt) do
      assert_raise RuntimeError, ~r/fabricated/, fn ->
        EpisodeAudit.verify!([Map.put(row, key, "forgery")], events)
      end
    end

    for event <- [old, Enum.find(events, &(&1.key == "withdrawn"))] do
      assert_raise RuntimeError, ~r/stale/, fn ->
        EpisodeAudit.verify!([decision(event)], events)
      end
    end
  end

  test "a tool outcome cannot earn credit as a user decision" do
    %{events: events} = EpisodeCorpus.build(:validation, 12)
    repair = Enum.find(events, &(&1.key == "repair"))
    assert %{kind: :outcome, entry: %{type: :tool_result}} = repair

    # Keep the excerpt, source identifiers and digest exact, even if the event was mislabelled.
    for source <- [repair, %{repair | kind: :decision}] do
      assert_raise RuntimeError, ~r/fabricated source citation/, fn ->
        EpisodeAudit.verify!([decision(repair)], [source])
      end
    end
  end

  defp decision(event) do
    %{
      "kind" => "decision",
      "key" => event.key,
      "session_id" => event.origin,
      "entry_id" => event.entry.id,
      "excerpt" => event.text,
      "revision" => Lemieux.Contract.sha256(Lemieux.Entry.encode!(event.entry))
    }
  end

  test "a slow, malformed or inventing host ranker falls back without adding evidence" do
    parent = self()

    waiting = fn _, _ ->
      send(parent, {:ranking, self()})

      receive do
        :never -> :unreachable
      after
        :timer.minutes(1) -> :too_late
      end
    end

    for callback <- [
          waiting,
          fn _, _ -> :broken end,
          fn _, _ -> %{automatic: [%{"key" => "fabricated"}], explicit: []} end
        ] do
      assert nil ==
               Standing.EpisodeCompare.choose(
                 make_ref(),
                 %{documents: [], queries: %{}},
                 %{text: "question"},
                 callback
               )
    end

    assert_receive {:ranking, worker}
    refute Process.alive?(worker)
  end

  test "the audit rejects stale material in the system, removed pins and hidden work" do
    assert_raise RuntimeError, ~r/forbidden/, fn ->
      EpisodeAudit.clean!(%{"system" => "Summary with a banned value"}, ["banned value"])
    end

    assert_raise RuntimeError, ~r/pins/, fn ->
      EpisodeAudit.pins!([%{"entry_id" => "intended"}], [%{"entry_id" => "different"}])
    end

    assert_raise RuntimeError, ~r/budget/, fn ->
      EpisodeAudit.allowance!(5000, 2048)
    end

    assert_raise RuntimeError, ~r/unexpected/, fn ->
      EpisodeAudit.calls!(2, 1)
    end
  end
end
