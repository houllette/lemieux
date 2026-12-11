defmodule Lemieux.Agent.Definition do
  @moduledoc """
  **Experimental.** Not part of the stable public API.

  An explicitly selected directory containing a portable session profile
  (`profile.json`), a final answer contract (`result.schema.json`) for
  one-shot work and/or named conversation bindings (`channels.json`).

  Load once to pin a revision for subsequent runs. Loading reads only JSON
  files. The calling host mounts the runtime and supplies credentials, storage,
  tool implementations and policy for each execution. A validated value and
  its session ID are available after the session has ended, so a host can
  independently approve or deliver the result.
  """

  alias Lemieux.Agent.Channel.Declaration
  alias Lemieux.Contract
  alias Lemieux.Extension.Profile
  alias Lemieux.Extensions.FinalResult
  alias Lemieux.Harness
  alias Lemieux.Harness.Snapshot
  alias Lemieux.ID
  alias Lemieux.Session
  alias Lemieux.Session.Document
  alias Lemieux.Store
  alias Lemieux.StructuredResult
  alias Lemieux.Supervisor, as: Runtime
  alias Lemieux.Transcript

  @enforce_keys [:profile, :contract]
  defstruct @enforce_keys ++ [channels: %{}]

  @type t :: %__MODULE__{profile: map(), contract: StructuredResult.t() | nil, channels: map()}
  @type result :: %{session_id: String.t(), structured_result: map()}

  @doc """
  Reads and validates the assets without starting a session. A file error
  names the path and reason. The profile and channels are limited to 64 KiB each and the schema
  to 48,000 bytes, the same limit as `lmx run --output-schema`.

  Provide `:tool_registry` to resolve custom tool names. Only the validated
  data is retained, so a run must supply its own registry for those names.
  """
  @spec load(directory :: Path.t(), opts :: keyword()) ::
          {:ok, t()} | {:error, {Path.t(), term()}}
  def load(directory, opts \\ []) when is_binary(directory) do
    opts = Keyword.validate!(opts, [:tool_registry])

    read(directory, &Profile.validate(&1, opts))
  end

  @doc """
  Describes a directory without resolving or starting its tools. A host can
  pass its current channel bindings to distinguish available integrations
  from declarations. No implementation, runtime option or secret is returned.
  """
  @spec describe(directory :: Path.t(), bindings :: [Lemieux.Agent.Channel.t()]) ::
          {:ok, map()} | {:error, {Path.t(), term()}}
  def describe(directory, bindings \\ []) do
    with {:ok, agent} <- read(directory, &Profile.validate_declaration/1) do
      bound =
        for %{definition: ^agent, name: name} = binding <- bindings,
            is_struct(binding, Lemieux.Agent.Channel),
            do: name

      channels =
        Map.new(agent.channels, fn {name, spec} ->
          {name, Map.put(spec, "bound", name in bound)}
        end)

      tools =
        for name <- agent.profile["tools"] do
          %{"name" => name, "status" => tool_status(name, bound)}
        end

      {:ok,
       %{
         "model" => Profile.model(agent.profile),
         "one_shot" => agent.contract != nil,
         "tools" => tools,
         "channels" => channels
       }}
    end
  end

  defp tool_status(name, bound) do
    cond do
      name in Profile.tool_names() -> "builtin"
      bound != [] -> "bound"
      true -> "unbound"
    end
  end

  defp validate_profile(data, validate) do
    with :ok <- validate.(data), do: {:ok, data}
  end

  defp read(directory, validate) do
    profile_path = Path.join(directory, "profile.json")
    channels_path = Path.join(directory, "channels.json")
    schema_path = Path.join(directory, "result.schema.json")

    with {:ok, profile} <-
           read_asset(profile_path, 65_536, &validate_profile(&1, validate)),
         {:ok, channels} <- optional(read_asset(channels_path, 65_536, &Declaration.parse/1), %{}),
         {:ok, contract} <- schema(schema_path, channels) do
      {:ok, %__MODULE__{profile: profile, contract: contract, channels: channels}}
    end
  end

  defp schema(path, channels) do
    result = read_asset(path, 48_000, &StructuredResult.new/1)
    if map_size(channels) > 0, do: optional(result, nil), else: result
  end

  defp optional({:error, {_path, :enoent}}, default), do: {:ok, default}
  defp optional(result, _default), do: result

  defp read_asset(path, limit, validate) do
    with {:ok, %{type: :regular}} <- File.stat(path),
         {:ok, bytes} <- File.open(path, [:read, :binary], &IO.binread(&1, limit + 1)),
         {:ok, data} <- decode(bytes, limit),
         {:ok, _asset} = result <- validate.(data) do
      result
    else
      {:ok, _other_stat} -> {:error, {path, :not_regular_file}}
      {:error, reason} -> {:error, {path, reason}}
    end
  end

  defp decode(:eof, _limit), do: {:error, :invalid_json}
  defp decode({:error, _reason} = error, _limit), do: error
  defp decode(bytes, limit) when byte_size(bytes) > limit, do: {:error, :file_too_large}

  defp decode(bytes, _limit) do
    case JSON.decode(bytes) do
      {:ok, data} -> {:ok, data}
      {:error, _syntax} -> {:error, :invalid_json}
    end
  end

  @doc """
  Runs one prompt through a fresh session using the host's `:supervisor`,
  `:provider` and `:store` (all required). `:cwd`, `:environment`, `:hooks`,
  `:disabled_tools` and `:tool_registry` have their ordinary embedding
  meanings. `:max_requests` may further restrict the profile's budget.

  To associate the run with a host job, pass `:correlation_ids`, a nonempty
  map of opaque, nonblank string keys and values. The session records them
  in its harness snapshots and run evidence. Keep secrets and raw input out
  of these identifiers. The runtime owns `session_id`, `root_session_id`
  and `run_id`. Pass the expected identifiers to `read_result/4` at delivery.

  `:run_deadline_ms` bounds the wait for the turn, defaults to one minute and
  includes session startup. Synchronous startup and cleanup may add time.
  On expiry the session is cancelled. Caller loss ends its owned session.

  A complete answer must pass the local schema and its validation report
  must be stored before success is returned. Errors after session startup
  carry the session ID. The caller may inspect the transcript in its store.
  """
  @spec run(definition :: t(), prompt :: String.t(), opts :: keyword()) ::
          {:ok, result()} | {:error, term()}
  def run(%__MODULE__{contract: nil}, _prompt, _opts), do: {:error, :result_schema_required}

  def run(%__MODULE__{} = definition, prompt, opts) when is_binary(prompt) do
    opts =
      Keyword.validate!(opts, [
        :supervisor,
        :provider,
        :store,
        :tool_registry,
        :cwd,
        :environment,
        :hooks,
        :disabled_tools,
        :correlation_ids,
        :max_requests,
        :run_deadline_ms
      ])

    provider = Keyword.fetch!(opts, :provider)
    supervisor = Keyword.fetch!(opts, :supervisor)
    store = Keyword.fetch!(opts, :store)
    correlations = correlation_ids!(opts)
    duration = positive!(Keyword.get(opts, :run_deadline_ms, :timer.minutes(1)), :run_deadline_ms)
    deadline = System.monotonic_time(:millisecond) + duration

    id = ID.generate()

    with :ok <- validate_prompt(prompt),
         {:ok, harness} <-
           assemble(definition, opts, [{FinalResult, schema: definition.contract.schema}]) do
      session_opts =
        [
          id: id,
          supervisor: supervisor,
          provider: provider,
          store: store,
          correlation_ids: correlations,
          harness: harness,
          model: Profile.model(definition.profile),
          lifetime_owner: self()
        ] ++ Keyword.take(opts, [:cwd, :environment])

      with_session(session_opts, &run_session(&1, id, prompt, definition.contract, deadline))
    end
  end

  @doc """
  Reads the saved prompt and validated result of a completed one-shot run
  from the host's store. This works after shutdown and needs no provider.

  The returned `:prompt` is the user entry after `:user_prompt` hooks.
  Later `:prepare_next_turn` changes apply to individual provider requests
  and leave that entry intact.

  Pass `correlation_ids: %{"job_id" => job_id}` to require every supplied
  identifier to match the saved snapshot. Without this option the read
  makes no claim about which host job submitted the input.
  The profile and schema must match the loaded definition. Forks, later turns,
  missing or mismatched identifiers, revised checkpoints and unvalidated
  results return `{:error, :no_validated_result}`.
  Store read errors pass through. The host authorizes the session ID and its
  intended destination before delivering the result.
  """
  @spec read_result(
          definition :: t(),
          store :: Store.t(),
          session_id :: String.t(),
          opts :: keyword()
        ) ::
          {:ok, %{session_id: String.t(), prompt: String.t(), structured_result: map()}}
          | {:error, term()}
  def read_result(definition, store, session_id, opts \\ [])

  def read_result(%__MODULE__{contract: nil}, _store, _id, _opts),
    do: {:error, :result_schema_required}

  def read_result(%__MODULE__{} = definition, store, session_id, opts) do
    expected = opts |> Keyword.validate!([:correlation_ids]) |> correlation_ids!()

    with {:ok, entries} <- Store.read(store, session_id) do
      stored_result(definition, session_id, Enum.reverse(entries), expected)
    end
  end

  # An explicitly empty filter would silently turn a checked delivery into
  # an ordinary lookup when a worker loses its job metadata.
  defp correlation_ids!(opts) do
    case Keyword.fetch(opts, :correlation_ids) do
      :error ->
        %{}

      {:ok, ids} ->
        if is_non_struct_map(ids) and map_size(ids) > 0 and Enum.all?(ids, &host_id?/1),
          do: ids,
          else: raise(ArgumentError, ":correlation_ids requires nonblank host string identifiers")
    end
  end

  defp host_id?({key, value}) do
    key not in ~w(session_id root_session_id run_id) and
      Enum.all?([key, value], &(is_binary(&1) and String.valid?(&1) and String.trim(&1) != ""))
  end

  defp stored_result(definition, id, history, expected) do
    profile_digest = Contract.digest(definition.profile)
    schema_digest = definition.contract.digest
    prompts = Enum.filter(history, &(&1.type in [:user, :fork] and not Transcript.stop_hook?(&1)))
    snapshot = Enum.find(history, &(&1.type == :harness_snapshot))

    # A continued turn can make an older checkpoint stale without adding user text.
    checkpoints =
      Enum.take_while(
        history,
        &(&1.type not in [:user, :harness_snapshot, :request, :assistant, :run_evidence])
      )

    with [%{type: :user, payload: %{"text" => prompt}}] when is_binary(prompt) <- prompts,
         %{
           payload: %{
             "correlations" => %{"session_id" => ^id} = correlations,
             "extensions" => %{"session_profile" => %{"profile_sha256" => ^profile_digest}}
           }
         } <- snapshot,
         ^expected <- Map.take(correlations, Map.keys(expected)),
         true <- map_size(expected) == 0 or verified_snapshot?(snapshot.payload),
         {:ok, %{revision: 1, value: report}} <-
           Document.read(checkpoints, "lemieux.structured_result"),
         %{"status" => "validated", "schema_sha256" => ^schema_digest, "value" => value} <- report,
         {:ok, ^value} <- StructuredResult.validate(definition.contract, JSON.encode!(value)) do
      {:ok, %{session_id: id, prompt: prompt, structured_result: report}}
    else
      _other -> {:error, :no_validated_result}
    end
  end

  defp verified_snapshot?(%{"semantic_sha256" => digest} = snapshot) when is_binary(digest),
    do: Snapshot.verify(snapshot) == :ok

  defp verified_snapshot?(_invalid), do: false

  defp validate_prompt(prompt) do
    if String.trim(prompt) == "", do: {:error, :empty_prompt}, else: :ok
  end

  @doc false
  @spec conversation_harness(definition :: t(), opts :: keyword()) ::
          {:ok, Harness.t()} | {:error, term()}
  def conversation_harness(definition, opts), do: assemble(definition, opts, [])

  defp assemble(definition, opts, extra) do
    provider = Keyword.fetch!(opts, :provider)

    profile_opts =
      [profile: definition.profile, provider: provider] ++ Keyword.take(opts, [:tool_registry])

    base = Harness.new(Keyword.take(opts, [:hooks, :disabled_tools]))

    with {:ok, harness} <- Harness.assemble(base, [{Profile, profile_opts} | extra]),
         do: {:ok, restrict(harness, opts)}
  end

  @doc false
  @spec with_session(opts :: keyword(), fun :: (pid() -> term())) :: term()
  def with_session(opts, fun) do
    with {:ok, session} <- Lemieux.start_session(opts) do
      try do
        fun.(session)
      after
        stop(Keyword.fetch!(opts, :supervisor), session)
      end
    end
  end

  defp stop(supervisor, session) do
    DynamicSupervisor.terminate_child(Runtime.session_supervisor(supervisor), session)
  catch
    # A host can shut down its entire supervision tree while the turn is running.
    :exit, {reason, {GenServer, :call, _args}} when reason in [:noproc, :normal, :shutdown] -> :ok
  end

  defp positive!(value, _key) when is_integer(value) and value > 0, do: value

  defp positive!(_value, key),
    do: raise(ArgumentError, "#{inspect(key)} must be a positive integer")

  defp restrict(harness, opts) do
    case Keyword.fetch(opts, :max_requests) do
      :error ->
        harness

      {:ok, value} ->
        maximum = positive!(value, :max_requests)
        %{harness | max_requests: min(maximum, harness.max_requests || maximum)}
    end
  end

  defp run_session(session, id, prompt, contract, deadline) do
    case Session.Await.run(session, prompt, [literal: true], deadline) do
      {:ok, turn} ->
        complete? = turn.stop_reason in [:stop, :end_turn] and is_nil(turn.error)
        report = StructuredResult.finish(session, contract, turn.text, complete?)
        result = %{session_id: id, structured_result: report}

        if report["status"] == "validated",
          do: {:ok, result},
          else: {:error, Map.put(result, :stop_reason, turn.stop_reason)}

      {:error, :deadline_exceeded} ->
        Session.cancel(session, :deadline_exceeded)
        {:error, %{session_id: id, reason: :deadline_exceeded}}

      {:error, reason} ->
        {:error, %{session_id: id, reason: reason}}
    end
  catch
    :exit, {reason, {GenServer, :call, [^session | _args]}} ->
      {:error, %{session_id: id, reason: {:session_down, reason}}}
  end
end
