defmodule Lemieux.Extensions.SourceMemory.Capture.Group do
  @moduledoc false

  alias Lemieux.{Entry, Store, Transcript}
  alias Lemieux.Memory.Episodes

  @doc "Projects a grouped source at its transcript position."
  @spec project(state :: map(), origin :: String.t(), entry :: Entry.t(), position :: integer()) ::
          :ok | {:error, term()}
  def project(state, origin, entry, position) do
    case state.approve.(origin, entry) do
      :skip ->
        :ok

      {:keep, attrs, span} ->
        commit(state.episodes, attrs, [{origin, entry, span, position}])

      {:episode, attrs, spans} when length(spans) in 1..8 ->
        grouped(state, origin, {entry, position}, attrs, spans)

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_capture_decision}
    end
  end

  defp grouped(state, origin, {entry, position} = boundary, attrs, spans) do
    with {:ok, entries} <- committed(state, origin),
         ^boundary <- entries[entry.id] do
      group =
        for {id, span} <- spans,
            {source, seq} <- [entries[id]],
            seq <= position,
            do: {origin, source, span, seq}

      if length(group) == length(spans),
        do: commit(state.episodes, attrs, group),
        else: {:error, :invalid_group}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_group}
    end
  end

  defp committed(%{replay: entries}, _), do: {:ok, entries}

  defp committed(state, origin) do
    with {:ok, entries} <- Store.read(state.store, origin),
         :ok <- Transcript.validate(entries),
         do: {:ok, sources(entries)}
  end

  # During replay build this once. An approval cannot reattribute a
  # copied prefix or reach ahead to an entry beyond its commit boundary.
  @doc "Indexes the grouped sources found in transcript entries."
  @spec sources(entries :: [Entry.t()]) :: map()
  def sources(entries) do
    entries
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn
      {%{type: :fork}, _}, _ -> %{}
      {entry, _} = source, acc -> Map.put(acc, entry.id, source)
    end)
  end

  defp commit(writer, attrs, group) do
    case Episodes.put(writer, attrs, group) do
      {:ok, _} -> :ok
      {:error, :pruned} -> :ok
      error -> error
    end
  end
end
