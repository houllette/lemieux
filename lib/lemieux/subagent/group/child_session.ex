defmodule Lemieux.Subagent.Group.ChildSession do
  @moduledoc false

  alias Lemieux.Session
  alias Lemieux.Subagent.Definition
  alias Lemieux.Subagent.Task, as: SubagentTask
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Tool

  @doc "Starts a child with the coordinator as its owner and returns the selected provider."
  @spec start(state :: map(), child :: map()) ::
          {:ok, pid(), {module(), term()}} | {:error, term()}
  def start(state, child) do
    request = child.request
    definition = request.definition
    provider = provider(state, request)
    extra = child_options(state.child_options, request)

    protected = [
      id: child.id,
      supervisor: state.supervisor,
      provider: provider,
      provider_limiter: state.context.provider_limiter,
      provider_limit_key: state.context.provider_limit_key,
      root_session_id: state.root_id,
      job_budget: state.context.job_budget,
      execution: Map.get(state.context, :execution),
      job_limits: nil,
      store: state.context.store,
      model: definition.model,
      system: system_prompt(state, request, child.id),
      output_schema: output_schema(definition),
      tools: definition.tools,
      hooks: state.context.hooks,
      cwd: state.context.cwd,
      environment: state.context.environment,
      max_turns: definition.max_turns,
      max_cost_usd: definition.max_cost_usd,
      max_requests: child.max_requests,
      # One time for the whole tree. A test that drives the group on a
      # `Lemieux.Clock.Manual` drives its children's deadlines and retry
      # backoff with the same clock, rather than leaving them on the real
      # clock, which no amount of advancing reaches.
      clock: state.clock,
      lifetime_owner: self(),
      subscriber: self()
    ]

    with {:ok, session} <- start_session(Keyword.merge(extra, protected)) do
      {:ok, session, provider}
    end
  end

  # `Lemieux.start_session/1` raises in its caller for a provider that is not
  # a `{module, state}` pair — a host's mistake, reported where it was made.
  # Here the caller is this coordinator, and the provider is whatever a host's
  # `:provider_factory` or `:providers` map handed one child: the raise took
  # the whole group down with it, siblings and all, where before that check
  # only the child failed. So the shape is checked first, and a malformed
  # provider fails its own child as any other start failure does — named by
  # key, never by value, since a provider's state carries its credentials and
  # the reason is written into the envelope the parent model reads.
  defp start_session(opts) do
    case Keyword.get(opts, :provider) do
      {module, _state} when is_atom(module) and not is_nil(module) ->
        Lemieux.start_session(opts)

      _malformed ->
        {:error, {:invalid_session_options, :provider}}
    end
  end

  @doc "Starts the prompt in a supervised task and reports the outcome to the group."
  @spec prompt(state :: map(), child :: map()) :: DynamicSupervisor.on_start_child()
  def prompt(state, child) do
    group = self()
    prompt = SubagentTask.prompt(child.request.task)

    Task.Supervisor.start_child(Sup.task_supervisor(state.supervisor), fn ->
      send(group, {:child_prompted, child.id, Session.prompt(child.session, prompt)})
    end)
  end

  defp system_prompt(state, request, child_id) do
    definition = request.definition

    [
      "You are a depth-one delegated investigator. The parent owns the decision and every write.",
      "Use only the supplied read-only tools. Do not attempt to delegate, modify repository files, or mutate an external system. If read-only bash is supplied, run analysis scripts inline within its enforced sandbox. For long scripts use background true, do independent reading, then yield; the host waits for completion without model polling.",
      "Your context is fresh by design. Treat the explicit brief, policy, snapshot, and references as complete; report uncertainty instead of inventing missing parent context.",
      definition.system_prompt,
      "Definition id: #{definition.id}",
      "Definition digest: #{Definition.digest(definition)}",
      "Root session id: #{state.root_id}",
      "Parent session id: #{state.parent_id}",
      "Group id: #{state.id}",
      "Child id: #{child_id}",
      "Inherited policy: #{JSON.encode!(state.policy)}",
      "Return exactly one JSON object matching this schema; do not wrap it in Markdown:\n#{JSON.encode!(definition.result_schema.schema())}"
    ]
    |> Enum.join("\n\n")
  end

  @doc "Captures the delegated brief and the first recorded request, when available."
  @spec input(state :: map(), child :: map(), session :: map() | nil) :: map()
  def input(state, child, session) do
    request = child.request

    input = %{
      "definition_id" => request.definition.id,
      "definition_digest" => Definition.digest(request.definition),
      "model" => request.definition.model,
      "route" => Map.get(request.definition.metadata, "route", %{}),
      "tools" => Enum.map(request.definition.tools, &Tool.name/1),
      "task" => SubagentTask.to_map(request.task),
      "system_prompt" => system_prompt(state, request, child.id),
      "user_prompt" => SubagentTask.prompt(request.task)
    }

    case session && Enum.find(Map.get(session, :entries, []), &(&1.type == :request)) do
      nil -> input
      entry -> Map.put(input, "request", entry.payload)
    end
  end

  defp provider(%{provider_factory: fun}, request) when is_function(fun, 1), do: fun.(request)

  defp provider(%{provider_factory: fun}, request) when is_function(fun, 2),
    do: fun.(request.definition, request.task)

  defp provider(state, request) do
    Map.get(state.providers, request.definition.id, state.context.provider)
  end

  defp child_options(fun, request) when is_function(fun, 1), do: fun.(request)
  defp child_options(options, _request) when is_list(options), do: options

  # Provider-native structured output is frequently a forced synthetic tool call.
  # Offering it beside investigative tools stops the child ever choosing `read`,
  # and Lemieux cannot execute the provider's private tool. Tool-using children
  # follow the schema in their system prompt and are validated after the final
  # assistant response.
  defp output_schema(%Definition{tools: []} = definition), do: definition.result_schema.schema()
  defp output_schema(%Definition{}), do: nil
end
