defmodule Lemieux.Agent.Channel do
  @moduledoc """
  **Experimental.** Not part of the stable public API.

  Bind a declared conversation to a host adapter.

  A host mounts its usual `Lemieux.Supervisor` and calls `handle/3` from
  workers. Each address has an independent transcript. Workers for one
  address wait their turn on the runtime's registry. A turn uses an ordinary
  session and releases it when finished. Only the transcript persists.
  Use one runtime per store and route an address to a single node. Durable
  queues, webhook acknowledgement, approval screens and delivery belong
  to the application.

  The adapter decides how to identify and authorize events. The declaration
  chooses which triggers can start and continue a conversation. It grants
  no tools. Bindings require an explicit allowlist even for built-in tools.
  """

  @behaviour Lemieux.Ingress

  alias Lemieux.Agent.Channel.Adapter
  alias Lemieux.Agent.Channel.Turn
  alias Lemieux.Agent.Definition
  alias Lemieux.Approval
  alias Lemieux.Contract
  alias Lemieux.Harness
  alias Lemieux.Session
  alias Lemieux.Supervisor, as: Runtime

  @enforce_keys [:definition, :name, :route, :adapter, :harness, :opts]
  @derive {Inspect, only: [:name]}
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          definition: Definition.t(),
          name: String.t(),
          route: map(),
          adapter: {module(), term()},
          harness: Harness.t(),
          opts: keyword()
        }

  @type reply :: %{
          id: String.t(),
          session_id: String.t(),
          entry_id: String.t(),
          address: Adapter.address(),
          text: String.t()
        }

  @doc """
  Resolves one declaration against a trusted `{adapter, state}`, a tenant
  `:scope`, stable `:agent` name and `:installation`. These host identifiers
  must be independent of message authors and unique in the shared store.

  Supply `:supervisor`, `:store`, `:provider`, `:allow_tools` (defaults to
  none) and any `:tool_registry`, `:hooks`, `:cwd`, `:environment` or tighter
  `:max_requests`. `:run_deadline_ms` defaults to five minutes per turn.
  `:on_approval` takes the live request and tool call in the worker process.
  Keep the request on the server. Return quickly so the worker can continue
  observing the deadline. `:approval_ttl_ms` can shorten the five-minute TTL.
  """
  @spec bind(definition :: Definition.t(), name :: String.t(), opts :: keyword()) ::
          {:ok, t()} | {:error, term()}
  def bind(%Definition{} = definition, name, opts) do
    opts =
      Keyword.validate!(opts, [
        :adapter,
        :agent,
        :installation,
        :scope,
        :supervisor,
        :provider,
        :store,
        :allow_tools,
        :tool_registry,
        :hooks,
        :cwd,
        :environment,
        :max_requests,
        :approval_ttl_ms,
        :on_approval,
        run_deadline_ms: :timer.minutes(5)
      ])

    {module, _state} = adapter = Keyword.fetch!(opts, :adapter)

    route = %{
      name: name,
      adapter: module.name(),
      scope: Keyword.fetch!(opts, :scope),
      agent: Keyword.fetch!(opts, :agent),
      installation: Keyword.fetch!(opts, :installation)
    }

    with :ok <- check_binding(definition, route, opts),
         {:ok, harness} <- Definition.conversation_harness(definition, opts) do
      {:ok,
       %__MODULE__{
         definition: definition,
         name: name,
         route: route,
         adapter: adapter,
         harness: harness,
         opts: Keyword.drop(opts, [:adapter, :hooks, :tool_registry])
       }}
    end
  end

  defp check_binding(definition, route, opts) do
    spec = definition.channels[route.name]
    missing = definition.profile["tools"] -- Keyword.get(opts, :allow_tools, [])

    cond do
      is_nil(spec) ->
        {:error, :unknown_channel}

      spec["adapter"] != route.adapter ->
        {:error, :adapter_mismatch}

      not Enum.all?(Map.values(route), &reference?/1) ->
        {:error, :invalid_address}

      missing != [] ->
        {:error, {:tools_not_allowed, missing}}

      not (is_integer(opts[:run_deadline_ms]) and opts[:run_deadline_ms] > 0) ->
        {:error, :invalid_deadline}

      not Enum.all?([:supervisor, :provider, :store], &Keyword.has_key?(opts, &1)) ->
        {:error, :missing_runtime}

      true ->
        :ok
    end
  end

  @doc """
  Authorizes one event and returns only the final committed reply. Retries of
  the same authorized event return the same reply ID and text. Reusing an ID
  with changed content or actor fails. An interrupted attempt returns
  `:outcome_unknown` on retry so the host can reconcile any side effects.
  `:ignore` means the event did not address this agent.
  """
  @spec handle(binding :: t(), event :: term(), evidence :: term()) ::
          {:ok, reply()} | :ignore | {:error, term()}
  def handle(%__MODULE__{adapter: {module, state}} = binding, event, evidence) do
    with {:ok, message} <- module.decode(state, event),
         :ok <- validate(message) do
      address = Map.put(binding.route, :conversation, message.conversation)
      id = session_id(address)
      registry = Runtime.registry(binding.opts[:supervisor])

      # Resolve authority after waiting. A queued event may have lost access.
      Registry.lock(registry, {__MODULE__, id}, fn ->
        dispatch(binding, id, %{address: address, message: message}, evidence)
      end)
    end
  end

  defp dispatch(binding, id, context, evidence) do
    with {:ok, actor} <- authorized(binding.adapter, :input, context, evidence),
         do: Turn.run(binding, id, context, actor)
  end

  defp validate(%{id: id, conversation: path, text: text, trigger: trigger})
       when is_list(path) and length(path) in 1..16 and is_binary(text) and
              byte_size(text) in 1..1_048_576 do
    if Enum.all?([id, trigger | path], &reference?/1) and String.valid?(text) and
         String.trim(text) != "", do: :ok, else: {:error, :invalid_message}
  end

  defp validate(_message), do: {:error, :invalid_message}

  defp reference?(value) do
    is_binary(value) and byte_size(value) in 1..128 and String.valid?(value) and
      String.trim(value) != ""
  end

  defp session_id(address), do: "channel_" <> Contract.digest(address)

  @doc """
  Resolves a live approval without waiting behind its own turn. The session's
  current adapter must independently authorize this decision. A follow-up
  message, saved transcript or expired card cannot answer a pending call.
  """
  @spec resolve(
          binding :: t(),
          conversation :: [String.t()],
          request :: Approval.Request.t(),
          decision :: Approval.decision(),
          evidence :: term()
        ) :: :ok | {:error, term()}
  def resolve(
        %__MODULE__{} = binding,
        conversation,
        %Approval.Request{} = request,
        decision,
        evidence
      ) do
    id = session_id(Map.put(binding.route, :conversation, conversation))

    with true <- id == request.session_id,
         {:ok, session} <- Lemieux.session(binding.opts[:supervisor], id) do
      Session.resolve_approval(session, request, decision, attestation: evidence)
    else
      false -> {:error, :wrong_conversation}
      :error -> {:error, :stale_approval}
    end
  catch
    :exit, {reason, {GenServer, :call, _}} when reason in [:noproc, :normal, :shutdown] ->
      {:error, :stale_approval}
  end

  # One worker has already verified this particular input. The reference
  # keeps the original envelope and authentication material out of the session.
  @impl Lemieux.Ingress
  def attest(
        %{owner: caller, token: token, actor: actor, address: address},
        caller,
        :input,
        token,
        _context
      ),
      do: audit(actor, address)

  def attest(%{adapter: adapter, address: address}, _caller, :approval, claim, context) do
    with {:ok, actor} <-
           authorized(adapter, :approval, Map.put(context, :address, address), claim),
         do: audit(actor, address)
  end

  def attest(_, _, _, _, _), do: {:error, :unattested}

  defp authorized({module, state}, operation, context, evidence) do
    case module.authorize(state, operation, context, evidence) do
      {:ok, actor} -> if reference?(actor), do: {:ok, actor}, else: {:error, :unauthorized}
      {:error, _} = error -> error
      _other -> {:error, :unauthorized}
    end
  end

  defp audit(actor, address),
    do: {:ok, %{source: :host_rpc, actor: actor, channel: address.name}}
end
