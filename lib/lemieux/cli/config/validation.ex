defmodule Lemieux.CLI.Config.Validation do
  @moduledoc false

  alias Lemieux.CLI.Extensions
  alias Lemieux.CLI.ProjectMemory.Encoder
  alias Lemieux.CLI.SystemOneInference
  alias Lemieux.CodexPooler
  alias Lemieux.Extensions.A2A, as: A2AExtension
  alias Lemieux.Ixway
  alias Lemieux.ModelSpec
  alias Lemieux.TUI.Keys
  alias Lemieux.TUI.Processing
  alias Lemieux.TUI.StartupAnimation
  alias Lemieux.TUI.Theme

  @permission_fields ~w(mode allow deny ask non_interactive)
  @permission_modes ~w(off ask default accept_edits acceptEdits auto full_auto bypassPermissions
                       read_only plan)
  @sandbox_fields ~w(enabled backend network localhost writable hidden)
  @capture_fields ~w(enabled max_input_bytes max_file_bytes max_files timeout_ms retention_days max_records verification_commands)
  @verify_fields ~w(enabled command max_continuations timeout_ms)
  @skills_fields ~w(omarchy disabled)
  @continuation_fields ~w(enabled max_continuations max_output_continuations completion_check)
  # What a model can be shown besides text, as the model catalog names it.
  # A fixed map rather than `String.to_existing_atom/1`: the file is data.
  @modalities %{"text" => :text, "image" => :image, "pdf" => :pdf}
  @price_fields ~w(up_to input_per_million output_per_million cached_input_per_million cache_write_per_million)
  @ixway_fields ~w(enabled endpoint api_key model effort headers)
  @provider_fields ~w(api_key base_url model effort discover_context_window usage_api_key usage_api_key_env usage_project_id)
  @systemone_limits ~w(max_evaluations max_cost_usd reservation_per_call_usd)
  @systemone_fields ~w(mode provider economics) ++ @systemone_limits
  @inference_fields ~w(mode provider features timeout_ms) ++ @systemone_limits
  @economics ~w(input_per_million cached_input_per_million prefill_ms_per_1k scorer_ms scorer_usd)
  @systemone_builtin ~w(typesafe ixway)
  @systemone_provider_fields ~w(type base_url api_key api_key_env api_key_header headers model
                                input_per_million output_per_million)
  @systemone_typesafe_fields ~w(api_key model input_per_million output_per_million)
  @systemone_ixway_fields ~w(base_url model input_per_million output_per_million)
  @shipped_extensions ~w(mcp interactive web elixir workspace delegation a2a systemone_compaction systemone_inference
                         environment_context planning continuation verify budget search
                         apply_patch checkpoints mcp_discovery capture watches learning agent_memory project_memory)

  @doc "Translates an input modality that passed validation into its catalog atom."
  @spec modality!(name :: String.t()) :: :text | :image | :pdf
  def modality!(name), do: Map.fetch!(@modalities, name)

  @doc "Formats a correction only when the unknown field has a close match."
  @spec suggestion(key :: String.t(), known :: [String.t()]) :: String.t()
  def suggestion(key, known) do
    case closest(key, known) do
      nil -> ""
      match -> " (did you mean #{inspect(match)}?)"
    end
  end

  # Jaro distance over the known names; below this, a guess is noise.
  @doc "Finds the most similar known field above the suggestion threshold."
  @spec closest(key :: term(), known :: [String.t()]) :: String.t() | nil
  def closest(key, known) when is_binary(key) do
    known
    |> Enum.map(&{&1, String.jaro_distance(key, &1)})
    |> Enum.max_by(&elem(&1, 1), fn -> {nil, 0.0} end)
    |> then(fn
      {match, score} when score >= 0.82 -> match
      _far -> nil
    end)
  end

  def closest(_key, _known), do: nil

  @doc "Checks the recognized settings before reading or persisting them."
  @spec validate(settings :: map()) :: :ok | {:error, String.t()}
  def validate(settings) do
    with :ok <- validate_fields(settings),
         :ok <- A2AExtension.validate(Map.get(settings, "a2a_peers", %{})),
         :ok <- validate_providers(Map.get(settings, "providers", %{})),
         :ok <- validate_extensions(Map.get(settings, "extensions", [])),
         :ok <- validate_disabled_extensions(Map.get(settings, "disabled_extensions", [])),
         :ok <- validate_themes(settings),
         :ok <- validate_key_map(settings),
         :ok <- validate_section(settings, "permissions", @permission_fields),
         :ok <- validate_section(settings, "sandbox", @sandbox_fields),
         :ok <- validate_section(settings, "verify", @verify_fields),
         :ok <- validate_section(settings, "capture", @capture_fields),
         :ok <- validate_section(settings, "watches", ~w(follow_up sources)),
         :ok <- validate_skills(Map.get(settings, "skills", %{})),
         :ok <- validate_section(settings, "continuation", @continuation_fields),
         :ok <- validate_mcp_servers(Map.get(settings, "mcp_servers", %{})),
         :ok <- validate_extension_options(Map.get(settings, "extension_options", %{})),
         :ok <- validate_web_search_providers(Map.get(settings, "web_search_providers", %{})),
         :ok <- validate_ixway(Map.get(settings, "ixway", %{})),
         :ok <-
           validate_systemone_providers(Map.get(settings, "systemone_providers", %{})) do
      validate_systemone(settings)
    end
  end

  # `"sandbox"`, `"verify"` and `"continuation"` also take a bare boolean;
  # only their object form has keys to check.
  defp validate_section(settings, section, allowed) do
    case Map.get(settings, section) do
      fields when is_map(fields) -> validate_section_fields(fields, section, allowed)
      _absent_or_boolean -> :ok
    end
  end

  defp validate_section_fields(fields, section, allowed) do
    with :ok <- known_fields(fields, allowed, "#{section} section") do
      if Enum.all?(fields, &valid_section_entry?(section, &1)),
        do: :ok,
        else: {:error, "Invalid lmx #{section} setting."}
    end
  end

  defp valid_section_entry?("permissions", {"mode", mode}), do: mode in @permission_modes

  defp valid_section_entry?("watches", {"follow_up", value}), do: is_boolean(value)

  defp valid_section_entry?("watches", {"sources", value}) when is_map(value) do
    map_size(value) <= 16 and
      Enum.all?(value, fn {name, command} ->
        is_binary(name) and name =~ ~r/\A[a-z][a-z0-9_-]{0,39}\z/ and
          name not in ["github", "background"] and is_binary(command) and
          byte_size(command) in 1..4096
      end)
  end

  defp valid_section_entry?("watches", {"sources", _value}), do: false

  defp valid_section_entry?("permissions", {key, rules}) when key in ~w(allow deny ask),
    do: is_list(rules) and Enum.all?(rules, &(is_binary(&1) and &1 != ""))

  defp valid_section_entry?("permissions", {"non_interactive", value}),
    do: value in ~w(deny allow)

  defp valid_section_entry?(section, {"enabled", value})
       when section in ~w(sandbox verify continuation capture),
       do: is_boolean(value)

  defp valid_section_entry?("capture", {"verification_commands", commands}),
    do:
      is_list(commands) and length(commands) <= 32 and
        Enum.all?(commands, &(is_binary(&1) and byte_size(&1) in 1..4096))

  defp valid_section_entry?("capture", {key, value}) when is_integer(value) and value > 0 do
    maxima = %{
      "max_input_bytes" => 1_048_576,
      "max_file_bytes" => 1_048_576,
      "max_files" => 512,
      "timeout_ms" => 2000,
      "retention_days" => 3650,
      "max_records" => 1000
    }

    value <= Map.get(maxima, key, 0)
  end

  defp valid_section_entry?("sandbox", {"backend", value}),
    do: value in ~w(auto seatbelt bubblewrap)

  defp valid_section_entry?("sandbox", {key, value}) when key in ~w(network localhost),
    do: is_boolean(value)

  defp valid_section_entry?("sandbox", {key, paths}) when key in ~w(writable hidden),
    do: is_list(paths) and Enum.all?(paths, &(is_binary(&1) and &1 != ""))

  defp valid_section_entry?("verify", {"command", value}),
    do: is_binary(value) and String.trim(value) != ""

  defp valid_section_entry?("verify", {"max_continuations", value}),
    do: is_integer(value) and value >= 0 and value <= 5

  defp valid_section_entry?("verify", {"timeout_ms", value}),
    do: is_integer(value) and value > 0

  # The bounds `Lemieux.Extensions.Continuation.init/1` enforces, checked
  # here so a bad file is refused when it is read rather than when a session
  # starts.
  defp valid_section_entry?("continuation", {"max_continuations", value}),
    do: is_integer(value) and value in 0..100

  defp valid_section_entry?("continuation", {"max_output_continuations", value}),
    do: is_integer(value) and value in 0..10

  defp valid_section_entry?("continuation", {"completion_check", value}),
    do: is_boolean(value)

  defp valid_section_entry?(_section, _entry), do: false

  # `"skills": {"omarchy": false, "disabled": ["diagnose-crash", "plugin:name"]}`
  # (`Lemieux.CLI.Skills`, `Lemieux.CLI.SystemSkills`). A name is checked for
  # its shape — a skill name, or a plugin's `namespace:name` — not for
  # existence: a skill that is not installed today may be tomorrow, and the
  # point of the list is that it stays out when it is.
  defp validate_skills(skills) do
    with :ok <- known_fields(skills, @skills_fields, "skills section") do
      if Enum.all?(skills, &valid_skills_entry?/1),
        do: :ok,
        else:
          {:error,
           ~s(Invalid lmx skills setting: "omarchy" is true or false, and "disabled" a ) <>
             ~s(list of skill names such as "diagnose-crash" or "plugin:name".)}
    end
  end

  defp valid_skills_entry?({"omarchy", value}), do: is_boolean(value)

  defp valid_skills_entry?({"disabled", names}),
    do:
      is_list(names) and
        Enum.all?(names, &(is_binary(&1) and Regex.match?(~r/\A(?:[^\s:]+:)?[a-z0-9-]+\z/, &1)))

  # The personal servers, in the shape `.mcp.json` and Claude Code use: an
  # object of names to server objects. What each server says is checked by
  # `Lemieux.MCP` when it connects, like any other configuration file.
  defp validate_mcp_servers(servers) do
    if Enum.all?(servers, fn {name, server} -> valid_server_name?(name) and is_map(server) end),
      do: :ok,
      else:
        {:error,
         "Invalid lmx config field: mcp_servers. It is an object of server names " <>
           "(letters, digits, - and _) to server objects, as in .mcp.json."}
  end

  defp valid_server_name?(name),
    do: is_binary(name) and Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9_.-]*$/, name)

  defp validate_extension_options(options) do
    if Enum.all?(options, fn {name, value} -> Extensions.valid_name?(name) and is_map(value) end),
      do: :ok,
      else:
        {:error,
         "Invalid lmx config field: extension_options. It maps an extension's name " <>
           "to a JSON object of its options."}
  end

  defp validate_extensions(selections) do
    {pins, local} = Enum.split_with(selections, &is_map/1)
    packages = Enum.map(pins, & &1["hex"])

    cond do
      error = Enum.find_value(pins, &Extensions.Package.pin_error/1) ->
        invalid("extensions", error)

      not Enum.all?(local, &Extensions.valid_name?/1) ->
        invalid(
          "extensions",
          "Use local directory names or exact Hex pins. Paths and modules are refused."
        )

      Enum.uniq(packages) != packages or Enum.any?(packages, &(&1 in local)) ->
        invalid(
          "extensions",
          "Select each Hex package once, with a name distinct from local extensions."
        )

      true ->
        :ok
    end
  end

  # The one renamed shipped extension gets its new name in the refusal, so the
  # person is not left to find it in a list of fifteen.
  defp validate_disabled_extensions(names) do
    cond do
      "jev_compaction" in names ->
        invalid(
          "disabled_extensions",
          "jev_compaction is now systemone_compaction; use that name to leave it out."
        )

      Enum.all?(names, &(&1 in @shipped_extensions)) and
          length(Enum.uniq(names)) == length(names) ->
        :ok

      true ->
        {:error,
         "Invalid lmx config field: disabled_extensions. Use unique shipped names: #{Enum.join(@shipped_extensions, ", ")}."}
    end
  end

  # The registry is built here, once, for the cross-field check: a `"theme"`
  # is valid if the screen will have it, and the screen has the shipped three
  # plus whatever `"themes"` registered. Every problem in every theme comes
  # back in one sentence, so the file is fixed in one pass.
  defp validate_themes(settings) do
    case Theme.registry(Map.get(settings, "themes", %{})) do
      {:ok, registry} ->
        validate_theme(Map.get(settings, "theme"), registry)

      {:error, problems} ->
        {:error, "Invalid lmx config field: themes. #{Enum.join(problems, "; ")}."}
    end
  end

  # Read once here, for the same reason `"themes"` is: a binding the screen
  # cannot use would otherwise be found when it opens, over a covered standard
  # error. Every problem — a key that does not parse, an action that does not
  # exist, two spellings of one key that disagree, `interrupt` left with no
  # key — comes back in one sentence. The map itself is what goes on the
  # harness; `Lemieux.TUI` reads it again when the screen opens.
  defp validate_key_map(%{"keys" => keys}) do
    case Keys.from_map(keys) do
      {:ok, _keys} ->
        :ok

      {:error, problems} ->
        {:error, "Invalid lmx config field: keys. #{Enum.join(problems, "; ")}."}
    end
  end

  defp validate_key_map(_settings), do: :ok

  defp validate_theme(nil, _registry), do: :ok

  defp validate_theme(name, registry) do
    case Theme.named(name, registry) do
      {:ok, _theme} ->
        :ok

      :error ->
        {:error,
         "Invalid lmx config field: theme. #{inspect(name)} is not a palette the screen has; " <>
           "it has #{Enum.join(Theme.names(registry), ", ")}."}
    end
  end

  defp known_fields(settings, allowed, label) do
    case settings |> Map.keys() |> Enum.reject(&(&1 in allowed)) |> Enum.sort() do
      [] ->
        :ok

      [key | _rest] ->
        {:error, "Unknown field #{inspect(key)} in lmx #{label}#{suggestion(key, allowed)}."}
    end
  end

  defp validate_fields(settings) do
    Enum.reduce_while(settings, :ok, fn {key, value}, :ok ->
      if valid_field?(key, value),
        do: {:cont, :ok},
        else: {:halt, {:error, "Invalid lmx config field: #{key}."}}
    end)
  end

  defp valid_field?("a2a_peers", value), do: is_map(value)

  defp valid_field?("version", value), do: value == 1

  defp valid_field?(key, value) when key in ~w(max_turns max_requests max_total_requests),
    do: is_integer(value) and value > 0

  defp valid_field?("prompt_caching", value), do: value in ~w(auto provider_default off)
  defp valid_field?("max_cost_usd", value), do: is_number(value) and value >= 0
  defp valid_field?("max_total_cost_usd", value), do: is_number(value) and value >= 0
  defp valid_field?("model", value), do: valid_model?(value)
  defp valid_field?("context_window", value), do: is_integer(value) and value > 0
  defp valid_field?("auto_compaction", value), do: is_boolean(value)

  defp valid_field?("compaction_window_cap", value),
    do: is_nil(value) or (is_integer(value) and value > 0)

  defp valid_field?("keep_recent_tokens", value), do: is_integer(value) and value > 0
  defp valid_field?("summary_sections", value), do: is_boolean(value)
  defp valid_field?("summary_model", value), do: valid_model?(value)
  defp valid_field?("compaction_price_tiers", value), do: valid_price_tiers?(value)
  defp valid_field?("systemone_compaction", value), do: is_map(value)
  defp valid_field?("systemone_inference", value), do: is_map(value)

  defp valid_field?("systemone_provider", value),
    do: value != "auto" and valid_backend_name?(value)

  defp valid_field?("systemone_providers", value), do: is_map(value)
  defp valid_field?("base_url", value), do: valid_base_url?(value)
  defp valid_field?("web_search", value), do: value in ["brave", "none"]
  # What each section holds is checked after the field pass, naming the
  # section and key: see `validate_web_search_providers/1`.
  defp valid_field?("web_search_providers", value), do: is_map(value)
  defp valid_field?("web_fetch", value), do: is_boolean(value)
  defp valid_field?("mouse", value), do: is_boolean(value)
  defp valid_field?("project_mcp", value), do: is_boolean(value)
  defp valid_field?("delegate", value), do: is_boolean(value)
  defp valid_field?("memory_search", value), do: Encoder.valid?(value)
  defp valid_field?("agent_memory", value), do: value in ~w(off session project)
  defp valid_field?("learning", value), do: is_boolean(value)
  # Whether the name is a palette is decided after the field pass, once
  # `"themes"` has been read: see `validate_themes/1`.
  defp valid_field?("theme", value), do: is_binary(value) and value != ""
  defp valid_field?("themes", value), do: is_map(value)
  # What the map says is checked after the field pass: see `validate_key_map/1`.
  defp valid_field?("keys", value), do: is_map(value)
  defp valid_field?("extensions", value), do: is_list(value)
  defp valid_field?("disabled_extensions", value), do: is_list(value)
  defp valid_field?("scrub_credentials", value), do: is_boolean(value)
  defp valid_field?("notifications", value), do: is_boolean(value)
  defp valid_field?("rex_tab_name", value), do: is_boolean(value)
  defp valid_field?("program_status_title", value), do: is_boolean(value)
  # What the object holds is checked after the field pass: `validate_skills/1`.
  defp valid_field?("skills", value), do: is_map(value)

  defp valid_field?("credential_allowlist", value),
    do: is_list(value) and Enum.all?(value, &valid_env_pattern?/1)

  # What the object holds is read by `Lemieux.Hooks.Config.load/2` when the
  # session is prepared, where every problem is named.
  defp valid_field?("hooks", value), do: is_map(value)
  defp valid_field?("permissions", value), do: is_map(value)

  defp valid_field?(key, value) when key in ~w(sandbox verify continuation capture watches),
    do: is_boolean(value) or is_map(value)

  defp valid_field?("mcp_servers", value), do: is_map(value)
  defp valid_field?("mcp_discovery", value), do: value in ~w(auto on off)
  defp valid_field?("extension_options", value), do: is_map(value)

  defp valid_field?(key, value) when key in ~w(scout_model scout_light_model),
    do: valid_model?(value)

  defp valid_field?("input_modalities", value),
    do: is_list(value) and value != [] and Enum.all?(value, &Map.has_key?(@modalities, &1))

  defp valid_field?(key, value) when key in ~w(plugin_dirs marketplaces plugins),
    do: is_list(value) and Enum.all?(value, &(is_binary(&1) and String.trim(&1) != ""))

  # The labels the status line calls a running turn, replacing the shipped list
  # rather than adding to it. Checked here rather than shrugged at while drawing: a
  # label too long for the row pushes the measured half of the line off the edge,
  # and a setting silently ignored when it is wrong is one nobody can debug.
  defp valid_field?("processing", value), do: Processing.valid?(value)
  defp valid_field?("startup_animation", value), do: StartupAnimation.valid?(value)

  defp valid_field?(key, value) when key in ["system", "sessions_dir"],
    do: is_binary(value) and value != ""

  defp valid_field?(key, value) when key in ["providers", "ixway"],
    do: is_map(value)

  defp valid_price_tiers?(prices) when is_map(prices) do
    Enum.all?(prices, fn {model, bands} ->
      valid_model?(model) and is_list(bands) and bands != [] and
        Enum.all?(bands, &valid_price_band?/1) and ordered_price_bands?(bands)
    end)
  end

  defp valid_price_tiers?(_prices), do: false

  defp valid_price_band?(band) when is_map(band) do
    Enum.all?(Map.keys(band), &(&1 in @price_fields)) and
      Map.has_key?(band, "up_to") and
      (is_nil(band["up_to"]) or (is_integer(band["up_to"]) and band["up_to"] > 0)) and
      valid_rate?(band["input_per_million"]) and
      valid_rate?(band["output_per_million"]) and
      valid_rate?(Map.get(band, "cache_write_per_million", 0)) and
      valid_rate?(Map.get(band, "cached_input_per_million", 0))
  end

  defp valid_price_band?(_band), do: false

  defp ordered_price_bands?(bands) do
    limits = Enum.map(bands, & &1["up_to"])
    finite = Enum.filter(limits, &is_integer/1)

    List.last(limits) == nil and length(finite) == length(limits) - 1 and
      finite == Enum.sort(Enum.uniq(finite))
  end

  defp valid_rate?(value), do: is_number(value) and value >= 0

  # The four sections that hold credentials are checked key by key, so the
  # sentence names the field and what it takes (the module documentation's
  # "Unknown fields are named"). Each `*_field/2` returns `:ok` or the
  # expectation for one key; `each_field/3` turns the first miss into the
  # sentence. The keys themselves were checked by `known_fields/3` first, so
  # no clause needs a fallback.
  @key_expectation "A key is one line of text."
  @endpoint_expectation "It must be an http(s) origin without /v1, credentials, query or fragment."
  @effort_expectation "It must be a lowercase name such as low, medium or high."

  defp validate_web_search_providers(providers) do
    Enum.reduce_while(providers, :ok, fn {name, settings}, :ok ->
      case validate_web_search_provider(name, settings) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  # The name is not echoed: what sits in a key's place in a mistyped file
  # may be the key.
  defp validate_web_search_provider(name, settings) do
    with :ok <-
           expect(
             valid_backend_name?(name),
             "web_search_providers",
             "A search provider's name is lowercase letters, digits and underscores."
           ),
         :ok <- object(settings, "web_search_providers.#{name}"),
         :ok <- known_fields(settings, ["api_key"], "web_search_providers.#{name} section") do
      each_field(settings, "web_search_providers.#{name}", fn "api_key", key ->
        expect(key_text?(key), @key_expectation)
      end)
    end
  end

  defp validate_providers(providers) do
    Enum.reduce_while(providers, :ok, fn {provider, settings}, :ok ->
      case validate_provider(provider, settings) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp validate_provider(provider, settings) do
    with :ok <- validate_provider_name(provider),
         :ok <- object(settings, "providers.#{provider}"),
         :ok <- known_fields(settings, @provider_fields, "providers.#{provider} section"),
         :ok <- provider_endpoint(provider, settings) do
      each_field(settings, "providers.#{provider}", &provider_field(provider, &1, &2))
    end
  end

  defp provider_endpoint("codex_pooler", settings) do
    expect(
      CodexPooler.valid_base_url?(settings["base_url"]),
      "providers.codex_pooler.base_url",
      "Use an http(s) URL ending in /v1 without credentials, query or fragment."
    )
  end

  defp provider_endpoint(_provider, _settings), do: :ok

  defp validate_provider_name(provider) do
    if valid_provider_name?(provider),
      do: :ok,
      else: {:error, "Invalid lmx provider name."}
  end

  @doc "Checks whether a name belongs in the ordinary providers table."
  @spec valid_provider_name?(name :: term()) :: boolean()
  def valid_provider_name?(name),
    do: is_binary(name) and name != "ixway" and Regex.match?(~r/^[a-z][a-z0-9_]*$/, name)

  defp provider_field(_provider, "api_key", key), do: expect(key_text?(key), @key_expectation)

  defp provider_field(_provider, "base_url", url),
    do: expect(valid_base_url?(url), "It must be an absolute http(s) URL.")

  defp provider_field(_provider, "discover_context_window", enabled),
    do: expect(is_boolean(enabled), "It must be true or false.")

  defp provider_field(_provider, "usage_api_key", key),
    do: expect(key_text?(key), @key_expectation)

  defp provider_field(_provider, "usage_api_key_env", name),
    do:
      expect(
        is_binary(name) and Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*$/, name),
        "It must name an environment variable holding an authorized reporting key."
      )

  defp provider_field("openai", "usage_project_id", id),
    do:
      expect(
        is_binary(id) and Regex.match?(~r/^[A-Za-z0-9_-]{1,128}$/, id),
        "It must be a reporting project identifier."
      )

  defp provider_field(_provider, "usage_project_id", _id),
    do: {:error, "Project-scoped usage reporting is currently supported only for OpenAI."}

  defp provider_field(provider, "model", model),
    do:
      expect(
        valid_model?(model) and ModelSpec.provider(model) == provider,
        "It must be a model specification for that provider (#{provider}:MODEL)."
      )

  defp provider_field(_provider, "effort", effort),
    do: expect(valid_effort?(effort), @effort_expectation)

  defp valid_effort?(value),
    do: is_binary(value) and Regex.match?(~r/^[a-z][a-z0-9_-]*$/, value)

  defp validate_ixway(ixway) do
    with :ok <- known_fields(ixway, @ixway_fields, "ixway section") do
      each_field(ixway, "ixway", &ixway_field/2)
    end
  end

  defp ixway_field("enabled", value), do: expect(is_boolean(value), "It must be true or false.")

  defp ixway_field("endpoint", value),
    do: expect(Ixway.valid_endpoint?(value), @endpoint_expectation)

  defp ixway_field("api_key", value), do: expect(key_text?(value), @key_expectation)

  defp ixway_field("model", value),
    do:
      expect(
        match?("ixway:" <> id when id != "", value),
        "It must name a gateway model as ixway:ID."
      )

  defp ixway_field("effort", value), do: expect(valid_effort?(value), @effort_expectation)

  defp ixway_field("headers", value),
    do: expect(valid_headers?(value), "It must be an object of header names to values.")

  defp valid_headers?(headers) when is_map(headers) do
    _connection = Ixway.new(endpoint: "http://localhost", headers: Map.to_list(headers))
    true
  rescue
    ArgumentError -> false
  end

  defp valid_headers?(_value), do: false

  defp validate_systemone(settings) do
    section = Map.get(settings, "systemone_compaction", %{})
    inference = Map.get(settings, "systemone_inference", %{})
    providers = Map.get(settings, "systemone_providers", %{})

    with :ok <-
           systemone_selection(settings["systemone_provider"], providers, "systemone_provider"),
         :ok <- moved_systemone_field(section),
         :ok <- known_fields(section, @systemone_fields, "systemone_compaction section"),
         :ok <- each_field(section, "systemone_compaction", &systemone_field/2),
         :ok <- systemone_budget(section, "systemone_compaction"),
         :ok <-
           systemone_selection(section["provider"], providers, "systemone_compaction.provider"),
         :ok <- known_fields(inference, @inference_fields, "systemone_inference section"),
         :ok <-
           each_field(
             Map.take(inference, @systemone_limits),
             "systemone_inference",
             &systemone_field/2
           ),
         :ok <- systemone_budget(inference, "systemone_inference") do
      SystemOneInference.validate(inference, providers, settings["systemone_provider"])
    end
  end

  # Fields `"jev_compaction"` held that moved out of the section when it was
  # renamed: a file whose section key was renamed by hand is told where each
  # one went, instead of "unknown field" or a guess at `mode` for `model`.
  @moved_systemone_fields [
    {"route", "it is systemone_compaction.provider"},
    {"api_key", "the TypeSafe key is systemone_providers.typesafe.api_key"},
    {"endpoint", "the Ixway endpoint is systemone_providers.ixway.base_url"},
    {"model", "a model is model in the selected provider's systemone_providers entry"},
    {"input_per_million", "a tariff lives in the selected provider's systemone_providers entry"},
    {"output_per_million", "a tariff lives in the selected provider's systemone_providers entry"}
  ]

  defp moved_systemone_field(section) do
    case Enum.find(@moved_systemone_fields, fn {key, _where} -> Map.has_key?(section, key) end) do
      nil -> :ok
      {key, where} -> invalid("systemone_compaction.#{key}", "It moved: #{where}.")
    end
  end

  defp systemone_field("mode", value),
    do: expect(value in ~w(auto apply shadow off), "It must be auto, apply, shadow or off.")

  defp systemone_field("provider", value),
    do:
      expect(
        value == "auto" or valid_backend_name?(value),
        "It must be auto, typesafe, ixway or the name of a provider in systemone_providers."
      )

  defp systemone_field("max_evaluations", value),
    do: expect(is_integer(value) and value > 0, "It must be a whole number above zero.")

  defp systemone_field(key, value) when key in ~w(max_cost_usd reservation_per_call_usd),
    do: expect(is_number(value) and value >= 0, "It must be a number, zero or more.")

  defp systemone_field("economics", value) do
    expect(
      is_map(value) and map_size(value) == length(@economics) + 1 and
        is_binary(value["model"]) and String.trim(value["model"]) != "" and
        Enum.all?(@economics, &(is_number(value[&1]) and value[&1] >= 0)) and
        value["cached_input_per_million"] <= value["input_per_million"],
      "Include a model, input and cached rates, prefill_ms_per_1k, scorer_ms and scorer_usd."
    )
  end

  defp systemone_budget(%{"max_cost_usd" => cap} = section, name) do
    reservation = section["reservation_per_call_usd"]

    expect(
      is_number(reservation) and reservation > 0 and reservation <= cap,
      "#{name}.reservation_per_call_usd",
      "With max_cost_usd set, it must be a number above zero and no more than max_cost_usd."
    )
  end

  defp systemone_budget(_section, _name), do: :ok

  # Checked here, once both sections are known to be well formed. The name is
  # not echoed: it passed the name check, but so might a pasted key. The two
  # built-in providers need no entry; any other name does.
  defp systemone_selection(name, entries, field)
       when name not in [nil, "auto" | @systemone_builtin] do
    expect(
      Map.has_key?(entries, name),
      field,
      "It names a provider systemone_providers does not declare."
    )
  end

  defp systemone_selection(_name, _entries, _field), do: :ok

  defp validate_systemone_providers(providers) do
    Enum.reduce_while(providers, :ok, fn {name, settings}, :ok ->
      case validate_systemone_provider(name, settings) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  # As for search providers, the name is not echoed before it has passed the
  # name check: what sits in a key's place in a mistyped file may be the key.
  defp validate_systemone_provider(name, settings) do
    path = "systemone_providers.#{name}"

    with :ok <-
           expect(
             valid_backend_name?(name),
             "systemone_providers",
             "A provider's name is lowercase letters, digits and underscores."
           ),
         :ok <-
           expect(
             name != "auto",
             path,
             "auto is the default choice between typesafe and ixway, not a provider's name."
           ),
         :ok <- object(settings, path),
         :ok <- systemone_entry_fields(name, settings, path),
         :ok <- each_field(settings, path, &systemone_provider_field/2) do
      paired_rates(settings, path)
    end
  end

  # What each kind of entry may hold. TypeSafe's address is fixed, so its
  # entry is a key, a model and a tariff. A gateway key lives in the `ixway`
  # section, beside the gateway it opens, so the Ixway entry has no key of
  # its own: `api_key` there is named and sent to where the key belongs.
  defp systemone_entry_fields("typesafe", settings, path),
    do: known_fields(settings, @systemone_typesafe_fields, "#{path} section")

  defp systemone_entry_fields("ixway", %{"api_key" => _key}, path),
    do:
      invalid(
        "#{path}.api_key",
        "The Ixway key is IXWAY_API_KEY, or ixway.api_key in the config file."
      )

  defp systemone_entry_fields("ixway", settings, path) do
    with :ok <- known_fields(settings, @systemone_ixway_fields, "#{path} section") do
      expect(
        not Map.has_key?(settings, "base_url") or Ixway.valid_endpoint?(settings["base_url"]),
        "#{path}.base_url",
        @endpoint_expectation
      )
    end
  end

  defp systemone_entry_fields(_name, settings, path) do
    with :ok <- known_fields(settings, @systemone_provider_fields, "#{path} section") do
      expect(
        Map.has_key?(settings, "base_url"),
        path,
        "It must include base_url, the root before /v1/systemone."
      )
    end
  end

  # One rate alone prices nothing: the extension treats a half-declared
  # tariff as unknown, which under a dollar cap skips every evaluation
  # without a word. TypeSafe's published output rate is zero, so "set the
  # input rate" is the likely habit; here it is named instead.
  defp paired_rates(settings, path) do
    if Map.has_key?(settings, "input_per_million") == Map.has_key?(settings, "output_per_million"),
      do: :ok,
      else:
        invalid(
          path,
          "input_per_million and output_per_million go together: a tariff with one side " <>
            "cannot price an evaluation, so declare both or neither."
        )
  end

  defp systemone_provider_field("type", value),
    do: expect(value == "endpoint", "It must be endpoint: a POST /v1/systemone service.")

  # A path prefix is allowed, unlike an Ixway endpoint: a vendor's decision
  # API often lives under an account path, and the evaluation route keeps the prefix.
  defp systemone_provider_field("base_url", value),
    do:
      expect(
        valid_system_one_url?(value),
        "It must be an http(s) URL without credentials, query or fragment: the root before /v1/systemone."
      )

  defp systemone_provider_field("api_key", value), do: expect(key_text?(value), @key_expectation)

  defp systemone_provider_field("api_key_env", value),
    do: expect(valid_env_name?(value), "It must name an environment variable.")

  defp systemone_provider_field("api_key_header", value),
    do:
      expect(
        valid_header_name?(value) and String.downcase(value) != "authorization",
        "It must name a header other than Authorization; without it the key travels as a bearer token."
      )

  defp systemone_provider_field("headers", value),
    do:
      expect(
        valid_system_one_headers?(value),
        "It must be an object of header names to one-line values, without Authorization " <>
          "(the key belongs in api_key or api_key_env)."
      )

  defp systemone_provider_field("model", value),
    do: expect(is_binary(value) and String.trim(value) != "", "It must name a model.")

  defp systemone_provider_field(key, value) when key in ~w(input_per_million output_per_million),
    do: expect(is_number(value) and value >= 0, "It must be a number, zero or more.")

  # A backend's name in a credentials section: search and System One
  # providers share the rule, which is stricter than a model provider's
  # (`valid_provider_name?/1` allows a hyphen, as req_llm's ids do).
  defp valid_backend_name?(name),
    do: is_binary(name) and Regex.match?(~r/^[a-z][a-z0-9_]*$/, name)

  defp valid_env_name?(value),
    do: is_binary(value) and Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*$/, value)

  # Any header a vendor's API wants, except the one that carries the key:
  # `api_key` and `api_key_env` are what the file-permission check and the
  # inspect protocol keep private, and a header value is neither.
  defp valid_system_one_headers?(headers) when is_map(headers) do
    Enum.all?(headers, fn
      {name, value} when is_binary(value) ->
        valid_header_name?(name) and String.downcase(name) != "authorization" and
          not String.contains?(value, ["\r", "\n"])

      _header ->
        false
    end)
  end

  defp valid_system_one_headers?(_headers), do: false

  defp valid_header_name?(name),
    do: is_binary(name) and Regex.match?(~r/^[A-Za-z0-9!#$%&'*+.^_`|~-]+$/, name)

  defp valid_system_one_url?(url) when is_binary(url) do
    case URI.new(String.trim(url)) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        true

      _ ->
        false
    end
  end

  defp valid_system_one_url?(_url), do: false

  defp each_field(settings, path, check) do
    Enum.reduce_while(settings, :ok, fn {key, value}, :ok ->
      case check.(key, value) do
        :ok -> {:cont, :ok}
        {:error, expectation} -> {:halt, invalid("#{path}.#{key}", expectation)}
      end
    end)
  end

  defp expect(true, _expectation), do: :ok
  defp expect(false, expectation), do: {:error, expectation}

  defp expect(true, _path, _expectation), do: :ok
  defp expect(false, path, expectation), do: invalid(path, expectation)

  defp invalid(path, expectation),
    do: {:error, "Invalid lmx config field: #{path}. #{expectation}"}

  defp object(settings, _path) when is_map(settings), do: :ok
  defp object(_settings, path), do: invalid(path, "It must be an object.")

  # An environment variable name, or one with `*` wildcards (`NPM_*`).
  defp valid_env_pattern?(value),
    do: is_binary(value) and Regex.match?(~r/^[A-Za-z_*][A-Za-z0-9_*]*$/, value)

  # What a key field may hold: one line of text, the empty line included,
  # since `Config.without_empty_keys/2` reads that as a placeholder. What may be
  # saved as a key is `valid_key?/1`, which also wants something in it.
  defp key_text?(value), do: is_binary(value) and not String.contains?(value, ["\r", "\n"])

  @doc "Checks that a credential contains non-whitespace text on one line."
  @spec valid_key?(value :: term()) :: boolean()
  def valid_key?(value), do: key_text?(value) and String.trim(value) != ""

  @doc "Checks that the value parses as a provider and model."
  @spec valid_model?(value :: term()) :: boolean()
  def valid_model?(value) when is_binary(value), do: match?({:ok, _}, ModelSpec.split(value))
  def valid_model?(_value), do: false

  @doc "Checks for an absolute HTTP or HTTPS endpoint with a host."
  @spec valid_base_url?(url :: term()) :: boolean()
  def valid_base_url?(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        true

      _ ->
        false
    end
  end

  def valid_base_url?(_url), do: false
end
