defmodule Lemieux.Extensions.Continuity.Delivery do
  @moduledoc false
  alias Lemieux.Extensions.AgentMemory.Tool
  alias Lemieux.Extensions.Continuity.{Dependencies, EpisodeReader, Redaction}
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Memory.Episodes
  alias Lemieux.RepositoryContext.Worker

  @max_sources 128
  @check "continuity_delivery_pins"

  # Selection can race a correction after the initial projection. Carry
  # only the affected pins on transient entries. A new winning source
  # cannot make an answer quoting the displaced source safe to send.
  @doc "Marks the entry with the references and binding used for delivery."
  @spec mark(entry :: struct(), references :: term(), binding :: binary() | nil) :: struct()
  def mark(entry, refs, binding) when is_list(refs) and is_binary(binding) do
    pins = Enum.flat_map(refs, &pin/1)

    case pins do
      [] ->
        entry

      pins ->
        %{entry | meta: Map.put(entry.meta, @check, %{"pins" => pins, "binding" => binding})}
    end
  end

  def mark(entry, _, _), do: entry

  defp pin(%{"kind" => "episode"} = ref), do: [Map.take(ref, ~w(key revision))]
  defp pin(%{"store" => "project"} = ref), do: [ref]
  defp pin(_), do: []

  @doc "Confirms which memory references survived into the outgoing request."
  @spec confirm(request :: struct(), context :: map(), policy :: map()) :: struct()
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
           {project, episodes} = Enum.split_with(pins, &(&1["store"] == "project")),
           {:ok, valid} <- check_episodes(policy.episodes, id, episodes) do
        current = Enum.filter(project, &valid_project?(policy.agent_memory, &1))
        {SourceMemory.grant_digest(id, grant), MapSet.new(current ++ valid)}
      end
    end

    if remaining > 0, do: Worker.run(work, remaining)
  end

  defp check_episodes(_, _, []), do: {:ok, []}

  defp check_episodes(%{reader: reader}, id, pins) do
    with {:ok, history} <- EpisodeReader.reader(reader, id),
         valid = Episodes.verified(history, pins),
         :ok <- EpisodeReader.current(reader, id, history),
         do: {:ok, Enum.map(valid, &Map.take(&1, ~w(key revision)))}
  end

  defp check_episodes(_, _, _), do: :error

  defp valid_project?(%{tool: %{mode: :project} = tool}, pin) do
    Dependencies.check_project(Tool.durable(tool), pin) == [pin]
  end

  defp valid_project?(_, _), do: false

  defp checked(entry, valid) do
    {check, meta} = Map.pop(entry.meta, @check)
    result = %{entry | meta: meta}
    if is_nil(check) or confirmed?(check, valid), do: result, else: Redaction.replace(result)
  end

  defp confirmed?(%{"binding" => binding, "pins" => pins}, {:ok, {binding, %MapSet{} = valid}})
       when is_list(pins),
       do: Enum.all?(pins, &MapSet.member?(valid, &1))

  defp confirmed?(_, _), do: false
end
