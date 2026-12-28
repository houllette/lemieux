defmodule LemieuxTest.ToolFixtures do
  @moduledoc false

  alias Lemieux.Environment.Local

  @spec local(context :: %{tmp_dir: Path.t()}) :: %{ctx: map()}
  def local(%{tmp_dir: dir}), do: %{ctx: context(dir, Lemieux.Environment.local())}

  @spec context(dir :: Path.t(), environment :: Lemieux.Environment.t()) :: map()
  def context(dir, environment),
    do: %{cwd: dir, session_id: "s1", call_id: "c1", environment: environment}

  @spec write(dir :: Path.t(), name :: Path.t(), contents :: iodata()) :: Path.t()
  def write(dir, name, contents) do
    LemieuxTest.Paths.write(dir, name, contents)
    name
  end

  @spec with_session(context :: map(), prefix :: String.t() | nil) :: map()
  def with_session(context, prefix \\ nil) do
    id = System.unique_integer([:positive])
    runtime = :"lemieux_tool_test_#{id}"
    ExUnit.Callbacks.start_supervised!({Lemieux.Supervisor, name: runtime}, id: runtime)
    ctx = Map.merge(context, %{session: self(), supervisor: runtime})
    if prefix, do: Map.put(ctx, :session_id, "#{prefix}#{id}"), else: ctx
  end

  # The local machine with some programs taken away, so each fallback backend
  # can be exercised on any machine: the shell's "command not found" is status
  # 127, which is exactly what the search tools read as "not available here".
  defmodule Without do
    @moduledoc false
    @behaviour Lemieux.Environment

    def read_file(_programs, cwd, path), do: Local.read_file(nil, cwd, path)
    def list_dir(_programs, cwd, path), do: Local.list_dir(nil, cwd, path)
    def write_file(_programs, cwd, path, contents), do: Local.write_file(nil, cwd, path, contents)

    def run(owner, command, opts) when is_pid(owner) do
      send(owner, {:rg_command, command})
      Local.run(nil, command, opts)
    end

    def run(programs, command, opts) do
      program =
        command
        |> String.split(" && ", parts: 2)
        |> List.last()
        |> String.trim_leading("'")
        |> String.split(["'", " "], parts: 2)
        |> hd()

      if program in programs,
        do: {:ok, [{:data, "sh: #{program}: command not found\n"}, {:exit_status, 127}]},
        else: Local.run(nil, command, opts)
    end
  end

  @spec backends(dir :: Path.t()) :: keyword(Lemieux.Environment.t())
  def backends(dir) do
    rg = if System.find_executable("rg"), do: [rg: {Without, self()}], else: []
    LemieuxTest.GitFixture.git(dir, ["init", "-q"])
    rg ++ [git: {Without, ["rg"]}, walk: {Without, ["rg", "git"]}]
  end
end
