defmodule Lemieux.CLI.Runtime.Inputs do
  @moduledoc false

  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Limits
  alias Lemieux.CLI.Options
  alias Lemieux.Prompt

  # Explain, interactive sessions and workers must resolve the same values
  # before connecting a provider or applying any extension. Current host
  # ceilings override history, and are applied again after composition.
  @doc "Resolves the model and options from the command, transcript and host overrides."
  @spec resolve(options :: Options.t(), recorded :: map(), overrides :: keyword()) ::
          {String.t(), keyword()}
  def resolve(options, recorded, overrides) do
    opts = options |> Options.limits() |> Limits.restore(recorded) |> Limits.merge(overrides)
    {requested_model(options, recorded), opts}
  end

  # A new session needs a model and the CLI always has one; a resumed session
  # already has the one it was running as, so passing the default would switch
  # it on every resume. The exception is a transcript with no configuration
  # recorded — written before lemieux recorded any, or by a host that does not —
  # where there is nothing to be faithful to.
  @doc "Chooses the model for a new or resumed session."
  @spec session_model(
          options :: Options.t(),
          model :: String.t(),
          recorded :: map(),
          resume :: String.t() | nil
        ) :: String.t() | nil
  def session_model(_options, model, _recorded, nil), do: model

  def session_model(%Options{given: given}, model, recorded, _resume) do
    if given[:model] || not Map.has_key?(recorded, "model"), do: model
  end

  defp requested_model(%Options{resume: nil} = options, _recorded), do: options.model

  defp requested_model(%Options{given: given} = options, recorded),
    do: given[:model] || recorded["model"] || options.model

  @doc "Resolves model-specific reasoning effort while respecting a resume."
  @spec configured_effort(
          opts :: keyword(),
          config :: Config.t(),
          model :: String.t(),
          resume :: String.t() | nil
        ) :: keyword()
  def configured_effort(opts, _config, _model, resume) when not is_nil(resume), do: opts

  def configured_effort(opts, config, model, nil) do
    case Config.effort(config, model) do
      nil -> opts
      effort -> Keyword.put_new(opts, :reasoning_effort, effort)
    end
  end

  @doc "Applies host defaults and recorded values to the session inputs."
  @spec defaults(
          opts :: keyword(),
          options :: Options.t(),
          recorded :: map(),
          resume :: String.t() | nil
        ) :: keyword()
  def defaults(opts, options, recorded, resume) do
    opts
    # Tuning rather than configuration. It exists for models `req_llm`'s
    # database has never heard of — anything served locally — where nothing
    # else can say how big the window is, and without it those sessions never
    # compact on a threshold.
    |> Keyword.put_new(:context_window, options.context_window)
    |> Keyword.put_new(:auto_compaction, Config.get(options.config, "auto_compaction", true))
    # The session enables all automatic compaction by default. A saved false
    # also clears the threshold so the TUI cannot warn about a disabled trigger.
    |> Keyword.put_new(
      :compact_at,
      if(Config.get(options.config, "auto_compaction", true), do: :default, else: nil)
    )
    |> Keyword.put_new(
      :compaction_window_cap,
      Config.get(options.config, "compaction_window_cap", :default)
    )
    |> Keyword.put_new(:compaction_price_tiers, price_tiers(options.config))
    |> Keyword.put_new(:keep_recent_tokens, Config.get(options.config, "keep_recent_tokens"))
    |> Keyword.put_new(:summary_sections, Config.get(options.config, "summary_sections", true))
    |> Keyword.put_new(:summary_model, Config.get(options.config, "summary_model"))
    # The palette a sitting starts with, the palettes it can switch to, the
    # key map and what the status line calls a running turn: data in the
    # config file. The status line *itself* and the layout are modules and
    # therefore an embedding host's option rather than a name in JSON —
    # `Lemieux.Extension.Profile` records why this file never resolves a
    # module name to code.
    |> Keyword.put_new(:theme, Config.get(options.config, "theme"))
    |> Keyword.put_new(:themes, Config.get(options.config, "themes", %{}))
    |> Keyword.put_new(:keys, Config.get(options.config, "keys"))
    |> Keyword.put_new(:processing, Config.get(options.config, "processing"))
    |> Keyword.put_new(:startup_animation, Config.get(options.config, "startup_animation"))
    |> Keyword.put_new(:system, system(options, recorded, resume))
  end

  defp price_tiers(config) do
    case Config.get(config, "compaction_price_tiers") do
      nil ->
        :auto

      prices ->
        Map.new(prices, fn {model, bands} ->
          {model, Enum.map(bands, &price_band/1)}
        end)
    end
  end

  defp price_band(band) do
    base = %{
      up_to: band["up_to"],
      input_per_million: band["input_per_million"],
      output_per_million: band["output_per_million"]
    }

    base =
      case band do
        %{"cache_write_per_million" => rate} -> Map.put(base, :cache_write_per_million, rate)
        _other -> base
      end

    case band do
      %{"cached_input_per_million" => rate} -> Map.put(base, :cached_input_per_million, rate)
      _other -> base
    end
  end

  # A new session's base prompt is what was typed or configured, else the
  # default — always a string, because the workspace layer composes over it.
  defp system(%Options{resume: nil} = options, _recorded, nil),
    do: options.system || Prompt.default()

  # A resume keeps the prompt its transcript recorded unless `--system` was
  # typed: `options.system` also holds the config file's prompt, and applying
  # that would rewrite every resumed conversation.
  defp system(%Options{given: given}, recorded, _resume) do
    cond do
      is_binary(given[:system]) ->
        given[:system]

      is_map(recorded["harness_assembly"]) and
          Map.has_key?(recorded["harness_assembly"], "system") ->
        recorded["harness_assembly"]["system"]

      Map.has_key?(recorded, "system") ->
        recorded["system"]

      true ->
        :default
    end
  end
end
