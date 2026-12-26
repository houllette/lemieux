defmodule Lemieux.Memory.Episodes.ContractTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Contract, Entry}
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.Local

  @moduletag :tmp_dir
  @attrs %{id: "export", task: "job17", tags: ["weekly"], related: ["client-33"]}

  setup c do
    opts = [scope: "project-a", max_records: 8]
    opts = if c.durable, do: Keyword.put(opts, :path, Path.join(c.tmp_dir, "history")), else: opts
    server = start_supervised!({Local, opts})
    grant = grant(server)
    %{server: server, opts: opts, reader: grant, writer: grant, tmp_dir: c.tmp_dir}
  end

  # Shard receipts key a test by file, module and name. Give the adapter
  # a place in the name so both runs can be verified independently.
  for backend <- [:memory, :journal] do
    describe "#{backend}" do
      @describetag durable: backend == :journal

      test "an approved external occurrence keeps its own identity and exact span", c do
        text = String.duplicate("étude ", 150)
        range = [byte_size(text) + 1, byte_size(text)]
        meta = %{"canonical" => true, "attribution" => "user", "authored_ranges" => [range]}

        source =
          Entry.new(:user, %{"text" => text <> " " <> text},
            id: "remote-88",
            meta: meta,
            at: ~U[2026-12-08 13:59:57.007Z]
          )

        writer = grant(c.server, external: true)

        approved =
          {"stream-2", source,
           %{kind: :decision, excerpt: text, range: range, locator: "00:31.20"}}

        assert {:ok, ver} = Episodes.put(writer, @attrs, [approved])
        assert {:ok, ^ver} = Episodes.put(writer, @attrs, [approved])
        reader = reopen(c)
        at = DateTime.to_unix(source.at)

        assert {:ok, [pin]} =
                 Episodes.search(reader, %{
                   from: at,
                   to: at,
                   related: ["client-33"],
                   task: "job17",
                   tags: ["weekly"]
                 })

        assert pin["source_revision"] == Contract.sha256(Entry.encode!(source))
        assert pin["episode_revision"] == ver
        assert pin["session_id"] == "stream-2" and pin["entry_id"] == "remote-88"
        assert pin["occurred_at"] == "2026-12-08T13:59:57.007Z"
        assert pin["range"] == range and pin["locator"] == "00:31.20"
        assert pin["attribution"] == "user" and pin["event"] == "decision"
        refute Map.has_key?(pin, "excerpt")
        assert {:ok, [%{"excerpt" => ^text}]} = Episodes.fetch(reader, [pin])

        for query <- [
              %{from: at + 1},
              %{to: at - 1},
              %{task: "job18"},
              %{related: ["unknown"]},
              %{tags: ["other"]}
            ] do
          assert {:ok, []} = Episodes.search(reader, query)
        end
      end

      test "out-of-order replacement, redelivery and withdrawal never revive a predecessor", c do
        old = decision("amber", 0)
        replacement = decision("quartz", 1)
        {:ok, previous} = Episodes.revision(c.writer, @attrs, [old])
        assert [] = search(c.reader)
        correction = Map.put(@attrs, :supersedes, [previous])
        assert {:ok, current} = Episodes.put(c.writer, correction, [replacement])
        assert {:ok, ^previous} = Episodes.put(c.writer, @attrs, [old])
        [pin] = search(c.reader)
        assert {:ok, [%{"excerpt" => "quartz"}]} = Episodes.fetch(c.reader, [pin])
        assert :ok = Episodes.forget(c.writer, current)
        assert :ok = Episodes.forget(c.writer, current)
        assert {:ok, ^current} = Episodes.put(c.writer, correction, [replacement])
        reader = reopen(c)
        assert [] = search(reader)
        assert {:error, _} = Episodes.fetch(reader, [pin])
      end

      test "competing heads require explicit resolution, including after expiry", c do
        assert {:ok, a} = Episodes.put(c.writer, @attrs, [decision("first", 0)])
        [pin] = search(c.reader)
        assert {:ok, b} = Episodes.put(c.writer, @attrs, [decision("second", 1)])
        assert [] = search(c.reader)
        assert {:error, _} = Episodes.fetch(c.reader, [pin])
        fix = Map.merge(@attrs, %{supersedes: [a, b], expires_at: 1})
        assert {:ok, _} = Episodes.put(c.writer, fix, [decision("third", 2)])
        assert [] = search(reopen(c))
      end

      test "permissions precede ranking, and an exact fetch is ordered and atomic", c do
        first = decision("export log", 1)
        last = decision("export log quartz", 2)
        assert {:ok, _} = Episodes.put(c.writer, @attrs, [first, last])
        reader = reopen(c)
        [a, b] = search(reader)

        assert {:ok, [%{"excerpt" => "export log quartz"}, %{"excerpt" => "export log"}]} =
                 Episodes.fetch(reader, [b, a])

        restricted = %{
          reader
          | authorize: fn
              :read, ref -> if ref["entry_id"] == b["entry_id"], do: :deny, else: :allow
              _, _ -> :allow
            end
        }

        assert {:ok, [^a]} = Episodes.search(restricted, %{text: "export log quartz"}, limit: 1)
        assert {:error, _} = Episodes.fetch(restricted, [a, b])
        assert {:error, _} = Episodes.fetch(restricted, [a], radius: 1)

        assert {:error, _} =
                 Episodes.fetch(reader, [a, Map.put(b, "revision", String.duplicate("f", 64))])

        assert {:error, _} = Episodes.fetch(reader, [b, b])
        assert {:error, _} = Episodes.fetch(%{reader | epoch: "new"}, [a])
        assert {:error, _} = Episodes.search(%{reader | scope: "project-b"}, %{task: "job17"})
        assert {:error, _} = Episodes.fetch(%{reader | max_bytes: 2}, [a])
      end

      test "validation and capacity failures leave the last complete change visible", c do
        {origin, entry, attrs} = decision("amber", 0)
        assert {:ok, _} = Episodes.put(c.writer, @attrs, [{origin, entry, attrs}])

        assert {:error, _} =
                 Episodes.put(c.writer, @attrs, [
                   {origin, %{entry | payload: %{"text" => "amber!"}}, attrs}
                 ])

        for seq <- 1..7 do
          assert {:ok, _} = Episodes.put(c.writer, %{id: "id-#{seq}"}, [decision("ok", seq)])
        end

        assert {:error, :capacity} = Episodes.put(c.writer, %{id: "over"}, [decision("over", 8)])
        reader = reopen(c)
        assert [_] = search(reader)
        assert {:ok, []} = Episodes.search(reader, %{text: "over"})
      end

      test "correction edges stay inside one logical history and survive a partial prune", c do
        assert {:ok, a} = Episodes.put(c.writer, @attrs, [decision("amber", 0)])
        unrelated = %{id: "other", supersedes: [a]}
        assert {:ok, _} = Episodes.put(c.writer, unrelated, [decision("other", 1)])
        assert [_] = search(c.reader)

        replacement = put_elem(decision("quartz", 0), 0, "second")
        assert {:ok, _} = Episodes.put(c.writer, Map.put(@attrs, :supersedes, [a]), [replacement])
        assert :ok = Episodes.prune(c.writer, %{"second" => 0})
        reader = reopen(c)
        assert [] = search(reader)

        assert {:error, :pruned} =
                 Episodes.put(reader, Map.put(@attrs, :supersedes, [a]), [replacement])

        assert {:ok, 0, %{}} = Episodes.references(reader, "second")
      end

      test "forgetting one competing head does not silently resolve the conflict", c do
        assert {:ok, a} = Episodes.put(c.writer, @attrs, [decision("old", 0)])
        assert {:ok, b} = Episodes.put(c.writer, @attrs, [decision("new", 1)])
        assert :ok = Episodes.forget(c.writer, a)
        assert :ok = Episodes.prune(c.writer, %{"source" => 0})
        reader = reopen(c)
        assert [] = search(reader)

        assert {:ok, _} =
                 Episodes.put(reader, Map.put(@attrs, :supersedes, [a, b]), [decision("fixed", 2)])

        assert [_] = search(reader)
      end

      test "a literal prefix cannot invent a shorter name on update or recovery", c do
        source = decision("Yorkshire freight", 0)
        {:ok, rev} = Episodes.put(c.writer, @attrs, [source])
        {:ok, first} = Episodes.summarize(c.writer, rev, %{text: "York", generator: "excerpt"})
        assert {:ok, []} = Episodes.search(c.reader, %{text: "York"})
        assert {:ok, [pin]} = Episodes.search(c.reader, %{text: "Yorkshire freight"})

        {:ok, second} =
          Episodes.summarize(c.writer, rev, %{
            text: "coastal road",
            generator: "label",
            previous: first
          })

        assert {:ok, [^pin]} = Episodes.search(c.reader, %{text: "coastal road"})

        {:ok, _} =
          Episodes.summarize(c.writer, rev, %{
            text: "York",
            generator: "excerpt",
            previous: second
          })

        reader = reopen(c)
        assert {:ok, []} = Episodes.search(reader, %{text: "York"})
        assert {:ok, []} = Episodes.search(reader, %{text: "coastal road"})
        assert {:ok, [^pin]} = Episodes.search(reader, %{text: "Yorkshire freight"})
      end

      test "a prefix of any source cannot attach a partial word to a sibling span", c do
        sources = [decision("Stansted delivery", 1), decision("County pass for Yorkshire", 2)]
        assert {:ok, rev} = Episodes.put(c.writer, @attrs, sources)
        assert {:ok, [county]} = Episodes.search(c.reader, %{text: "Yorkshire"})

        assert {:ok, first} =
                 Episodes.summarize(c.writer, rev, %{text: "road trip", generator: "label"})

        assert {:ok, [_, _]} = Episodes.search(c.reader, %{text: "road trip"})

        assert {:ok, shortened} =
                 Episodes.summarize(c.writer, rev, %{
                   previous: first,
                   text: "County pass for York",
                   generator: "excerpt"
                 })

        assert {:ok, []} = Episodes.search(c.reader, %{text: "York"})
        assert {:ok, []} = Episodes.search(c.reader, %{text: "County York"}, mode: :automatic)
        assert {:ok, [^county]} = Episodes.search(c.reader, %{text: "County pass"})
        reader = reopen(c)
        assert {:ok, []} = Episodes.search(reader, %{text: "York"})
        assert {:ok, []} = Episodes.search(reader, %{text: "Stansted York"}, mode: :automatic)
        assert {:ok, [^county]} = Episodes.search(reader, %{text: "County pass"})

        assert {:ok, _} =
                 Episodes.summarize(reader, rev, %{
                   previous: shortened,
                   text: "ticket office",
                   generator: "label"
                 })

        assert {:ok, [_, _]} = Episodes.search(reader, %{text: "ticket office"})
        assert {:ok, []} = Episodes.search(reader, %{text: "road trip"})
      end

      test "changing one hint preserves shared terms and unrelated source postings", c do
        {:ok, a} = Episodes.put(c.writer, %{id: "east"}, [decision("pale blue", 0)])
        {:ok, b} = Episodes.put(c.writer, %{id: "west"}, [decision("amber", 1)])
        attrs = %{text: "harbour", generator: "alias"}
        {:ok, digest} = Episodes.summarize(c.writer, a, attrs)
        {:ok, _} = Episodes.summarize(c.writer, b, attrs)
        assert {:ok, [_, _]} = Episodes.search(c.reader, %{text: "harbour"})

        assert {:ok, _} =
                 Episodes.summarize(
                   c.writer,
                   a,
                   Map.merge(attrs, %{text: "ridge", previous: digest})
                 )

        reader = reopen(c)
        assert {:ok, [%{"episode_id" => "west"}]} = Episodes.search(reader, %{text: "harbour"})
        assert {:ok, [%{"episode_id" => "east"}]} = Episodes.search(reader, %{text: "ridge"})
        assert {:ok, [%{"episode_id" => "east"}]} = Episodes.search(reader, %{text: "blue"})
      end

      test "a hint is versioned separately, requires every contributor and never becomes a quote",
           c do
        assert {:ok, rev} =
                 Episodes.put(c.writer, @attrs, [decision("first", 1), decision("second", 2)])

        attrs = %{generator: "host:v1", text: "export error"}
        assert {:ok, hint} = Episodes.summarize(c.writer, rev, attrs)
        assert {:ok, ^hint} = Episodes.summarize(c.writer, rev, attrs)
        replacement = %{attrs | text: "secret quartz"}
        assert {:error, :stale} = Episodes.summarize(c.writer, rev, replacement)
        assert {:ok, _} = Episodes.summarize(c.writer, rev, Map.put(replacement, :previous, hint))
        reader = reopen(c)
        assert {:ok, []} = Episodes.search(reader, %{text: attrs.text})
        assert {:ok, [a, b]} = Episodes.search(reader, %{text: replacement.text})

        assert {:ok, [%{"excerpt" => "first"}, %{"excerpt" => "second"}]} =
                 Episodes.fetch(reader, [a, b])

        restricted = %{
          reader
          | authorize: fn
              :read, ^b -> :deny
              _, _ -> :allow
            end
        }

        assert {:ok, []} = Episodes.search(restricted, %{text: replacement.text})
        assert :ok = Episodes.forget(reader, rev)
        assert {:error, :stale} = Episodes.summarize(reader, rev, attrs)
        assert {:ok, []} = Episodes.search(reader, %{text: replacement.text})
      end

      test "dialogue, tool observations and outcomes keep distinct provenance", c do
        assistant =
          Entry.new(:assistant, %{"content" => [%{"type" => "text", "text" => "checking"}]},
            meta: %{"canonical" => true, "attribution" => "assistant", "played" => true}
          )

        check =
          Entry.new(:tool_result, %{"name" => "check", "output" => "ok"},
            seq: 1,
            meta: %{"canonical" => true, "attribution" => "tool"}
          )

        dialogue = %{kind: :dialogue, excerpt: "checking"}
        outcome = %{kind: :outcome, excerpt: "ok", workspace_revision: "v2"}
        writer = grant(c.server, external: true, tools: ["check"])

        for {entry, attrs} <- [
              {assistant, %{dialogue | kind: :decision}},
              {%{assistant | meta: Map.put(assistant.meta, "played", false)}, dialogue},
              {%{
                 check
                 | payload: Map.put(check.payload, "metadata", %{"evidence_origin" => "derived"})
               }, outcome},
              {%{check | payload: Map.put(check.payload, "name", "other")}, outcome},
              {check, Map.delete(outcome, :workspace_revision)},
              {check, %{outcome | kind: :decision}}
            ] do
          assert {:error, :invalid_episode} =
                   Episodes.put(writer, @attrs, [{"origin", entry, attrs}])
        end

        assert {:ok, _} =
                 Episodes.put(writer, Map.put(@attrs, :outcome, "run-2"), [
                   {"origin", assistant, dialogue},
                   {"origin", check, outcome}
                 ])

        reader = reopen(c)

        assert {:ok, [%{"attribution" => "assistant"}]} =
                 Episodes.search(reader, %{kind: :dialogue})

        assert {:ok,
                [%{"attribution" => "tool", "source_workspace" => "v2", "outcome" => "run-2"}]} =
                 Episodes.search(reader, %{kind: :outcome})

        assert {:ok, []} = Episodes.search(reader, %{kind: :decision})
      end

      test "ranking abstains on ties and weak matches, and rejects a concurrent change", c do
        assert {:ok, rev} = Episodes.put(c.writer, @attrs, [decision("export report", 0)])
        assert {:ok, _} = Episodes.put(c.writer, %{id: "other"}, [decision("export report", 1)])
        reader = reopen(c)

        for text <- ["export", "export report", "export report archives nightly"] do
          assert {:ok, []} = Episodes.search(reader, %{text: text}, mode: :automatic)
        end

        racing = %{
          reader
          | authorize: fn
              :read, _ ->
                assert :ok = Episodes.forget(reader, rev)
                :allow

              _, _ ->
                :allow
            end
        }

        assert {:error, :stale} = Episodes.search(racing, %{task: @attrs.task})
        assert {:ok, [_]} = Episodes.search(reader, %{text: "export report"}, mode: :automatic)
        assert [] = search(reader)
      end

      test "callers can only narrow the grant and capture readiness is independent", c do
        assert {:ok, _} = Episodes.put(c.writer, @attrs, [decision("amber", 0)])
        reader = reopen(c)
        [pin] = search(reader)
        pending = %{reader | ready: fn -> false end}
        assert {:error, :capture_pending} = Episodes.search(pending, %{task: @attrs.task})
        assert {:error, :capture_pending} = Episodes.fetch(pending, [pin])
        assert {:error, :capture_pending} = Episodes.references(pending, "source")
        assert {:error, _} = Episodes.fetch(reader, nil, radius: 1)

        for query <- [
              %{},
              %{text: nil},
              %{tags: []},
              %{from: 4, to: 3},
              %{scope: "other"},
              %{tags: ["a", "a"]}
            ] do
          assert {:error, :invalid_query} = Episodes.search(reader, query)
        end

        assert {:error, :invalid_query} = Episodes.search(reader, %{task: @attrs.task}, limit: 9)
        assert [^pin] = search(reader)
      end

      test "a pruned correction still retires a predecessor from a late writer", c do
        old = decision("amber", 0)
        assert {:ok, previous} = Episodes.revision(c.writer, @attrs, [old])
        replacement = put_elem(decision("quartz", 0), 0, "editor")

        assert {:ok, _} =
                 Episodes.put(c.writer, Map.put(@attrs, :supersedes, [previous]), [replacement])

        assert :ok = Episodes.prune(c.writer, %{"editor" => 0})
        reader = reopen(c)
        assert {:ok, ^previous} = Episodes.put(reader, @attrs, [old])
        assert [] = search(reader)
      end

      test "batch verification checks pins atomically against one generation via Local.verify/3",
           c do
        assert function_exported?(Local, :verify, 3)

        assert {:ok, rev_a} = Episodes.put(c.writer, %{id: "a"}, [decision("alpha", 0)])
        assert {:ok, _} = Episodes.put(c.writer, %{id: "b"}, [decision("beta", 1)])
        assert {:ok, rev_gone} = Episodes.put(c.writer, %{id: "gone"}, [decision("gamma", 2)])
        assert {:ok, rev_old} = Episodes.put(c.writer, %{id: "rep"}, [decision("old", 3)])
        assert {:ok, _} = Episodes.put(c.writer, %{id: "denied"}, [decision("secret", 4)])
        assert {:ok, _} = Episodes.put(c.writer, %{id: "tampered"}, [decision("delta", 5)])

        {:ok, [pin_a]} = Episodes.search(c.reader, %{id: "a"})
        {:ok, [pin_b]} = Episodes.search(c.reader, %{id: "b"})
        {:ok, [pin_gone]} = Episodes.search(c.reader, %{id: "gone"})
        {:ok, [pin_old]} = Episodes.search(c.reader, %{id: "rep"})
        {:ok, [pin_denied]} = Episodes.search(c.reader, %{id: "denied"})
        {:ok, [pin_tampered]} = Episodes.search(c.reader, %{id: "tampered"})

        assert :ok = Episodes.forget(c.writer, rev_gone)

        assert {:ok, _} =
                 Episodes.put(c.writer, %{id: "rep", supersedes: [rev_old]}, [
                   decision("new", 6)
                 ])

        reader = reopen(c)
        {:ok, [pin_new]} = Episodes.search(reader, %{id: "rep"})

        tampered = Map.put(pin_tampered, "revision", String.duplicate("0", 64))

        missing = %{
          "key" => String.duplicate("a", 64),
          "revision" => String.duplicate("b", 64)
        }

        restricted = %{
          reader
          | authorize: fn
              :read, ^pin_denied -> :deny
              _, _ -> :allow
            end
        }

        claims = [
          pin_a,
          pin_gone,
          pin_old,
          pin_denied,
          tampered,
          missing,
          pin_new,
          pin_b
        ]

        assert Episodes.verified(restricted, claims) == [pin_a, pin_new, pin_b]

        # A concurrent write during per-pin authorization invalidates the entire batch.
        racing = %{
          reader
          | authorize: fn
              :read, ^pin_b ->
                assert :ok = Episodes.forget(reader, rev_a)
                :allow

              _, _ ->
                :allow
            end
        }

        assert Episodes.verified(racing, [pin_a, pin_b]) == []

        {Local, server} = reader.backend

        wrong_scope = %{
          scope: "other",
          binding: Episodes.binding_digest(reader),
          permit: fn _ -> true end
        }

        assert {:error, :unauthorized} =
                 Local.verify(server, wrong_scope, [{pin_b["key"], pin_b["revision"]}])
      end
    end
  end

  defp decision(text, seq) do
    {"source", Entry.new(:user, %{"text" => text}, seq: seq), %{kind: :decision, excerpt: text}}
  end

  defp grant(server, extra \\ []) do
    opts = [
      backend: {Local, server},
      scope: "project-a",
      epoch: "first",
      authorize: fn _, _ -> :allow end
    ]

    {:ok, grant} = Episodes.new(Keyword.merge(opts, extra))
    grant
  end

  defp reopen(%{durable: false} = c), do: c.reader

  defp reopen(c) do
    stop_supervised!(Local)
    grant(start_supervised!({Local, c.opts}))
  end

  defp search(grant) do
    assert {:ok, pins} = Episodes.search(grant, %{task: "job17"})
    pins
  end
end
