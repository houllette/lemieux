defmodule LemieuxTest.ProjectMemoryFixtures do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]
  import ExUnit.CaptureIO

  alias Lemieux.CLI
  alias Lemieux.CLI.AgentMemory
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.Conversation.Command.AgentMemory, as: Command
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Tool

  alias LemieuxTest.ProjectSearchFixtures, as: Fixture

  @spec configured(context :: map()) :: map()
  def configured(c) do
    File.write!(c.config, JSON.encode!(Map.put(Fixture.settings(), "capture", false)))
    %{c | runtime: Keyword.put(c.runtime, :memory_encoder, Fixture.factory(self()))}
  end

  @spec project(context :: map()) :: map()
  def project(%{tmp_dir: tmp}) do
    config = Path.join(tmp, "personal.json")
    File.write!(config, JSON.encode!(%{"version" => 1, "capture" => false}))
    File.chmod!(config, 0o600)
    work = Path.join(tmp, "repo")
    File.mkdir_p!(Path.join(work, ".git"))
    supervisor = :"lmx_enrolled_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: supervisor})
    {:ok, options} = Options.parse(["--config", config], command: :tui)
    dir = AgentMemory.directory(options.host.state_dir, work)

    runtime = [
      cwd: work,
      supervisor: supervisor,
      store: Store.JSONL.new(Path.join(tmp, "sessions")),
      personal?: false,
      stdin_terminal?: true,
      learning_replay: false
    ]

    %{config: config, work: work, dir: dir, runtime: runtime}
  end

  @spec command(ctx :: map(), args :: [String.t()]) :: term()
  def command(ctx, args) do
    capture_io(fn ->
      assert CLI.run(["agent-memory", "--config", ctx.config, "--json" | args], ctx.runtime) ==
               :ok
    end)
    |> JSON.decode!()
  end

  @spec start(ctx :: map(), script :: list(), extra :: list(), command :: atom()) ::
          {pid(), Lemieux.Provider.t()}
  def start(ctx, script, extra \\ [], command \\ :tui) do
    provider = Scripted.new(script)
    args = ["--config", ctx.config, "--no-sandbox", "--model", "test:model" | extra]
    assert {:ok, options} = Options.parse(args, command: command)
    opts = Keyword.put(ctx.runtime, :provider, provider)
    assert {:ok, session} = Runtime.start_session(options, opts)
    {session, provider}
  end

  @spec names(session :: pid()) :: [String.t()]
  def names(session), do: Enum.map(Session.tools(session), &Tool.name/1)

  @spec slash(session :: pid(), input :: String.t()) :: term()
  def slash(session, input) do
    host =
      Dispatch.new(
        session: session,
        commands: [Command],
        say: fn _, text -> text end,
        run: fn _, work ->
          {:said, text} = work.()
          text
        end,
        write: fn acc, _ -> acc end,
        fold: fn acc, _ -> acc end,
        react: fn acc, _ -> acc end
      )

    [action] = Command.parse(input, nil)
    Dispatch.perform(nil, host, action)
  end

  defmodule Narrow do
    @moduledoc false
    @behaviour Lemieux.Extension
    @impl true
    def apply(harness, _) do
      Lemieux.Harness.append_hooks(harness,
        prepare_next_turn: fn request, _ ->
          {:ok,
           %{request | tools: Enum.reject(request.tools, &(Tool.name(&1) == "episode_fetch"))}}
        end
      )
    end
  end
end
