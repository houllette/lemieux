defmodule Lemieux.Extensions.Continuity.LocalFocus do
  @moduledoc false

  alias Lemieux.Extensions.AgentMemory.Tool
  alias Lemieux.Extensions.Retrieval
  alias Lemieux.Memory
  alias Lemieux.Memory.Focus
  alias Lemieux.Session

  # Rank in the same bounded worker as the final read. Filter denied keys
  # before measuring ambiguity. An omitted message is eligible only when
  # this session actually summarized it since the last clear.
  @doc "Finds supporting local memory among the entries visible to this session."
  @spec select(query :: String.t(), context :: map(), agent :: map(), visible :: MapSet.t()) ::
          term()
  def select(query, ctx, agent, visible) do
    memory = Memory.local({:session, ctx.session}, ctx.session_id, :read_only)
    grant = Tool.search_grant(agent.tool, memory, "session", ctx)

    with true <- eligible?(agent, query, ctx) and Focus.eligible?(query),
         {:ok, rows} <- Memory.list(grant) do
      case choose(rows, query, ctx.session, agent, visible) do
        :miss -> project(agent, query, ctx)
        selected -> selected
      end
    else
      false -> :skip
      error -> error
    end
  end

  defp eligible?(%{tool: %{controls: %{eligible?: check}}}, text, ctx),
    do: ctx.current_input.source in [:unknown, :direct_interactive] and check.(text)

  defp eligible?(_, _, _), do: true

  defp choose(rows, query, session, agent, visible) do
    decisions = Enum.filter(rows, &(&1["kind"] == "decision"))
    check = get_in(agent.tool.controls, [:session_supported?])

    case Focus.choose(decisions, query) do
      {:ok, row} ->
        checkpoint(row, query, session, check, visible)

      :skip when is_function(check) and length(decisions) > 1 ->
        {:error, :ambiguous}

      other ->
        other
    end
  end

  defp checkpoint(row, query, session, check, visible) do
    id = row["entry_id"]

    cond do
      is_function(check) and MapSet.member?(visible, id) -> {:error, :visible}
      Session.summarized_entry_ids(session, [id]) == [] -> :skip
      is_nil(check) or check.(row, query) -> Retrieval.pins([row])
      true -> {:abstain, :unsupported, :skipped, nil}
    end
  end

  defp project(%{automatic: false}, query, _), do: {:episodes, %{text: query}}

  defp project(%{tool: %{controls: %{automatic_search: select}}}, _, _),
    do: {:automatic, select}

  # A search-only encoder stays out of automatic matching.
  defp project(%{tool: tool}, query, ctx) do
    args = %{"action" => "search", "lifetime" => "project", "query" => query}
    grant = Tool.search_grant(tool, Tool.durable(tool), "project", ctx)

    with true <- Retrieval.permitted?(tool, args, ctx),
         {:ok, rows} <- Memory.list(grant),
         {:ok, row} <- project_decision(rows, query),
         {:ok, keys, versions} <- Retrieval.pins([row]) do
      {:ok, keys, versions, %{project: grant, via: "project"}}
    else
      :miss -> {:episodes, %{text: query}}
      :skip -> {:error, :conflict}
      false -> :deny
      error -> error
    end
  end

  defp project_decision(rows, query) do
    exact = query |> String.trim() |> String.downcase()
    decisions = Enum.filter(rows, &(&1["kind"] == "decision"))

    case Enum.find(decisions, &(&1["key"] == exact)) do
      nil -> Focus.choose(decisions, query)
      row -> {:ok, row}
    end
  end
end
