defmodule Lemieux.Extensions.SystemOne.Inference do
  @moduledoc """
  Automatic, request-local savings around a fixed reasoning model.

  The coding recipe uses *auto*. Without a destination it encodes repeated
  lines locally and can suggest one unambiguous match from a hidden MCP
  catalog. A provider or client authorizes one wide round per eligible
  prompt, sending the goal, names and short descriptions only. No provider
  is inferred from compaction settings, a key or the generation model.

  Embedders can grant a specific read set and independently verify typed
  fields via the `:records` callback in `Lemieux.Extensions.SystemOne.Records`.
  This does not reuse a scoring provider or a generation schema.

  Choose a mode and explicit features. Use `:discovery` for tool selection
  or `:wide_discovery` for a single initial batch of up to 64 operations
  in a scored mode. Choose `:effort` for reasoning effort and at most one log policy. `:log_runs`
  encodes repeated lines locally and retains all distinct observations,
  even when using a scorer for the other features. `:evidence` can rank
  blocks and omit lines. Scored modes send the user goal to the supplied ReqLLM
  client or provider. Evidence may send log excerpts, discovery may send
  tool names and descriptions. A shadow run transmits and pays too.

    * `:deterministic` keeps the local defaults even with a shared provider.
    * `:adaptive` asks only for ambiguous log blocks, ambiguous discovery
      matches or a supported effort choice. It reuses the prompt's choice.
    * `:always` asks about intent on each ordinary turn and uses the
      response to choose a follow-up risk check, then ranks eligible data.
    * `:batched` asks the intent and risk questions together.
    * `:shadow` evaluates the always policy without changing the request.

  The MCP discovery extension consumes the recommendation only while it
  hides schemas. Its own explicit selector wins. Only the original tools
  can execute and all of their authorization checks still apply. A ranking
  failure preserves the original evidence. Independent local encoding can
  still run when a remote effort decision fails.
  """
  @behaviour Lemieux.Extension
  import Kernel, except: [apply: 2]

  alias Lemieux.Extensions.SystemOne.{Decision, Discovery, Evidence, Records, Scorer}
  alias Lemieux.{Harness, Session}

  @modes [:auto, :deterministic, :adaptive, :always, :batched, :shadow]
  @features [:evidence, :log_runs, :discovery, :wide_discovery, :effort]
  @view "systemone_inference.view"
  @options ~w(mode features records provider client max_evaluations timeout_ms max_cost_usd
              reservation_per_call_usd input_per_million output_per_million)a

  @impl true
  @spec init(opts :: keyword()) :: {:ok, keyword()} | {:error, String.t()}
  def init(opts) do
    unless Keyword.keyword?(opts) and Keyword.drop(opts, @options) == [] do
      raise ArgumentError, "choose known System One inference options"
    end

    opts = Keyword.merge([mode: :auto, max_evaluations: 24, timeout_ms: 2_000], opts)
    remote? = not is_nil(opts[:provider] || opts[:client])
    validate_limits!(opts)
    validate_provider!(opts)

    if not is_nil(opts[:records]) and (opts[:mode] != :auto or not is_function(opts[:records], 2)) do
      raise ArgumentError, "records requires auto mode and a function of the goal and read paths"
    end

    with {:ok, features} <- features(opts[:mode], opts[:features], remote?) do
      {:ok, Keyword.put(opts, :features, features)}
    end
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  # CLI validation runs before looking up credentials. Both hosts resolve
  # the same defaults and reject combinations which cannot do anything.
  @doc false
  @spec features(mode :: atom(), requested :: list() | nil, remote? :: boolean()) ::
          {:ok, [atom()]} | {:error, String.t()}
  def features(:deterministic, nil, _), do: features(:auto, nil, false)
  def features(:auto, nil, true), do: {:ok, [:log_runs, :wide_discovery]}
  def features(:auto, nil, false), do: {:ok, [:log_runs, :discovery]}

  def features(mode, [_ | _] = features, remote?) when mode in @modes do
    cond do
      features -- @features != [] ->
        {:error, "choose known features once each"}

      :log_runs in features and :evidence in features ->
        {:error, "choose one log policy"}

      :wide_discovery in features and :discovery in features ->
        {:error, "choose one discovery policy"}

      true ->
        check_policy(mode, features, remote?)
    end
  end

  def features(_, _, _), do: {:error, "choose a mode and its features"}

  defp check_policy(:auto, features, true) do
    if Enum.any?(features, &(&1 in [:discovery, :wide_discovery])) do
      features = Enum.map(features, &if(&1 == :discovery, do: :wide_discovery, else: &1))
      auto_features(features)
    else
      {:error, "a provider in auto mode requires discovery"}
    end
  end

  defp check_policy(mode, features, remote?) do
    cond do
      mode == :deterministic and Enum.any?(features, &(&1 in [:effort, :wide_discovery])) ->
        {:error, "effort and wide_discovery require a scored mode"}

      :wide_discovery in features and not remote? ->
        {:error, "wide_discovery requires an explicit provider or client"}

      mode == :auto ->
        auto_features(features)

      true ->
        {:ok, features}
    end
  end

  defp auto_features(features) do
    if Enum.any?(features, &(&1 in [:effort, :evidence])),
      do: {:error, "effort and evidence require an explicit mode"},
      else: {:ok, features}
  end

  defp validate_provider!(opts) do
    if opts[:client] && opts[:provider] do
      raise ArgumentError, "choose only one System One client or provider"
    end

    Scorer.validate_provider!(opts[:provider])

    requires_client? =
      opts[:mode] not in [:auto, :deterministic] or not is_nil(opts[:client]) or
        not is_nil(opts[:provider])

    if requires_client? and is_nil(Scorer.client(opts)) do
      raise ArgumentError, "System One inference requires an explicit provider or client"
    end
  end

  defp validate_limits!(opts) do
    unless opts[:max_evaluations] in 1..256 and opts[:timeout_ms] in 1..60_000 do
      raise ArgumentError, "max_evaluations must be 1..256 and timeout_ms 1..60000"
    end

    unless Scorer.valid_costs?(opts), do: raise(ArgumentError, "costs must be non-negative")
    cap = opts[:max_cost_usd]
    reservation = opts[:reservation_per_call_usd]

    if cap && not (is_number(reservation) and reservation > 0 and reservation <= cap) do
      raise ArgumentError, "a cost limit requires a positive reservation within the cap"
    end
  end

  @impl true
  @spec describe(opts :: keyword()) :: map()
  def describe(opts) do
    %{
      "mode" => Atom.to_string(opts[:mode]),
      "features" => Enum.map(opts[:features], &Atom.to_string/1),
      "provider" => Scorer.provider_name(opts),
      "records" => is_function(opts[:records], 2),
      "max_evaluations" => opts[:max_evaluations],
      "max_cost_usd" => opts[:max_cost_usd],
      "reservation_per_call_usd" => opts[:reservation_per_call_usd],
      "timeout_ms" => opts[:timeout_ms]
    }
  end

  @impl true
  @spec apply(harness :: Harness.t(), opts :: keyword()) :: Harness.t()
  def apply(harness, opts) do
    harness =
      case recommendation(opts) do
        nil -> harness
        recommend -> Harness.append_hooks(harness, recommend_tools: recommend)
      end

    if is_function(opts[:records], 2) or
         Enum.any?(opts[:features], &(&1 in [:log_runs, :evidence, :effort])) do
      Harness.append_hooks(harness, prepare_next_turn: &prepare(&1, &2, opts))
    else
      harness
    end
  end

  @doc "Builds the optional MCPDiscovery selector from the same explicit configuration."
  @spec selector(opts :: keyword()) :: function() | nil
  def selector(opts) do
    case init(opts) do
      {:ok, validated} -> recommendation(validated)
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  defp recommendation(opts) do
    if Enum.any?(opts[:features], &(&1 in [:discovery, :wide_discovery])) do
      &recommend(&1, &2, &3, opts)
    end
  end

  defp recommend(request, context, limit, opts) do
    case Decision.prompt(request, context) do
      {user, active} ->
        Discovery.select(request, user, active, context, opts, limit)

      nil ->
        Decision.observe(context, :discovery, :ineligible_prompt)
        :manual
    end
  end

  defp prepare(request, context, opts) do
    with {user, active} <- Decision.prompt(request, context),
         efforts = efforts(request, context, opts),
         {:ok, verdict} <- route(request, user, active, context, opts, efforts) do
      {projected, views} = project(request, user, active, context, opts, verdict)
      commit(request, projected, effort(verdict, efforts), views, context, opts)
    else
      nil ->
        Decision.observe(context, :view, :ineligible_prompt)
        {:ok, request}

      :skip ->
        {:ok, request}
    end
  end

  defp project(request, user, active, context, opts, verdict) do
    case Records.project(request, user, active, context, opts[:records]) do
      :pass -> evidence(request, user, active, context, opts, verdict)
      result -> result
    end
  end

  defp evidence(request, user, active, context, opts, verdict) do
    cond do
      :log_runs in opts[:features] ->
        # Never pass the decision route to the local encoder. Discovery
        # and effort are separate permissions from sending a log.
        Evidence.project(request, user, active, context, mode: :deterministic)

      :evidence in opts[:features] and verdict["verbatim"] < 0.5 ->
        opts = Keyword.put(opts, :cautious, verdict["risk"] >= 0.8)
        Evidence.project(request, user, active, context, opts)

      true ->
        {request, []}
    end
  end

  defp efforts(request, context, opts) do
    if :effort in opts[:features] and
         request.params[:reasoning_effort] in [nil, "default", :default] do
      info = Session.info(context.session)

      if info.model == request.model,
        do: Enum.filter(info.reasoning_efforts, &(&1 in ["low", "high"])),
        else: []
    else
      []
    end
  end

  @intent %{
    "complex" => "Does this task require multi-step reasoning, diagnosis or comparing evidence?",
    "verbatim" =>
      "Does the task demand complete reproduction, enumeration or exact wording of the log?"
  }
  @risk "Could a quick answer easily miss a constraint, cause or conflicting observation?"
  @local %{"verbatim" => 0, "risk" => 0.5, "complex" => 0.5}

  defp route(request, user, active, context, opts, efforts) do
    if efforts != [] or
         (:evidence in opts[:features] and opts[:mode] in [:always, :batched, :shadow] and
            Evidence.candidates(request, user, active, context, opts[:mode]) != []) do
      classify(user, active, context, opts, efforts) |> local_fallback(opts)
    else
      {:ok, @local}
    end
  end

  defp local_fallback(:skip, opts),
    do: if(:log_runs in opts[:features], do: {:ok, @local}, else: :skip)

  defp local_fallback(result, _), do: result

  defp classify(user, active, context, opts, efforts) do
    results = Enum.filter(active, &(&1.type == :tool_result))
    errors = Enum.count(results, &(&1.payload["error"] == true))
    goal = %{"goal" => user.payload["text"]}
    state = Map.merge(goal, %{"observations" => length(results), "errors" => errors})
    id = {user.id, Enum.map(active, & &1.id)}

    case opts[:mode] do
      :deterministic ->
        {:ok, @local}

      :adaptive when efforts == [] ->
        {:ok, @local}

      :adaptive ->
        Decision.ask(context, opts, "route", user.id, goal, Map.put(@intent, "risk", @risk))

      :batched ->
        Decision.ask(context, opts, "route", id, state, Map.put(@intent, "risk", @risk))

      _ ->
        review(context, opts, id, state)
    end
  end

  defp review(context, opts, id, state) do
    with {:ok, intent} <- Decision.ask(context, opts, "intent", id, state, @intent),
         {:ok, risk} <-
           Decision.ask(context, opts, "review", id, state, %{"risk" => risk(intent)}) do
      {:ok, Map.merge(intent, risk)}
    end
  end

  defp risk(%{"complex" => score}) when score >= 0.5,
    do:
      "Would reconciling evidence or considering multiple causes reduce the chance of a wrong answer?"

  defp risk(_), do: @risk

  defp effort(scores, efforts) do
    cond do
      scores["complex"] >= 0.7 and scores["risk"] >= 0.65 and "high" in efforts -> "high"
      scores["complex"] <= 0.2 and scores["risk"] <= 0.2 and "low" in efforts -> "low"
      true -> nil
    end
  end

  defp commit(request, _, nil, [], context, opts) do
    if :effort in opts[:features], do: Decision.observe(context, :effort, :unchanged)
    {:ok, request}
  end

  defp commit(request, projected, effort, views, context, opts) do
    report = %{
      "views" => views,
      "effort" => effort,
      "applied" => opts[:mode] != :shadow,
      "request_id" => context[:request_id]
    }

    with {:ok, doc} <- Session.document(context.session, @view),
         {:ok, _} <- Session.put_document(context.session, @view, doc.revision, report) do
      observe_view(context, report)
      if report["applied"], do: {:ok, put_effort(projected, effort)}, else: {:ok, request}
    else
      _ ->
        Decision.observe(context, :view, :checkpoint_failed)
        {:ok, request}
    end
  end

  defp observe_view(context, report) do
    status = if report["applied"], do: :applied, else: :shadow
    if report["effort"], do: Decision.observe(context, :effort, status)

    for row <- report["views"] do
      Decision.observe(context, :view, status, %{
        source_bytes: row["source_bytes"],
        view_bytes: row["view_bytes"]
      })
    end
  end

  defp put_effort(request, nil), do: request

  defp put_effort(request, effort),
    do: %{request | params: Keyword.put(request.params, :reasoning_effort, effort)}
end
