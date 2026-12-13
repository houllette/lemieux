defmodule Lemieux.CLI.SystemOneCompaction do
  @moduledoc """
  Selects the optional System One compaction step for the `lmx` host, and the
  System One provider its evaluations go to.

  ReqLLM handles scorer requests. The extension lives in
  `dist/lmx/extensions/systemone_compaction`; the installed `lmx` bundles it,
  and a source embedder may add it as a Mix dependency. Only a fixed module
  name is resolved here, never a module from JSON configuration.

  ## Choosing a provider

  `"systemone_compaction"` holds the step's choice and budget: `mode`,
  `provider`, `economics`, `max_evaluations`, `max_cost_usd` and
  `reservation_per_call_usd`. The providers themselves — TypeSafe, an Ixway
  gateway, anything that speaks `POST /v1/systemone` — are declared once in
  `systemone_providers`. Set `systemone_provider` once or override it here
  with `systemone_compaction.provider`. `Lemieux.CLI.SystemOne` resolves
  the choice without contacting the destination.

  In `auto` mode the step is on only when the selected provider is complete;
  in `apply` and `shadow` an incomplete provider stops the start, naming the
  missing piece. There is no fallback from one provider to another: a person
  who pointed the step at their own machine chose where the conversation
  excerpts go, and a request to TypeSafe instead would be the failure the
  choice was made to prevent.

  The step's provider is chosen in the file alone: there is no flag and no
  `LMX_` variable for it, unlike `--web-search`. Where the excerpts go is a
  per-machine decision that belongs beside the credentials it needs, and a
  variable that redirects them is one more thing a launcher's or an agent's
  shell could set without the person noticing.

  ## Why a bundled extension, and why this name

  ReqLLM supplies the evaluation protocols. Choosing a scorer and deciding
  which past reads are eligible for projection remain host policy. The
  extension accepts the selected provider or a prebuilt client. Only the
  JSON settings and a fixed module name enter the CLI configuration.

  The step was called Jev compaction, after TypeSafe's model. Once any System
  One provider could score, the vendor's model name described one provider
  rather than the step, so the extension, its config key, its transcript
  namespace and its `disabled_extensions` name became `systemone_compaction`
  together, and the provider list became `systemone_providers`, shared with
  the other features that ask such a model; there is no alias: two spellings would be two names for one thing in
  every file and transcript. A file that still says `jev_compaction` is
  refused with a sentence naming the new keys, rather than ignored, because
  ignoring it would silently switch the step off or change where it sends.
  """

  alias Lemieux.CLI.{Config, SystemOne}

  @module Module.concat(["LemieuxSystemOneCompaction"])
  @bounds %{
    "economics" => :economics,
    "max_evaluations" => :max_evaluations,
    "max_cost_usd" => :max_cost_usd,
    "reservation_per_call_usd" => :reservation_per_call_usd
  }

  @doc "The configured projection mode, respecting the automatic compaction switch."
  @spec mode(config :: Config.t() | nil) :: String.t()
  def mode(config) do
    if Config.get(config, "auto_compaction", true) and
         "systemone_compaction" not in Config.get(config, "disabled_extensions", []) do
      config |> Config.get("systemone_compaction", %{}) |> Map.get("mode", "auto")
    else
      "off"
    end
  end

  @doc "Returns the optional extension specification for the current host."
  @spec spec(config :: Config.t() | nil, ixway_endpoint :: String.t() | nil) ::
          {:ok, {module(), keyword()} | nil} | {:error, String.t()}
  def spec(config, ixway_endpoint) do
    settings = Config.get(config, "systemone_compaction", %{})
    mode = mode(config)

    cond do
      mode == "off" ->
        {:ok, nil}

      not Code.ensure_loaded?(@module) and mode == "auto" and map_size(settings) == 0 ->
        {:ok, nil}

      # The release host in dist/lmx has its own deps directory, which a fresh
      # clone has not fetched: the hint used to say only `cd dist/lmx && mix
      # lmx.tui`, and that stopped on the missing dependencies. `-C ../..` is the
      # checkout the source run opens anyway, spelled out so a copied line says
      # where it works.
      not Code.ensure_loaded?(@module) ->
        {:error,
         "System One compaction requires the lemieux_systemone_compaction extension, which the installed lmx bundles. " <>
           "In a source checkout it lives in dist/lmx/extensions/systemone_compaction, and the release host in dist/lmx includes it: " <>
           "run `cd dist/lmx && mise exec -- mix deps.get && mise exec -- mix lmx -C ../..`."}

      true ->
        build_spec(settings, mode, config, ixway_endpoint)
    end
  end

  defp build_spec(settings, mode, config, ixway_endpoint) do
    case provider(config, ixway_endpoint) do
      {:ok, provider} ->
        {:ok, {@module, options(settings, mode, provider, config)}}

      {:unavailable, _reason} when mode == "auto" ->
        {:ok, nil}

      {:unavailable, reason} ->
        {:error, "System One compaction is set to #{mode}, but #{reason}."}
    end
  end

  @doc """
  Resolves the compaction override or shared default without contacting it (`Lemieux.CLI.SystemOne.provider/3`).
  """
  @spec provider(config :: Config.t() | nil, ixway_endpoint :: String.t() | nil) ::
          {:ok, SystemOne.provider()} | {:unavailable, String.t()}
  def provider(config, ixway_endpoint) do
    selection = config |> Config.get("systemone_compaction", %{}) |> Map.get("provider")

    SystemOne.provider(config, selection,
      ixway_endpoint: ixway_endpoint,
      selected_by: "systemone_compaction.provider"
    )
  end

  defp options(settings, mode, provider, config) do
    [
      enabled: if(mode == "auto", do: :auto, else: true),
      mode: if(mode == "shadow", do: :shadow, else: :apply),
      provider: provider
    ]
    |> put_bounds(settings)
    |> Keyword.put_new(:economics, if(mode != "shadow", do: :auto))
    |> Keyword.merge(SystemOne.rates(config, provider.name))
  end

  defp put_bounds(opts, settings) do
    Enum.reduce(@bounds, opts, fn {key, option}, acc ->
      case Map.fetch(settings, key) do
        {:ok, value} -> Keyword.put(acc, option, value)
        :error -> acc
      end
    end)
  end
end
