if Code.ensure_loaded?(ExRatatui.CodeBlock) do
  defmodule Lemieux.TUI.ReplayRows do
    @moduledoc """
    Builds a transcript in newest-first chunks. The rows within each chunk
    are chronological. A tool announcement or child has a slot in the list:
    its result can change that slot without copying the prefix or scanning
    through earlier answers. The final pass resolves the slots in order.
    """

    alias Lemieux.TUI.ToolText

    @typep slot :: non_neg_integer() | {:child, String.t()}
    @type t :: %{
            chunks: [[term()] | slot()],
            slots: %{optional(slot()) => [term()]},
            tasks: %{optional(String.t()) => MapSet.t(slot())}
          }

    @doc false
    @spec new() :: t()
    def new, do: %{chunks: [], slots: %{}, tasks: %{}}

    @doc false
    @spec append(t(), list()) :: t()
    def append(rows, []), do: rows
    def append(rows, chunk), do: %{rows | chunks: [chunk | rows.chunks]}

    @doc "Transform only the latest ordinary chunk. Never update a tool or child slot."
    @spec update_last(rows :: t(), project :: (list() -> list())) :: t()
    def update_last(%{chunks: [chunk | older]} = rows, project) when is_list(chunk),
      do: %{rows | chunks: [project.(chunk) | older]}

    def update_last(rows, _project), do: rows

    @doc false
    @spec last(t()) :: term()
    def last(%{chunks: []}), do: nil
    def last(%{chunks: [head | _]} = rows), do: List.last(resolve(rows, head))

    @doc false
    @spec chronological(t()) :: list()
    def chronological(rows),
      do: rows.chunks |> Enum.reverse() |> Enum.flat_map(&resolve(rows, &1))

    defp resolve(_rows, chunk) when is_list(chunk), do: chunk
    defp resolve(rows, slot), do: Map.fetch!(rows.slots, slot)

    @doc "Reserves a fresh slot even for a call ID reused in a later wave."
    @spec announce(t(), list()) :: {t(), non_neg_integer()}
    def announce(rows, chunk) do
      # Group headings belong to all calls in the group. Keep them outside
      # the slot that a single result can change.
      {headings, details} = Enum.split_while(chunk, &is_nil(ToolText.call_id(&1)))
      slot = map_size(rows.slots)
      {rows |> append(headings) |> put(slot, details), slot}
    end

    @doc false
    @spec update_call(t(), non_neg_integer(), list()) :: t()
    def update_call(rows, slot, chunk), do: put(rows, slot, chunk)

    @doc "A replacement moves to the result position, unlike an in-place update."
    @spec replace_call(t(), non_neg_integer(), list()) :: t()
    def replace_call(rows, slot, chunk), do: rows |> put(slot, []) |> append(chunk)

    @doc false
    @spec child(t(), map()) :: t()
    def child(rows, child) do
      key = {:child, child.id}

      update =
        case Map.get(rows.slots, key) do
          nil -> child
          [{:subagent_child, existing}] -> merge_child(existing, child)
        end

      put(rows, key, [{:subagent_child, update}])
    end

    # Results carry status but omit the brief recorded with the spawn.
    defp merge_child(existing, update) do
      Map.merge(existing, update, fn
        _key, kept, nil -> kept
        _key, _kept, replacement -> replacement
      end)
    end

    @doc false
    @spec complete_tasks(t(), [map()]) :: t()
    def complete_tasks(rows, results) do
      Enum.reduce(results, rows, fn result, rows ->
        Enum.reduce(Map.get(rows.tasks, result["name"], []), rows, fn slot, rows ->
          update_in(rows.slots[slot], &ToolText.complete_tasks(&1, [result]))
        end)
      end)
    end

    defp put(rows, key, chunk) do
      chunks = if Map.has_key?(rows.slots, key), do: rows.chunks, else: [key | rows.chunks]

      tasks =
        Enum.reduce(chunk, rows.tasks, fn
          {:tool_task, _id, name, _summary, _status}, tasks when is_binary(name) ->
            Map.update(tasks, name, MapSet.new([key]), &MapSet.put(&1, key))

          _row, tasks ->
            tasks
        end)

      %{rows | chunks: chunks, slots: Map.put(rows.slots, key, chunk), tasks: tasks}
    end
  end
end
