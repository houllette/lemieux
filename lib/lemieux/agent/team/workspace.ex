defmodule Lemieux.Agent.Team.Workspace do
  @moduledoc """
  **Experimental.** Not part of the stable public API.

  Retained, isolated worktrees for a single local team.

  The host starts this manager with `:owner` (team coordinator), `:parent`
  (lead session) and `:directory` (private storage outside the repository).
  The first writer captures the working tree. Concurrent writers share that
  base, keep their own sessions across assignments and may only change their
  granted files. The lead's sandbox still governs each path as seen from
  the source repository. Read-only sandboxes cannot open writers. Releasing
  the last lease allows a new stage to capture the accepted changes.

  The lead calls `review/4` on a settled member and reads all pages. A follow-up
  prompt or an edit invalidates the review. The lead then calls `integrate/3`
  with the exact member-to-digest map and fresh host authorization. The host
  must serialize assignments and other edits to those paths while integrating.
  Accepted writers stay sealed until release. A failed check permits repair in
  the same session.

  Every change must be UTF-8 text backed by a successful file tool. Elixir
  and JSON files must parse. These checks do not run project code or establish
  correctness. A host may also supply a bounded `:checks` callback accepting
  the candidate directory and returning named evidence as for `Lemieux.Writers`.
  The same checks run again on the primary tree inside guarded rollback.

  The manager monitors both owners. Writer custody separately guards against
  the manager dying and preserves interrupted work before releasing leases.
  A full runtime loss uses `Lemieux.Writers.Worktree` recovery.
  """
  use GenServer, restart: :temporary

  alias Lemieux.Agent.Team.Workspace.Review
  alias Lemieux.Environment
  alias Lemieux.Environment.Sandbox
  alias Lemieux.Session
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Tools
  alias Lemieux.Writers
  alias Lemieux.Writers.Custody
  alias Lemieux.Writers.Plan
  alias Lemieux.Writers.Scoped
  alias Lemieux.Writers.Worktree

  @doc "Starts an empty manager. No Git work or inference runs at startup."
  @spec start(opts :: keyword()) :: {:ok, pid()} | {:error, term()}
  def start(opts) do
    with parent when is_pid(parent) <- opts[:parent],
         context = Session.delegation_context(parent),
         :ok <- Session.Delegation.top_level(context),
         {:ok, _local} <- Environment.local_files(context.environment),
         :ok <- writable(context.environment),
         true <- is_nil(opts[:checks]) or is_function(opts[:checks], 1),
         owner when is_pid(owner) <- opts[:owner],
         directory when is_binary(directory) and directory != "" <- opts[:directory] do
      context =
        context
        |> Map.take([:supervisor, :id, :job_budget, :cwd, :environment, :store, :execution])
        |> Map.update!(:cwd, &Sandbox.real/1)

      DynamicSupervisor.start_child(
        Sup.subagent_group_supervisor(context.supervisor),
        {__MODULE__, Keyword.put(opts, :context, context)}
      )
    else
      :custom -> {:error, :local_workspace_required}
      false -> {:error, :invalid_checks}
      {:error, _reason} = error -> error
      _invalid -> {:error, :invalid_workspace_options}
    end
  catch
    :exit, _gone -> {:error, :workspace_unavailable}
  end

  defp writable({Sandbox, %{read_only: true}}), do: {:error, :read_only_workspace}
  defp writable({Sandbox, %{inner: inner}}), do: writable(inner)
  defp writable(_local), do: :ok

  @doc """
  Starts a fresh session with exact file paths or directory prefixes ending in `/`.

  Pass the host's member options, including a fresh `:id`, the lead's
  `:root_session_id`, its shared `:job_budget`, `:provider`, `:model` and
  `:tools`. Only built-in read, write and edit tools and the coordinator's
  peer communication capability are accepted. The manager owns the session
  lifetime and supplies its confined working directory.
  """
  @spec open(server :: pid(), name :: String.t(), paths :: [Path.t()], session_opts :: keyword()) ::
          {:ok, pid()} | {:error, term()}
  def open(server, name, paths, session_opts),
    do: call(server, {:open, name, paths, session_opts})

  @doc """
  Reads the report and patch in order. Pass the returned `"next_offset"`
  to continue. Only a final page returns the integration digest. Each
  complete JSON response must fit `max_bytes` before its cursor advances.
  """
  @spec review(
          server :: pid(),
          name :: String.t(),
          offset :: non_neg_integer(),
          max_bytes :: pos_integer()
        ) ::
          {:ok, map()} | {:error, term()}
  def review(server, name, offset \\ 0, max_bytes \\ 120_000),
    do: call(server, {:review, name, offset, max_bytes})

  @doc "Combines reviewed patches, rechecking authority on the exact paths before application."
  @spec integrate(
          server :: pid(),
          accepted :: map(),
          authorize :: ([Path.t()] -> :ok | {:error, term()})
        ) ::
          {:ok, map()} | {:error, term()}
  def integrate(server, accepted, authorize), do: call(server, {:integrate, accepted, authorize})

  @doc false
  @spec request_integration(
          server :: pid(),
          accepted :: map(),
          authorize :: ([Path.t()] -> :ok | {:error, term()})
        ) :: :gen_server.request_id()
  def request_integration(server, accepted, authorize),
    do: :gen_server.send_request(server, {:integrate, accepted, authorize})

  @doc "Stops an active integration, waiting for its rollback guards. Retains the writers."
  @spec cancel(server :: pid()) :: :ok | {:error, term()}
  def cancel(server), do: call(server, :cancel)

  @doc "Stops the named session and releases only its lease."
  @spec release(server :: pid(), name :: String.t()) :: :ok | {:error, term()}
  def release(server, name), do: elem(retire(server, name), 0)

  @doc false
  @spec retire(server :: pid(), name :: String.t()) :: {:ok | {:error, term()}, String.t() | nil}
  def retire(server, name) do
    case call(server, {:release, name}) do
      {:retired, outcome, digest} -> {outcome, digest}
      {:error, _} = error -> {error, nil}
    end
  end

  @doc "Cancels pending integration, drains every lease and stops the manager."
  @spec close(server :: pid()) :: :ok | {:error, term()}
  def close(server), do: call(server, :close)

  defp call(server, request) do
    GenServer.call(server, request, :infinity)
  catch
    :exit, _gone -> {:error, :workspace_unavailable}
  end

  @doc false
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    owner = Keyword.fetch!(opts, :owner)
    parent = Keyword.fetch!(opts, :parent)

    {:ok,
     %{
       owner: owner,
       parent: parent,
       owner_ref: Process.monitor(owner),
       parent_ref: Process.monitor(parent),
       context: opts[:context],
       directory: Keyword.fetch!(opts, :directory),
       checks: opts[:checks],
       adapter: nil,
       custody: nil,
       custody_ref: nil,
       members: %{},
       transaction: nil
     }}
  end

  @impl true
  def handle_call(:cancel, _from, state), do: {:reply, :ok, stop_transaction(state)}

  def handle_call(:close, _from, state) do
    state = stop_transaction(state)
    {:stop, :normal, drain(state), %{state | custody: nil}}
  end

  def handle_call({:release, name}, _from, state) when is_map_key(state.members, name) do
    state =
      if state.transaction && Map.has_key?(state.transaction.writers, name),
        do: stop_transaction(state),
        else: state

    {outcome, digest} = Custody.retire(state.custody, name)

    state =
      if outcome == :ok,
        do: reset_empty(%{state | members: Map.delete(state.members, name)}),
        else: state

    {:reply, {:retired, outcome, digest}, state}
  end

  def handle_call({:release, _name}, _from, state),
    do: {:reply, {:error, :unknown_writer}, state}

  def handle_call(_operation, _from, %{transaction: transaction} = state)
      when not is_nil(transaction),
      do: {:reply, {:error, :integration_in_progress}, state}

  def handle_call({:open, name, paths, opts}, _from, state) do
    with {:ok, plan} <- plan(state, name, paths),
         :ok <- Scoped.visible(state.context, paths),
         :ok <- validate_options(state, opts),
         {:ok, ready} <- prepare(state, paths) do
      case allocate(ready, plan, opts) do
        {:ok, writer} ->
          {:reply, {:ok, writer.session}, put_in(ready.members[name], writer)}

        error ->
          {:reply, error, reset_empty(ready)}
      end
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:review, name, offset, max_bytes}, _from, state) do
    with {:ok, writer} <- member(state, name),
         {:ok, page, review} <- Review.page(state.adapter, writer, offset, max_bytes) do
      {:reply, {:ok, page}, put_in(state.members[name].review, review)}
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:integrate, accepted, authorize}, from, state)
      when is_map(accepted) and map_size(accepted) > 0 and is_function(authorize, 1) do
    case selected(state, Map.keys(accepted)) do
      {:ok, writers} ->
        tx = integrate_async(state, writers, accepted, authorize, from)
        {:noreply, %{state | transaction: tx}}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call(_request, _from, state), do: {:reply, {:error, :invalid_request}, state}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when ref == state.owner_ref or ref == state.parent_ref or ref == state.custody_ref,
      do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{transaction: %{caller: ref}} = state),
    do: {:noreply, stop_transaction(state)}

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{transaction: %{task: %{ref: ref}, guards: guards}} = state
      ) do
    Writers.await_integration_guards(guards)
    {:noreply, interrupted(state, :integration_interrupted)}
  end

  def handle_info({ref, outcome}, %{transaction: %{task: %{ref: ref}}} = state),
    do: {:noreply, complete(state, outcome)}

  def handle_info({:integration_guard, pid}, %{transaction: %{guards: guards}} = state),
    do: {:noreply, put_in(state.transaction.guards, [pid | guards])}

  def handle_info({:writer_violation, name, _reason}, state) when is_map_key(state.members, name),
    do: {:noreply, put_in(state.members[name].violation?, true)}

  def handle_info(_late, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: state |> stop_transaction() |> drain()

  defp member(state, name) do
    case Map.fetch(state.members, name) do
      {:ok, writer} -> {:ok, writer}
      :error -> {:error, :unknown_writer}
    end
  end

  defp plan(state, name, paths) do
    plan = %Plan{id: name, paths: paths, task: "Team writer", tools: ~w(read write edit)}

    cond do
      not Plan.valid?(plan) ->
        {:error, :invalid_writer_scope}

      Map.has_key?(state.members, name) ->
        {:error, :duplicate_writer}

      Enum.any?(state.members, fn {_id, writer} -> Plan.overlaps?(writer.plan, plan) end) ->
        {:error, :overlapping_scopes}

      true ->
        {:ok, plan}
    end
  end

  defp validate_options(%{context: context, owner: owner}, opts) do
    cond do
      not is_list(opts[:tools]) or not Enum.all?(opts[:tools], &allowed?(&1, owner)) ->
        {:error, :tool_permissions_not_granted}

      not shared?(context.job_budget, opts[:job_budget]) ->
        {:error, :shared_allowance_required}

      not identity?(opts[:id], context.id, opts[:root_session_id]) ->
        {:error, :invalid_writer_identity}

      not session_options?(opts) ->
        {:error, :invalid_writer_options}

      true ->
        :ok
    end
  end

  defp shared?(budget, budget) when is_pid(budget), do: Process.alive?(budget)
  defp shared?(_expected, _actual), do: false

  defp identity?(id, parent, parent) when is_binary(id), do: id != "" and id != parent
  defp identity?(_id, _parent, _root), do: false

  defp session_options?(opts) do
    match?({module, _} when is_atom(module) and not is_nil(module), opts[:provider]) and
      opts[:model] not in [nil, ""] and Keyword.get(opts, :evidence, :full) in [:full, :digests]
  end

  defp allowed?(%{__struct__: Lemieux.Extensions.Team.Tool, role: role, server: owner}, owner),
    do: role in [:peer, :independent]

  defp allowed?(tool, _owner), do: tool in [Tools.Read, Tools.Write, Tools.Edit]

  defp prepare(%{custody: pid} = state, _paths) when is_pid(pid), do: {:ok, state}

  defp prepare(state, paths) do
    adapter =
      Worktree.new(
        root: state.context.cwd,
        directory: state.directory,
        source: :working_tree,
        paths: paths
      )

    opts = [
      owner: self(),
      parent: state.parent,
      workspace: adapter,
      id: Lemieux.ID.generate(),
      supervisor: state.context.supervisor,
      store: state.context.store
    ]

    with {:ok, pid} <-
           DynamicSupervisor.start_child(
             Sup.background_supervisor(state.context.supervisor),
             {Custody, opts}
           ) do
      {:ok, %{state | custody: pid, custody_ref: Process.monitor(pid), adapter: adapter}}
    end
  rescue
    ArgumentError -> {:error, :writer_workspace_unavailable}
  end

  defp allocate(state, plan, opts) do
    with {:ok, workspace} <- Custody.prepare(state.custody, plan) do
      frozen = :atomics.new(1, [])
      source = Map.take(state.context, [:environment, :cwd])

      scoped =
        {Scoped,
         %{
           environment: workspace.environment,
           cwd: workspace.cwd,
           plan: plan,
           coordinator: self(),
           commands?: false,
           source: source,
           frozen: frozen
         }}

      options =
        Keyword.merge(opts,
          cwd: workspace.cwd,
          environment: scoped,
          store: state.context.store,
          supervisor: state.context.supervisor,
          execution: state.context.execution,
          # File tools are valid only inside this lease. A person opening
          # the transcript in a different directory must regain none of them.
          tools: [],
          host_tools: opts[:tools],
          mcp_servers: [],
          lifetime_owner: state.custody,
          expected_revision: {0, nil},
          transcript_lock: true,
          resume: nil,
          entries: [],
          job_limits: nil
        )

      case Custody.session(state.custody, plan.id, options) do
        {:ok, session} ->
          {:ok,
           %{
             session: session,
             source: source,
             workspace: workspace,
             plan: plan,
             tools: opts[:tools],
             frozen: frozen,
             violation?: false,
             integrated?: false,
             review: nil
           }}

        error ->
          release_failed_start(state, plan.id, error)
      end
    end
  end

  defp release_failed_start(state, name, error) do
    with :ok <- Custody.release(state.custody, name), do: error
  end

  defp reset_empty(%{members: members} = state) when map_size(members) == 0 do
    Process.demonitor(state.custody_ref, [:flush])
    GenServer.stop(state.custody)
    %{state | adapter: nil, custody: nil, custody_ref: nil}
  end

  defp reset_empty(state), do: state

  defp selected(state, names) do
    writers = Map.take(state.members, names)

    cond do
      map_size(writers) != length(names) ->
        {:error, :unknown_writer}

      Enum.any?(writers, fn {_name, writer} -> writer.integrated? end) ->
        {:error, :already_integrated}

      true ->
        {:ok, writers}
    end
  end

  defp freeze(writers, flag),
    do: Enum.each(writers, fn {_name, writer} -> :atomics.put(writer.frozen, 1, flag) end)

  defp integrate_async(state, writers, accepted, authorize, {caller, _} = from) do
    freeze(writers, 1)
    manager = self()
    owners = [state.owner, state.parent, state.custody, caller]
    current = fn -> current(owners, writers) end
    {Worktree, adapter} = state.adapter
    tracked = Worktree.track_integration(adapter)

    task =
      Task.Supervisor.async(Sup.task_supervisor(state.context.supervisor), fn ->
        Process.put(:lemieux_writers_coordinator, manager)

        apply_reviewed(
          %{state | adapter: {Worktree, tracked}},
          writers,
          accepted,
          authorize,
          current
        )
      end)

    %{
      task: task,
      from: from,
      caller: Process.monitor(caller),
      guards: [],
      writers: writers,
      tracked: tracked,
      accepted: accepted
    }
  end

  defp current(owners, writers) do
    if Enum.all?(owners, &Process.alive?/1) and
         Enum.all?(writers, fn {_name, writer} -> Review.current?(writer) end),
       do: :ok,
       else: {:error, :stale_review}
  end

  defp apply_reviewed(state, writers, accepted, authorize, current) do
    {Worktree, adapter} = state.adapter

    with {:ok, artifacts} <- artifacts(state.adapter, writers, accepted),
         paths = artifacts |> Enum.flat_map(& &1.paths) |> Enum.sort(),
         check = &check_candidate(&1, paths, state.checks, current),
         permit = fn -> permit(paths, authorize, current) end,
         {:ok, result} <- Worktree.integrate(adapter, artifacts, check, permit),
         do: receipt(result, accepted)
  end

  defp receipt(result, accepted) do
    {:ok,
     %{
       "status" => "integrated",
       "transaction_id" => result.transaction_id,
       "accepted" => accepted,
       "paths" => result.paths,
       "staged_checks" => result.staged_checks,
       "checks" => result.checks
     }}
  end

  defp check_candidate(cwd, paths, checks, current) do
    with {:ok, evidence} <- Review.checks(cwd, paths, checks),
         :ok <- current.(),
         do: {:ok, evidence}
  end

  defp permit(paths, authorize, current) do
    with :ok <- current.(),
         :ok <- authorize.(paths),
         do: current.()
  end

  defp artifacts(adapter, writers, accepted) do
    Enum.reduce_while(writers, {:ok, []}, fn {name, writer}, {:ok, artifacts} ->
      case Review.accepted(adapter, writer, accepted[name]) do
        {:ok, artifact} -> {:cont, {:ok, [artifact | artifacts]}}
        error -> {:halt, error}
      end
    end)
  end

  defp complete(%{transaction: tx} = state, outcome) do
    Process.demonitor(tx.task.ref, [:flush])
    Process.demonitor(tx.caller, [:flush])

    state =
      case outcome do
        {:ok, _receipt} ->
          Enum.reduce(Map.keys(tx.writers), state, fn name, state ->
            :ok = Custody.captured(state.custody, name)
            put_in(state.members[name].integrated?, true)
          end)

        _failure ->
          freeze(tx.writers, 0)
          state
      end

    GenServer.reply(tx.from, outcome)
    %{state | transaction: nil}
  end

  defp stop_transaction(%{transaction: nil} = state), do: state

  defp stop_transaction(%{transaction: tx} = state) do
    Writers.cancel_integration(tx.task, tx.guards)
    interrupted(state, :cancelled)
  end

  defp interrupted(%{transaction: tx} = state, reason) do
    outcome =
      case Worktree.integration_outcome(tx.tracked) do
        :unapplied -> {:error, reason}
        {:ok, result} -> receipt(result, tx.accepted)
        {:error, _} = error -> error
      end

    complete(state, outcome)
  end

  defp drain(%{custody: nil}), do: :ok

  defp drain(state) do
    Custody.drain(state.custody)
  catch
    :exit, _gone -> {:error, :writer_cleanup_interrupted}
  end
end
