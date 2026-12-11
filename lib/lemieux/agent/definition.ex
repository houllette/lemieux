defmodule Lemieux.Agent.Definition do
  @moduledoc """
  **Experimental.** Not part of the stable public API.

  An explicitly selected directory containing a portable session profile
  (`profile.json`) and its final answer contract (`result.schema.json`).

  Load once to pin both documents for subsequent runs. Loading reads two JSON
  files. The calling host mounts the runtime and supplies credentials, storage,
  tool implementations and policy for each execution. A validated value and
  its session ID are available after the session has ended, so a host can
  independently approve or deliver the result.
  """

  alias Lemieux.Contract
  alias Lemieux.Extension.Profile
  alias Lemieux.Extensions.FinalResult
  alias Lemieux.Harness
  alias Lemieux.ID
  alias Lemieux.Session
  alias Lemieux.Session.Document
  alias Lemieux.Store
  alias Lemieux.StructuredResult
  alias Lemieux.Supervisor, as: Runtime
  alias Lemieux.Transcript

  @enforce_keys [:profile, :contract]
  defstruct @enforce_keys

  @type t :: %__MODULE__{profile: map(), contract: StructuredResult.t()}
  @type result :: %{session_id: String.t(), structured_result: map()}

  @doc """
  Reads and validates the two files without starting a session. A file error
  names the path and reason. The profile is limited to 64 KiB and the schema
  to 48,000 bytes, the same limit as `lmx run --output-schema`.

  Provide `:tool_registry` to resolve custom tool names. Only the validated
  data is retained, so a run must supply its own registry for those names.
  """
  @spec load(directory :: Path.t(), opts :: keyword()) ::
          {:ok, t()} | {:error, {Path.t(), term()}}
  def load(directory, opts \\ []) when is_binary(directory) do
    opts = Keyword.validate!(opts, [:tool_registry])

    with {:ok, profile} <-
           read_asset(Path.join(directory, "profile.json"), 65_536, &validate_profile(&1, opts)),
         {:ok, contract} <-
           read_asset(Path.join(directory, "result.schema.json"), 48_000, &StructuredResult.new/1) do
      {:ok, %__MODULE__{profile: profile, contract: contract}}
    end
  end

  defp validate_profile(data, opts) do
    with :ok <- Profile.validate(data, opts), do: {:ok, data}
  end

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

  `:run_deadline_ms` bounds the wait for the turn, defaults to one minute and
  includes session startup. Synchronous startup and cleanup may add time.
  On expiry the session is cancelled. Caller loss ends its owned session.

  A complete answer must pass the local schema and its validation report
  must be stored before success is returned. Errors after session startup
  carry the session ID. The caller may inspect the transcript in its store.
  """
  @spec run(definition :: t(), prompt :: String.t(), opts :: keyword()) ::
          {:ok, result()} | {:error, term()}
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
        :max_requests,
        :run_deadline_ms
      ])

    provider = Keyword.fetch!(opts, :provider)
    supervisor = Keyword.fetch!(opts, :supervisor)
    store = Keyword.fetch!(opts, :store)
    duration = positive!(Keyword.get(opts, :run_deadline_ms, :timer.minutes(1)), :run_deadline_ms)
    deadline = System.monotonic_time(:millisecond) + duration

    id = ID.generate()

    with :ok <- validate_prompt(prompt),
         {:ok, harness} <- assemble(definition, provider, opts) do
      session_opts =
        [
          id: id,
          supervisor: supervisor,
          provider: provider,
          store: store,
          harness: restrict(harness, opts),
          model: Profile.model(definition.profile),
          lifetime_owner: self()
        ] ++ Keyword.take(opts, [:cwd, :environment])

      with {:ok, session} <- Lemieux.start_session(session_opts) do
        try do
          run_session(session, id, prompt, definition.contract, deadline)
        after
          stop(supervisor, session)
        end
      end
    end
  end

  @doc """
  Reads the effective prompt and validated result of a completed one-shot run
  from the host's store. This works after shutdown and needs no provider.

  The returned `:prompt` includes any host rewrites. Keep original routing
  metadata with the host job so a policy can redact or replace input safely.
  The profile and schema must match the loaded definition. Forks, later turns,
  revised checkpoints and unvalidated results return `{:error, :no_validated_result}`.
  Store read errors pass through. The host authorizes the session ID and its
  intended destination before delivering the result.
  """
  @spec read_result(definition :: t(), store :: Store.t(), session_id :: String.t()) ::
          {:ok, %{session_id: String.t(), prompt: String.t(), structured_result: map()}}
          | {:error, term()}
  def read_result(%__MODULE__{} = definition, store, session_id) do
    with {:ok, entries} <- Store.read(store, session_id) do
      stored_result(definition, session_id, Enum.reverse(entries))
    end
  end

  defp stored_result(definition, id, history) do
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
             "correlations" => %{"session_id" => ^id},
             "extensions" => %{"session_profile" => %{"profile_sha256" => ^profile_digest}}
           }
         } <- snapshot,
         {:ok, %{revision: 1, value: report}} <-
           Document.read(checkpoints, "lemieux.structured_result"),
         %{"status" => "validated", "schema_sha256" => ^schema_digest, "value" => value} <- report,
         {:ok, ^value} <- StructuredResult.validate(definition.contract, JSON.encode!(value)) do
      {:ok, %{session_id: id, prompt: prompt, structured_result: report}}
    else
      _other -> {:error, :no_validated_result}
    end
  end

  defp validate_prompt(prompt) do
    if String.trim(prompt) == "", do: {:error, :empty_prompt}, else: :ok
  end

  defp assemble(definition, provider, opts) do
    profile_opts =
      [profile: definition.profile, provider: provider] ++ Keyword.take(opts, [:tool_registry])

    extensions = [{Profile, profile_opts}, {FinalResult, schema: definition.contract.schema}]
    base = Harness.new(Keyword.take(opts, [:hooks, :disabled_tools]))
    Harness.assemble(base, extensions)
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
