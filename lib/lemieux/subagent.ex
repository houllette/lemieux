defmodule Lemieux.Subagent do
  @moduledoc """
  Depth-one, bounded, read-only delegation owned by a parent session.

  This is intentionally not a general multi-agent framework. A parent reserves
  one foreground group, one to three ordinary `Lemieux.Session` children read
  an explicit snapshot through certified read-only tools, and an ordered
  all-settled result returns to the parent. Children cannot receive the
  `delegate` tool, broaden their authority, survive as background peers, or
  write to the shared checkout.

  `spawn/4` and `spawn_many/3` return after durable spawn intents and atomic
  admission, not after model work. `await/2` is only a convenience over the
  addressable group; it never owns child lifetime. Refs contain an unforgeable
  live control capability in addition to public transcript ids, because a pid
  or id by itself is not authorization.
  """

  alias Lemieux.OpenTelemetry
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Subagent.Access
  alias Lemieux.Subagent.Definition
  alias Lemieux.Subagent.Group
  alias Lemieux.Subagent.Group.Ref, as: GroupRef
  alias Lemieux.Subagent.Ref
  alias Lemieux.Subagent.Replay
  alias Lemieux.Subagent.Request
  alias Lemieux.Subagent.Snapshot
  alias Lemieux.Subagent.Task
  alias Lemieux.Supervisor, as: Sup

  @default_fan_out 3
  @hard_fan_out 4

  @doc "Starts one child and returns its addressable ref."
  @spec spawn(
          parent :: Session.session() | String.t(),
          definition :: Definition.t(),
          task :: Task.t(),
          opts :: keyword()
        ) :: {:ok, Ref.t()} | {:error, term()}
  def spawn(parent, %Definition{} = definition, %Task{} = task, opts \\ []) do
    with {:ok, group_ref} <- spawn_many(parent, [Request.new(definition, task)], opts),
         {:ok, [child_ref]} <- children(group_ref) do
      {:ok, child_ref}
    end
  end

  @doc """
  Starts an atomically admitted, input-ordered fan-out.

  Returns once the reservation holds and the spawn intents are durable, not
  once the children have answered — `await/2` is for that.

  Required: `:max_cost_usd`, the whole tree's allowance.

  Optional:

    * `:timeout` — the group's own hard deadline, one hour by default. It
      is a ceiling on waiting, not the guard against a stuck child: that is
      the check below and the budgets.
    * `:deadline_ms` — a host allowance composed with the group's. The
      effective deadline is the shorter of the two, it is persisted in each
      spawn intent with its source, and every child's hard clock is clamped
      to what is left of it. A definition's own `timeout` cannot extend it.
    * `:check_sources` — when true, recheck local files cited in observed
      read windows at group settlement. Off for direct calls, enabled by
      the shipped delegation extension. Other environments stay unverified.
    * `:acceptance_checks` — criterion strings mapped to functions for
      `Lemieux.Subagent.Acceptance.assess/3`. Checks share up to 250 ms per
      completed scout. Missing checks and timeouts remain unverified.
    * `:progress` — who decides at a child's soft deadline, which fires
      every `progress_interval` of its definition. `assess: :model` (the
      default) settles the clear cases from the transcript and asks a model
      about the rest; `assess: :activity` never asks; `assess: false` arms
      no checks, so the hard deadline is the only clock; a one-argument
      function is the host's own assessor. `:provider` and `:model` name
      the judge (the child's own by default) and `:timeout_ms` bounds one
      judge request. See `Lemieux.Progress`.
    * `:cancel_grace_ms` — how long a cancelled child is given to checkpoint
      before the group stops waiting for it (default five seconds).
    * `:clock` — the `Lemieux.Clock` the group's deadline, its children's
      clocks, their progress checks and the cancel grace are measured on.
      The real clock when omitted; a test passes a `Lemieux.Clock.Manual`
      and moves time itself.
    * `:authorize` — `(action, context -> :ok | {:error, reason})`, consulted
      after the capability token on every control call. See
      `Lemieux.Subagent.Group.authorized_actions/0` for the vocabulary.
    * `:max_fan_out` — lower the four-child ceiling.
    * `:providers`, `:provider_factory`, `:child_options`, `:policy` — what
      each child session is built from.
  """
  @spec spawn_many(
          parent :: Session.session() | String.t(),
          requests :: [Request.t()],
          opts :: keyword()
        ) :: {:ok, GroupRef.t()} | {:error, term()}
  def spawn_many(parent, requests, opts \\ []) when is_list(requests) and is_list(opts) do
    with :ok <- validate_batch(requests, opts),
         {:ok, max_cost_usd} <- tree_budget(opts),
         :ok <- request_budget(Keyword.get(opts, :max_requests)),
         {:ok, parent} <- resolve_parent(parent, opts),
         context <- Session.delegation_context(parent),
         :ok <- top_level(context) do
      start_group(parent, context, requests, max_cost_usd, opts)
    end
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  catch
    :exit, reason -> {:error, reason}
  end

  @doc """
  Finds groups still owned by this live parent. Historical identities never
  grant control of a prior parent's group after resume. Child inspection,
  steering and cancellation still pass the group's current host authorization.
  Hosts must authorize access to the parent session handle before calling.
  """
  @spec current(parent :: Session.session()) :: {:ok, [GroupRef.t()]} | {:error, term()}
  def current(parent) do
    with parent when is_pid(parent) <- GenServer.whereis(parent),
         context <- Session.work_context(parent) do
      refs =
        Enum.flat_map(context.owners, &owned_group(&1, context.supervisor, parent))

      {:ok, refs}
    else
      _gone -> {:error, :not_running}
    end
  catch
    :exit, _gone -> {:error, :not_running}
  end

  defp owned_group({id, pid}, supervisor, parent) do
    case Registry.lookup(Sup.registry(supervisor), {:subagent_group, id}) do
      [{^pid, _}] ->
        case Group.current(pid, parent) do
          {:ok, ref} -> [ref]
          _gone -> []
        end

      _other ->
        []
    end
  end

  @doc "Lists child refs in the same order the group request used."
  @spec children(group_ref :: GroupRef.t()) :: {:ok, [Ref.t()]} | {:error, term()}
  def children(%GroupRef{} = ref) do
    dispatch(ref, :child_refs, &Group.child_refs(&1, ref.control_token), fn access, _store ->
      refs =
        Enum.map(access.children, fn {id, _definition} ->
          %Ref{
            id: id,
            group_id: ref.id,
            parent_id: ref.parent_id,
            supervisor: ref.supervisor,
            control_token: ref.control_token
          }
        end)

      {:ok, refs}
    end)
  end

  @doc """
  Awaits a child or group result. An observation timeout returns
  `{:error, :timeout}` and leaves the assignment running.
  """
  @spec await(ref :: Ref.t() | GroupRef.t(), timeout()) :: {:ok, term()} | {:error, term()}
  def await(ref, timeout \\ :infinity)

  def await(%GroupRef{} = ref, timeout) do
    dispatch(ref, :await, &Group.await(&1, ref.control_token, timeout), fn _access, store ->
      Replay.group_result(store, ref.parent_id, ref.id)
    end)
  end

  def await(%Ref{} = ref, timeout) do
    dispatch(ref, :await, &Group.await_child(&1, ref.control_token, ref.id, timeout), fn _access,
                                                                                         store ->
      Replay.child_result(store, ref.parent_id, ref.id)
    end)
  end

  @doc "Returns a bounded child snapshot. Live lists may set `include_entries: false` to fetch metadata without copying the transcript."
  @spec inspect(ref :: Ref.t(), opts :: keyword()) ::
          {:ok, Lemieux.Subagent.Snapshot.t()} | {:error, term()}
  def inspect(%Ref{} = ref, opts \\ []) do
    include_entries? = Keyword.get(opts, :include_entries, true) != false

    result =
      dispatch(
        ref,
        :inspect,
        &Group.inspect_child(&1, ref.control_token, ref.id, include_entries?),
        fn _access, store ->
          durable_snapshot(ref, store)
        end
      )

    omit_entries(result, include_entries?)
  end

  defp omit_entries({:ok, %Snapshot{session: session} = snapshot}, false) when is_map(session),
    do: {:ok, %{snapshot | session: Map.delete(session, :entries)}}

  defp omit_entries(result, _include_entries?), do: result

  @doc "Durably steers one running child without changing its authority."
  @spec steer(ref :: Ref.t(), instruction :: String.t()) :: :ok | {:error, term()}
  def steer(%Ref{} = ref, instruction) when is_binary(instruction) do
    dispatch(
      ref,
      :steer,
      &Group.steer_child(&1, ref.control_token, ref.id, instruction),
      fn _access, _store -> {:error, :not_running} end
    )
  end

  @doc """
  Cancels one child or an entire group while retaining completed siblings.

  `reason` is the caller's own words for why, and it reaches the cancelled
  child's terminal envelope rather than being discarded at the boundary: every
  cancellation used to look identical whatever provoked it. Children are
  cancelled concurrently and given a bounded grace interval to checkpoint;
  this returns when the last one is terminal or when that interval expires.
  """
  @spec cancel(ref :: Ref.t() | GroupRef.t(), reason :: term()) :: :ok | {:error, term()}
  def cancel(ref, reason \\ :cancelled)

  def cancel(%GroupRef{} = ref, reason) do
    dispatch(ref, :cancel, &Group.cancel(&1, ref.control_token, reason), fn _, _ -> :ok end)
  end

  def cancel(%Ref{} = ref, reason) do
    dispatch(ref, :cancel, &Group.cancel_child(&1, ref.control_token, ref.id, reason), fn _, _ ->
      :ok
    end)
  end

  @doc false
  @spec group(ref :: Ref.t() | GroupRef.t()) :: {:ok, pid()} | {:error, :not_running}
  def group(%{supervisor: supervisor, group_id: group_id}), do: lookup(supervisor, group_id)
  def group(%GroupRef{supervisor: supervisor, id: group_id}), do: lookup(supervisor, group_id)

  defp lookup(supervisor, group_id) do
    case Registry.lookup(Sup.registry(supervisor), {:subagent_group, group_id}) do
      [{pid, _value}] -> {:ok, pid}
      [] -> {:error, :not_running}
    end
  end

  defp durable_snapshot(ref, store) do
    with {:ok, result} <- Replay.child_result(store, ref.parent_id, ref.id) do
      entries = read_entries(store, ref.id)

      {:ok,
       %Snapshot{
         id: ref.id,
         group_id: ref.group_id,
         parent_id: ref.parent_id,
         status: result.status,
         definition_id: result.definition_id,
         transcript_id: result.transcript_id,
         input: durable_input(store, ref, entries),
         session: %{id: ref.id, status: :idle, entries: entries},
         result: result
       }}
    end
  end

  defp durable_input(store, ref, child_entries) do
    parent_entries = read_entries(store, ref.parent_id)

    spawn =
      Enum.find(parent_entries, fn entry ->
        entry.type == :subagent_spawn and entry.payload["child_id"] == ref.id
      end)

    session = Enum.find(child_entries, &(&1.type == :session))
    user = Enum.find(child_entries, &(&1.type == :user))
    request = Enum.find(child_entries, &(&1.type == :request))

    %{
      "definition_id" => payload(spawn, "definition_id"),
      "definition_digest" => payload(spawn, "definition_digest"),
      "model" => payload(spawn, "model") || payload(session, "model"),
      "route" => payload(spawn, "route"),
      "tools" => payload(session, "tools"),
      "task" => payload(spawn, "task"),
      "system_prompt" => payload(session, "system"),
      "user_prompt" => payload(user, "text"),
      "request" => if(request, do: request.payload)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp read_entries(store, id) do
    case Store.read(store, id) do
      {:ok, entries} -> Lemieux.Transcript.expand(entries)
      {:error, _reason} -> []
    end
  end

  defp payload(nil, _key), do: nil
  defp payload(entry, key), do: entry.payload[key]

  # A nil child id would otherwise select group-level authorization and
  # register the caller as an observer of the whole batch.
  defp dispatch(%Ref{id: id}, _action, _live, _historical) when not is_binary(id),
    do: {:error, :unauthorized}

  defp dispatch(ref, action, live, historical) do
    case group(ref) do
      {:ok, pid} -> live_call(pid, live, fn -> history(ref, action, historical) end)
      {:error, :not_running} -> history(ref, action, historical)
    end
  end

  defp live_call(group, call, fallback) do
    call.(group)
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
    :exit, reason -> if(Process.alive?(group), do: {:error, reason}, else: fallback.())
  end

  defp history(ref, action, read) do
    {group_id, child_id} = target(ref)

    with {:ok, parent} <- Lemieux.session(ref.supervisor, ref.parent_id),
         {:ok, access, store} <- Session.subagent_access(parent, group_id, ref.control_token),
         :ok <- Access.allow(access, action, child_id) do
      read.(access, store)
    else
      :error -> {:error, :not_running}
      {:error, _} = error -> error
    end
  catch
    :exit, _gone -> {:error, :not_running}
  end

  defp target(%Ref{} = ref), do: {ref.group_id, ref.id}
  defp target(%GroupRef{} = ref), do: {ref.id, nil}

  defp top_level(%{id: id, root_session_id: id, delegated?: false}), do: :ok
  defp top_level(_delegated), do: {:error, :delegated_parent}

  defp start_group(parent, context, requests, max_cost_usd, opts) do
    supervisor = context.supervisor
    id_generator = Keyword.get(opts, :id_generator, &Lemieux.ID.generate/0)
    group_id = id_generator.()
    child_ids = Enum.map(requests, fn _request -> id_generator.() end)
    control_token = make_ref()

    group_opts =
      opts
      |> Keyword.drop([:max_fan_out, :id_generator])
      |> Keyword.merge(
        id: group_id,
        child_ids: child_ids,
        control_token: control_token,
        parent: parent,
        requests: requests,
        supervisor: supervisor,
        max_cost_usd: max_cost_usd,
        open_telemetry_parent_contexts: OpenTelemetry.capture_contexts()
      )

    # The last child can settle before start_child returns to its caller.
    # All parts of the handle are already known without another live call.
    with {:ok, _group} <-
           DynamicSupervisor.start_child(
             Sup.subagent_group_supervisor(supervisor),
             {Group, group_opts}
           ) do
      {:ok,
       %GroupRef{
         id: group_id,
         parent_id: context.id,
         supervisor: supervisor,
         control_token: control_token
       }}
    end
  end

  defp resolve_parent(parent, _opts) when is_pid(parent) do
    if Process.alive?(parent), do: {:ok, parent}, else: {:error, :parent_not_running}
  end

  defp resolve_parent(parent_id, opts) when is_binary(parent_id) do
    supervisor = Keyword.get(opts, :supervisor, Sup)

    case Lemieux.session(supervisor, parent_id) do
      {:ok, parent} -> {:ok, parent}
      :error -> {:error, :parent_not_running}
    end
  end

  defp resolve_parent(_parent, _opts), do: {:error, :invalid_parent}

  defp validate_batch(requests, opts) do
    configured_fan_out = Keyword.get(opts, :max_fan_out, @default_fan_out)

    cond do
      not is_integer(configured_fan_out) or configured_fan_out <= 0 ->
        {:error, :invalid_fan_out_limit}

      requests == [] ->
        {:error, :empty_group}

      length(requests) > min(configured_fan_out, @hard_fan_out) ->
        {:error, {:fan_out_limit, min(configured_fan_out, @hard_fan_out)}}

      Enum.all?(requests, &match?(%Request{}, &1)) ->
        validate_requests(requests)

      true ->
        {:error, :invalid_request}
    end
  end

  defp validate_requests(requests) do
    Enum.each(requests, fn request ->
      Definition.validate!(request.definition)
      Task.validate!(request.task)
    end)

    :ok
  end

  defp request_budget(nil), do: :ok
  defp request_budget(n) when is_integer(n) and n > 0, do: :ok
  defp request_budget(other), do: {:error, {:invalid_tree_request_budget, other}}

  defp tree_budget(opts) do
    case Keyword.fetch(opts, :max_cost_usd) do
      {:ok, value} when is_number(value) and value > 0 -> {:ok, value}
      {:ok, value} -> {:error, {:invalid_tree_budget, value}}
      :error -> {:error, :tree_budget_required}
    end
  end
end
