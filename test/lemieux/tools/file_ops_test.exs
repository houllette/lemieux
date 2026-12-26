defmodule Lemieux.Tools.FileOpsTest do
  use ExUnit.Case, async: true

  alias Lemieux.Environment.Local
  alias Lemieux.Tools.FileOps

  @moduletag :tmp_dir

  # A custom environment without `delete_file/3`, simulating a container whose
  # workspace lives at `state.root` while the host `cwd` is an opaque token.
  defmodule ContainerEnv do
    @moduledoc false
    @behaviour Lemieux.Environment

    @impl true
    def read_file(state, _cwd, path), do: Local.read_file(nil, state.root, path)

    @impl true
    def write_file(state, _cwd, path, contents),
      do: Local.write_file(nil, state.root, path, contents)

    @impl true
    def workspace_path(_state, _cwd, "/app/" <> relative), do: relative
    def workspace_path(_state, _cwd, path), do: path

    @impl true
    def run(state, command, opts) do
      send(state.owner, {:container_ran, opts[:cwd], command})
      Local.run(nil, command, Keyword.put(opts, :cwd, state.root))
    end
  end

  test "deletes a symlink in a custom environment without resolving its target", %{
    tmp_dir: tmp_dir
  } do
    root = Path.join(tmp_dir, "workspace")
    outside = Path.join(tmp_dir, "outside.txt")
    File.mkdir_p!(root)
    File.write!(outside, "keep me")
    File.ln_s!(outside, Path.join(root, "away"))

    env = {ContainerEnv, %{root: root, owner: self()}}

    assert :ok = FileOps.delete(env, "/host-workspace", "away")
    assert_received {:container_ran, "/host-workspace", "rm -f -- 'away'"}
    assert {:error, :enoent} = File.lstat(Path.join(root, "away"))
    assert File.read!(outside) == "keep me"
  end

  test "passes container-relative paths instead of host absolute paths", %{tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "workspace")
    File.mkdir_p!(Path.join(root, "sub"))
    File.write!(Path.join(root, "sub/a.txt"), "a")
    File.write!(Path.join(root, "sub/b.txt"), "b")

    env = {ContainerEnv, %{root: root, owner: self()}}

    assert :ok = FileOps.delete(env, "/host-workspace", "sub/a.txt")
    assert_received {:container_ran, "/host-workspace", "rm -f -- 'sub/a.txt'"}
    refute File.exists?(Path.join(root, "sub/a.txt"))

    assert :ok = FileOps.delete(env, "/host-workspace", "/app/sub/b.txt")
    assert_received {:container_ran, "/host-workspace", "rm -f -- 'sub/b.txt'"}
    refute File.exists?(Path.join(root, "sub/b.txt"))
  end

  test "refuses escaping paths and workspace root before running rm", %{tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "workspace")
    File.mkdir_p!(root)
    env = {ContainerEnv, %{root: root, owner: self()}}

    assert {:error, :outside_worktree} = FileOps.delete(env, "/host-workspace", "../escape.txt")
    assert {:error, :outside_worktree} = FileOps.delete(env, "/host-workspace", "/etc/passwd")
    assert {:error, :eisdir} = FileOps.delete(env, "/host-workspace", ".")
    assert {:error, :eisdir} = FileOps.delete(env, "/host-workspace", "/host-workspace")
    refute_received {:container_ran, _cwd, _command}
  end
end
