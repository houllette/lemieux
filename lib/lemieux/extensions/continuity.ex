defmodule Lemieux.Extensions.Continuity do
  @moduledoc """
  Opt-in session continuity for an embedding host. Mount this extension after
  configuring the harness's compaction strategy. Managed cuts carry bounded
  provenance. Both ordinary requests and the next summarizer recheck earlier
  dependencies, including the original references behind inherited summaries.
  A missing grant, incomplete capture or an unverified legacy summary cannot
  establish a valid dependency.

  Supply a local `:authorize` callback receiving the session ID. Return
  `{:ok, scope, epoch, workspace_revision_or_nil}` only for a current authenticated
  grant over this session or return `:deny`. Never call the session from the
  callback. It is also used during synchronous compaction projections. Pass
  the host-supervised `Lemieux.Extensions.SourceMemory.Capture` as `:capture`
  when projecting passively approved evidence. Session memory checkpoints
  are read directly from the transcript.

  Removing a source affects future projections. Historical transcripts,
  previous requests and backups remain subject to host retention.
  """
  @behaviour Lemieux.Extension

  alias Lemieux.Compaction
  alias Lemieux.Extensions.AgentMemory
  alias Lemieux.Extensions.Continuity.Strategy
  alias Lemieux.Harness.Validation

  @impl true
  def init(opts) do
    with {:ok, opts} <-
           Keyword.validate(opts, [:authorize, :agent_memory, capture: nil, timeout_ms: 150]),
         true <- is_function(opts[:authorize], 1) and opts[:timeout_ms] in 1..10_000,
         {:ok, agent} <- agent(opts[:agent_memory]) do
      {:ok, Map.put(Map.new(opts), :agent_memory, agent)}
    else
      _ -> {:error, :invalid_continuity_configuration}
    end
  end

  defp agent(nil), do: {:ok, nil}
  defp agent(opts) when is_list(opts), do: AgentMemory.init(opts)
  defp agent(_), do: :error

  @impl true
  def apply(harness, policy) do
    strategy = Validation.strategy!(harness.compaction || Compaction, :compaction, Compaction)

    harness =
      if policy.agent_memory, do: AgentMemory.apply(harness, policy.agent_memory), else: harness

    %{harness | compaction: {Strategy, %{strategy: strategy, policy: policy}}}
  end

  @impl true
  def describe(policy),
    do: %{"capture" => not is_nil(policy.capture), "timeout_ms" => policy.timeout_ms}
end
