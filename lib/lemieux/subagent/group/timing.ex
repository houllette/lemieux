defmodule Lemieux.Subagent.Group.Timing do
  @moduledoc false

  alias Lemieux.Clock
  alias Lemieux.Subagent.Definition
  alias Lemieux.Subagent.Request, as: SubagentRequest

  # The group's own deadline when the caller names none: a ceiling on waiting, not
  # a guard against loops — those are the budgets and the repeat rules — so it is
  # set where a working child never meets it. There is deliberately no runtime
  # maximum above it; the one this replaced was three minutes, could not be raised
  # by any host, and was the clock that killed working scouts.
  @default_group_timeout :timer.hours(1)
  @default_judge_timeout :timer.seconds(60)

  # The shorter of the caller and host allowances sets the group deadline.
  # Record the longest declared child timeout as context. Each child gets its
  # own limit clamped to what remains of the group allowance. The caller's own number is taken as given — a runtime
  # cap it could not raise was the deadline that killed working children — and
  # `deadline_source` still accepts the `"runtime_maximum"` those transcripts
  # recorded.
  @doc "Resolves the hard deadline and records which limit determined it."
  @spec deadline(opts :: keyword(), requests :: [SubagentRequest.t()], clock :: Clock.t()) ::
          map()
  def deadline(opts, requests, clock) do
    requested = Keyword.get(opts, :timeout, @default_group_timeout)
    host = Keyword.get(opts, :deadline_ms, :infinity)
    longest_child = requests |> Enum.map(& &1.definition.timeout) |> Enum.max(fn -> 0 end)

    budget =
      [requested, host]
      |> Enum.filter(&is_integer/1)
      |> Enum.min()
      |> max(1)

    %{
      budget_ms: budget,
      at: Clock.now_ms(clock) + budget,
      source: source(requested, host, budget),
      longest_child_ms: longest_child
    }
  end

  defp source(requested, host, budget) do
    if is_integer(host) and host == budget and host < requested, do: "host", else: "group"
  end

  # Who decides at a soft deadline. `:model` (the default) lets the transcript
  # rules settle the clear cases and asks a model about the rest; `:activity` never
  # asks; `false` arms no checks, leaving the hard deadline as the only clock; a
  # function is the host's own assessor. The judge defaults to the child's own
  # provider and model, because that is the one route the group knows it has.
  @doc "Validates the assessor and configures the soft progress checks."
  @spec progress_policy(opts :: keyword()) :: map()
  def progress_policy(opts) do
    policy = Keyword.get(opts, :progress, [])

    unless Keyword.keyword?(policy) do
      raise ArgumentError, "progress must be a keyword list, got: #{inspect(policy)}"
    end

    assess = Keyword.get(policy, :assess, :model)

    unless assess in [:model, :activity, false] or is_function(assess, 1) do
      raise ArgumentError,
            "progress assess must be :model, :activity, false or a one-argument function, " <>
              "got: #{inspect(assess)}"
    end

    %{
      assess: assess,
      provider: Keyword.get(policy, :provider),
      model: Keyword.get(policy, :model),
      timeout_ms: Keyword.get(policy, :timeout_ms, @default_judge_timeout)
    }
  end

  @doc "Returns the transcript label without persisting a host callback."
  @spec assess_label(policy :: map()) :: String.t()
  def assess_label(%{assess: :model}), do: "model"
  def assess_label(%{assess: :activity}), do: "activity"
  def assess_label(%{assess: false}), do: "none"
  def assess_label(%{assess: _fun}), do: "host"

  # What is left of the composed deadline, which is the ceiling on every child
  # timer. A definition may declare two minutes; if the group has thirty
  # seconds left, the child gets thirty seconds.
  @doc "Returns milliseconds left on the group clock, floored at zero."
  @spec remaining(state :: map()) :: non_neg_integer()
  def remaining(state),
    do: max(state.deadline.at - Clock.now_ms(state.clock), 0)

  @doc "Bounds a child timeout by the remaining group budget."
  @spec child_timeout(state :: map(), definition :: Definition.t()) :: non_neg_integer()
  def child_timeout(state, definition), do: min(definition.timeout, remaining(state))
end
