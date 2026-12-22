defmodule Lemieux.Extensions.Continuity.ProjectFocus do
  @moduledoc false

  alias Lemieux.Contract
  alias Lemieux.Extensions.AgentMemory.Tool
  alias Lemieux.Extensions.Continuity.{EpisodeReader, EpisodeTool}
  alias Lemieux.Extensions.{Retrieval, SourceMemory}

  # Only a session miss can reach the host's combined selector. Both
  # searches and every candidate's read must pass the ordinary tool policy.
  # A visible decision can veto an insertion but cannot itself be restored.
  @doc "Invokes the project selector within the current memory policy."
  @spec select(selector :: function(), text :: String.t(), context :: map(), policy :: map()) ::
          term()
  def select(select, text, ctx, policy) do
    tool = policy.agent_memory.tool
    target = Tool.durable(tool)
    narrow = &Tool.search_grant(tool, &1, "project", ctx)
    search = EpisodeReader.tool(policy, :search)
    args = %{"action" => "search", "lifetime" => "project", "query" => text}
    filters = EpisodeTool.arguments(%{text: text, kind: :decision})

    authorize = fn ->
      if policy.authorize.(ctx.session_id) == ctx.recall_grant and
           Retrieval.permitted?(tool, args, ctx) and Retrieval.permitted?(search, filters, ctx),
         do: :ok,
         else: {:error, :unauthorized}
    end

    with :ok <- authorize.(),
         {:ok, grant} <- EpisodeReader.reader(policy.episodes.reader, ctx.session_id) do
      history =
        grant
        |> EpisodeReader.earlier(Map.put(ctx, :local_checkpoints, true), policy.visible)
        |> EpisodeTool.search_grant(search.config, ctx, ctx.recall_grant)

      access = %{
        memory: narrow.(target),
        list_keys: fn -> tool.controls.automatic_keys.(target, narrow) end,
        history: history,
        authorize: authorize,
        session: ctx.session,
        visible: policy.visible,
        probe?: probe?(ctx),
        deadline: ctx.projection_started_at + policy.timeout_ms * 1000
      }

      selected = select.(text, access)
      prepare(selected, access, grant, Contract.digest(filters), ctx, policy)
    end
  end

  # A retry can revalidate a previously selected paraphrase. Never
  # reconsider a suggestion or a miss for delivery. The planner checks
  # the exact previous pins and SourceMemory checks confirmed dispatch.
  defp probe?(%{retry: nil}), do: true

  defp probe?(ctx) do
    match?(
      {:ok, %{"support" => "corroborated", "sources" => [_]}},
      SourceMemory.receipt(ctx.session, "continuity.recall")
    )
  end

  defp prepare({:ok, pin, support, check}, access, grant, digest, ctx, policy) do
    with {:ok, keys, pins, selected} <- bind(pin, access.memory, grant, digest, ctx, policy) do
      verify = fn -> verify(access, grant, ctx.session_id, policy.episodes.reader, check) end
      {:ok, keys, pins, Map.merge(selected, %{support: support, verify: verify})}
    end
  end

  defp prepare(other, _, _, _, _, _), do: other

  defp verify(access, grant, id, reader, check) do
    with :ok <- access.authorize.(),
         :ok <- EpisodeReader.current(reader, id, grant),
         do: check.()
  end

  defp bind(%{"kind" => "episode"} = pin, _, grant, digest, ctx, policy) do
    EpisodeReader.selection([pin], grant, {digest, nil}, ctx, policy)
  end

  defp bind(%{"kind" => "decision"} = pin, memory, _, _, _, _) do
    {:ok, keys, versions} = Retrieval.pins([pin])
    {:ok, keys, versions, %{project: memory, via: "project"}}
  end
end
