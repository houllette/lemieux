defmodule Lemieux.Extensions.Continuity.LocalFocus do
  @moduledoc false

  alias Lemieux.Extensions.AgentMemory.Tool
  alias Lemieux.Extensions.Retrieval
  alias Lemieux.Memory
  alias Lemieux.Memory.{Focus, Search}
  alias Lemieux.Session

  # Rank in the same bounded worker as the final read. Filter denied keys
  # before measuring ambiguity. An omitted message is eligible only when
  # this session actually summarized it since the last clear.
  @spec select(query :: String.t(), context :: map(), agent :: map()) :: term()
  def select(query, ctx, agent) do
    memory = Memory.local({:session, ctx.session}, ctx.session_id, :read_only)
    grant = Tool.search_grant(agent.tool, memory, "session", ctx)

    with true <- Focus.eligible?(query),
         {:ok, rows} <- Memory.list(grant) do
      case choose(rows, query, ctx.session) do
        :miss -> project(agent, query, ctx)
        selected -> selected
      end
    else
      false -> :skip
      error -> error
    end
  end

  defp choose(rows, query, session) do
    decisions = Enum.filter(rows, &(&1["kind"] == "decision"))

    case Focus.choose(decisions, query) do
      {:ok, row} ->
        case Session.summarized_entry_ids(session, [row["entry_id"]]) do
          [_] -> Retrieval.pins([row])
          [] -> :skip
        end

      other ->
        other
    end
  end

  defp project(%{automatic: false}, query, _), do: {:episodes, %{text: query}}

  # Keep the configured encoder for deliberate searches only.
  defp project(%{tool: tool}, query, ctx) do
    args = %{"action" => "search", "lifetime" => "project", "query" => query}
    grant = Tool.search_grant(tool, Tool.durable(tool), "project", ctx)

    with true <- Retrieval.permitted?(tool, args, ctx),
         {:ok, rows} <- Search.select(grant, query, [min_score: 1.0], :automatic),
         {:ok, keys, versions} <- Retrieval.pins(rows) do
      {:ok, keys, versions, %{project: grant, via: "project"}}
    else
      :skip -> {:episodes, %{text: query}}
      false -> :deny
      error -> error
    end
  end
end
