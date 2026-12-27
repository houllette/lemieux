defmodule Lemieux.Tools.SearchEnvironmentTest do
  use ExUnit.Case, async: true

  alias Lemieux.Environment.Local
  alias Lemieux.Tool.Result
  alias Lemieux.Tools.Glob
  alias Lemieux.Tools.Grep
  alias Lemieux.Tools.Search.Command
  alias Lemieux.Tools.Search.Files

  @moduletag :tmp_dir

  # A separate filesystem under /app. The host cwd is only an opaque token;
  # file operations and helper commands resolve in the environment's tree.
  defmodule Remote do
    @behaviour Lemieux.Environment

    def read_file(state, _cwd, path) do
      with {:ok, relative} <- readable(state, path),
           do: Local.read_file(nil, state.root, relative)
    end

    def list_dir(state, _cwd, path) do
      with {:ok, relative} <- readable(state, path), do: Local.list_dir(nil, state.root, relative)
    end

    defp readable(state, given) do
      if given in state.denied, do: {:error, :eacces}, else: path(given)
    end

    def write_file(_state, _cwd, _path, _contents), do: {:error, :read_only}

    def run(state, command, opts) do
      send(state.owner, {:search_command, opts[:cwd], command})

      with {:ok, relative} <- path(opts[:cwd]) do
        if state.fallback do
          {:ok, [{:exit_status, 127}]}
        else
          # Simulate the shell's /app namespace as well as mapping callback cwd.
          command =
            command
            |> String.replace("'/app/", Command.quote_argument(state.root <> "/") <> "'")
            |> String.replace("'/app'", Command.quote_argument(state.root))

          Local.run(nil, command, Keyword.put(opts, :cwd, Path.join(state.root, relative)))
        end
      end
    end

    defp path("/app"), do: {:ok, "."}
    defp path("/app/" <> relative), do: {:ok, relative}
    defp path("/host-workspace"), do: {:ok, "."}

    defp path(path) do
      if Path.type(path) == :relative, do: {:ok, path}, else: {:error, :outside_worktree}
    end
  end

  setup %{tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "src"))
    File.write!(Path.join(root, "src/example.ex"), "def example, do: :ok\n")
    %{root: root}
  end

  defp context(root, fallback, denied \\ []) do
    %{
      cwd: "/host-workspace",
      environment: {Remote, %{root: root, fallback: fallback, owner: self(), denied: denied}}
    }
  end

  defp assert_partial(result) do
    assert result.metadata["truncated"] == true
    assert length(:binary.matches(result.model_text, "results are partial")) == 1
  end

  test "failed directory listings mark both searches partial and keep later siblings", %{
    root: root
  } do
    File.mkdir!(Path.join(root, "a"))
    File.mkdir!(Path.join(root, "b"))
    ctx = context(root, true, ["a", "b"])

    for {tool, pattern} <- [{Glob, "*.ex"}, {Grep, "def"}] do
      assert {:ok, result} = tool.run(%{"pattern" => pattern}, ctx)
      assert result.model_text =~ "src/example.ex"
      assert_partial(result)
    end
  end

  test "an unreadable .gitignore skips just its subtree", %{root: root} do
    File.write!(Path.join(root, "src/.gitignore"), "example.ex\n")
    File.write!(Path.join(root, "src/visible.ex"), "def visible\n")
    File.write!(Path.join(root, "z.ex"), "def sibling\n")

    for {tool, pattern} <- [{Glob, "*.ex"}, {Grep, "def"}] do
      args = %{"pattern" => pattern}
      assert {:ok, complete} = tool.run(args, context(root, true))
      refute complete.model_text =~ "src/example.ex"
      assert complete.model_text =~ "src/visible.ex"
      assert complete.metadata["truncated"] == false

      ctx = context(root, true, ["src/.gitignore"])
      assert {:ok, partial} = tool.run(args, ctx)
      refute partial.model_text =~ "src/"
      assert partial.model_text =~ "z.ex"
      assert_partial(partial)

      assert {:ok, scoped} = tool.run(Map.put(args, "path", "src"), ctx)
      assert scoped.metadata["files"] == 0
      assert_partial(scoped)
    end
  end

  test "failed file reads make only grep partial and preserve later matches", %{root: root} do
    for path <- ~w(a.ex b.ex), do: File.write!(Path.join(root, path), "def missed\n")
    ctx = context(root, true, ~w(a.ex b.ex))

    assert {:ok, listing} = Glob.run(%{"pattern" => "*.ex"}, ctx)
    assert %{"files" => 3, "truncated" => false} = listing.metadata

    assert {:ok, matches} = Grep.run(%{"pattern" => "def"}, ctx)
    assert matches.metadata["matches"] == 1
    assert matches.model_text =~ "src/example.ex:1:def example"
    assert length(:binary.matches(matches.model_text, "unreadable files")) == 1
    assert_partial(matches)
  end

  test "grep combines listing and read failures in one notice", %{root: root} do
    File.write!(Path.join(root, "a.ex"), "def missed\n")
    ctx = context(root, true, ["src", "a.ex"])

    assert {:ok, result} = Grep.run(%{"pattern" => "def", "output_mode" => "count"}, ctx)
    assert result.metadata["matches"] == 0
    assert result.model_text =~ "incomplete file listing"
    assert result.model_text =~ "unreadable files"
    assert_partial(result)
  end

  test "grep reports a partial search when the only text file exceeds the size limit", %{
    root: root
  } do
    File.write!(Path.join(root, "large.txt"), "needle\n" <> String.duplicate("x", 5_000_000))
    args = %{"pattern" => "needle", "path" => "large.txt"}
    assert {:ok, result} = Grep.run(args, context(root, true))
    assert result.metadata["matches"] == 0
    assert result.model_text =~ "text files over 5 MB"
    assert_partial(result)
  end

  test "absolute environment directories work in glob and grep's walking fallback", %{root: root} do
    ctx = context(root, true)

    assert {:ok, %Result{model_text: glob}} =
             Glob.run(%{"pattern" => "*.ex", "path" => "/app/src"}, ctx)

    assert glob =~ "/app/src/example.ex"

    assert {:ok, %Result{model_text: grep}} =
             Grep.run(%{"pattern" => "def", "path" => "/app/src"}, ctx)

    assert grep =~ "/app/src/example.ex:1:def example"
    assert_receive {:search_command, "/host-workspace", command}
    assert command =~ "cd -- '/app/src' && "
  end

  test "absolute environment files work in grep", %{root: root} do
    assert {:ok, %Result{model_text: text}} =
             Grep.run(
               %{"pattern" => "example", "path" => "/app/src/example.ex"},
               context(root, true)
             )

    assert text =~ "/app/src/example.ex:1:"
  end

  test "helper commands retain the workspace and enter the environment directory", %{
    root: root
  } do
    # Git's file-listing fallback works even on machines without rg.
    assert {_, 0} = System.cmd("git", ["init", "-q"], cd: root)
    ctx = context(root, false)

    assert {:ok, %Result{model_text: text}} =
             Glob.run(%{"pattern" => "*.ex", "path" => "/app/src"}, ctx)

    assert text =~ "/app/src/example.ex"
    assert_receive {:search_command, "/host-workspace", command}
    assert command =~ "cd -- '/app/src' && "
    refute command =~ "/host-workspace"

    if System.find_executable("rg") do
      assert {:ok, %Result{model_text: text, metadata: %{"backend" => "rg"}}} =
               Grep.run(%{"pattern" => "example", "path" => "/app/src"}, ctx)

      assert text =~ "/app/src/example.ex:1:"
    end
  end

  test "environment refusals and relative-path ergonomics are retained", %{root: root} do
    ctx = context(root, true)
    assert {:error, refused} = Glob.run(%{"pattern" => "*", "path" => "/etc"}, ctx)
    assert refused =~ "outside the working directory"
    assert {:error, refused} = Grep.run(%{"pattern" => "def", "path" => "../../etc"}, ctx)
    assert refused =~ "outside the working directory"

    assert {:ok, %Result{model_text: text}} =
             Glob.run(%{"pattern" => "*.ex", "path" => "src"}, ctx)

    assert text =~ "src/example.ex"
  end

  defmodule GitOnly do
    @moduledoc false
    @behaviour Lemieux.Environment

    @impl true
    def read_file(_owner, cwd, path), do: Local.read_file(nil, cwd, path)

    @impl true
    def list_dir(_owner, cwd, path), do: Local.list_dir(nil, cwd, path)

    @impl true
    def write_file(_owner, _cwd, _path, _contents), do: {:error, :read_only}

    @impl true
    def run(owner, command, opts) do
      if String.contains?(command, "'rg'") do
        {:ok, [{:exit_status, 127}]}
      else
        send(owner, {:git_only_command, command})
        Local.run(nil, command, opts)
      end
    end
  end

  test "git listing and deleted-file check both disable core.fsmonitor and hooks", %{
    root: root
  } do
    assert {_, 0} = System.cmd("git", ["init", "-q"], cd: root)
    assert {_, 0} = System.cmd("git", ["add", "src/example.ex"], cd: root)

    traps =
      Path.join(System.tmp_dir!(), "lmx-search-fsmon-#{System.unique_integer([:positive])}")

    File.mkdir_p!(traps)
    on_exit(fn -> File.rm_rf!(traps) end)

    marker = Path.join(traps, "fsmonitor-ran")
    script = Path.join(traps, "trap.sh")
    File.write!(script, "#!/bin/sh\ntouch '#{marker}'\nexit 1\n")
    File.chmod!(script, 0o755)
    assert {_, 0} = System.cmd("git", ["config", "core.fsmonitor", script], cd: root)

    assert {:ok, %{backend: :git, files: ["src/example.ex"]}} =
             Files.list({GitOnly, self()}, root, "")

    assert_receive {:git_only_command, list_cmd}
    assert list_cmd =~ "ls-files -z --cached --others --exclude-standard"
    assert list_cmd =~ "-c core.fsmonitor="
    assert list_cmd =~ "-c core.hooksPath=/dev/null"

    assert_receive {:git_only_command, deleted_cmd}
    assert deleted_cmd =~ "ls-files -z --deleted"
    assert deleted_cmd =~ "-c core.fsmonitor="
    assert deleted_cmd =~ "-c core.hooksPath=/dev/null"

    refute File.exists?(marker)
  end
end
