defmodule Lemieux.Agent.Team.Policy do
  @moduledoc false

  alias Lemieux.Agent.Team.Tasks
  alias Lemieux.Clock
  alias Lemieux.Extensions.Team.Tool
  alias Lemieux.ModelSpec
  alias Lemieux.Provider
  alias Lemieux.Session.Configuration
  alias Lemieux.Tools.{Edit, Glob, Grep, Read, Write}

  @profiles %{
    "researcher" => %{"system" => "Investigate the assignment and cite decisive sources."},
    "reviewer" => %{
      "independent" => true,
      "system" => "Look for counterexamples and missing coverage. Report independently."
    },
    "writer" => %{
      "writer" => true,
      "system" => "Implement the assigned change, then report the patch and remaining checks."
    }
  }
  @defaults %{
    "mode" => "orchestrated",
    "member_model" => "auto",
    "max_members" => 6,
    "max_active" => 3,
    "max_requests" => 2_000,
    "timeout_ms" => 86_400_000,
    "max_wakes" => 12,
    "writers" => true,
    "profiles" => %{}
  }
  @profile_keys ~w(model reasoning_effort max_turns max_requests max_cost_usd system independent writer tools)
  @read_tools %{"read" => Read, "grep" => Grep, "glob" => Glob}

  # A retained specialist can serve many assignments. Give each the
  # ordinary turn allowance, while counting retries, compaction and every
  # follow-up against the same lifetime and whole-job request budgets.
  defp defaults do
    @defaults
    |> Map.put("max_turns", Configuration.defaults().max_turns)
    |> Map.put("max_tasks", Tasks.max_tasks())
  end

  @doc "Resolves data-only settings separately from executable host grants."
  @spec new(opts :: keyword()) :: {:ok, map()} | {:error, atom()}
  def new(opts) do
    settings = Keyword.get(opts, :settings, %{})

    if valid_settings?(settings) and valid_host?(opts) do
      settings = Map.merge(defaults(), settings)
      workspace = if settings["writers"], do: opts[:workspace]

      profiles =
        Map.merge(@profiles, settings["profiles"], fn _, base, custom ->
          Map.merge(base, custom)
        end)

      profiles = Map.reject(profiles, fn {_, p} -> p["writer"] == true and is_nil(workspace) end)

      {:ok,
       %{
         settings: settings,
         profiles: profiles,
         member_effort: opts[:member_effort],
         workspace: workspace,
         providers: Keyword.get(opts, :providers, %{}),
         clock: opts[:clock],
         prepare: opts[:prepare],
         authorize: opts[:authorize]
       }}
    else
      {:error, :invalid_team_settings}
    end
  end

  defp valid_host?(opts) do
    is_map(Keyword.get(opts, :providers, %{})) and valid_workspace?(opts[:workspace]) and
      valid_effort?(opts[:member_effort]) and
      (is_nil(opts[:authorize]) or is_function(opts[:authorize], 2)) and
      (is_nil(opts[:prepare]) or is_function(opts[:prepare], 2))
  end

  defp valid_effort?(nil), do: true

  defp valid_effort?({model, level}),
    do: member_model?(model) and model not in ~w(lead auto) and text?(level, 32)

  defp valid_effort?(_), do: false

  defp valid_workspace?(nil), do: true

  defp valid_workspace?(opts) do
    Keyword.keyword?(opts) and text?(opts[:directory], 4096) and
      (is_nil(opts[:checks]) or is_function(opts[:checks], 1))
  end

  @doc "Checks user configuration before assembly or any model call."
  @spec valid_settings?(settings :: term()) :: boolean()
  def valid_settings?(settings) when is_map(settings) do
    defaults = defaults()
    merged = Map.merge(defaults, settings)

    Map.keys(settings) -- Map.keys(defaults) == [] and
      merged["mode"] in ~w(orchestrated swarm) and is_boolean(merged["writers"]) and
      member_model?(merged["member_model"]) and limits?(merged) and profiles?(merged["profiles"])
  end

  def valid_settings?(_settings), do: false

  defp limits?(merged) do
    merged["max_members"] in 1..8 and merged["max_active"] in 1..8 and
      merged["max_tasks"] in 1..Tasks.max_tasks() and merged["max_turns"] in 1..10_000 and
      merged["max_requests"] in 1..10_000 and merged["timeout_ms"] in 1..86_400_000 and
      merged["max_wakes"] in 0..128
  end

  @doc "A host can follow the lead, use the role's policy or name one explicit route."
  @spec member_model?(choice :: term()) :: boolean()
  def member_model?(choice) when choice in ["lead", "auto"], do: true

  def member_model?(choice),
    do:
      text?(choice, 256) and match?({:ok, _}, ModelSpec.split(choice)) and
        not Regex.match?(~r/[\s\p{C}]/u, choice)

  @doc "Selects a model for future members only. Existing sessions keep their provider and context."
  @spec selection(settings :: map(), context :: map()) :: String.t()
  def selection(settings, context),
    do: get_in(context, [:choices, __MODULE__]) || settings["member_model"] || "auto"

  defp selected_model(policy, context, spec) do
    case selection(policy.settings, context) do
      "auto" -> spec["model"] || context.model
      "lead" -> context.model
      selected -> selected
    end
  end

  @doc "The host's effort applies only to the original member selection and resolved model."
  @spec member_effort(policy :: map(), context :: map()) :: String.t() | nil
  def member_effort(%{member_effort: {model, level}} = policy, context) do
    choice = selection(policy.settings, context)

    if choice != "auto" and choice == policy.settings["member_model"] and
         selected_model(policy, context, %{}) == model,
       do: level
  end

  def member_effort(_, _), do: nil

  defp profiles?(profiles) when is_map(profiles) and map_size(profiles) <= 24,
    do: Enum.all?(profiles, &profile?/1)

  defp profiles?(_), do: false

  defp profile?({name, profile}) when is_map(profile) do
    name?(name) and Map.keys(profile) -- @profile_keys == [] and
      Enum.all?(profile, &valid_field?/1) and valid_role?(name, profile)
  end

  defp profile?(_), do: false

  defp valid_role?("writer", profile),
    do: Map.get(profile, "writer", true) and not Map.has_key?(profile, "tools")

  defp valid_role?("reviewer", profile),
    do: Map.get(profile, "independent", true) and not writer?(profile)

  defp valid_role?("researcher", profile), do: not writer?(profile)
  defp valid_role?(_name, profile), do: not writer?(profile) or not Map.has_key?(profile, "tools")

  defp writer?(profile), do: profile["writer"] == true

  defp valid_field?({"model", model}),
    do: text?(model, 256) and match?({:ok, _}, ModelSpec.split(model))

  defp valid_field?({"system", system}), do: text?(system, 8192)
  defp valid_field?({"reasoning_effort", effort}), do: text?(effort, 32)

  defp valid_field?({field, limit}) when field in ~w(max_requests max_turns),
    do: limit in 1..10_000

  defp valid_field?({"max_cost_usd", cost}), do: is_number(cost) and cost > 0
  defp valid_field?({key, flag}) when key in ~w(independent writer), do: is_boolean(flag)

  defp valid_field?({"tools", names}) when is_list(names),
    do: length(names) <= 3 and Enum.uniq(names) == names and names -- Map.keys(@read_tools) == []

  defp valid_field?(_), do: false

  @doc "Stable member and task identifiers are data, never process names or atoms."
  @spec name?(value :: term()) :: boolean()
  def name?(value),
    do: text?(value, 48) and value != "lead" and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, value)

  @doc "Bounds text by bytes, including provider-supplied tool arguments."
  @spec text?(value :: term(), limit :: pos_integer()) :: boolean()
  def text?(value, limit),
    do:
      is_binary(value) and byte_size(value) in 1..limit and String.valid?(value) and
        String.trim(value) != ""

  @doc "Only profiles, never provider connections or their credentials, enter tool descriptions."
  @spec profiles(policy :: map(), writer? :: boolean()) :: [String.t()]
  def profiles(policy, writer?) do
    for {name, profile} <- policy.profiles, writer?(profile) == writer?, do: name
  end

  @doc "Resolves a member against the current host and the lead's live model."
  @spec resolve(
          policy :: map(),
          context :: map(),
          profile :: String.t(),
          writer? :: boolean(),
          requested :: term()
        ) ::
          {:ok, map()} | {:error, atom()}
  def resolve(policy, context, profile, writer?, requested \\ nil) do
    with {:ok, spec} <- fetch(policy, profile, writer?),
         {:ok, effort} <-
           effort(spec["reasoning_effort"] || member_effort(policy, context), requested),
         {:ok, provider} <- connection(policy, profile, context),
         tools = tools(spec, writer?),
         # Even a member without file tools needs a tool-capable route.
         # Use this exact catalog for validation and dispatch.
         catalog = tools ++ [Tool.peer(self(), spec["independent"] == true)],
         {:ok, provider, model} <-
           prepare(policy, provider, selected_model(policy, context, spec)),
         :ok <- supported(provider, model, catalog, effort) do
      {:ok,
       %{
         provider: provider,
         model: model,
         effort: effort,
         tools: tools,
         catalog: catalog,
         system: spec["system"],
         independent: spec["independent"] == true,
         turns: limit(policy, spec, "max_turns"),
         requests: limit(policy, spec, "max_requests"),
         cost: spec["max_cost_usd"]
       }}
    end
  end

  defp limit(policy, spec, key),
    do: min(Map.get(spec, key, policy.settings[key]), policy.settings[key])

  defp effort(fixed, nil), do: {:ok, fixed || "default"}
  defp effort(nil, requested) when is_binary(requested), do: {:ok, requested}
  defp effort(fixed, fixed), do: {:ok, fixed}
  defp effort(_, _), do: {:error, :fixed_reasoning_effort}

  defp fetch(policy, name, writer?) do
    case policy.profiles[name] do
      nil -> {:error, :unknown_profile}
      spec -> if writer?(spec) == writer?, do: {:ok, spec}, else: {:error, :wrong_tool}
    end
  end

  defp connection(policy, profile, context) do
    case Map.get(policy.providers, profile, context.provider) do
      {module, _} = provider when is_atom(module) and not is_nil(module) -> {:ok, provider}
      _invalid -> {:error, :invalid_provider}
    end
  end

  defp tools(_spec, true), do: [Read, Write, Edit]

  defp tools(spec, false),
    do: Enum.map(Map.get(spec, "tools", ~w(read grep glob)), &Map.fetch!(@read_tools, &1))

  defp prepare(%{prepare: nil}, provider, model), do: {:ok, provider, model}

  defp prepare(policy, provider, model) do
    case policy.prepare.(provider, model) do
      {:ok, _, _} = prepared -> prepared
      _ -> {:error, :model_unavailable}
    end
  end

  defp supported(provider, model, tools, effort) do
    cond do
      not text?(model, 256) -> {:error, :model_unavailable}
      not text?(effort, 32) -> {:error, :unsupported_effort}
      Provider.validate_model(provider, model, tools) != :ok -> {:error, :model_unavailable}
      effort == "default" or effort in Provider.reasoning_efforts(provider, model) -> :ok
      true -> {:error, :unsupported_effort}
    end
  end

  @doc "Time remaining on the coordinator's absolute clock, including time spent waiting on the host."
  @spec remaining(policy :: map()) :: non_neg_integer() | :infinity
  def remaining(%{deadline_at: deadline, clock: clock}),
    do: max(deadline - Clock.now_ms(clock), 0)

  def remaining(_policy), do: :infinity

  @doc "A persisted assignment conveys no authority on recovery."
  @spec authorize(policy :: map(), action :: atom(), context :: map()) :: :ok | {:error, atom()}
  def authorize(policy, action, context) do
    # A slow approval can overtake the expiry or DOWN in the mailbox.
    with true <- remaining(policy) != 0,
         true <- is_nil(policy.authorize) or policy.authorize.(action, context) == :ok,
         true <- remaining(policy) != 0 and Process.alive?(context.parent) do
      :ok
    else
      _ -> {:error, :not_authorized}
    end
  catch
    _kind, _error -> {:error, :not_authorized}
  end
end
