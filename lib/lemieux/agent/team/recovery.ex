defmodule Lemieux.Agent.Team.Recovery do
  @moduledoc false

  alias Lemieux.Agent.Team.{Journal, Policy}
  alias Lemieux.ID
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Transcript
  alias Lemieux.Transcript.Dedup

  @namespace "lemieux.team.member"

  @doc "Only an explicit reopen can continue an interrupted team. Old queues never run again."
  @spec source(parent :: pid(), action :: String.t(), policy :: map()) ::
          {:ok, map()} | {:error, atom()}
  def source(parent, "reopen", policy) do
    case Journal.roster(parent) do
      {:ok, %{"status" => "interrupted", "members" => members} = value} ->
        if length(members) <= policy.settings["max_members"] do
          {:ok,
           %{id: value["id"], tasks: value["tasks"], members: Map.new(members, &{&1["name"], &1})}}
        else
          {:error, :member_limit}
        end

      _ ->
        {:error, :no_recoverable_team}
    end
  end

  def source(_parent, _action, _policy), do: {:ok, %{id: ID.generate(), tasks: [], members: %{}}}

  @doc "Pairs a settled reader with the exact lead, member, profile and checkout it served."
  @spec checkpoint(state :: map(), name :: String.t()) :: map()
  def checkpoint(state, name) do
    member = state.members[name]
    pid = state.sessions[name]
    receipt = ID.generate()

    with [] <- member["paths"],
         {:ok, doc} <- Session.document(pid, @namespace),
         origin = binding_for(state, member, Session.info(pid).cwd, receipt),
         {:ok, _} <- Session.put_document(pid, @namespace, doc.revision, origin) do
      put_in(state, [:members, name, "receipt"], receipt)
    else
      _ -> state
    end
  catch
    :exit, _ -> state
  end

  defp binding_for(state, member, cwd, receipt) do
    %{
      "lead_id" => state.lead_id,
      "team_id" => state.id,
      "name" => member["name"],
      "session_id" => member["session_id"],
      "profile" => member["profile"],
      "cwd" => cwd,
      "model" => member["model"],
      "reasoning_effort" => member["reasoning_effort"],
      "independent" => member["independent"],
      "receipt" => receipt
    }
  end

  @doc "An earlier successful assignment cannot vouch for a later interrupted one."
  @spec reader(state :: map(), name :: String.t()) :: {:ok, map()} | {:error, atom()}
  def reader(state, name) do
    with %{"paths" => [], "status" => "interrupted", "receipt" => receipt} = member <-
           state.members[name],
         true <- valid_id?(receipt) and valid_id?(member["session_id"]),
         true <- Policy.name?(member["profile"]) do
      {:ok, member}
    else
      _ -> {:error, :not_recoverable}
    end
  end

  defp valid_id?(value), do: is_binary(value) and ID.timestamp(value) != :error

  @doc "Treat a saved id as a constraint. Read only after granting the current profile again."
  @spec resume(state :: map(), member :: map(), spec :: map(), opts :: keyword()) ::
          {:ok, pid(), non_neg_integer()} | {:error, atom()}
  def resume(state, member, spec, opts) do
    id = member["session_id"]

    with true <- spec.model == member["model"] and spec.independent == member["independent"],
         :ok <-
           Policy.authorize(state.policy, :reopen, %{
             parent: state.parent,
             name: member["name"],
             session_id: id,
             profile: member["profile"],
             model: spec.model,
             paths: []
           }),
         {:ok, revision} <- verify(state, member, opts[:cwd]),
         options =
           Keyword.merge(opts,
             id: id,
             entries: :from_store,
             expected_revision: revision,
             mcp_servers: []
           ),
         {:ok, session} <- Lemieux.start_session(options) do
      {:ok, session, elem(revision, 0) - 1}
    else
      false -> {:error, :profile_changed}
      {:error, :not_authorized} = error -> error
      _ -> {:error, :stale_member}
    end
  end

  defp verify(state, member, cwd) do
    id = member["session_id"]
    origin = binding_for(state, member, cwd, member["receipt"])

    with {:ok, stored} <- Store.read(state.store, id),
         {:ok, entries} <- Dedup.expand_checked(stored),
         :ok <- Transcript.validate(entries),
         true <- Transcript.delegated?(entries, id),
         %{type: :extension_state, payload: %{"namespace" => @namespace, "value" => ^origin}} <-
           List.last(entries) do
      {:ok, Transcript.revision(entries)}
    else
      _ -> {:error, :stale_member}
    end
  end
end
