defmodule Lemieux.Extensions.Continuity.Strategy do
  @moduledoc false
  @behaviour Lemieux.Compaction

  alias Lemieux.Extensions.Continuity.Projection

  @impl true
  def snapshot(%{policy: policy, strategy: {module, state}}, entries, context) do
    inner =
      if function_exported?(module, :snapshot, 3),
        do: module.snapshot(state, own_history(entries), context),
        else: state

    %{
      strategy: {module, inner},
      view: Projection.new(policy, entries, context),
      focused?: not is_nil(policy.focus) or policy.keys != []
    }
  end

  @impl true
  def prepare_summary(%{view: view, strategy: strategy}, elder) do
    with {:ok, checked, provenance} <- Projection.prepare(view, elder),
         do: prepare_inner(strategy, checked, provenance)
  end

  defp prepare_inner({module, state}, checked, provenance) do
    if function_exported?(module, :prepare_summary, 2) do
      with {:ok, filtered, inner} <- module.prepare_summary(state, checked),
           do: {:ok, filtered, Map.put(provenance, "strategy", inner)}
    else
      {:ok, checked, provenance}
    end
  end

  @impl true
  def plan(%{strategy: {module, state}}, entries, opts),
    do: module.plan(state, entries, opts)

  @impl true
  def applied(%{strategy: {module, state}, view: view}, entries, opts),
    do: Projection.filter(view, module.applied(state, own_history(entries), opts))

  @impl true
  def conversation?(%{strategy: {module, state}}, entries),
    do: module.conversation?(state, own_history(entries))

  @impl true
  def summary(%{view: %{previous: nil}}, _entries), do: nil

  def summary(%{strategy: {module, state}}, entries),
    do: module.summary(state, own_history(entries))

  @impl true
  def sections(%{strategy: {module, state}}, summary), do: module.sections(state, summary)

  @impl true
  def instructions(%{strategy: {module, state}}, previous, opts),
    do: module.instructions(state, previous, opts)

  @impl true
  # A derived summary can quote a source verbatim or paraphrase it. With a
  # task selector, inserting the summary before selection would bypass both
  # abstention and the evidence allowance. It remains available to the next
  # authorized summarizer. Independent summaries keep their usual framing.
  def with_summary(
        %{
          focused?: true,
          view: %{previous: %{"provenance" => %{"sources" => [_ | _]}}},
          strategy: {module, state}
        },
        system,
        _summary
      ),
      do: module.with_summary(state, system, nil)

  def with_summary(%{strategy: {module, state}}, system, summary),
    do: module.with_summary(state, system, summary)

  # A child has no authority over the parent's managed tail or its summary.
  defp own_history(entries) do
    case Enum.find_index(Enum.reverse(entries), &(&1.type == :fork)) do
      nil -> entries
      count -> Enum.take(entries, -count)
    end
  end
end
