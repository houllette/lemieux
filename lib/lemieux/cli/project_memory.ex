defmodule Lemieux.CLI.ProjectMemory do
  @moduledoc false
  alias Lemieux.CLI.ProjectMemory.{Store, Vectors}
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.AgentMemory.Storage.Project
  alias Lemieux.Extensions.SourceMemory.Index.Disk
  alias Lemieux.ID
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Search

  @enrollment ".project-memory"
  @max_bytes 512
  @read [:read, :search, :fetch, :references]

  @doc "Persists the project scope and enrollment choice."
  @spec configure(directory :: Path.t(), enabled :: boolean()) :: {:ok, map()} | {:error, term()}
  def configure(directory, enabled) do
    with :ok <- Project.directory(directory, true) do
      Project.locked(directory, fn -> change_and_clean(directory, enabled) end)
    end
  end

  # Withdrawal takes precedence over cleaning up derived data.
  defp change_and_clean(directory, enabled) do
    with {:ok, status} <- change(directory, enabled) do
      if enabled or Vectors.clear(directory) == :ok,
        do: {:ok, status},
        else: {:ok, Map.put(status, "index_cleanup", "failed")}
    end
  end

  # Serialize consent changes with episode writes. Rotation invalidates
  # outstanding readers even after an immediate disable / enable cycle.
  defp change(directory, enabled) do
    case load(directory) do
      {:ok, %{enabled: false} = policy} when not enabled ->
        {:ok, status(policy)}

      {:ok, _} when not enabled ->
        publish(directory, false)

      {:ok, policy} ->
        Store.locked(directory, fn _, _ -> enable(policy) end)

      {:error, :enoent} when not enabled ->
        {:ok, %{"enabled" => false, "scope" => Path.basename(directory)}}

      {:error, :enoent} ->
        Store.locked(directory, fn _, _ -> publish(directory, true) end, :create)

      error ->
        error
    end
  end

  defp enable(%{enabled: true} = policy), do: {:ok, status(policy)}
  defp enable(policy), do: publish(policy.directory, true)

  defp publish(directory, enabled) do
    path = Path.join(directory, @enrollment)

    data = %{
      "version" => 1,
      "scope" => Path.basename(directory),
      "epoch" => ID.generate(),
      "enabled" => enabled
    }

    with :ok <- Disk.replace(path <> "." <> ID.generate(), path, JSON.encode!(data), @max_bytes),
         {:ok, policy} <- load(directory),
         do: {:ok, status(policy)}
  end

  @doc "Loads the active policy for a project, returning `:off` when unenrolled."
  @spec enrollment(directory :: Path.t()) :: {:ok, map()} | :off | {:error, term()}
  def enrollment(directory) do
    case load(directory) do
      {:ok, %{enabled: true} = policy} -> {:ok, policy}
      {:ok, _} -> :off
      {:error, :enoent} -> :off
      error -> error
    end
  end

  @doc "Loads the recorded policy for an explicit operator request."
  @spec operator(directory :: Path.t()) :: {:ok, map()} | :off | {:error, term()}
  def operator(directory) do
    case load(directory) do
      {:ok, policy} -> {:ok, %{policy | operator: true}}
      {:error, :enoent} -> :off
      error -> error
    end
  end

  @doc "Returns the enabled flag and scope for display."
  @spec status(policy :: map()) :: map()
  def status(policy), do: %{"enabled" => policy.enabled, "scope" => policy.scope}

  defp load(directory) do
    path = Path.join(directory, @enrollment)
    scope = Path.basename(directory)

    with :ok <- Project.directory(directory, false),
         {:ok, %{type: :regular, links: 1, mode: mode, size: size}} <- File.lstat(path),
         true <- size <= @max_bytes and Bitwise.band(mode, 0o077) == 0,
         {:ok, bytes} <- File.read(path),
         {:ok, %{"version" => 1, "scope" => ^scope, "epoch" => epoch, "enabled" => enabled}} <-
           JSON.decode(bytes),
         true <- is_boolean(enabled) and is_binary(epoch) and byte_size(epoch) in 1..64 do
      {:ok,
       %{directory: directory, scope: scope, epoch: epoch, enabled: enabled, operator: false}}
    else
      {:error, :enoent} = absent -> absent
      _ -> {:error, :invalid_project_memory}
    end
  end

  @doc "Checks whether an issued policy still matches the stored enrollment."
  @spec current?(policy :: map()) :: boolean()
  def current?(policy) do
    (policy.operator or policy.enabled) and
      load(policy.directory) == {:ok, %{policy | operator: false}}
  end

  @doc "Builds a memory handle for decisions in this project's scope."
  @spec decisions(policy :: map()) :: Lemieux.Memory.t()
  def decisions(policy) do
    grant = Lemieux.Memory.local({:project, policy.directory}, policy.scope, :read_only)
    authorize = fn _, _, _ -> if current?(policy), do: :allow, else: :deny end
    %{grant | authorize: authorize}
  end

  @doc "Issues episode access for a role and the requested embedding permission."
  @spec grant(policy :: map(), role :: :read | :capture | :operator, embed? :: boolean()) ::
          {:ok, Episodes.t()} | {:error, term()}
  def grant(policy, role, embed? \\ false) do
    if current?(policy) and (role != :operator or policy.operator) do
      Episodes.new(
        backend: {Store, policy},
        scope: policy.scope,
        epoch: policy.epoch,
        tools: ["bash"],
        authorize: fn action, _ ->
          if permitted?(role, action, embed?) and (action == :read or current?(policy)),
            do: :allow,
            else: :deny
        end
      )
    else
      {:error, :unauthorized}
    end
  end

  defp permitted?(role, :embed, embed?), do: embed? and role in [:read, :operator]
  defp permitted?(:read, action, _), do: action in @read
  defp permitted?(:capture, action, _), do: action == :put
  defp permitted?(:operator, _, _), do: true

  @doc "Prunes stored project history under the current policy."
  @spec prune(directory :: Path.t()) :: :ok | {:error, term()}
  def prune(directory) do
    case operator(directory) do
      {:ok, policy} -> Store.prune(policy)
      :off -> :ok
      error -> error
    end
  end

  @doc "Lists project memory entries visible to the operator."
  @spec list(directory :: Path.t()) :: {:ok, [map()]} | {:error, term()}
  def list(directory) do
    with {:ok, pins, _} <- inventory(directory), do: {:ok, Enum.map(pins, &reference/1)}
  end

  @doc "Summarizes stored project memory counts."
  @spec counts(directory :: Path.t()) :: {:ok, map()} | {:error, term()}
  def counts(directory) do
    with {:ok, pins, info} <- inventory(directory),
         do: {:ok, Map.put(info, "history", length(pins))}
  end

  defp inventory(directory) do
    with {:ok, policy} <- operator(directory),
         {:ok, grant} <- grant(policy, :operator),
         {:ok, pins, counts} <- Store.inventory(policy, Episodes.binding_digest(grant)) do
      {:ok, pins, Map.merge(status(policy), counts)}
    else
      :off ->
        info = %{"enabled" => false, "scope" => Path.basename(directory)}
        {:ok, [], Map.merge(info, Store.capacity(0))}

      error ->
        error
    end
  end

  @doc "Searches the project's authorized memory for the supplied text."
  @spec search(directory :: Path.t(), query :: String.t(), opts :: keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def search(directory, query, opts \\ []) do
    with {:ok, policy} <- operator(directory),
         {:ok, grant} <- grant(policy, :operator, not is_nil(opts[:embedder])),
         {:ok, [_ | _] = pins} <- Episodes.search(grant, %{text: query}, opts),
         {:ok, rows} <- Episodes.fetch(grant, pins) do
      {:ok, Enum.map(rows, &reference/1)}
    else
      :off -> {:ok, []}
      other -> other
    end
  end

  @doc "Applies an operator action to the specified memory key."
  @spec manage(directory :: Path.t(), key :: String.t(), action :: tuple()) ::
          {:ok, map()} | {:error, term()}
  def manage(directory, "@" <> id, action) do
    case operator(directory) do
      {:ok, policy} -> history_action(policy, id, action)
      :off -> {:error, :not_found}
      error -> error
    end
  end

  # The interactive operator must retain the session's original epoch.
  # Resolving a fresh operator by path here could silently authorize a
  # review that began before another terminal disabled and re-enabled it.
  @doc "Applies a change under the current policy, rejecting stale authority."
  @spec edit_current(policy :: map(), action :: tuple()) :: {:ok, map()} | {:error, term()}
  def edit_current(policy, action) do
    case elem(action, 2) do
      "@" <> id -> history_action(%{policy | operator: true}, id, action)
      key -> edit_key(policy, key, action)
    end
  end

  defp edit_key(policy, key, {:agent_memory_set, _, _, text, id, ttl}),
    do:
      Storage.edit_project(policy.directory, key, {:set, text, id, ttl}, fn ->
        current?(policy)
      end)

  defp edit_key(policy, key, {:agent_memory_forget, _, _, id}),
    do: Storage.edit_project(policy.directory, key, {:forget, id}, fn -> current?(policy) end)

  defp edit_key(policy, key, {:agent_memory_show, _, _}) do
    with true <- current?(policy) or {:error, :unauthorized},
         do: Storage.recall({:project, policy.directory}, key)
  end

  defp history_action(policy, id, action) do
    with {:ok, grant} <- grant(policy, :operator),
         {:ok, [pin]} <- Episodes.search(grant, %{id: id}),
         {:ok, [row]} <- Episodes.fetch(grant, [pin]) do
      edit(grant, row, action)
    else
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  defp edit(%{backend: {Store, policy}}, row, {:agent_memory_show, _, _}) do
    with {:ok, hint} <- Store.hint(policy, row) do
      ref = reference(row)
      {:ok, if(hint, do: Map.put(ref, "alias", hint["text"]), else: ref)}
    end
  end

  defp edit(
         %{backend: {Store, policy}} = grant,
         %{"entry_id" => entry} = row,
         {:agent_memory_alias, _, key, entry, name}
       ) do
    with {:ok, hint} <- Store.hint(policy, row),
         :ok <- set_alias(grant, row["episode_revision"], hint["revision"], name) do
      {:ok, %{"key" => key, "alias" => name, "entry_id" => entry}}
    end
  end

  defp edit(grant, %{"entry_id" => entry} = row, {:agent_memory_forget, _, key, entry}) do
    with :ok <- Episodes.forget(grant, row["episode_revision"]), do: {:ok, %{"forgotten" => key}}
  end

  defp edit(
         grant,
         %{"entry_id" => entry, "event" => "decision"} = row,
         {:agent_memory_set, _, key, text, entry, nil}
       ) do
    if is_binary(text) and byte_size(text) in 1..512 and String.valid?(text) and
         String.trim(text) != "" do
      correct(grant, row, key, text)
    else
      {:error, :invalid_correction}
    end
  end

  defp edit(
         _,
         %{"entry_id" => entry, "event" => "outcome"},
         {:agent_memory_set, _, _, _, entry, _}
       ),
       do: {:error, :immutable_outcome}

  defp edit(_, %{"entry_id" => entry}, {:agent_memory_set, _, _, _, entry, ttl})
       when not is_nil(ttl),
       do: {:error, :history_ttl}

  defp edit(_, _, _), do: {:error, :conflict}

  defp correct(grant, row, key, text) do
    source = Lemieux.Entry.new(:user, %{"text" => text}, meta: %{"origin" => "operator"})
    attrs = %{id: row["episode_id"], supersedes: [row["episode_revision"]]}

    with {:ok, _} <-
           Episodes.put(grant, attrs, [
             {"operator:" <> source.id, source, %{kind: :decision, excerpt: text}}
           ]),
         do: {:ok, %{"key" => key, "entry_id" => source.id, "origin" => "operator"}}
  end

  defp set_alias(%{backend: {Store, policy}}, revision, previous, nil),
    do: Store.clear_hint(policy, revision, previous)

  defp set_alias(grant, revision, previous, name) do
    if Search.valid_query?(name) and byte_size(name) <= 256 and
         Lemieux.Memory.search_terms(name) != [] do
      hint = %{text: name, generator: "operator-alias-v1", previous: previous}
      with {:ok, _} <- Episodes.summarize(grant, revision, hint), do: :ok
    else
      {:error, :invalid_alias}
    end
  end

  @doc "Builds an addressable episode reference with source and revision information."
  @spec reference(row :: map()) :: map()
  def reference(row) do
    row
    |> Map.take(
      ~w(entry_id session_id episode_revision source_revision event occurred_at locator source_workspace excerpt)
    )
    |> Map.put("key", "@" <> row["episode_id"])
    |> Map.put(
      "origin",
      if(String.starts_with?(row["session_id"], "operator:"), do: "operator", else: "episode")
    )
  end
end
