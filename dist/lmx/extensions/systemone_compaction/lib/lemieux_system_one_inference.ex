defmodule LemieuxSystemOneInference do
  @moduledoc """
  Opt-in, request-local decisions around a fixed Lemieux reasoning model.

  Choose a mode and explicit features. Use `:discovery` for tool selection
  or `:wide_discovery` for a single initial batch of up to 64 operations
  in a scored mode. Choose `:effort` for reasoning effort and at most one log policy. `:log_runs`
  encodes repeated lines locally and retains all distinct observations,
  even when using a scorer for the other features. `:evidence` can rank
  blocks and omit lines. Scored modes send the user goal to the supplied ReqLLM
  client or provider. Evidence may send log excerpts, discovery may send
  tool names and descriptions. A shadow run transmits and pays too.

    * `:deterministic` uses local rules alone.
    * `:adaptive` asks only for ambiguous log blocks, ambiguous discovery
      matches or a supported effort choice. It reuses the prompt's choice.
    * `:always` asks about intent on each ordinary turn and uses the
      response to choose a follow-up risk check, then ranks eligible data.
    * `:batched` asks the intent and risk questions together.
    * `:shadow` evaluates the always policy without changing the request.

  A failure falls back to the ordinary request. No decision changes the
  provider or model, authorizes an action, edits stored messages or generates
  a final answer. For MCP, also pass `selector(opts)` to the discovery
  extension. This keeps its schema selection and authorization together.
  """
  @behaviour Lemieux.Extension
  import Kernel, except: [apply: 2]

  alias Lemieux.{Entry, Harness, Session}
  alias LemieuxSystemOne.Scorer
  alias LemieuxSystemOneInference.{Decision, Discovery, Evidence}

  @modes [:deterministic, :adaptive, :always, :batched, :shadow]
  @features [:evidence, :log_runs, :discovery, :wide_discovery, :effort]
  @view "systemone_inference.view"
  @options ~w(mode features provider client max_evaluations timeout_ms max_cost_usd
              reservation_per_call_usd input_per_million output_per_million)a

  @impl true
  @spec init(opts :: keyword()) :: {:ok, keyword()} | {:error, String.t()}
  def init(opts) do
    unless Keyword.keyword?(opts) and Keyword.drop(opts, @options) == [] and opts[:mode] in @modes do
      raise ArgumentError, "choose a System One inference mode and known options"
    end

    features = opts[:features]

    unless is_list(features) and features != [] and features -- @features == [] and
             not (:evidence in features and :log_runs in features) do
      raise ArgumentError,
            "choose unique discovery, effort and log features (log_runs or evidence)"
    end

    if :wide_discovery in features and (:discovery in features or opts[:mode] == :deterministic) do
      raise ArgumentError, "wide_discovery requires a scored mode and excludes discovery"
    end

    opts = opts |> Keyword.put_new(:max_evaluations, 24) |> Keyword.put_new(:timeout_ms, 2_000)

    unless opts[:max_evaluations] in 1..256 and opts[:timeout_ms] in 1..60_000 do
      raise ArgumentError, "max_evaluations must be 1..256 and timeout_ms 1..60000"
    end

    if opts[:client] && opts[:provider] do
      raise ArgumentError, "choose only one System One client or provider"
    end

    Scorer.validate_provider!(opts[:provider])

    if opts[:mode] != :deterministic and is_nil(Scorer.client(opts)) do
      raise ArgumentError, "System One inference requires an explicit provider or client"
    end

    for key <- [:max_cost_usd, :reservation_per_call_usd, :input_per_million, :output_per_million] do
      value = opts[key]

      unless is_nil(value) or (is_number(value) and value >= 0) do
        raise ArgumentError, "#{key} must be non-negative"
      end
    end

    cap = opts[:max_cost_usd]
    reservation = opts[:reservation_per_call_usd]

    if cap && not (is_number(reservation) and reservation > 0 and reservation <= cap) do
      raise ArgumentError, "a cost limit requires a positive reservation within the cap"
    end

    {:ok, opts}
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  @impl true
  @spec describe(opts :: keyword()) :: map()
  def describe(opts) do
    %{
      "mode" => Atom.to_string(opts[:mode]),
      "features" => Enum.map(opts[:features], &Atom.to_string/1),
      "provider" => Scorer.provider_name(opts),
      "max_evaluations" => opts[:max_evaluations],
      "max_cost_usd" => opts[:max_cost_usd],
      "reservation_per_call_usd" => opts[:reservation_per_call_usd],
      "timeout_ms" => opts[:timeout_ms]
    }
  end

  @impl true
  @spec apply(harness :: Harness.t(), opts :: keyword()) :: Harness.t()
  def apply(harness, opts) do
    if Enum.any?(opts[:features], &(&1 in [:log_runs, :evidence, :effort])) do
      Harness.append_hooks(harness, prepare_next_turn: &prepare(&1, &2, opts))
    else
      harness
    end
  end

  @doc "Builds the optional MCPDiscovery selector from the same explicit configuration."
  @spec selector(opts :: keyword()) :: function() | nil
  def selector(opts) do
    case init(opts) do
      {:ok, validated} ->
        if Enum.any?(validated[:features], &(&1 in [:discovery, :wide_discovery])) do
          fn request, context, limit ->
            case prompt(request, context) do
              {user, active} -> Discovery.select(request, user, active, context, validated, limit)
              nil -> :manual
            end
          end
        end

      {:error, reason} ->
        raise ArgumentError, reason
    end
  end

  defp prompt(request, context) do
    if Decision.root_prompt?(context) do
      recent = Enum.reverse(request.entries)
      {tail, prompt} = Enum.split_while(recent, &(&1.type != :user))

      case prompt do
        [%Entry{payload: %{"text" => goal} = payload} = user | _]
        when is_binary(goal) and byte_size(goal) in 1..2000 and
               not is_map_key(payload, "stop_hook") and not is_map_key(payload, "source") ->
          active = tail |> Enum.filter(&(&1.type in [:tool_result, :assistant])) |> Enum.reverse()
          {user, active}

        _ ->
          nil
      end
    end
  end

  defp prepare(request, context, opts) do
    with {user, active} <- prompt(request, context),
         efforts = efforts(request, context, opts),
         {:ok, verdict} <- route(user, active, context, opts, efforts) do
      effort = effort(verdict, efforts)

      {projected, views} = project(request, user, active, context, opts, verdict)

      commit(request, projected, effort, views, context, opts)
    else
      _ -> {:ok, request}
    end
  end

  defp project(request, user, active, context, opts, verdict) do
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
      if info.model == request.model, do: info.reasoning_efforts, else: []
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

  defp route(user, active, context, opts, efforts) do
    if :evidence in opts[:features] or :effort in opts[:features] do
      classify(user, active, context, opts, efforts)
    else
      {:ok, @local}
    end
  end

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
        with {:ok, intent} <- Decision.ask(context, opts, "intent", id, state, @intent) do
          question =
            if intent["complex"] >= 0.5,
              do:
                "Would reconciling evidence or considering multiple causes reduce the chance of a wrong answer?",
              else: @risk

          with {:ok, risk} <-
                 Decision.ask(context, opts, "review", id, state, %{"risk" => question}) do
            {:ok, Map.merge(intent, risk)}
          end
        end
    end
  end

  defp effort(scores, efforts) do
    cond do
      scores["complex"] >= 0.7 and scores["risk"] >= 0.65 and "high" in efforts -> "high"
      scores["complex"] <= 0.2 and scores["risk"] <= 0.2 and "low" in efforts -> "low"
      true -> nil
    end
  end

  defp commit(request, _, nil, [], _, _), do: {:ok, request}

  defp commit(request, projected, effort, views, context, opts) do
    report = %{
      "views" => views,
      "effort" => effort,
      "applied" => opts[:mode] != :shadow,
      "request_id" => context[:request_id]
    }

    with {:ok, doc} <- Session.document(context.session, @view),
         {:ok, _} <- Session.put_document(context.session, @view, doc.revision, report),
         true <- report["applied"] do
      params =
        if effort,
          do: Keyword.put(projected.params, :reasoning_effort, effort),
          else: projected.params

      {:ok, %{projected | params: params}}
    else
      _ -> {:ok, request}
    end
  end
end
