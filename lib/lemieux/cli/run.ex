defmodule Lemieux.CLI.Run do
  @moduledoc """
  `lmx run PROMPT` — one prompt, one answer, then exit.

  The headless half of the CLI: no terminal to type into, no turn after this
  one. It is the shape a script or a CI job uses, which is why the discipline
  about which stream gets what matters here more than anywhere else.

  ## What reaches stdout

  **Only the answer.** In the default `--output-format text`, stdout gets the
  final answer once the prompt has finished — not the narration the model
  wrote before each tool call. Streaming every text delta used to run those
  together ("I'll read the README.Here's…"), so `lmx run "…" > answer.txt`
  held a transcript fragment rather than an answer. Session ids, tool calls,
  retries, the context window and compaction, what `/undo` will not cover,
  the usage the prompt cost and errors go to stderr; stream-json carries the
  window and compaction notices as `notice` objects. Log lines go to
  neither (`Lemieux.CLI.Logs`): a connection failure used to
  put `req_llm`'s `[error]` line on stdout, in front of the answer or the
  JSON a script was about to parse.

  `--output-format json` writes one object when the prompt ends;
  `--output-format stream-json` writes one object per line as the work
  happens, ending with the same result object. Both name the model the
  session ran on, because a run that nobody gave `--model` picks one
  (`Lemieux.CLI.Models`), and both are documented in the CLI guide — they are
  what a script should parse instead of prose.

  `usage` belongs to the lead's prompt. When the prompt also spends tokens
  on specialists, `delegated_usage` reports those requests and `total_usage`
  includes both. A resumed prompt excludes usage from earlier prompts.

  On a terminal, text mode writes the answer and every stderr line through
  `Lemieux.CLI.Sanitize`: the answer is what a repository file or a fetched
  page may have talked the model into, and escape sequences in it would
  otherwise reach the terminal. Redirected, the answer is written exactly.

  ## Exit status

  The status says why the command stopped, as `Lemieux.CLI.Errors` defines
  it: 0 answered, 2 usage, 3 credentials, 4 a limit, 5 cancelled, 6 the
  provider failed or refused after the session's retries, 1 anything else. A model
  specification that does not parse and a missing key are both found before
  a session exists: the first is status 2 and says how to write one, the
  second status 3 with the variable to set, and neither leaves a transcript
  behind.

  ## The prompt and the workspace

  The prompt is the arguments, joined. `-` among them stands for standard
  input, and with no arguments at all, piped input is the prompt. A terminal
  is never read, so a person who forgot the prompt is told rather than left
  at a waiting cursor.

  The repository's workspace — instructions, memory, skills and selected
  plugins, as `Lemieux.CLI.Runtime.discover_workspace/2` finds them — is
  loaded by default, so a script and the terminal UI answer from the same
  context. `--bare` opts out, and so does `--system`: a caller who wrote the
  whole system prompt meant all of it. An extension profile runs bare as
  well, because its prompt must reach every host unchanged. Personal
  instruction files are read
  only where lmx has a personal state directory, so `--config none` stays
  hermetic.

  `-c/--continue` resumes the newest session that ran in this directory, the
  way the terminal UI's flag does.

  Waiting goes through `Lemieux.Session.await/3`, which monitors the session:
  one that dies ends the command with an error status rather than hanging it.
  """

  alias Lemieux.Agent.Definition
  alias Lemieux.Agent.Team
  alias Lemieux.CLI
  alias Lemieux.CLI.AgentMemory
  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Errors
  alias Lemieux.CLI.ExtensionExperience
  alias Lemieux.CLI.Models
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.CLI.Sanitize
  alias Lemieux.CLI.SessionIndex
  alias Lemieux.CLI.Startup.Checks
  alias Lemieux.Clock
  alias Lemieux.Context
  alias Lemieux.Conversation
  alias Lemieux.Conversation.Doctor
  alias Lemieux.Entry
  alias Lemieux.Extensions.AgentMemory.Receipt
  alias Lemieux.Extensions.FinalResult
  alias Lemieux.Extensions.Verify
  alias Lemieux.ID.Shorthand
  alias Lemieux.ModelSpec
  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Session
  alias Lemieux.Session.Accounting
  alias Lemieux.StructuredResult
  alias Lemieux.Terminal
  alias Lemieux.Usage

  @formats %{"text" => :text, "json" => :json, "stream-json" => :stream_json}

  # Bounds what one stream-json line carries of a tool's output, in
  # characters: a consumer that wants the whole thing reads the transcript,
  # and a line the size of a log file is one a line-oriented reader chokes on.
  @stream_output_chars 2_000

  # The tools whose changes `/undo` records only in a git repository; see
  # `undo_watch/2`.
  @command_tools ["bash", "elixir"]

  @window_notices [:context_window_unknown, :context_window_small, :compaction_ineffective]

  @doc """
  Runs the command, returning `:ok` or `{:error, exit_status}`.

  `opts` may carry `:stdin` — the input as a binary, or a zero-arity function
  returning `{:ok, binary}` — and `:stdin_terminal?`, which say what standard
  input holds without reading the real one; `:terminal?`, which says whether
  standard output and standard error are terminals (`Lemieux.CLI.Sanitize`);
  and `:program`, how hints spell the command (`Lemieux.CLI.program/1`).
  Tests use all of them.
  """
  @spec main(argv :: [String.t()], opts :: keyword()) :: :ok | {:error, pos_integer()}
  def main(argv, opts \\ []) do
    out = %{format: :text, opts: opts, model: nil, write_json: nil}

    with {:ok, options} <- Options.parse(argv, command: :run),
         {:ok, format} <- output_format(options.given) do
      checked(options, %{out | format: format, write_json: json_writer(format)}, opts)
    else
      {:error, message} -> fail(out, :usage, message)
    end
  end

  defp output_format(given) do
    case Keyword.get(given, :output_format, "text") do
      name when is_map_key(@formats, name) ->
        {:ok, Map.fetch!(@formats, name)}

      name ->
        {:error,
         "invalid value for --output-format: #{inspect(name)} (expected text, json or stream-json)"}
    end
  end

  defp checked(options, out, opts) do
    with {:ok, options, opts, contract} <- usage(agent_definition(options, opts)),
         {:ok, opts} <- usage(Runtime.with_routes(options, opts)),
         {:ok, contract, opts} <- usage(result_contract(contract, options, opts)),
         {:ok, options, opts} <- usage(ExtensionExperience.prepare(options, opts)),
         :ok <- usage(Checks.one_of_continue_or_resume(options)),
         {:ok, prompt} <- usage(submission(options, opts)) do
      opts = Keyword.drop(opts, [:stdin, :stdin_terminal?])

      start(
        options,
        prompt,
        out |> Map.put(:opts, opts) |> Map.put(:contract, contract),
        opts
      )
    else
      {:error, category, message} -> fail(out, category, message)
    end
  end

  defp usage({:error, message}) when is_binary(message), do: {:error, :usage, message}
  defp usage(result), do: result

  defp agent_definition(options, opts) do
    case Keyword.get_values(options.given, :agent) do
      [] -> {:ok, options, opts, nil}
      [dir] -> load_agent(dir, options, opts)
      _several -> {:error, "Choose one --agent directory per run"}
    end
  end

  defp load_agent(dir, options, opts) do
    with :ok <- agent_flags(options.given, opts),
         {:ok, grant} <- AgentMemory.definition(options),
         {:ok, definition} <- Definition.load(dir, Keyword.take(opts, [:tool_registry])),
         %{} <- definition.contract do
      # Select the data files before resolving routes. Loading personal executable
      # extensions here would let a different machine change the agent's tools.
      options = %{
        options
        | host: %{
            options.host
            | agent_memory: if(grant["mode"] == "project", do: :project, else: :off)
          },
          extensions: [],
          delegate: false,
          web_search: nil,
          web_fetch: false,
          mcp_config: false
      }

      opts = Keyword.merge(opts, extension_profile: definition.profile, extension_name: dir)
      {:ok, options, opts, definition.contract}
    else
      nil ->
        {:error, "lmx run --agent requires result.schema.json"}

      {:error, {path, reason}} ->
        {:error, "Cannot load --agent file #{inspect(path)}: #{inspect(reason)}"}

      {:error, message} ->
        {:error, message}
    end
  end

  defp agent_flags(given, opts) do
    flags = ~w(output_schema extension_profile build_ext quota model system continue resume
               elixir delegate web_search web_fetch mcp_config project_mcp extension extension_dir
               user_extensions skill_dir plugin_dir marketplace plugin)a

    cond do
      Keyword.has_key?(opts, :extension_profile) ->
        {:error, "Choose --agent or the host's extension profile"}

      flag = Enum.find(flags, &given[&1]) ->
        {:error,
         "--agent cannot be combined with --#{flag |> Atom.to_string() |> String.replace("_", "-")}"}

      true ->
        :ok
    end
  end

  defp result_contract(%{schema: _schema} = contract, _options, opts),
    do: with_contract(contract, opts)

  defp result_contract(nil, options, opts) do
    case options.given[:output_schema] do
      nil ->
        {:ok, nil, opts}

      path ->
        with {:ok, file} <- File.open(path, [:read, :binary]),
             contents = IO.binread(file, 48_001),
             :ok <- File.close(file),
             true <- is_binary(contents) and byte_size(contents) <= 48_000,
             {:ok, schema} <- JSON.decode(contents),
             {:ok, contract} <- StructuredResult.new(schema) do
          with_contract(contract, opts)
        else
          _error ->
            {:error,
             "--output-schema requires a valid local JSON object schema (at most 48,000 bytes); external references are unsupported"}
        end
    end
  end

  defp with_contract(contract, opts) do
    extensions = Keyword.get(opts, :extensions, []) ++ [{FinalResult, schema: contract.schema}]
    {:ok, contract, Keyword.put(opts, :extensions, extensions)}
  end

  defp submission(options, opts) do
    cond do
      not Keyword.get(options.given, :retry, false) -> prompt(options.argv, opts)
      not is_binary(options.resume) -> {:error, "--retry requires --resume SESSION"}
      options.argv != [] -> {:error, "--retry reuses the saved request and takes no prompt"}
      true -> {:ok, {:retry, []}}
    end
  end

  defp prompt(argv, opts) do
    cond do
      "-" in argv ->
        with {:ok, input} <- read_stdin(opts), do: joined(argv, input, opts)

      argv == [] and not terminal?(opts) ->
        with {:ok, input} <- read_stdin(opts), do: joined(["-"], input, opts)

      true ->
        joined(argv, nil, opts)
    end
  end

  defp joined(parts, input, opts) do
    # Keep the prompt byte-for-byte compatible while distinguishing literal
    # arguments from each pipe substitution, including repeated dashes.
    {chunks, {_, spans}} =
      Enum.map_reduce(parts, {0, []}, fn
        "-", {offset, spans} ->
          {input, {offset + byte_size(input) + 1, spans}}

        text, {offset, spans} ->
          size = byte_size(text)
          {text, {offset + size + 1, [[offset, size] | spans]}}
      end)

    prompt = Enum.join(chunks, " ")
    options = if is_nil(input), do: [], else: [authored_ranges: Enum.reverse(spans)]

    if String.trim(prompt) == "",
      do:
        {:error,
         "run needs a prompt: #{CLI.program(opts)} run \"what should I do?\", or pipe one in"},
      else: {:ok, {prompt, options}}
  end

  defp read_stdin(opts) do
    case Keyword.get(opts, :stdin, &read_standard_input/0) do
      input when is_binary(input) -> {:ok, input}
      read when is_function(read, 0) -> read.()
    end
  end

  defp read_standard_input do
    case IO.read(:stdio, :eof) do
      data when is_binary(data) ->
        {:ok, data}

      :eof ->
        {:ok, ""}

      {:error, reason} ->
        {:error, "could not read the prompt from standard input: #{inspect(reason)}"}
    end
  end

  defp terminal?(opts),
    do: Keyword.get_lazy(opts, :stdin_terminal?, &standard_input_terminal?/0)

  # OTP reports whether standard input is a terminal among the io options. A
  # device that does not say — a test's captured io — counts as a terminal:
  # not reading is the safe answer, because a pipe nobody closes would be
  # waited on forever.
  defp standard_input_terminal? do
    case :io.getopts(:standard_io) do
      options when is_list(options) -> Keyword.get(options, :stdin, true)
      _unknown -> true
    end
  end

  defp start(options, prompt, out, opts) do
    store = Runtime.store(options, opts)
    cwd = Keyword.get_lazy(opts, :cwd, &File.cwd!/0)

    case SessionIndex.continuation(options, store, cwd) do
      {:ok, options, continued} -> start_resolved(options, prompt, out, opts, continued)
      {:error, message} -> refused(out, options, :other, message)
    end
  end

  defp start_resolved(options, prompt, out, opts, continued) do
    options = resolve_model(options, opts)
    out = %{out | model: reported_model(options)}
    context = error_context(options, opts)

    # Session.await/3 receives events through a private alias. A second
    # subscription would fill this process's mailbox with unread events.
    with :ok <- Checks.model_spec(options, opts),
         :ok <- credential(options, opts),
         {:ok, opts} <- usage(Runtime.with_workspace(options, opts)),
         {:ok, prepared} <- prepared(Runtime.prepare(options, opts), context),
         {:ok, session} <- started(Runtime.start(prepared, subscriber: []), context) do
      out =
        Map.merge(out, %{
          agent: options.given[:agent],
          model: prepared.model,
          context: context,
          memory:
            {options.host.agent_memory,
             Keyword.get_values(options.given, :recall_key) ++
               Keyword.get_values(options.given, :require_recall_key)},
          checkpoints: prepared.checkpoints
        })

      converse(session, prompt, out, prepared.harness.notices ++ continued)
    else
      {:error, category, message} ->
        refused(out, options, category, message)
    end
  end

  # Refused before any session existed, so before the harness's notices were
  # said. The configuration's warnings are said first all the same: they are
  # often the reason — "the model you last chose is not available (Ollama
  # did not answer), so this session starts on …" is why a key is missing —
  # and a credential refusal used to arrive alone, with the sentence that
  # explained it never printed.
  defp refused(out, options, category, message) do
    notices(out, Config.warnings(options.config))
    fail(out, category, message)
  end

  # What an error sentence may name. The model and the gateway let a failed
  # connection say where it was going; an Ixway route's failures describe
  # themselves (`Lemieux.Ixway.Error`), so it gets no model to guess with.
  defp error_context(options, opts) do
    [
      model: if(is_nil(options.ixway), do: options.model),
      base_url:
        options.base_url ||
          Config.provider_base_urls(options.config)[ModelSpec.provider(options.model)],
      resume: options.resume,
      program: CLI.program(opts)
    ]
  end

  @doc """
  `options` with the model a new `lmx run` session starts on.

  A model nobody chose follows `Lemieux.CLI.Models`: the model the person
  last chose, then the first provider with a key, then a local Ollama model
  that can call tools. A host that supplied its own provider, gateway or
  endpoint keeps the model it asked for — picking another would point it
  somewhere it does not serve. Public so `lmx explain` reports this model
  rather than a guess at it (`Lemieux.CLI.Explain`).
  """
  @spec resolve_model(options :: Options.t(), opts :: keyword()) :: Options.t()
  defdelegate resolve_model(options, opts), to: Checks

  # Give new sessions missing-key guidance before startup. Hosts check their
  # own credentials. A resumed session checks on its first request, when it
  # knows the model recorded in the transcript.
  defp credential(options, opts) do
    provider = ModelSpec.provider(options.model)

    if Checks.host_route?(options, opts) or options.resume != nil or
         Models.credential(provider, options.config, opts) != :missing,
       do: :ok,
       else: {:error, :auth, Models.missing_key_message(options, CLI.program(opts))}
  end

  # A preparation message describes a usage error in the supplied command,
  # file or extension. Classify typed failures with start_category/1.
  defp prepared({:ok, prepared}, _context), do: {:ok, prepared}

  defp prepared({:error, message}, _context) when is_binary(message),
    do: {:error, :usage, message}

  defp prepared({:error, reason}, context),
    do:
      {:error, start_category(reason),
       "could not start a session: " <> Errors.describe(reason, context)}

  defp started({:ok, session}, _context), do: {:ok, session}

  defp started({:error, reason}, context),
    do: {:error, start_category(reason), Errors.describe(reason, context)}

  # A `--resume` reference that names no stored session, or names several,
  # is a wrong argument like any other, so status 2; it fell through to the
  # provider categories and exited 1, which `lmx run`'s contract keeps for
  # the unexpected.
  defp start_category(:not_found), do: :usage
  defp start_category({:ambiguous, _ids}), do: :usage
  defp start_category(reason), do: Errors.error_category(reason)

  # The model a failure before the session reports: for a resume, none until
  # the transcript is read — the model resolved so far is the placeholder a
  # new session would start on, which the JSON result named as if the
  # session had run on it.
  defp reported_model(%Options{resume: resume}) when is_binary(resume), do: nil
  defp reported_model(options), do: options.model

  # What the harness wants the person to know — a configuration file that was
  # named and could not be read — goes to stderr before the answer starts:
  # stdout is the answer. In stream-json it is an event like any other.
  defp notices(%{format: :stream_json} = out, notices),
    do: Enum.each(notices, &emit(out, %{"type" => "notice", "text" => &1}))

  defp notices(out, notices), do: Enum.each(notices, &say(out, &1))

  defp converse(session, {prompt, input}, out, startup_notices) do
    id = Session.id(session)
    info = info(session)
    out = Map.put(out, :time_limit, time_limit(info))
    announce(out, info, id, startup_notices)
    out = Map.put(out, :undo, undo_watch(out.checkpoints, info))

    program_status(out, :working)

    input = Keyword.merge(input, literal: is_binary(out.agent), on_event: &progress(out, &1))
    result = session |> submit(prompt, input) |> settle_delegation(session)
    outcome = Map.put(outcome(id, result), :verification, verification(session))
    outcome = memory_result(outcome, out.memory, result)
    outcome = validate_result(outcome, session, Map.get(out, :contract))
    deliver(out, outcome)

    # After the answer, so a `session_end` hook that prints lands on its own
    # line; before returning, because the halt that follows runs nobody's
    # `terminate/2`. See `Runtime.stop_session/1`.
    Runtime.stop_session(session)

    program_status(out, completed_status(outcome.category))
    status(outcome.category)
  end

  defp submit(session, :retry, input), do: Session.Await.retry(session, input)
  defp submit(session, prompt, input), do: Session.await(session, prompt, input)

  # The coordinator and the CLI observe :finished independently. At an
  # abnormal stop the coordinator can still be settling a cancelled request.
  # Join its shutdown while the lead owns the transcript, then include only
  # the receipts that arrived after this prompt's private subscription ended.
  defp settle_delegation(
         {:ok, %{stop_reason: reason, entries: [_ | _] = entries} = result},
         session
       )
       when reason != :stop do
    if Enum.any?(entries, &match?(%Entry{payload: %{"namespace" => "lemieux.team"}}, &1)) do
      Team.stop(session)
      through = List.last(entries).seq

      late =
        for %Entry{type: :extension_state, seq: seq} = entry <- Session.snapshot(session).entries,
            seq > through,
            do: entry

      {:ok, %{result | entries: entries ++ late}}
    else
      {:ok, result}
    end
  end

  defp settle_delegation(result, _session), do: result

  defp memory_result(outcome, {:off, _}, _result), do: outcome

  defp memory_result(outcome, {mode, keys}, {:ok, %{entries: entries}}),
    do: Map.put(outcome, :memory, Map.put(Receipt.summary(mode, entries), "requested", keys))

  defp memory_result(outcome, _, _), do: outcome

  defp completed_status(:ok), do: :done
  defp completed_status(:cancelled), do: :idle
  defp completed_status(_category), do: :error

  # Keep stdout's answer/JSON contract exact, including when only stdout is
  # redirected. A terminal on stderr can still observe the run. A pipe or
  # file on stderr receives no terminal protocol bytes.
  defp program_status(out, state) do
    if Sanitize.terminal?(:stderr, out.opts[:terminal?]) do
      Terminal.program_status(state, {:session, nil, &IO.binwrite(:stderr, &1)})
    end

    :ok
  end

  defp validate_result(outcome, _session, nil), do: outcome

  defp validate_result(outcome, session, contract) do
    report = StructuredResult.finish(session, contract, outcome.text, outcome.category == :ok)
    outcome = Map.put(outcome, :structured_result, report)

    if report["status"] == "validated" or outcome.category != :ok,
      do: outcome,
      else: %{outcome | category: :other, error: {:structured_result, report["reason"]}}
  end

  # Both names, because this line has two readers. A script captures the id
  # and feeds it back to `--resume`; a person reading their terminal wants
  # the one they could still type tomorrow. The model, because nobody may
  # have chosen it, and its context window when it is known. An unknown one
  # is the session's to say: it sends `{:context_window_unknown, _}` before
  # the model's first request, with the size compaction assumes, and this
  # command hears it (`activity/1`). Said here as well, it came out twice,
  # the first line guessing at what the second one knew.
  defp announce(%{format: :stream_json} = out, info, id, startup_notices) do
    # A stream consumer needs the session identity before any of its notices.
    # The automatic-policy fallback exposed the reverse ordering on Linux.
    event = %{
      "type" => "session",
      "session_id" => id,
      "name" => Shorthand.of(id),
      "model" => out.model,
      "context_window" => window(info)
    }

    emit(out, Map.merge(event, out.time_limit))
    notices(out, startup_notices)
  end

  defp announce(out, info, id, startup_notices) do
    notices(out, startup_notices)

    case window(info) do
      nil ->
        say(out, "session #{id} · #{Shorthand.of(id)} · #{out.model}")

      tokens ->
        say(
          out,
          "session #{id} · #{Shorthand.of(id)} · #{out.model} (#{thousands(tokens)} window)"
        )
    end

    if cutoff = out.time_limit["time_limit_at"], do: say(out, "Session time limit is #{cutoff}.")
  end

  defp time_limit(%{time_limit_at_ms: ms}) when is_integer(ms),
    do: %{"time_limit_at" => Clock.utc_iso8601(ms)}

  defp time_limit(_), do: %{}

  defp thousands(tokens) when tokens >= 10_000, do: "#{div(tokens, 1000)}k-token"
  defp thousands(tokens), do: "#{tokens}-token"

  # A session that stopped as it started is `Session.await/3`'s to report,
  # with a status; asking it here must not turn that into a crash first.
  defp info(session) do
    Session.info(session)
  catch
    :exit, _gone -> nil
  end

  defp window(%{context_window_known?: true, context: %{window: tokens}}) when is_integer(tokens),
    do: tokens

  defp window(_unknown), do: nil

  # What commands change is recorded for `/undo` only in a git repository
  # (`Lemieux.Conversation.Doctor.undo_coverage/1`), and `lmx run` records
  # checkpoints like the terminal UI does — `lmx --resume ID`, then `/undo`.
  # So the first command run where it is not says so, once, after its own
  # activity line: the check runs `git`, so it waits for a command, and a
  # run that only reads files hears nothing about it. The flag is shared
  # with the event callback, which `Lemieux.Session.await/3` calls with the
  # event alone.
  defp undo_watch(dir, %{cwd: cwd}) when is_binary(dir) and is_binary(cwd),
    do: %{cwd: cwd, said: :atomics.new(1, [])}

  defp undo_watch(_dir, _info), do: nil

  defp undo_scope(%{undo: %{cwd: cwd, said: said}} = out, {:tool_call, %{name: name}})
       when name in @command_tools do
    with :ok <- :atomics.compare_exchange(said, 1, 0, 1),
         notice when is_binary(notice) <- Doctor.undo_notice(cwd),
         do: say(out, notice)

    :ok
  end

  defp undo_scope(_out, _event), do: :ok

  # What happens while the prompt runs. In text and json the answer waits for
  # the end, so a person watching a five-minute run is told on stderr that
  # something is happening — which tool, which retry, a compaction — and the
  # model's narration between tool calls goes nowhere: it is in the
  # transcript, and on a terminal it would repeat the answer that follows.
  defp progress(%{format: :stream_json} = out, event) do
    case stream_event(event, out) do
      nil -> :ok
      line -> emit(out, line)
    end
  end

  defp progress(out, event) do
    case activity(event) do
      nil -> :ok
      line -> say(out, line)
    end

    undo_scope(out, event)
  end

  @doc """
  The line text and json mode write on standard error for a session event,
  without the `lmx: ` in front, or `nil` for an event they say nothing
  about.

  Public because compaction and the window notices, which several of these
  report, cannot be produced by one `lmx run` against a scripted provider
  without staging a whole earlier conversation; the event shapes are
  `Lemieux.Session`'s.
  """
  @spec activity(event :: term()) :: String.t() | nil
  def activity({:tool_call, call}),
    do: "#{call.name} #{Conversation.Messages.tool_argument(call.arguments)}"

  def activity({:provider_retry, %{} = retry}), do: retrying(retry)

  def activity({:waiting_for_mcp, %{servers: servers}}),
    do: "waiting for MCP servers: #{Enum.join(servers, ", ")}"

  def activity({:context_window_unknown, %{model: _model} = unknown}), do: window_unknown(unknown)

  # The terminal UI's sentences (`Lemieux.Conversation`): a 4,096-token
  # Ollama window drops the task without an error, and a script running one
  # heard nothing about it.
  def activity({:context_window_small, %{model: _, window: _, overhead: _} = small}),
    do: Conversation.small_window(small)

  def activity({:compaction_ineffective, %{input_tokens: _, threshold: _, retry_in: _} = info}),
    do: Conversation.ineffective_compaction(info)

  def activity({:compacted, %{} = compacted}), do: compacted(compacted)

  def activity({:compaction_failed, reason}),
    do: "compaction failed, so nothing was cut: #{Errors.describe(reason)}"

  def activity({:context_recovery, %{}}),
    do: "the request did not fit the context window; compacting once and sending it again"

  def activity({:entry, %Entry{} = entry}),
    do: Receipt.notice(entry)

  def activity(_event), do: nil

  defp retrying(retry) do
    kept = if retry[:after_output], do: "; the partial answer is kept", else: ""

    "provider request failed (#{ProviderError.message(retry[:reason])}); " <>
      "retrying in #{retry[:delay_ms]}ms (#{retry[:attempt]}/#{retry[:max]})#{kept}"
  end

  # Said before the model's first request, and again if the model changes,
  # because it explains a long run that compacts late or not at all. A local
  # Ollama model's window is the server's own setting, which the session
  # learns once the model is loaded: `--context-window` only tells the
  # planner a number, and the window Ollama serves still decides what the
  # model sees, so for one the advice is that setting and where to read it.
  defp window_unknown(%{model: model, fallback: fallback}) when is_integer(fallback),
    do:
      "nothing knows #{model}'s context window; compaction assumes #{fallback} tokens" <>
        window_advice(model)

  defp window_unknown(%{model: model, fallback: nil}),
    do:
      "nothing knows #{model}'s context window, so the conversation is never compacted " <>
        "on its own" <> window_advice(model)

  defp window_unknown(%{model: model}),
    do: "nothing knows #{model}'s context window" <> window_advice(model)

  defp window_advice("ollama:" <> _tag),
    do:
      " until Ollama reports the window it serves (set OLLAMA_CONTEXT_LENGTH to 32768 or " <>
        "more for the Ollama server; `ollama ps` shows the window once the model is loaded)"

  defp window_advice(_model), do: " (--context-window N says how many tokens it holds)"

  defp compacted(%{tokens: %{before: before, after: remaining}}),
    do: "compacted the conversation: about #{before} → #{remaining} tokens"

  defp compacted(_compacted), do: "compacted the conversation"

  # The stream-json vocabulary: a small, documented projection of the
  # session's events, never the internal terms themselves, which change.
  defp stream_event({:text_delta, %{text: text}}, _out), do: %{"type" => "text", "text" => text}

  defp stream_event({:tool_call, call}, _out) do
    %{"type" => "tool_call", "id" => call.id, "name" => call.name, "arguments" => call.arguments}
  end

  defp stream_event({:entry, %Entry{type: :tool_result, payload: payload}}, _out) do
    output = payload |> Map.get("output") |> to_text()

    %{
      "type" => "tool_result",
      "id" => Map.get(payload, "call_id"),
      "name" => Map.get(payload, "name"),
      "error" => Map.get(payload, "error") == true,
      "output" => String.slice(output, 0, @stream_output_chars),
      "output_bytes" => byte_size(output)
    }
  end

  defp stream_event({:provider_retry, %{} = retry}, _out) do
    %{
      "type" => "retry",
      "attempt" => retry[:attempt],
      "max" => retry[:max],
      "delay_ms" => retry[:delay_ms],
      "after_output" => retry[:after_output] == true,
      "message" => ProviderError.message(retry[:reason])
    }
  end

  defp stream_event({:waiting_for_mcp, %{servers: servers} = waiting}, _out),
    do: %{"type" => "waiting_for_mcp", "servers" => servers, "timeout_ms" => waiting[:timeout_ms]}

  defp stream_event({:error, reason}, out) do
    %{
      "type" => "error",
      "category" => Atom.to_string(Errors.error_category(reason)),
      "message" => Errors.describe(reason, Map.get(out, :context, []))
    }
  end

  # What text mode says about the context window and compaction, as the
  # notices a configuration problem already is here: a script running a
  # local model whose window cannot hold the task has more reason to hear it
  # than a person at a terminal.
  defp stream_event({kind, _detail} = event, _out) when kind in @window_notices do
    case activity(event) do
      nil -> nil
      text -> %{"type" => "notice", "text" => text}
    end
  end

  defp stream_event(_event, _out), do: nil

  defp to_text(text) when is_binary(text), do: text
  defp to_text(nil), do: ""
  defp to_text(other), do: inspect(other)

  defp outcome(id, {:ok, result}) do
    category = Errors.category(result.stop_reason, result.error)

    %{
      session_id: id,
      text: answer(result, category),
      stop_reason: result.stop_reason,
      error: result.error,
      usage_fields: usage_fields(result),
      category: category,
      loop_stop: loop_stop(result)
    }
  end

  defp outcome(id, {:error, reason}),
    do: %{
      session_id: id,
      text: "",
      stop_reason: if(reason == :deadline_exceeded, do: reason),
      error: reason,
      usage_fields: %{"usage" => nil},
      category: admission_category(reason)
    }

  defp admission_category(:deadline_exceeded), do: :limit
  defp admission_category(:nothing_to_retry), do: :usage
  defp admission_category(_), do: :other

  # Session.await returns just this prompt's entries. Its direct usage is
  # the existing CLI contract. Only durable child receipts count here,
  # never repeated team status snapshots or a scout group's rollup.
  defp usage_fields(result) do
    case Context.delegated_usages(result.entries) do
      [] ->
        %{"usage" => result.usage}

      receipts ->
        delegated = Usage.sum(receipts)

        %{
          "usage" => result.usage,
          "delegated_usage" => delegated,
          "total_usage" => Usage.add(inclusive_lead_usage(result), delegated)
        }
    end
  end

  # Preserve the existing direct usage field. For the combined figure
  # account for missing provider meters and any priced lead tools too.
  defp inclusive_lead_usage(result) do
    case Accounting.receipts(result.entries) do
      :missing -> Usage.add(result.usage, %{"cost_usd" => nil, "usage_reported" => false})
      {:complete, cost} -> Map.put(result.usage, "cost_usd", cost)
    end
  end

  defp loop_stop(%{stop_reason: reason, entries: entries})
       when reason in [:max_turns, :no_progress] do
    reason = Atom.to_string(reason)

    Enum.find_value(Enum.reverse(entries), fn
      %{
        type: :error,
        payload: %{"stop_reason" => ^reason, "max_turns" => _, "turns_taken" => _} = payload
      } ->
        Map.take(payload, ~w(stop_reason reason turns_taken max_turns follow_up_saved))

      _entry ->
        nil
    end)
  end

  defp loop_stop(_result), do: nil

  # The answer the prompt ended on. A run that failed before finishing one
  # keeps the last text the model produced — an interrupted stream's partial
  # answer — because a script can still use what was said: the status, not
  # silence, says it failed.
  defp answer(%{text: text}, _category) when text != "", do: text
  defp answer(_result, :ok), do: ""

  defp answer(%{entries: entries}, _category) do
    entries
    |> Enum.reverse()
    |> Enum.find_value("", fn
      %Entry{type: :assistant, payload: %{"content" => content}} when is_list(content) ->
        content |> Entry.content_text() |> non_empty()

      _entry ->
        nil
    end)
  end

  defp non_empty(""), do: nil
  defp non_empty(text), do: text

  defp deliver(%{format: :text} = out, outcome) do
    if outcome.text != "",
      do: IO.puts(Sanitize.for_device(outcome.text, :stdio, out.opts[:terminal?]))

    report_usage(out, "usage", outcome.usage_fields["usage"])
    report_usage(out, "delegated usage", outcome.usage_fields["delegated_usage"])
    report_usage(out, "total usage", outcome.usage_fields["total_usage"])
    complain(out, outcome)
  end

  defp deliver(%{format: :json} = out, outcome) do
    emit(out, result_object(out, outcome))
    complain(out, outcome)
  end

  defp deliver(%{format: :stream_json} = out, outcome),
    do: emit(out, result_object(out, outcome))

  # What the prompt cost, after the answer, on stderr: the json formats
  # carry it in the result object, and text mode had no way to learn it at
  # all. A prompt that made no request has nothing to say.
  defp report_usage(_out, _label, nil), do: :ok
  defp report_usage(_out, "usage", %{"input_tokens" => 0, "output_tokens" => 0}), do: :ok

  defp report_usage(out, label, usage) do
    tokens = if Usage.reported?(usage), do: token_counts(usage), else: "tokens unavailable"
    say(out, "#{label}: #{tokens} · #{usage_cost(usage)}")
  end

  defp token_counts(%{"input_tokens" => input, "output_tokens" => output} = usage) do
    cached = Map.get(usage, "cache_read_tokens", 0)
    writes = Map.get(usage, "cache_write_tokens", 0)

    cached =
      if cached + writes > 0, do: " (#{cached} cache read, #{writes} cache write)", else: ""

    "#{input} tokens in#{cached} · #{output} out"
  end

  defp usage_cost(usage) do
    case Usage.cost_usd(usage) do
      nil ->
        "cost unknown"

      dollars ->
        prefix = if usage["cost_basis"] in ["api_equivalent", "mixed"], do: "~$", else: "$"
        prefix <> :erlang.float_to_binary(dollars / 1, decimals: 4)
    end
  end

  defp complain(_out, %{category: :ok}), do: :ok
  defp complain(out, outcome), do: say(out, message(out, outcome))

  defp message(_out, %{error: {:session_down, reason}}),
    do: "the session stopped: #{inspect(reason)}"

  # A resumed session is a different job: it has neither this definition's
  # contract nor its single-prompt delivery guarantees.
  defp message(%{agent: dir}, %{error: nil, stop_reason: :length}) when is_binary(dir),
    do: "The model reached its output token limit before completing the agent's answer."

  defp message(%{agent: dir}, %{loop_stop: %{} = limit}) when is_binary(dir),
    do: Conversation.loop_stop_message(limit)

  # The output cap ended the answer. The partial answer is on stdout and the
  # status still says it failed, so a script cannot take half an answer for
  # a whole one; the sentence says why, where `:length` said nothing, and how
  # to have the model carry on.
  defp message(out, %{error: nil, stop_reason: :length, session_id: id}) when is_binary(id),
    do:
      "the answer did not complete: it was cut off at the model's output limit; " <>
        "#{CLI.program(out.opts)} run --resume #{id} continue picks up where it stopped"

  defp message(out, %{loop_stop: %{"stop_reason" => "max_turns"} = limit, session_id: id}) do
    Conversation.loop_stop_message(limit) <>
      " To continue with a chosen allowance, use #{CLI.program(out.opts)} " <>
      "run --resume #{id} --max-turns N 'continue the unfinished task'."
  end

  defp message(_out, %{loop_stop: %{} = limit}), do: Conversation.loop_stop_message(limit)

  defp message(_out, %{stop_reason: :deadline_exceeded}), do: Errors.describe(:deadline_exceeded)

  defp message(_out, %{error: nil, stop_reason: reason}),
    do: "session did not complete: #{inspect(reason)}"

  defp message(out, %{error: error}), do: Errors.describe(error, Map.get(out, :context, []))

  defp result_object(out, outcome) do
    result = %{
      "type" => "result",
      "session_id" => outcome.session_id,
      "model" => out.model,
      "text" => outcome.text,
      "stop_reason" => stop_reason_text(outcome.stop_reason),
      "verification" => Map.get(outcome, :verification),
      "structured_result" => Map.get(outcome, :structured_result),
      "error" => error_object(out, outcome),
      "exit_status" => Errors.exit_status(outcome.category)
    }

    result = result |> Map.merge(outcome.usage_fields) |> Map.merge(out.time_limit)
    if outcome[:memory], do: Map.put(result, "memory", outcome.memory), else: result
  end

  defp verification(session) do
    case Verify.status(session) do
      {:ok, %{enabled: false}} ->
        %{"status" => "skipped", "reason" => "verification disabled"}

      {:ok, %{last: last}} ->
        last

      {:error, _reason} ->
        %{"status" => "unavailable", "reason" => "verification status unavailable"}
    end
  end

  defp error_object(_out, %{category: :ok}), do: nil

  defp error_object(out, outcome) do
    fields = %{"category" => Atom.to_string(outcome.category), "message" => message(out, outcome)}

    counts =
      Map.take(Map.get(outcome, :loop_stop) || %{}, ~w(turns_taken max_turns follow_up_saved))

    Map.merge(fields, counts)
  end

  defp stop_reason_text(nil), do: nil
  defp stop_reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp stop_reason_text({kind, _detail}) when is_atom(kind), do: Atom.to_string(kind)
  defp stop_reason_text(reason), do: inspect(reason)

  defp status(:ok), do: :ok
  defp status(category), do: {:error, Errors.exit_status(category)}

  # JSON keeps the text exactly; `Sanitize.json/1` only escapes the C1
  # controls its encoder leaves raw, which a decoder reads back unchanged.
  defp emit(out, object), do: out.write_json.([object |> JSON.encode!() |> Sanitize.json(), "\n"])

  # A pipe without a UTF-8 locale uses a Latin-1 device. Hand it the encoded
  # bytes directly. A Unicode device transcodes a binary write from Latin-1,
  # so it must receive the same JSON as Unicode text.
  defp json_writer(:text), do: nil

  defp json_writer(_format) do
    if {:encoding, :latin1} in List.wrap(:io.getopts()), do: &IO.binwrite/1, else: &IO.write/1
  end

  # One line on stderr, through the sanitiser when stderr is a terminal: the
  # lines name tools, arguments and errors the model's output chose.
  defp say(out, line),
    do: IO.puts(:stderr, Sanitize.for_device("lmx: " <> line, :stderr, out.opts[:terminal?]))

  # Pre-session refusals share the base result fields with completed runs.
  # A null session_id tells JSON readers that no session started.
  defp fail(out, category, message) do
    program_status(out, :error)
    say(out, message)

    if out.format in [:json, :stream_json] do
      emit(out, %{
        "type" => "result",
        "session_id" => nil,
        "model" => out.model,
        "text" => "",
        "stop_reason" => nil,
        "usage" => nil,
        "error" => %{"category" => Atom.to_string(category), "message" => message},
        "exit_status" => Errors.exit_status(category)
      })
    end

    {:error, Errors.exit_status(category)}
  end
end
