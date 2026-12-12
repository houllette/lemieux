defmodule Lemieux.CLI.SystemOneInference do
  @moduledoc """
  Automatic local savings and explicit destination selection for inference.

  A named inference override wins over `systemone_provider`. A key or
  compaction-only provider does not authorize inference to send user
  goals and tool descriptions. Never reroute on failure.
  """

  alias Lemieux.CLI.{Config, SystemOne}

  @extension Lemieux.Extensions.SystemOne.Inference
  @modes %{
    "auto" => :auto,
    "adaptive" => :adaptive,
    "always" => :always,
    "batched" => :batched,
    "deterministic" => :deterministic,
    "shadow" => :shadow
  }
  @features %{
    "evidence" => :evidence,
    "log_runs" => :log_runs,
    "discovery" => :discovery,
    "wide_discovery" => :wide_discovery,
    "effort" => :effort
  }
  @limits %{
    "max_evaluations" => :max_evaluations,
    "max_cost_usd" => :max_cost_usd,
    "reservation_per_call_usd" => :reservation_per_call_usd,
    "timeout_ms" => :timeout_ms
  }

  @doc "Returns the inference policy with its shared default, without resolving credentials."
  @spec settings(config :: Config.t() | nil) :: map()
  def settings(config) do
    inherit(
      Config.get(config, "systemone_inference", %{}),
      Config.get(config, "systemone_provider")
    )
  end

  # Adding a shared route must preserve a deliberately local feature set.
  defp inherit(settings, nil), do: settings

  defp inherit(settings, name) do
    mode = Map.get(settings, "mode", "auto")

    local? =
      mode in ["off", "deterministic"] or
        (mode == "auto" and settings["features"] == ["log_runs"])

    if local?, do: settings, else: Map.put_new(settings, "provider", name)
  end

  @doc "Checks the declared data flows before resolving any provider secrets."
  @spec validate(settings :: map(), providers :: map(), shared :: String.t() | nil) ::
          :ok | {:error, String.t()}
  def validate(settings, providers, shared \\ nil)

  def validate(%{"provider" => name}, _, _) when not is_binary(name),
    do: invalid("provider", "Choose a named destination or omit the field.")

  def validate(%{"features" => names}, _, _) when not is_list(names),
    do: invalid("features", "Choose an array of features or omit the field.")

  def validate(settings, providers, shared) do
    settings = inherit(settings, shared)
    mode = Map.get(settings, "mode", "auto")

    cond do
      mode != "off" and not Map.has_key?(@modes, mode) ->
        invalid("mode", "Choose auto, off, deterministic, adaptive, batched, always or shadow.")

      Map.get(settings, "timeout_ms", 2000) not in 1..60_000 ->
        invalid("timeout_ms", "Use a whole number from 1 to 60000.")

      Map.get(settings, "max_evaluations", 24) not in 1..256 ->
        invalid("max_evaluations", "Use a whole number from 1 to 256.")

      true ->
        with :ok <- validate_destination(mode, settings["provider"], providers),
             {:ok, _} <- features(mode, settings),
             do: :ok
    end
  end

  defp features(mode, settings) do
    names = Map.get(settings, "features")
    requested = if is_list(names), do: Enum.map(names, &Map.get(@features, &1)), else: names
    policy = if mode == "off", do: :off, else: Map.fetch!(@modes, mode)

    case validate_policy(policy, requested, settings["provider"]) do
      {:ok, _} = valid -> valid
      {:error, reason} -> invalid("features", reason)
    end
  end

  defp validate_policy(:off, nil, _), do: {:ok, []}
  defp validate_policy(:off, [], _), do: {:ok, []}
  defp validate_policy(:off, features, _), do: @extension.features(:always, features, true)

  defp validate_policy(mode, features, provider),
    do: @extension.features(mode, features, not is_nil(provider))

  defp validate_destination(mode, nil, _) when mode in ["auto", "off", "deterministic"], do: :ok

  defp validate_destination(_, nil, _),
    do: invalid("provider", "Set systemone_provider or choose an inference provider.")

  defp validate_destination(_, name, providers) do
    if name in ["typesafe", "ixway"] or (name != "auto" and Map.has_key?(providers, name)),
      do: :ok,
      else: invalid("provider", "Choose typesafe, ixway or a declared System One provider.")
  end

  defp invalid(field, detail),
    do: {:error, "Invalid lmx config field systemone_inference.#{field}. #{detail}"}

  @doc "The configured inference mode, taking disabled extensions into account."
  @spec mode(config :: Config.t() | nil) :: String.t()
  def mode(config) do
    if "systemone_inference" in Config.get(config, "disabled_extensions", []) do
      "off"
    else
      Map.get(Config.get(config, "systemone_inference", %{}), "mode", "auto")
    end
  end

  @doc "Resolves only the explicitly selected provider and enabled features."
  @spec spec(config :: Config.t() | nil, ixway_endpoint :: String.t() | nil) ::
          {:ok, {module(), keyword()} | nil} | {:error, String.t()}
  def spec(config, ixway_endpoint) do
    settings = settings(config)
    mode = mode(config)

    if mode == "off", do: {:ok, nil}, else: resolve(mode, settings, config, ixway_endpoint)
  end

  defp resolve(mode, settings, config, endpoint) do
    with {:ok, features} <- features(mode, settings),
         {:ok, provider_opts} <- destination(mode, settings, config, endpoint) do
      limits = for {name, key} <- @limits, Map.has_key?(settings, name), do: {key, settings[name]}
      # Auto never substitutes another endpoint when credentials disappear.
      # Keep the approved local capabilities, including a local shortlist.
      effective = if provider_opts == [], do: local(features), else: features
      opts = [mode: Map.fetch!(@modes, mode), features: effective] ++ limits ++ provider_opts
      {:ok, {@extension, opts}}
    end
  end

  defp local(features) do
    Enum.map(features, fn
      :wide_discovery -> :discovery
      local -> local
    end)
  end

  defp destination("deterministic", _, _, _), do: {:ok, []}

  defp destination("auto", settings, _, _) when not is_map_key(settings, "provider"),
    do: {:ok, []}

  defp destination(mode, settings, config, endpoint) do
    case SystemOne.provider(config, settings["provider"],
           ixway_endpoint: endpoint,
           selected_by: "systemone_inference.provider"
         ) do
      {:ok, provider} -> {:ok, [provider: provider] ++ SystemOne.rates(config, provider.name)}
      {:unavailable, _} when mode == "auto" -> {:ok, []}
      {:unavailable, reason} -> {:error, "System One inference cannot start because #{reason}."}
    end
  end
end
