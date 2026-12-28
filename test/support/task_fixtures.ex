defmodule LemieuxTest.TaskFixtures do
  @moduledoc false

  alias Lemieux.CLI.{Options, Runtime}
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.SessionFixtures

  @spec prepare(context :: %{tmp_dir: Path.t()}) :: map()
  def prepare(%{tmp_dir: dir}) do
    %{dir: dir, runtime: SessionFixtures.new_runtime(), options: options("none")}
  end

  @spec options(config :: Path.t()) :: Options.t()
  def options(config) do
    # Exercise native task control independently of sandbox availability.
    # These fixed commands need explicit approval on hosts without bubblewrap.
    {:ok, options} =
      Options.parse([
        "--config",
        config,
        "--bare",
        "--no-delegate",
        "--permission-mode",
        "full_auto",
        "--no-sandbox"
      ])

    options
  end

  @spec command_provider(reply :: String.t()) :: Lemieux.Provider.t()
  def command_provider(reply) do
    Scripted.new([
      Scripted.tool_call("start", "bash", %{
        "command" => "printf READY; sleep 60",
        "background" => true
      }),
      Scripted.complete(reply)
    ])
  end

  @spec start_session(context :: map(), provider :: Lemieux.Provider.t(), overrides :: keyword()) ::
          pid()
  def start_session(ctx, provider, overrides \\ []) do
    defaults = [supervisor: ctx.runtime, provider: provider, cwd: ctx.dir, store: ctx.store]
    {:ok, session} = Runtime.start_session(ctx.options, Keyword.merge(defaults, overrides))
    session
  end
end
