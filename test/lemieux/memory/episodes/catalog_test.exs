defmodule Lemieux.Memory.Episodes.CatalogTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Contract, Entry}
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.{Catalog, Event, Local, Query}

  @moduletag :tmp_dir
  @policy %{external: false, tools: []}
  @day1 ~U[2026-12-01 12:00:00Z]
  @day2 ~U[2026-12-02 12:00:00Z]
  @day3 ~U[2026-12-03 12:00:00Z]
  @day4 ~U[2026-12-04 12:00:00Z]

  test "supersede and prune cycles beyond limit * 8 keep retired bounded and admit writes", %{
    tmp_dir: dir
  } do
    limit = 4
    cycles = limit * 8 + 8
    first = episode(%{id: "item", task: "job"}, [decision("rev-0", 0, @day1)])
    assert {:ok, catalog} = Catalog.change(%Catalog{}, {:put, first}, limit)

    {final_catalog, final_rev} =
      Enum.reduce(1..cycles, {catalog, first["revision"]}, fn n, {acc, prev} ->
        next =
          episode(
            %{id: "item", task: "job", supersedes: [prev]},
            [decision("rev-#{n}", n, @day1)]
          )

        assert {:ok, acc} = Catalog.change(acc, {:put, next}, limit)
        assert {:ok, acc} = Catalog.change(acc, {:prune, %{"origin" => n - 1}}, limit)
        assert MapSet.size(acc.retired) == 0
        assert map_size(acc.records) == 1
        {acc, next["revision"]}
      end)

    assert final_catalog.heads["item"] == MapSet.new([final_rev])

    # Exercise the same > limit * 8 cycle through a durable Local backend.
    path = Path.join(dir, "history")
    server = start_supervised!({Local, scope: "bounded", path: path, max_records: limit})

    {:ok, grant} =
      Episodes.new(
        backend: {Local, server},
        scope: "bounded",
        epoch: "v1",
        authorize: fn _, _ -> :allow end
      )

    assert {:ok, initial} =
             Episodes.put(grant, %{id: "item", task: "job"}, [decision("step-0", 0, @day1)])

    last =
      Enum.reduce(1..cycles, initial, fn n, prev ->
        assert {:ok, current} =
                 Episodes.put(grant, %{id: "item", task: "job", supersedes: [prev]}, [
                   decision("step-#{n}", n, @day1)
                 ])

        assert :ok = Episodes.prune(grant, %{"origin" => n - 1})
        current
      end)

    assert {:ok, [pin]} = Episodes.search(grant, %{id: "item"})
    assert pin["episode_revision"] == last
  end

  test "incremental summary, clear_summary, forget, and superseding put match a full rebuild" do
    limit = 32

    r1 =
      episode(
        %{id: "alpha", task: "job-1", tags: ["t1"], related: ["rel-1"]},
        [decision("quartz copper first", 0, @day1), decision("quartz second", 1, @day1)]
      )

    r_other =
      episode(
        %{id: "other", task: "job-2", tags: ["t2"]},
        [decision("quartz silver", 2, @day2)]
      )

    assert {:ok, catalog} = Catalog.change(%Catalog{}, {:put, r1}, limit)
    assert {:ok, catalog} = Catalog.change(catalog, {:put, r_other}, limit)
    assert_matches_rebuild(catalog, limit)

    # Add summary hint incrementally.
    h1 = hint(r1["revision"], "falcon beacon")
    assert {:ok, catalog} = Catalog.change(catalog, {:summary, h1}, limit)
    assert_matches_rebuild(catalog, limit)
    assert search_ids(catalog, %{text: "falcon beacon"}) == ["alpha", "alpha"]

    # Replace summary hint incrementally.
    h2 = hint(r1["revision"], "aurora compass", h1["revision"])
    assert {:ok, catalog} = Catalog.change(catalog, {:summary, h2}, limit)
    assert_matches_rebuild(catalog, limit)
    assert search_ids(catalog, %{text: "falcon beacon"}) == []
    assert search_ids(catalog, %{text: "aurora compass"}) == ["alpha", "alpha"]

    # Clear summary hint incrementally.
    assert {:ok, catalog} =
             Catalog.change(catalog, {:clear_summary, r1["revision"], h2["revision"]}, limit)

    assert_matches_rebuild(catalog, limit)
    assert search_ids(catalog, %{text: "aurora compass"}) == []
    assert search_ids(catalog, %{text: "copper"}) == ["alpha"]

    # Re-add hint, then supersede r1 with r2 on another day.
    h3 = hint(r1["revision"], "nebula signal")
    assert {:ok, catalog} = Catalog.change(catalog, {:summary, h3}, limit)

    r2 =
      episode(
        %{id: "alpha", task: "job-1", supersedes: [r1["revision"]]},
        [decision("obsidian replacement", 3, @day3)]
      )

    assert {:ok, catalog} = Catalog.change(catalog, {:put, r2}, limit)
    assert_matches_rebuild(catalog, limit)
    refute Map.has_key?(catalog.summaries, r1["revision"])
    assert search_ids(catalog, %{text: "nebula signal"}) == []
    assert search_ids(catalog, %{text: "copper"}) == []
    assert search_ids(catalog, %{text: "obsidian"}) == ["alpha"]
    # Day 1 has no remaining episodes; date-only query must succeed with [].
    assert search_ids(catalog, %{from: DateTime.to_unix(@day1), to: DateTime.to_unix(@day1)}) ==
             []

    # Cross-id supersedes must not unindex r2.
    r_cross =
      episode(
        %{id: "unrelated", task: "job-3", supersedes: [r2["revision"]]},
        [decision("topaz note", 4, @day3)]
      )

    assert {:ok, catalog} = Catalog.change(catalog, {:put, r_cross}, limit)
    assert_matches_rebuild(catalog, limit)
    assert search_ids(catalog, %{text: "obsidian"}) == ["alpha"]

    # Forget an episode with an active summary and verify shared words survive on r_other.
    r3 = episode(%{id: "ephemeral", task: "job-4"}, [decision("quartz temporary", 5, @day4)])
    assert {:ok, catalog} = Catalog.change(catalog, {:put, r3}, limit)
    h4 = hint(r3["revision"], "zephyr alias")
    assert {:ok, catalog} = Catalog.change(catalog, {:summary, h4}, limit)
    assert {:ok, catalog} = Catalog.change(catalog, {:forget, r3["revision"]}, limit)
    assert_matches_rebuild(catalog, limit)
    assert search_ids(catalog, %{text: "zephyr alias"}) == []
    assert search_ids(catalog, %{text: "temporary"}) == []
    assert search_ids(catalog, %{text: "quartz"}) == ["other"]

    assert search_ids(catalog, %{from: DateTime.to_unix(@day4), to: DateTime.to_unix(@day4)}) ==
             []

    # Out-of-order arrival: late predecessor must not be indexed.
    ooo_old = episode(%{id: "ooo", task: "job-5"}, [decision("stale predecessor", 6, @day4)])

    ooo_new =
      episode(
        %{id: "ooo", task: "job-5", supersedes: [ooo_old["revision"]]},
        [decision("fresh successor", 7, @day4)]
      )

    assert {:ok, catalog} = Catalog.change(catalog, {:put, ooo_new}, limit)
    assert {:ok, catalog} = Catalog.change(catalog, {:put, ooo_old}, limit)
    assert_matches_rebuild(catalog, limit)
    assert search_ids(catalog, %{text: "stale predecessor"}) == []
    assert search_ids(catalog, %{text: "fresh successor"}) == ["ooo"]
  end

  defp assert_matches_rebuild(catalog, limit) do
    assert {:ok, rebuilt} =
             Catalog.restore(
               catalog.records,
               catalog.summaries,
               catalog.floors,
               catalog.retired,
               limit
             )

    assert catalog.postings == rebuilt.postings
    assert catalog.days == rebuilt.days
    assert catalog.keys == rebuilt.keys
    assert catalog.summaries == rebuilt.summaries
    assert catalog.heads == rebuilt.heads
    assert catalog.retired == rebuilt.retired
    assert catalog.owners == rebuilt.owners
  end

  defp search_ids(catalog, filters) do
    {:ok, query} = Query.new(filters, [], 16)

    catalog
    |> Catalog.candidates(String.duplicate("1", 64), query)
    |> Enum.map(& &1.pin["episode_id"])
    |> Enum.sort()
  end

  defp episode(attrs, sources) do
    assert {:ok, record} = Event.build(@policy, attrs, sources)
    record
  end

  defp decision(text, seq, at) do
    {"origin", Entry.new(:user, %{"text" => text}, seq: seq, at: at),
     %{kind: :decision, excerpt: text}}
  end

  defp hint(revision, text, previous \\ nil) do
    base = %{
      "episode_revision" => revision,
      "generator" => "test:v1",
      "text" => text,
      "previous" => previous
    }

    Map.put(base, "revision", Contract.digest(base))
  end
end
