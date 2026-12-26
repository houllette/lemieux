defmodule LemieuxTest.RecallFixtures do
  @moduledoc false

  alias Lemieux.CLI.{AgentMemory, Config, Options, ProjectMemory, Runtime}
  alias Lemieux.CLI.ProjectMemory.Encoder
  alias Lemieux.{Harness, Memory, Session, Store}
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.ProjectSearchFixtures, as: Fixture

  @spec workspace(tmp :: Path.t(), runtime :: atom(), options :: keyword()) :: map()
  def workspace(tmp, runtime, opts \\ []) do
    store = Store.JSONL.new(Path.join(tmp, "sessions"))
    build(tmp, runtime, opts, [], store: store)
  end

  # Building the environment prompt and delegation snapshot launches
  # five Git commands for every question, even in an empty fixture repo.
  # Keep those extensions out of offline tests. Measurement scripts use
  # workspace/3 with the original CLI settings.
  @spec offline_workspace(tmp :: Path.t(), runtime :: atom(), options :: keyword()) :: map()
  def offline_workspace(tmp, runtime, opts \\ []) do
    opts = Keyword.put(opts, :disabled_extensions, ~w(environment_context delegation))

    if opts[:default_timeouts] do
      workspace(tmp, runtime, opts)
    else
      # The project journal and index stay on disk. Keep the independent
      # transcripts in memory and give suspended probes time to resume.
      {:ok, store} = Store.Memory.new()
      flags = ["--memory-timeout-ms", "10000"]
      build(tmp, runtime, opts, flags, store: store, memory_probe_timeout_ms: 5_000)
    end
  end

  defp build(tmp, runtime, opts, flags, host_opts) do
    path = Path.join(tmp, "personal.json")
    work = Path.join(tmp, "repo")
    File.mkdir_p!(Path.join(work, ".git"))
    model = Keyword.get(opts, :model, "fixture:local")
    mode = Keyword.get(opts, :mode, "auto")
    settings = %{"model" => model, "mode" => mode, "provider" => "ollama"}
    config = %{"capture" => false}

    config =
      if disabled = opts[:disabled_extensions],
        do: Map.put(config, "disabled_extensions", disabled),
        else: config

    config = if mode, do: Map.put(config, "memory_search", settings), else: config
    File.write!(path, JSON.encode!(config))
    {:ok, config} = Config.load(path)
    args = ["--config", path, "--no-sandbox", "--model", "test:model" | flags]
    {:ok, options} = Options.parse(args, command: :tui)
    dir = AgentMemory.directory(options.host.state_dir, work)
    {:ok, _} = ProjectMemory.configure(dir, true)
    {:ok, policy} = ProjectMemory.enrollment(dir)
    {:ok, operator} = ProjectMemory.operator(dir)
    {:ok, grant} = ProjectMemory.grant(operator, :operator, true)

    host =
      [
        cwd: work,
        supervisor: runtime,
        personal?: false,
        stdin_terminal?: true,
        learning_replay: false,
        memory_encoder: Keyword.get(opts, :factory, Fixture.factory(self()))
      ] ++ host_opts

    encoder = Encoder.resolve(config, options.given, policy, host)
    %{dir: dir, grant: grant, policy: policy, host: host, args: args, encoder: encoder}
  end

  # Use the CLI's assembled harness and original session constraints. Keep
  # index publication under test control so a cold generation stays cold.
  @spec start(context :: map(), script :: list(), overrides :: keyword()) ::
          {pid(), Lemieux.Provider.t()}
  def start(c, script, overrides \\ []) do
    provider = Scripted.new(script)
    {extra, overrides} = Keyword.pop(overrides, :flags, [])
    {hooks, overrides} = Keyword.pop(overrides, :extra_hooks, [])
    {:ok, options} = Options.parse(c.args ++ extra, command: :tui)

    opts =
      c.host
      |> Keyword.merge(overrides)
      |> Keyword.put(:provider, provider)

    {:ok, plan} = Runtime.prepare(options, opts)
    harness = Harness.append_hooks(plan.harness, hooks)
    session_opts = Keyword.put(plan.options, :harness, harness)

    {:ok, session} =
      if plan.resume do
        Lemieux.resume_session([{:resume, plan.resume} | session_opts])
      else
        Lemieux.start_session(session_opts)
      end

    {session, provider}
  end

  @spec evidence(session :: pid(), request :: struct()) :: {[String.t()], map()}
  def evidence(session, request) do
    {:ok, receipt} = Memory.receipt(session, request.context.request_id, "continuity.recall")
    {LemieuxTest.ContinuityFixtures.injected(request), receipt}
  end

  @spec ask(session :: pid(), provider :: Lemieux.Provider.t(), text :: String.t()) ::
          {[String.t()], map()}
  def ask(session, provider, text) do
    {:ok, %{stop_reason: :stop}} = Session.await(session, text)
    evidence(session, List.last(Scripted.requests(provider)))
  end
end
