defmodule Lemieux.Feedback.Store.JSONLTest do
  use ExUnit.Case, async: true

  alias Lemieux.Feedback
  alias Lemieux.Feedback.Store
  alias Lemieux.Feedback.Store.JSONL

  @moduletag :tmp_dir

  test "appends revisions and reloads them without changing order or raw text", context do
    store = JSONL.new(context.tmp_dir)
    feedback = feedback()

    assert :ok = Store.append(store, feedback)

    assert {:ok, revised} =
             Feedback.revise(
               feedback,
               %{
                 "created_by" => "human",
                 "confidence" => 1.0,
                 "questions_asked" => 0
               },
               status: :triaged
             )

    assert :ok = Store.append(store, revised)
    assert {:ok, [first, second]} = Store.read(store, feedback.id)
    assert [first.revision, second.revision] == [1, 2]
    assert first.raw_text == second.raw_text
    assert {:ok, ^second} = Store.latest(JSONL.new(context.tmp_dir), feedback.id)
    assert {:ok, [id]} = Store.list_feedback(store)
    assert id == feedback.id
  end

  test "rejects a revision that rewrites the immutable raw feedback", context do
    store = JSONL.new(context.tmp_dir)
    feedback = feedback()
    assert :ok = Store.append(store, feedback)

    rewritten = %{feedback | revision: 2, raw_text: "different"}
    assert {:error, :raw_text_changed} = Store.append(store, rewritten)
  end

  test "reads and appends refuse broken revision chains on disk", %{tmp_dir: dir} do
    store = JSONL.new(dir)
    first = feedback()
    path = Path.join(dir, first.id <> ".jsonl")
    {:ok, second} = Feedback.revise(first, %{"note" => "triage"})
    {:ok, third} = Feedback.revise(second, %{"note" => "classification"})

    for history <- [
          [],
          [second],
          [first, first],
          [first, %{second | revision: 2.0}],
          [first, third],
          [first, %{second | id: "fb_other"}],
          [first, %{second | raw_text: "replacement"}],
          [first, %{second | provenance: Map.put(first.provenance, "entry_id", "other")}],
          [first, %{second | actor: %{"type" => "model", "id" => "other"}}],
          [first, %{second | created_at: DateTime.add(first.created_at, 60)}]
        ] do
      bytes = Enum.map_join(history, "", &(Feedback.encode!(&1) <> "\n"))
      File.write!(path, bytes)
      assert {:error, _} = Store.read(store, first.id)
      assert {:error, _} = Store.latest(store, first.id)
      assert {:error, _} = Store.append(store, third)
      assert File.read!(path) == bytes
    end
  end

  test "appending to a complete last line without a newline preserves both records", %{
    tmp_dir: dir
  } do
    store = JSONL.new(dir)
    first = feedback()
    path = Path.join(dir, first.id <> ".jsonl")
    File.write!(path, Feedback.encode!(first))
    {:ok, second} = Feedback.revise(first, %{"note" => "triage"})
    assert :ok = Store.append(store, second)
    assert {:ok, [^first, ^second]} = Store.read(store, first.id)
  end

  test "an existing record belongs to the id on the file", %{tmp_dir: dir} do
    store = JSONL.new(dir)
    File.write!(Path.join(dir, "fb_other.jsonl"), Feedback.encode!(feedback()) <> "\n")
    assert {:error, _} = Store.read(store, "fb_other")
  end

  test "a revision cannot move the original timestamp or reattribute the observation", context do
    store = JSONL.new(context.tmp_dir)
    first = feedback()
    :ok = Store.append(store, first)
    {:ok, second} = Feedback.revise(first, %{"note" => "triage"})

    assert {:error, _} =
             Store.append(store, %{second | created_at: DateTime.add(first.created_at, 1)})

    assert {:error, _} =
             Store.append(store, %{second | actor: %{"type" => "model", "id" => "other"}})

    assert {:ok, [^first]} = Store.read(store, first.id)
  end

  test "a literal ledger path selects only that source and preserves lexical order", %{
    tmp_dir: dir
  } do
    store = JSONL.new(Path.join(dir, "source[1]"))
    other = JSONL.new(Path.join(dir, "source1"))
    assert {:ok, []} = Store.list_feedback(store)
    :ok = Store.append(other, %{feedback() | id: "fb_elsewhere"})
    :ok = Store.append(store, %{feedback() | id: "fb_second"})
    :ok = Store.append(store, %{feedback() | id: "fb_first"})
    File.write!(Path.join([dir, "source[1]", "fb_extra.jsonl.bak"]), "ignored")
    File.write!(Path.join([dir, "source[1]", "notes.jsonl"]), "ignored")
    assert {:ok, ["fb_first", "fb_second"]} = Store.list_feedback(store)
  end

  test "listing errors cannot masquerade as an empty ledger", %{tmp_dir: dir} do
    path = Path.join(dir, "feedback")
    File.write!(path, "")
    assert {:error, :enotdir} = Store.list_feedback(JSONL.new(path))
  end

  test "a linked feedback file cannot import or rewrite a different ledger", %{tmp_dir: dir} do
    store = JSONL.new(dir)
    first = feedback()
    foreign = Path.join(dir, "foreign.jsonl")
    original = Feedback.encode!(first) <> "\n"
    File.write!(foreign, original)
    File.ln_s!(foreign, Path.join(dir, first.id <> ".jsonl"))
    {:ok, second} = Feedback.revise(first, %{"note" => "triage"})
    assert {:error, _} = Store.read(store, first.id)
    assert {:error, _} = Store.append(store, second)
    assert File.read!(foreign) == original
  end

  defp feedback do
    {:ok, feedback} =
      Feedback.new("run the formatter", %{
        "host" => "standalone",
        "tenant_id" => "local",
        "project_id" => "project",
        "session_id" => "session",
        "entry_id" => "entry"
      })

    feedback
  end
end
