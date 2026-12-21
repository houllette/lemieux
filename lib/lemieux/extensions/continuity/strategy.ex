defmodule Lemieux.Extensions.Continuity.Strategy do
  @moduledoc false
  @behaviour Lemieux.Compaction

  alias Lemieux.Extensions.Continuity.{EpisodeReader, Projection}

  @impl true
  def snapshot(%{policy: policy, strategy: {module, state}}, entries, context) do
    inner =
      if function_exported?(module, :snapshot, 3),
        do: module.snapshot(state, own_history(entries), context),
        else: state

    %{
      strategy: {module, inner},
      view: Projection.new(policy, entries, context),
      selecting?:
        context.purpose == :request and
          (not is_nil(policy.focus) or policy.keys != [] or
             EpisodeReader.automatic?(policy[:episodes]))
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

  # A summary can repeat the constraint or paraphrase it. In an ordinary
  # prompt that would bypass both task selection and its input allowance.
  # The next authorized summarizer can still use a verified summary.
  def summary(
        %{selecting?: true, view: %{previous: %{"provenance" => %{"sources" => [_ | _]}}}},
        _entries
      ),
      do: nil

  def summary(%{strategy: {module, state}}, entries),
    do: module.summary(state, own_history(entries))

  @impl true
  def sections(%{strategy: {module, state}}, summary), do: module.sections(state, summary)

  @impl true
  def instructions(%{strategy: {module, state}}, previous, opts),
    do: module.instructions(state, previous, opts)

  @impl true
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
