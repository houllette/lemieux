defmodule LemieuxTest.GitFixture do
  @moduledoc false

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc "Create one starting commit per test module in setup_all."
  @spec seed(files :: %{Path.t() => binary()}) :: map()
  def seed(files) do
    id = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    dir = Path.join(System.tmp_dir!(), "lemieux-git-#{id}")
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    git(dir, ["init", "--quiet", "--template="])

    for {name, contents} <- files do
      LemieuxTest.Paths.write(dir, name, contents)
    end

    git(dir, ["add", "--all"])

    # A detached maintenance job can remove .git/objects/maintenance.lock
    # between File.cp_r!'s directory listing and copy of the seed.
    git(dir, ["-c", "maintenance.auto=false", "commit", "--quiet", "-m", "fixture"])

    %{git_seed: dir}
  end

  @doc "Copy an independent repository into this test's temporary directory."
  @spec checkout(context :: map(), name :: String.t()) :: Path.t()
  def checkout(%{tmp_dir: dir, git_seed: seed}, name) do
    work = Path.join(dir, name)
    # A local clone adds a remote and can share object inodes. Worktrees
    # share refs. Neither is a clean starting point for recovery tests.
    File.cp_r!(seed, work)
    # Populate the new stat data now. Otherwise even a read-only status
    # check can rewrite the index whose exact bytes the test protects.
    git(work, ["update-index", "--refresh"])
    work
  end

  @doc "Run a fixture command with a local identity and signing disabled."
  @spec git(dir :: Path.t(), args :: [String.t()]) :: binary()
  def git(dir, args) do
    config = [
      "-c",
      "user.name=Fixture",
      "-c",
      "user.email=fixture@example.invalid",
      "-c",
      "commit.gpgsign=false"
    ]

    {output, 0} = System.cmd("git", config ++ args, cd: dir, stderr_to_stdout: true)
    output
  end
end
