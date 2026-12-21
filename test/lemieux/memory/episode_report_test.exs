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
      assert runs.episodes.quality.correction_hits > 0
      assert runs.episodes.quality.top3_hits >= runs.episodes.quality.hits - 1
      assert runs.episodes.quality.stale == 0
      assert runs.episodes.quality.false_recalls == 1
      assert Enum.find(runs.episodes.controls, &(&1.kind == :backoff)).first == ["parcel"]
      assert Enum.all?(runs.episodes.controls, &(&1.delivered == []))
      assert runs.episodes.quality.citations == runs.episodes.quality.verified
      assert runs.episodes.context.bytes > 0
      assert runs.episodes.resources.store_bytes > 0
      assert runs.episodes.timings.retrieval_us.p95 >= runs.episodes.timings.retrieval_us.p50
    end

    assert {:ok, %{"runs" => [_ | _]}} = JSON.decode(JSON.encode!(report))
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
