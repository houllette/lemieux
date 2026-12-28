defmodule LemieuxTest.CLI do
  @moduledoc false
  import ExUnit.Assertions
  import ExUnit.CaptureIO

  alias Lemieux.CLI
  alias Lemieux.Providers.Scripted

  @type result :: %{status: :ok | {:error, pos_integer()}, stdout: binary(), stderr: binary()}

  # Keep the streams separate. A session banner on stdout corrupts a piped answer.
  @spec lmx(argv :: [String.t()], opts :: keyword()) :: result()
  def lmx(argv, opts \\ []) do
    {{status, stderr}, stdout} =
      with_io(fn -> with_io(:stderr, fn -> CLI.run(argv, opts) end) end)

    %{status: status, stdout: stdout, stderr: stderr}
  end

  # Run in the test's workspace and never wait for real terminal input.
  @spec lmx(argv :: [String.t()], context :: map(), extra :: keyword()) :: result()
  def lmx(argv, context, extra) do
    defaults = [
      store: context.store,
      supervisor: context.supervisor,
      cwd: context.tmp_dir,
      stdin_terminal?: true
    ]

    lmx(argv, Keyword.merge(defaults, extra))
  end

  @spec start_web_session(store :: Lemieux.Store.t(), argv :: [String.t()]) :: {atom(), pid()}
  def start_web_session(store, argv) do
    assert {:ok, options} = CLI.Options.parse(argv)
    supervisor = :"lemieux_cli_web_#{System.unique_integer([:positive])}"

    assert {:ok, session} =
             CLI.Runtime.start_session(options,
               provider: Scripted.new([]),
               store: store,
               supervisor: supervisor
             )

    {supervisor, session}
  end

  @spec scripted(script :: list()) :: keyword()
  def scripted(script), do: [provider: Scripted.new(script)]

  @spec assert_error(result :: result(), code :: pos_integer(), fragment :: String.t()) :: true
  def assert_error(result, code, fragment) do
    assert result.status == {:error, code}
    assert result.stderr =~ fragment
  end
end
