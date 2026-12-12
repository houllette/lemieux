defmodule InferenceTrial.Tier do
  @moduledoc """
  Compare three fixed subscription models, a prompt-length rule, a
  closed choice and several binary decision policies. Choose once
  before the first prompt, with no access to tools, answers or grades.
  Every arm then runs the same focused discovery and log policy.
  """
  alias Lemieux.Session
  alias LemieuxSystemOneInference.Decision

  @arms ~w(tier_low tier_mid tier_high tier_length tier_batch tier_tree tier_choice tier_gate tier_save)a
  @simple "Can a direct lookup or a straightforward edit following explicit instructions settle this task?"
  @exception "Could a missing value, competing source or exception make the straightforward answer wrong?"
  @hard "Does the task demand reconciling multiple pieces of evidence or reasoning through interacting constraints?"
  @profile {
    "Which profile best describes the work needed to answer the goal? Classify solely by the actions and evidence required.",
    %{
      "mechanical" =>
        "Retrieve a single explicit value, transcribe it, do basic arithmetic, or make a literal change to named files. No diagnosis.",
      "localized" =>
        "Inspect one source or query a service and interpret the result. Follow a few constraints on which values apply.",
      "investigation" =>
        "Resolve conflicting sources, trace causes or combine evidence from separate files or systems to calculate outcomes."
    }
  }

  @spec arms() :: [atom()]
  def arms, do: @arms

  @spec models!(arms :: [atom()], opts :: keyword()) :: [String.t()]
  def models!(arms, opts) do
    if Enum.any?(arms, &(&1 in @arms)) or opts[:tier_models] do
      pair = String.split(opts[:tier_models] || "", ",")
      all = [opts[:model] | pair]

      unless Enum.all?(arms, &(&1 in @arms)) and length(pair) == 2 and
               length(Enum.uniq(all)) == 3 and
               Enum.all?(all, &match?("openai_codex:" <> id when id != "", &1)) do
        raise ArgumentError,
              "tier arms require a middle Codex model and --tier-models LOW,HIGH on the same route"
      end

      pair
    else
      []
    end
  end

  @spec prepare(session :: pid(), prompt :: String.t(), arm :: atom(), cfg :: map()) :: map()
  def prepare(session, prompt, arm, cfg) when arm in @arms do
    [low, high] = cfg.tier_models
    id = Session.id(session)
    ctx = %{session: session, session_id: id, root_session_id: id}

    ask = fn
      stage, {_, _} = rubric ->
        Decision.pick(ctx, cfg.scorer, stage, id, %{"goal" => prompt}, rubric)

      stage, prompts ->
        Decision.ask(ctx, cfg.scorer, stage, id, %{"goal" => prompt}, prompts)
    end

    model =
      case choose(arm, String.length(prompt), ask) do
        :low -> low
        :high -> high
        :mid -> cfg.model
      end

    if model != cfg.model do
      {:ok, ^model} = Session.set_model(session, model)
    end

    %{cfg | model: model}
  end

  def prepare(_, _, _, cfg), do: cfg

  defp choose(:tier_low, _, _), do: :low
  defp choose(:tier_mid, _, _), do: :mid
  defp choose(:tier_high, _, _), do: :high
  defp choose(:tier_length, n, _) when n <= 120, do: :low
  defp choose(:tier_length, n, _) when n >= 300, do: :high
  defp choose(:tier_length, _, _), do: :mid

  defp choose(:tier_choice, _, ask) do
    case ask.("profile", @profile) do
      {:ok, "mechanical"} -> :low
      {:ok, "investigation"} -> :high
      _ -> :mid
    end
  end

  defp choose(arm, _, ask) when arm in [:tier_gate, :tier_save] do
    case ask.("hard", %{"hard" => @hard}) do
      {:ok, %{"hard" => p}} when p <= 0.2 and arm == :tier_save ->
        :low

      {:ok, %{"hard" => p}} when p >= 0.8 and arm == :tier_gate ->
        :high

      {:ok, %{"hard" => p}} when p <= 0.2 ->
        case ask.("simple", %{"simple" => @simple}) do
          {:ok, %{"simple" => q}} when q >= 0.65 -> :low
          _ -> :mid
        end

      _ ->
        :mid
    end
  end

  defp choose(:tier_batch, _, ask) do
    case ask.("tier", %{"simple" => @simple, "hard" => @hard}) do
      {:ok, %{"simple" => s, "hard" => h}} when s >= 0.8 and h <= 0.2 -> :low
      {:ok, %{"simple" => s, "hard" => h}} when s <= 0.2 and h >= 0.8 -> :high
      _ -> :mid
    end
  end

  defp choose(:tier_tree, _, ask) do
    case ask.("simple", %{"simple" => @simple}) do
      {:ok, %{"simple" => p}} when p >= 0.5 ->
        case ask.("exception", %{"exception" => @exception}) do
          {:ok, %{"exception" => q}} when p >= 0.8 and q <= 0.2 -> :low
          _ -> :mid
        end

      {:ok, %{"simple" => p}} ->
        case ask.("hard", %{"hard" => @hard}) do
          {:ok, %{"hard" => q}} when p <= 0.2 and q >= 0.8 -> :high
          _ -> :mid
        end

      :skip ->
        :mid
    end
  end
end
