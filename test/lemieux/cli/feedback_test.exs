defmodule Lemieux.CLI.FeedbackTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Lemieux.CLI
  alias Lemieux.Entry
  alias Lemieux.Feedback.Store, as: FeedbackStore
  alias Lemieux.Feedback.Store.JSONL, as: FeedbackJSONL
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir

  test "without an entry the existing local capture still anchors to the latest", context do
    store = JSONL.new(Path.join(context.tmp_dir, "sessions"))
    feedback = FeedbackJSONL.new(Path.join(context.tmp_dir, "feedback"))
    earlier = Entry.new(:user, %{"text" => "earlier"})
    latest = Entry.new(:user, %{"text" => "latest"})
    assert :ok = Store.append(store, "session-1", [earlier, latest])

    capture_io("check the result\n", fn ->
      assert :ok =
               CLI.run(["feedback", "session-1"], store: store, feedback_store: feedback)
    end)

    assert {:ok, [id]} = FeedbackStore.list_feedback(feedback)
    assert {:ok, record} = FeedbackStore.latest(feedback, id)
    assert record.provenance["entry_id"] == latest.id
    assert record.raw_text == "check the result"
    assert record.durability == :one_off
  end

  test "anchors feedback to an earlier entry without inference or transcript changes", context do
    transcript_store = JSONL.new(Path.join(context.tmp_dir, "sessions"))
    feedback_store = FeedbackJSONL.new(Path.join(context.tmp_dir, "feedback"))
    session_id = "session-1"
    entry = Entry.new(:user, %{"text" => "change it"})
    later = Entry.new(:user, %{"text" => "something else"})
    provider = Scripted.new([])

    assert :ok = Store.append(transcript_store, session_id, [entry, later])

    output =
      capture_io(fn ->
        assert :ok =
                 CLI.run(
                   [
                     "feedback",
                     session_id,
                     "--entry",
                     entry.id,
                     "--text",
                     "run the formatter",
                     "--scope",
                     "project",
                     "--standing-rule"
                   ],
                   provider: provider,
                   store: transcript_store,
                   feedback_store: feedback_store,
                   project_id: "project-1",
                   tenant_id: "local"
                 )
      end)

    assert output =~ "feedback fb_"
    assert Scripted.requests(provider) == []
    assert {:ok, [^entry, ^later]} = Store.read(transcript_store, session_id)
    assert {:ok, [feedback_id]} = FeedbackStore.list_feedback(feedback_store)
    assert {:ok, feedback} = FeedbackStore.latest(feedback_store, feedback_id)
    assert feedback.provenance["entry_id"] == entry.id
    assert feedback.raw_text == "run the formatter"
    assert feedback.durability == :standing_rule
  end

  test "mining rejects capture options before sending a transcript to the model", context do
    sessions = Path.join(context.tmp_dir, "sessions")
    store = JSONL.new(sessions)
    feedback = FeedbackJSONL.new(Path.join(context.tmp_dir, "feedback"))
    entry = Entry.new(:user, %{"text" => "private session"})
    assert :ok = Store.append(store, "session-1", [entry])
    provider = Scripted.new([Scripted.complete("[]")])
    opts = [provider: provider, feedback_store: feedback]
    argv = ["feedback", "--mine", "session-1", "--sessions-dir", sessions]

    for flags <- [
          ["--entry", entry.id],
          ["--text", "private observation"],
          ["--scope", "task"],
          ["--standing-rule"]
        ] do
      stderr =
        capture_io(:stderr, fn ->
          assert {:error, 1} = CLI.run(argv ++ flags, opts)
        end)

      assert stderr =~ "--mine"
      assert stderr =~ hd(flags)
      assert stderr =~ "lmx feedback SESSION --entry ID --text TEXT"
      refute stderr =~ "private"
      refute stderr =~ entry.id
    end

    assert Scripted.requests(provider) == []
    assert {:ok, []} = FeedbackStore.list_feedback(feedback)
    assert {:ok, [^entry]} = Store.read(store, "session-1")
  end

  test "refuses an entry that is not in the anchored transcript", context do
    transcript_store = JSONL.new(Path.join(context.tmp_dir, "sessions"))
    feedback_store = FeedbackJSONL.new(Path.join(context.tmp_dir, "feedback"))
    assert :ok = Store.append(transcript_store, "session-1", [Entry.new(:user, %{"text" => "x"})])

    stderr =
      capture_io(:stderr, fn ->
        assert {:error, 1} =
                 CLI.run(
                   ["feedback", "session-1", "--entry", "missing", "--text", "bad"],
                   store: transcript_store,
                   feedback_store: feedback_store
                 )
      end)

    assert stderr =~ "no entry missing"
    assert {:ok, []} = FeedbackStore.list_feedback(feedback_store)
  end
end
