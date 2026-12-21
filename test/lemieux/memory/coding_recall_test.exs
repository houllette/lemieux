defmodule Lemieux.Memory.CodingRecallTest do
  use ExUnit.Case, async: true
  alias Lemieux.{Entry, Memory}
  alias Lemieux.Memory.{Episodes, Focus, Search}

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    server = start_supervised!({Episodes.Local, scope: "repo"})

    {:ok, history} =
      Episodes.new(
        scope: "repo",
        epoch: "v1",
        backend: {Episodes.Local, server},
        authorize: fn _, _ -> :allow end
      )

    {:ok, project} = Memory.new(directory: tmp, scope: {:project, "repo"})
    %{history: history, project: project}
  end

  defp save(c, key, text) do
    user = Entry.new(:user, %{"text" => text})

    {:ok, _} =
      Episodes.put(c.history, %{id: key}, [{"writer", user, %{kind: :decision, excerpt: text}}])

    {:ok, _} = Memory.record(c.project, {"writer", user}, %{key: key, excerpt: text})
  end

  defp match(c, query, expected) do
    assert {:ok, pins} = Episodes.search(c.history, %{text: query}, mode: :automatic)
    assert Enum.map(pins, & &1["episode_id"]) == expected, query
    assert {:ok, rows} = Search.select(c.project, query, [min_score: 1.0], :automatic)
    assert Enum.map(rows, & &1["key"]) == expected, query
    {:ok, all} = Memory.list(c.project)

    if expected == [] do
      refute match?({:ok, _}, Focus.choose(all, query)), query
    else
      assert {:ok, row} = Focus.choose(all, query), query
      assert row["key"] in expected
    end
  end

  test "path, arity and compound identifiers disambiguate similar source text", c do
    save(c, "first", "Keep retries in lib/jobs/cache_worker.ex near CacheWorker.deliver/2.")
    save(c, "second", "Keep retries in lib/cache/jobs_worker.ex near CacheWorker.deliver/3.")
    match(c, "retries lib/jobs/cache_worker.ex", ["first"])
    match(c, "CacheWorker.deliver/2 retries", ["first"])
    match(c, "deliver/3 retries", ["second"])
    match(c, "lib/admin/cache_worker.ex retries", [])
    match(c, "CacheWorker.deliver/1 retries", [])
    match(c, "cache worker retries", [])

    assert {:ok, [row]} =
             Episodes.search(c.history, %{text: "lib/jobs/cache_worker.ex"}, limit: 1)

    assert row["episode_id"] == "first"
    assert {:ok, [first | _]} = Memory.search(c.project, "lib/jobs/cache_worker.ex")
    assert first["key"] == "first"
  end

  test "job identity is not satisfied by an unrelated retry count", c do
    save(c, "build", "For job 18 allow 17 retries.")
    match(c, "job 17 retries", [])
    match(c, "job #18 retries", ["build"])
    match(c, "job 18 retries", ["build"])
  end

  test "a qualified module and snake case spelling refer to a common symbol", c do
    save(c, "jobs", "LedgerWriter uses the transaction queue.")
    match(c, "ledger_writer queue", ["jobs"])
    match(c, "LedgerWriter queues", ["jobs"])
    match(c, "queue transactions", ["jobs"])
  end

  test "a standing policy cannot establish when its last execution happened", c do
    save(c, "release", "Production releases use a signed tag.")
    match(c, "production releases", ["release"])

    for query <- [
          "When was the last production release?",
          "How often do production releases use a signed tag?",
          "When did production releases use a signed tag?"
        ] do
      match(c, query, [])
      assert {:ok, [_]} = Episodes.search(c.history, %{text: query})
    end
  end

  test "measurements, exceptions, other scopes and numeric conflicts require explicit search",
       c do
    save(c, "paper", "Print job 42 with letter paper for parcel labels.")

    for query <- [
          "parcel labels statistics",
          "how many parcel labels?",
          "parcel labels exceptions",
          "who owns parcel labels?",
          "parcel labels live status",
          "parcel labels now",
          "different project parcel labels",
          "parcel labels in another workspace",
          "job 43 parcel labels",
          "replace parcel labels",
          "parcel labels currently",
          "change parcel labels"
        ] do
      match(c, query, [])
      assert {:ok, [%{"episode_id" => "paper"}]} = Episodes.search(c.history, %{text: query})
    end

    match(c, "job 42 parcel labels", ["paper"])
  end
end
