defmodule Lemieux.Extensions.Continuity.EpisodeHistory do
  @moduledoc false

  alias Lemieux.Contract
  alias Lemieux.Extensions.Continuity.EpisodeReader
  alias Lemieux.Extensions.Continuity.Redaction
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.{Event, Evidence}
  alias Lemieux.RepositoryContext.Worker

  @max_sources 128
  @check "continuity_episode_pins"

  # Only pins enter the verification task. In particular, a search result,
  # a tool's output and a generated answer never become original evidence.
  @spec claims(config :: map() | nil, current :: [map()]) :: list()
  def claims(nil, _), do: []

  def claims(_, current) do
    current
    |> Stream.flat_map(&sources/1)
    |> Stream.filter(&pinned?/1)
    |> Stream.map(&Map.take(&1, ~w(key revision)))
    |> Stream.uniq()
    |> Enum.take(@max_sources)
  end

  defp sources(%{
         type: :extension_state,
         payload: %{"namespace" => "continuity.recall", "value" => %{"sources" => refs}}
       })
       when is_list(refs), do: refs

  defp sources(%{type: :tool_result, payload: %{"structured_content" => %{"matches" => refs}}})
       when is_list(refs), do: refs

  defp sources(%{type: :compaction, payload: %{"provenance" => %{"sources" => refs}}})
       when is_list(refs), do: refs

  defp sources(_), do: []

  defp pinned?(%{"kind" => "episode", "key" => key, "revision" => rev}),
    do: Event.digest?(key) and Event.digest?(rev)

  defp pinned?(_), do: false

  @spec verify(config :: map() | nil, id :: String.t(), claims :: list(), grant :: String.t()) ::
          {:ok, String.t(), integer(), map()} | {:error, term()}
  def verify(nil, _, _, grant), do: {:ok, grant, -1, %{}}

  def verify(%{reader: reader}, id, claims, grant) do
    with {:ok, history} <- EpisodeReader.reader(reader, id),
         {:ok, floor, local} <- Episodes.references(history, id),
         refs = Enum.reduce(claims, local, &verify_pin(&1, &2, history)),
         :ok <- EpisodeReader.current(reader, id, history) do
      digest = Contract.sha256([grant, Episodes.binding_digest(history)])
      {:ok, digest, floor, refs}
    end
  end

  # A revoked pin invalidates only its dependent answers. The lookup key
  # includes the episode revision and ordinal. Never join another origin's
  # event ID directly to a local message that happens to have that ID.
  defp verify_pin(pin, refs, history) do
    case Episodes.fetch(history, [pin]) do
      {:ok, [row]} -> Map.put(refs, {:episode, pin["key"]}, [Evidence.ref(row)])
      _ -> refs
    end
  end

  # Selection can race a correction after the initial projection. Carry
  # only the affected pins on transient entries. A new winning source
  # cannot make an answer quoting the displaced source safe to send.
  @spec mark(entry :: struct(), references :: term(), binding :: binary() | nil) :: struct()
  def mark(entry, refs, binding) when is_list(refs) and is_binary(binding) do
    pins = for ref <- refs, pinned?(ref), do: Map.take(ref, ~w(key revision))

    case pins do
      [] ->
        entry

      pins ->
        %{entry | meta: Map.put(entry.meta, @check, %{"pins" => pins, "binding" => binding})}
    end
  end

  def mark(entry, _, _), do: entry

  @spec confirm(request :: struct(), context :: map(), policy :: map()) :: struct()
  def confirm(request, _, %{episodes: nil}), do: request

  def confirm(request, ctx, policy) do
    checks =
      for entry <- request.entries,
          %{"pins" => pins} when is_list(pins) <- [entry.meta[@check]],
          do: pins

    if checks == [] do
      request
    else
      pins = checks |> Stream.concat() |> Stream.uniq() |> Enum.take(@max_sources)
      valid = confirm_pins(policy, ctx.session_id, pins, ctx.projection_started_at)
      entries = Enum.map(request.entries, &checked(&1, valid))
      Redaction.audit(%{request | entries: entries})
    end
  end

  defp confirm_pins(policy, id, pins, start) do
    remaining = policy.timeout_ms - div(System.monotonic_time(:microsecond) - start, 1000)

    work = fn ->
      with {:ok, _, _, _} = grant <- policy.authorize.(id),
           true <- SourceMemory.valid_grant?(grant),
           {:ok, history} <- EpisodeReader.reader(policy.episodes.reader, id),
           valid = Enum.filter(pins, &match?({:ok, [_]}, Episodes.fetch(history, [&1]))),
           :ok <- EpisodeReader.current(policy.episodes.reader, id, history) do
        {SourceMemory.grant_digest(id, grant), MapSet.new(valid)}
      end
    end

    if remaining > 0, do: Worker.run(work, remaining)
  end

  defp checked(entry, valid) do
    {check, meta} = Map.pop(entry.meta, @check)
    result = %{entry | meta: meta}
    if is_nil(check) or confirmed?(check, valid), do: result, else: Redaction.replace(result)
  end

  defp confirmed?(%{"binding" => binding, "pins" => pins}, {:ok, {binding, %MapSet{} = valid}})
       when is_list(pins),
       do: Enum.all?(pins, &MapSet.member?(valid, &1))

  defp confirmed?(_, _), do: false

  @spec prune(refs :: map(), recent :: [map()], floor :: integer()) :: map()
  def prune(refs, _, -1), do: refs

  def prune(refs, recent, floor) do
    # A pruned batch no longer carries its source IDs. Withhold the entire
    # retired prefix using physical positions, including legacy transcripts.
    recent
    |> Enum.reverse()
    |> Enum.take(floor + 1)
    |> Enum.reduce(refs, &Map.put(&2, &1.id, :withheld))
  end
end
