defmodule Lemieux.Extensions.Delegation.Routing do
  @moduledoc """
  Selects a host-approved scout for an assignment.

  The parent classifies the work. A short objective alone says little about
  its difficulty, so a cheaper route also needs one concrete starting file,
  a stopping condition and a small brief. Only the stock scout can take that
  route. A workspace role keeps its own prompt, tools and model choice.
  """

  alias Lemieux.Extensions.Delegation
  alias Lemieux.Provider
  alias Lemieux.Subagent.Definition
  alias Lemieux.Subagent.Delegate
  alias Lemieux.Subagent.Task
  alias Lemieux.Tools.Read

  @doc false
  @spec guidance(model :: String.t() | nil) :: String.t()
  def guidance(model) do
    target = if model, do: "the host's lighter model", else: "the normal scout model"

    """
    For one independent fact within a larger investigation, a repository-scout
    lookup uses #{target} with read only. Give one references item with a
    relative path and a concrete stop_when. Keep reasoning, verification and
    multi-file questions on investigation or review. If a lookup cannot
    establish the fact, read the decisive source or assign a focused review.
    """
  end

  @doc false
  @spec select(tool :: Delegate.t(), definition :: Definition.t(), task :: Task.t()) ::
          Definition.t()
  def select(tool, %Definition{id: "repository-scout"} = definition, %{kind: "lookup"} = task) do
    if small?(task) do
      lookup(definition, tool.options[:routing], hd(task.references)["path"])
    else
      trace(definition, "lookup", "broader_scope")
    end
  end

  def select(_tool, %Definition{id: "repository-scout"} = definition, %{kind: "review"}) do
    prompt = """
    Give an independent review. Look for a counterexample and check the
    strongest competing explanation. Identify the decisive lines and a test
    that could settle the question. State what remains unverified.
    """

    %{
      definition
      | max_turns: 24,
        max_requests: 32,
        timeout: :timer.minutes(5),
        system_prompt: prompt <> definition.system_prompt
    }
    |> trace("review", "independent_review")
  end

  def select(_tool, definition, task) do
    reason = if definition.id == "repository-scout", do: "investigation", else: "workspace_role"
    trace(definition, task.kind, reason)
  end

  defp small?(
         %{
           references: [%{"path" => path} = ref],
           stop_when: stop,
           context: nil,
           branch: nil,
           challenge: nil
         } = task
       )
       when is_binary(path) and is_binary(stop) do
    Enum.all?(Map.keys(ref), &(&1 in ~w(path digest))) and
      concrete?(path) and byte_size(task.objective) <= 512 and byte_size(stop) <= 256 and
      length(task.expected_evidence) <= 1 and length(task.acceptance_criteria) <= 1 and
      byte_size(JSON.encode!(Map.delete(Task.to_map(task), "snapshot"))) <= 2_048
  end

  defp small?(_task), do: false

  defp concrete?(path) do
    byte_size(path) in 1..512 and String.trim(path) != "" and Path.type(path) == :relative and
      not String.starts_with?(path, "~") and
      not String.contains?(path, ["*", "?", "[", "{", "\n", "\0"]) and
      not String.ends_with?(path, "/") and not Enum.any?(Path.split(path), &(&1 in [".", ".."]))
  end

  defp lookup(definition, routing, path) do
    {base, reason} =
      case routing.light do
        nil ->
          {definition, "no_light_model"}

        %{supported?: false} ->
          {definition, "light_unavailable"}

        light ->
          {%{definition | model: light.model, max_cost_usd: light.max_cost_usd}, "bounded_lookup"}
      end

    prompt = """
    Read the named file to find this one fact. Stop at the requested condition.
    If another file or deeper analysis is needed, report the gap for the parent.
    """

    %{
      base
      | tools: [%Read.OneFile{path: path}],
        metadata: Map.put(base.metadata, "read_path", path),
        max_turns: 6,
        max_requests: 8,
        timeout: :timer.minutes(2),
        system_prompt: prompt <> Delegation.citation_prompt()
    }
    |> trace("lookup", reason)
  end

  defp trace(definition, kind, reason) do
    source =
      if reason == "bounded_lookup",
        do: "scout_light_model",
        else: definition.metadata["model_source"] || "parent"

    route = %{"kind" => kind, "reason" => reason, "source" => source}
    %{definition | metadata: Map.put(definition.metadata, "route", route)}
  end

  @doc false
  @spec light(model :: String.t() | nil, provider :: Provider.t() | nil, prices :: map()) ::
          map() | nil
  def light(nil, _provider, _prices), do: nil

  def light(model, provider, prices) do
    supported = is_nil(provider) or Provider.validate_model(provider, model, [Read]) == :ok
    priced = supported and priced?(model, provider, prices)

    %{
      model: model,
      supported?: supported,
      max_cost_usd: Delegation.repository_scout(model, priced).max_cost_usd
    }
  end

  @doc false
  @spec priced?(model :: String.t(), provider :: Provider.t() | nil, prices :: map()) :: boolean()
  def priced?(model, provider, prices) do
    Map.get_lazy(prices, model, fn ->
      not is_nil(provider) and Delegation.priced?(provider, model)
    end)
  end
end
