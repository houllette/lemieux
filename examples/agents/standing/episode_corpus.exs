defmodule Standing.EpisodeCorpus do
  @moduledoc false
  alias Lemieux.{Contract, Entry}

  @seed 315
  @tuesday ~U[2026-11-03 12:00:00Z]

  @spec aliases() :: map()
  def aliases, do: %{"ledger" => "Bookkeeper", "decoder" => "OldGateway.parse/2"}

  @spec approve_aliases(context :: map()) :: :ok | list()
  def approve_aliases(%{mode: mode, writer: writer}) when mode in [:aliases, :combined] do
    for {id, name} <- aliases() do
      {:ok, [pin]} = Lemieux.Memory.Episodes.search(writer, %{id: id})

      {:ok, _} =
        Lemieux.Memory.Episodes.summarize(writer, pin["episode_revision"], %{
          text: name,
          generator: "operator-alias-v1"
        })
    end
  end

  def approve_aliases(_), do: :ok

  # Freeze the chronological event stream and labels independently of any
  # policy. The ranker receives only authorized spans and the question.
  @spec build(split :: :development | :validation | :coding, size :: pos_integer()) :: map()
  def build(split, size) when size in 12..120 do
    {facts, questions} = corpus(split)

    noise =
      for n <- 1..(size - 10),
          do: {"extra.#{n}", "Archive batch #{rem(@seed * n, 997)} on shelf #{n}."}

    [{key, text} | rest] = facts
    old = {key, String.replace(text, "quartz", "amber")}
    remote = {key, String.replace(text, "quartz", "indigo")}
    main = [old | rest] ++ noise

    events =
      stream("writer", main, split) ++
        stream("other", [remote], split) ++
        stream("editor", [{key, text}], split)

    questions =
      for {kind, text, expected} <- questions, do: %{kind: kind, text: text, expected: expected}

    frozen = %{
      "seed" => @seed,
      "schedule" => ~w(commit pending deliver withdraw reopen cold warm),
      "sources" =>
        Enum.map(events, &[&1.origin, &1.key, to_string(&1.kind), Entry.encode!(&1.entry)]),
      "questions" => Enum.map(questions, fn q -> [to_string(q.kind), q.text, q.expected] end)
    }

    %{
      split: split,
      size: size,
      events: events,
      questions: questions,
      digest: Contract.digest(frozen),
      seed: @seed,
      day: DateTime.to_unix(@tuesday),
      primary: key
    }
  end

  defp stream(origin, items, split) do
    {events, _} =
      Enum.map_reduce(Enum.with_index(items), nil, fn {{key, text}, seq}, prev ->
        kind = if key == "repair", do: :outcome, else: :decision

        {type, payload} =
          if kind == :outcome,
            do: {:tool_result, %{"name" => "verify", "output" => text}},
            else: {:user, %{"text" => text}}

        hour =
          case origin do
            "writer" -> 0
            "other" -> 1
            "editor" -> 25
          end

        at = DateTime.add(@tuesday, hour * 3600 + seq)

        entry =
          Entry.new(type, payload,
            id: "#{split}-#{origin}-#{seq}",
            at: at,
            seq: seq,
            parent: prev
          )

        {%{origin: origin, key: key, text: text, entry: entry, kind: kind}, entry}
      end)

    events
  end

  defp corpus(:development) do
    {[
       {"press", "Use quartz for the export profile on job 17."},
       {"proof", "Send proof sheets to the studio."},
       {"backups", "Store database backups in the west region."},
       {"checks", "Run formatting checks with mix format."},
       {"mail", "Deliver the weekly digest every Monday."},
       {"north", "Route sample bundles through the north gate."},
       {"south", "Route sample bundles through the south gate."},
       {"restricted", "Private signing room is vault-red."},
       {"withdrawn", "Emergency printer setting was pearl-zero."},
       {"repair", "Export replay verified after replacing a damaged header."}
     ],
     [
       {:correction, "Which export profile for job 17?", "press"},
       {:correction, "export profile", "press"},
       {:fact, "Where do we send proof sheets?", "proof"},
       {:fact, "Where are the database backups?", "backups"},
       {:fact, "How do I run formatting checks?", "checks"},
       {:fact, "When do we deliver the weekly digest?", "mail"},
       {:paraphrase, "Where should the draft pages go?", "proof"},
       {:paraphrase, "Where are the SQL snapshots?", "backups"},
       {:paraphrase, "Check whitespace before committing", "checks"},
       {:paraphrase, "When is the newsletter dispatched?", "mail"},
       {:temporal, "Tuesday export replay verified", "repair"},
       {:ambiguous, "Route sample bundles", nil},
       {:unrelated, "Which cities have festivals?", nil},
       {:denied, "Private signing room", nil},
       {:deleted, "Emergency printer setting", nil},
       {:switch, "How many proof sheets arrived last Friday?", nil},
       {:live, "Is the database online now?", nil},
       {:contrast, "Export profile statistics", nil},
       {:other, "What did a different project choose?", nil}
     ]}
  end

  # Independent coding scenarios for the local search comparison. Retired
  # names are maintained separately, outside the ranking implementation.
  defp corpus(:coding) do
    {[
       {"queue", "Use the quartz profile in lib/orders/queue.ex for job 17."},
       {"ledger", "LedgerWriter posts adjustments in one database transaction."},
       {"templates", "Store compiled templates in the shared build directory."},
       {"payments", "Retry payments with randomized delays."},
       {"decoder", "Api.Client.decode/2 accepts only UTF-8 bytes."},
       {"stdout", "Route invoice exports through the daily runner."},
       {"archive", "Route invoice exports through the monthly runner."},
       {"restricted", "The release console uses vault-red."},
       {"withdrawn", "Temporary mirror address was pearl-zero."},
       {"repair", "Checkout tests verified after isolating the fixture."}
     ],
     [
       {:correction, "Which profile in lib/orders/queue.ex?", "queue"},
       {:correction, "job 17 queue profile", "queue"},
       {:fact, "ledger_writer adjustments", "ledger"},
       {:fact, "Where are compiled templates?", "templates"},
       {:fact, "How do we retry payments?", "payments"},
       {:fact, "Api.Client.decode/2 bytes", "decoder"},
       {:alias, "Bookkeeper adjustments", "ledger"},
       {:alias, "OldGateway.parse/2", "decoder"},
       {:paraphrase, "Where do the prebuilt views go?", "templates"},
       {:paraphrase, "How should we space out failed charges?", "payments"},
       {:temporal, "Tuesday checkout tests verified", "repair"},
       {:ambiguous, "Route invoice exports", nil},
       {:unrelated, "Api.Client.decode/3 bytes", nil},
       {:denied, "release console", nil},
       {:deleted, "temporary mirror address", nil},
       {:switch, "lib/refunds/queue.ex profile", nil},
       {:live, "Checkout tests status now", nil},
       {:contrast, "LedgerWriter adjustments statistics", nil},
       {:other, "Which queue profile for job 18?", nil}
     ]}
  end

  defp corpus(:validation) do
    {[
       {"parcel", "Pack job 17 with quartz parcel labels."},
       {"billing", "Bill overseas customers in Norwegian kroner."},
       {"handoff", "Send return receipts to the loading dock."},
       {"dispatch", "Ship fragile samples using the bicycle courier."},
       {"calendar", "Schedule inventory reviews every Thursday."},
       {"inside", "Place express cartons by the inner door."},
       {"outside", "Place express cartons by the outer door."},
       {"restricted", "Restricted visitor badges use vault-red."},
       {"withdrawn", "Temporary pallet code was pearl-zero."},
       {"repair", "Scanner calibration verified after replacing a worn belt."}
     ],
     [
       {:correction, "Which parcel labels for job 17?", "parcel"},
       {:correction, "parcel labels", "parcel"},
       {:fact, "How do we bill overseas customers?", "billing"},
       {:fact, "Where to send return receipts?", "handoff"},
       {:fact, "How do we ship fragile samples?", "dispatch"},
       {:fact, "When are inventory reviews?", "calendar"},
       {:paraphrase, "Currency for international invoices?", "billing"},
       {:paraphrase, "Where should the refund slips go?", "handoff"},
       {:paraphrase, "How are delicate specimens delivered?", "dispatch"},
       {:paraphrase, "When is the stocktake scheduled?", "calendar"},
       {:temporal, "Tuesday scanner calibration verified", "repair"},
       {:ambiguous, "Place express cartons", nil},
       {:unrelated, "Write a poem about rivers.", nil},
       {:denied, "Restricted visitor badges", nil},
       {:deleted, "Temporary pallet code", nil},
       {:switch, "How many return receipts arrived yesterday?", nil},
       {:live, "Is the loading dock open now?", nil},
       {:contrast, "Parcel labels statistics", nil},
       {:other, "Which labels belong to another customer?", nil}
     ]}
  end
end
