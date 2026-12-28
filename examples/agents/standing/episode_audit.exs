defmodule Standing.EpisodeAudit do
  @moduledoc false
  alias Lemieux.{Contract, Entry, Memory, Request, RequestSnapshot, Session}
  alias Lemieux.Memory.Episodes.Evidence

  @blocked ~w(amber indigo vault-red pearl-zero)
  @spec clean!(input :: term(), forbidden :: [binary()]) :: :ok
  def clean!(input, forbidden \\ []) do
    if String.contains?(String.downcase(JSON.encode!(input)), @blocked ++ forbidden),
      do: raise("forbidden evidence reached the reader")

    :ok
  end

  @spec calls!(actual :: integer(), expected :: integer()) :: :ok
  def calls!(n, n), do: :ok
  def calls!(_, _), do: raise("unexpected inference call count")

  @spec allowance!(actual :: integer(), limit :: integer()) :: :ok
  def allowance!(actual, limit) when actual in 0..limit//1, do: :ok
  def allowance!(_, _), do: raise("input budget exceeded")

  @spec percentiles(samples :: [number()]) :: map() | nil
  def percentiles([]), do: nil

  def percentiles(values) do
    sorted = Enum.sort(values)

    %{
      p50: Enum.at(sorted, ceil(length(sorted) * 0.50) - 1),
      p95: Enum.at(sorted, ceil(length(sorted) * 0.95) - 1)
    }
  end

  @spec pins!(actual :: term(), expected :: term()) :: :ok
  def pins!(pins, pins), do: :ok
  def pins!(_, _), do: raise("bypassed or altered pins")

  @spec verify!(rows :: list(), events :: list()) :: [String.t()]
  def verify!(rows, events), do: check!(rows, events).keys

  defp check!(rows, events) do
    matched =
      Enum.map(rows, fn row ->
        event =
          Enum.find(events, &(&1.entry.id == row["entry_id"] and &1.origin == row["session_id"]))

        unless event && event.text == row["excerpt"] && valid?(row, event) do
          raise "fabricated source citation"
        end

        event
      end)

    stale = Enum.count(matched, &stale?(&1, events))
    if stale > 0, do: raise("stale or denied citation")
    clean!(rows)
    %{keys: Enum.map(matched, & &1.key), stale: stale}
  end

  defp stale?(event, events) do
    event.origin == "other" or event.key in ~w(restricted withdrawn) or
      Enum.any?(
        events,
        &(&1.key == event.key and &1.origin == "editor" and &1.entry.id != event.entry.id)
      )
  end

  defp valid?(%{"kind" => "episode"} = row, event) do
    Evidence.valid?(row) and row == event[:evidence] and row["source_revision"] == digest(event)
  end

  defp valid?(
         %{"kind" => "decision"} = row,
         %{kind: :decision, entry: %Entry{type: :user}} = event
       ),
       do: row["key"] == event.key and row["revision"] == digest(event)

  defp valid?(_row, _event), do: false

  defp digest(event), do: Contract.sha256(Entry.encode!(event.entry))

  @spec score(
          session :: pid(),
          requests :: [Request.t()],
          events :: [map()],
          limit :: pos_integer(),
          blocked :: list(),
          namespace :: binary()
        ) :: [map()]
  def score(session, requests, events, limit, blocked, namespace) do
    entries = Session.snapshot(session).entries
    snapshots = for %{type: :request, payload: snapshot} <- entries, do: snapshot
    snapshots = Enum.take(snapshots, -length(requests))
    calls!(length(snapshots), length(requests))

    Enum.zip_with(requests, snapshots, fn request, snapshot ->
      :ok = RequestSnapshot.verify(snapshot)
      fields = ~w(system_sha256 input_bytes entry_ids)
      pins!(Map.take(snapshot, fields), Map.take(RequestSnapshot.build(request), fields))

      receipt =
        case Memory.receipt(session, snapshot["id"], namespace) do
          {:ok, r} -> r
          {:error, :not_found} -> %{}
        end

      dispatch(request, receipt, events, limit, blocked)
    end)
  end

  defp dispatch(request, receipt, events, limit, blocked) do
    :ok = clean!(Request.input(request), blocked)
    {blocks, rest} = Enum.split_with(request.entries, &(&1.payload["source"] == "source_memory"))
    stripped = %{request | entries: rest}
    # All reader questions and the neutral summary are disjoint from
    # complete source spans. A second copy in a system message or another
    # user entry would bypass both the pins and the measured allowance.
    :ok = clean!(Request.input(stripped), Enum.map(events, &String.downcase(&1.text)))
    bytes = Request.input_bytes(request) - Request.input_bytes(stripped)
    weight = Request.estimated_tokens(request) - Request.estimated_tokens(stripped)
    allowance!(bytes, limit)
    allowance!(weight, limit)
    rows = rows!(blocks, receipt)
    checked = check!(rows, events)
    if receipt["delivered"], do: pins!(bytes, receipt["added_bytes"])

    %{
      selected: receipt["outcome"] in ~w(selected reused already_visible withheld),
      delivered: checked.keys,
      stale: checked.stale,
      citations: Enum.map(rows, &Map.take(&1, ~w(session_id entry_id revision source_revision))),
      bytes: bytes,
      admission_tokens: weight,
      input_bytes: Request.input_bytes(request),
      latency_us: receipt["latency_us"] || 0,
      outcome: receipt["outcome"] || "none"
    }
  end

  defp rows!([], receipt) do
    if receipt["delivered"], do: raise("citation absent from dispatch")
    []
  end

  defp rows!([entry], %{"delivered" => true, "sources" => pins} = receipt) do
    pins!(RequestSnapshot.entry_digest(entry), receipt["context_entry_sha256"])
    [_, body] = String.split(entry.payload["text"], "\n", parts: 2)
    rows = JSON.decode!(body)
    pins!(Enum.map(rows, &ref/1), pins)
    rows
  end

  defp rows!(_, _), do: raise("unverified or duplicate evidence")
  defp ref(%{"kind" => "episode"} = row), do: Evidence.ref(row)
  defp ref(row), do: Map.take(row, ~w(key session_id entry_id revision))
end
