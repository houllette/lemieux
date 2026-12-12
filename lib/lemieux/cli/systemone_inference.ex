defmodule Lemieux.CLI.SystemOneInference do
  @moduledoc """
  Explicit feature and destination selection for the bundled decision tree.

  This is separate from compaction. A provider configured for metadata-only
  compaction does not imply permission to send parts of logs or an MCP tool
  description. There is no automatic destination and no destination fallback.
  """

  alias Lemieux.CLI.{Config, SystemOne}

  @extension Module.concat(["LemieuxSystemOneInference"])
  @modes %{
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

  @doc "Checks the declared data flows before resolving any provider secrets."
  @spec validate(settings :: map(), providers :: map()) :: :ok | {:error, String.t()}
  def validate(settings, providers) do
    mode = Map.get(settings, "mode", "off")
    features = Map.get(settings, "features", [])

    cond do
      mode != "off" and not Map.has_key?(@modes, mode) ->
        invalid("mode", "Choose off, deterministic, adaptive, batched, always or shadow.")

      not valid_features?(mode, features) ->
        invalid(
          "features",
          "Choose effort, up to one of discovery or wide_discovery (scored modes only), " <>
            "and up to one of log_runs or evidence. Use each feature once."
        )

      Map.get(settings, "timeout_ms", 2000) not in 1..60_000 ->
        invalid("timeout_ms", "Use a whole number from 1 to 60000.")

      Map.get(settings, "max_evaluations", 24) not in 1..256 ->
        invalid("max_evaluations", "Use a whole number from 1 to 256.")

      true ->
        validate_destination(mode, settings["provider"], providers)
    end
  end

  defp valid_features?(mode, features) when is_list(features) do
    wide = "wide_discovery" in features

    features -- Map.keys(@features) == [] and
      not ("evidence" in features and "log_runs" in features) and
      not (wide and ("discovery" in features or mode == "deterministic")) and
      (mode == "off" or features != [])
  end

  defp valid_features?(_, _), do: false

  defp validate_destination(mode, nil, _) when mode in ["off", "deterministic"], do: :ok

  defp validate_destination(_, nil, _),
    do: invalid("provider", "A scored mode needs an explicit provider.")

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
      Map.get(Config.get(config, "systemone_inference", %{}), "mode", "off")
    end
  end

  @doc "Resolves only the explicitly selected provider and enabled features."
  @spec spec(config :: Config.t() | nil, ixway_endpoint :: String.t() | nil) ::
          {:ok, {module(), keyword()} | nil} | {:error, String.t()}
  def spec(config, ixway_endpoint) do
    settings = Config.get(config, "systemone_inference", %{})
    mode = mode(config)

    cond do
      mode == "off" ->
        {:ok, nil}

      not Code.ensure_loaded?(@extension) ->
        {:error, "System One inference requires the installed lmx or a source run from dist/lmx."}

      true ->
        resolve(mode, settings, config, ixway_endpoint)
    end
  end

  defp resolve(mode, settings, config, endpoint) do
    with {:ok, provider_opts} <- destination(mode, settings, config, endpoint) do
      limits = for {name, key} <- @limits, Map.has_key?(settings, name), do: {key, settings[name]}
      features = Enum.map(settings["features"], &Map.fetch!(@features, &1))
      opts = [mode: Map.fetch!(@modes, mode), features: features] ++ limits ++ provider_opts
      {:ok, {@extension, opts}}
    end
  end

  defp destination("deterministic", _, _, _), do: {:ok, []}

  defp destination(_, settings, config, endpoint) do
    case SystemOne.provider(config, settings["provider"],
           ixway_endpoint: endpoint,
           selected_by: "systemone_inference.provider"
         ) do
      {:ok, provider} -> {:ok, [provider: provider] ++ SystemOne.rates(config, provider.name)}
      {:unavailable, reason} -> {:error, "System One inference cannot start because #{reason}."}
    end
  end

  @doc "Attaches the optional recommendation to the existing MCP discovery extension."
  @spec discovery(recipe :: keyword(), spec :: {module(), keyword()} | nil) :: keyword()
  def discovery(recipe, nil), do: recipe

  def discovery(recipe, {extension, opts}) do
    if Enum.any?(opts[:features], &(&1 in [:discovery, :wide_discovery])) do
      Enum.map(recipe, fn
        {:mcp_discovery, {module, discovery}} ->
          {:mcp_discovery, {module, Keyword.put(discovery, :selector, extension.selector(opts))}}

        other ->
          other
      end)
    else
      recipe
    end
  end
end
