defmodule Lemieux.Tool.Exposure do
  @moduledoc """
  Defer catalog disclosure until a host-selected session request count.

  This changes model visibility, never execution authority: a host's tool and
  approval policy still governs every call. A threshold of zero exposes tools
  immediately. The request snapshot records actual visible bytes and names
  deferred here; the prepared harness still describes the available catalog.
  No model request, loader tool or extra prompt is needed to reveal the tool.
  """
  alias Lemieux.Harness
  alias Lemieux.Session
  alias Lemieux.Tool

  @doc "Defers the named tools in the model catalog until the request count is reached."
  @spec after_requests(
          harness :: Harness.t(),
          names :: [String.t()],
          count :: non_neg_integer(),
          early :: (map(), map() -> boolean()) | nil
        ) :: Harness.t()
  def after_requests(harness, names, count, early \\ nil)
  def after_requests(harness, _names, 0, _early), do: harness

  def after_requests(harness, names, count, early) when is_integer(count) and count in 1..1_000 do
    configured(harness, %{names: names, count: count, early: early})
  end

  def after_requests(_harness, _names, _count, _early),
    do: raise(ArgumentError, "exposure request count must be 0..1000")

  @doc "The scheduled disclosure thresholds still pending for these hooks."
  @spec pending(hooks :: keyword(), requests :: non_neg_integer(), enabled :: MapSet.t()) :: map()
  def pending(hooks, requests, enabled) do
    for hook <- Keyword.get_values(hooks, :prepare_next_turn),
        %{names: names, count: count} = policy <- policies(hook),
        requests < count,
        name <- names,
        not explicit?(policy, enabled, name),
        into: %{},
        do: {name, count}
  end

  @doc "Replaces only this owner's disclosure hook; other host policies remain in order."
  @spec configure(
          harness :: Harness.t(),
          names :: [String.t()],
          count :: non_neg_integer(),
          owner :: String.t()
        ) :: Harness.t()
  def configure(harness, names, count, owner)
      when is_integer(count) and count in 0..1000 and is_binary(owner) and byte_size(owner) > 0 do
    hooks = Enum.reject(harness.hooks || [], &owned?(&1, owner))
    harness = %{harness | hooks: hooks}
    configured(harness, %{exposure_owner: owner, names: names, count: count})
  end

  defp configured(harness, %{count: 0}), do: harness

  defp configured(harness, policy),
    do:
      Harness.append_hooks(harness,
        prepare_next_turn: fn request, context -> prepare(request, context, policy) end
      )

  defp owned?({:prepare_next_turn, hook}, owner),
    do: Enum.any?(policies(hook), &match?(%{exposure_owner: ^owner}, &1))

  defp owned?(_other, _owner), do: false

  # The same immutable policy is captured by the disclosure hook and read
  # for status. Reporting a threshold does not execute any host hook.
  defp policies(hook) when is_function(hook, 2) do
    if :erlang.fun_info(hook, :module) == {:module, __MODULE__},
      do: elem(:erlang.fun_info(hook, :env), 1),
      else: []
  end

  defp policies(_other), do: []

  defp explicit?(%{early: fun}, enabled, name) when is_function(fun, 2),
    do: MapSet.member?(enabled, name)

  defp explicit?(_policy, _enabled, _name), do: false

  defp early?(%{early: fun} = policy, request, context) when is_function(fun, 2) do
    enabled = Map.get(context, :explicit_tools, MapSet.new())
    Enum.any?(policy.names, &explicit?(policy, enabled, &1)) or fun.(request, context)
  end

  defp early?(_policy, _request, _context), do: false

  defp prepare(request, context, policy) do
    count =
      Map.get_lazy(context, :request_count, fn -> Session.budget(context.session).requests end)

    if count < policy.count and not early?(policy, request, context) do
      tools = Enum.reject(request.tools, &(Tool.name(&1) in policy.names))
      deferred = Enum.uniq(Map.get(request.context, :deferred_tools, []) ++ policy.names)

      {:ok,
       %{request | tools: tools, context: Map.put(request.context, :deferred_tools, deferred)}}
    else
      {:ok, request}
    end
  end
end
