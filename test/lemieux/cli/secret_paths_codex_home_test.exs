defmodule Lemieux.CLI.SecretPathsCodexHomeTest do
  use ExUnit.Case, async: false

  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime.SecretPaths
  alias Lemieux.Environment.Sandbox

  @moduletag :tmp_dir

  setup do
    original = System.get_env("CODEX_HOME")

    on_exit(fn ->
      if original,
        do: System.put_env("CODEX_HOME", original),
        else: System.delete_env("CODEX_HOME")
    end)

    :ok
  end

  test "blank CODEX_HOME is treated as unset instead of hiding cwd/auth.json", %{tmp_dir: tmp_dir} do
    work = Path.join(tmp_dir, "work")
    other = Path.join(tmp_dir, "other")
    config_dir = Path.join(tmp_dir, "lmx")
    File.mkdir_p!(work)
    File.mkdir_p!(other)
    File.mkdir_p!(config_dir)

    auth = Path.join(other, "auth.json")
    File.write!(auth, "{}")
    # Another file keeps `other` from being treated as an lmx-only directory.
    File.write!(Path.join(other, "unrelated.txt"), "keep")

    config = Path.join(config_dir, "config.json")
    File.write!(config, JSON.encode!(%{"version" => 1}))
    File.chmod!(config, 0o600)

    {:ok, options} =
      Options.parse([
        "--sandbox",
        "--config",
        config,
        "--sessions-dir",
        Path.join(tmp_dir, "sessions")
      ])

    options = put_in(options.host.state_dir, config_dir)

    System.put_env("CODEX_HOME", "")

    hidden =
      File.cd!(other, fn ->
        SecretPaths.paths(options, {__MODULE__, :elsewhere}, work)
      end)

    refute Sandbox.real(auth) in hidden

    System.put_env("CODEX_HOME", other)

    hidden_when_set =
      File.cd!(other, fn ->
        SecretPaths.paths(options, {__MODULE__, :elsewhere}, work)
      end)

    assert Sandbox.real(auth) in hidden_when_set
  end
end
