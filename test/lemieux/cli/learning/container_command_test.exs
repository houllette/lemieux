defmodule Lemieux.CLI.Learning.ContainerCommandTest do
  # These tests inspect the exact client arguments offline. ContainerTest runs
  # the same environment against Docker and verifies actual confinement.
  use ExUnit.Case, async: false
  alias Lemieux.CLI.Learning.Container
  alias Lemieux.CLI.Learning.Leases
  alias Lemieux.CLI.Learning.Repositories
  alias Lemieux.Contract
  alias Lemieux.Environment

  @moduletag :tmp_dir
  @image "sha256:" <> String.duplicate("1", 64)

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "recorded client")
    File.mkdir_p!(bin)
    client = Path.join(bin, "docker")

    File.write!(client, """
    #!/bin/sh
    set -eu
    record=$(dirname "$0")
    case "$1" in
      image)
        [ "$2" = inspect ] && [ "$3" != absent ] || exit 1
        printf '%s\\n' '#{@image}' ;;
      create|start|rm)
        printf '%s\\n' "$@" > "$record/$1"
        if [ "$1" = start ]; then printf 'recorded\\n'; fi ;;
      *) exit 2 ;;
    esac
    """)

    File.chmod!(client, 0o700)
    path = System.fetch_env!("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)
    System.put_env("PATH", bin <> ":" <> path)
    assert System.find_executable("docker") == client
    %{bin: bin}
  end

  test "the verifier pins a local image, caps resources and passes literal arguments" do
    args = ["python3", "-m", "pytest", "an example.py"]
    assert {:ok, @image, argv} = Container.verifier("tag", args)
    assert ["docker", "run", "--rm", "--pull=never", "--user", user | _] = argv
    refute String.starts_with?(user, "0:")
    assert {"--volume", "{cwd}:/workspace:ro"} in pairs(argv)
    assert {"--entrypoint", "timeout"} in pairs(argv)
    assert Enum.take(argv, -8) == [@image, "-k", "5", "30" | args]
    assert_isolated(argv)
    assert {:error, :qualification_image_unavailable} = Container.new("absent")
    assert {:error, :invalid_verifier} = Container.verifier("tag", [])

    for invalid <- [
          ["-o"],
          ["run", "{cwd}"],
          ["run", "{answer}"],
          ["run", "{task_id}"],
          ["run", <<0>>]
        ] do
      assert {:error, :invalid_or_unavailable_replay_image_or_command} =
               Container.verifier("tag", invalid)
    end
  end

  test "agent and grader receive separate mounts and cleanup follows the named container", %{
    tmp_dir: dir,
    bin: bin
  } do
    {path, source, private} = manifest(dir)
    {[fixture], metadata} = Repositories.materialize(path, Path.join(dir, "materialized"))
    assert metadata["manifest_sha256"] == Contract.sha256(File.read!(path))
    assert fixture.immutable == %{"public.py" => "public"}
    assert fixture.task.prompt =~ "public.py"
    refute fixture.task.prompt =~ "private"
    assert fixture.task.cwd != source

    assert {:ok, [%{name: "public.py", type: :file}]} =
             Environment.list_dir(fixture.environment, fixture.task.cwd, "/app")

    assert :ok = Environment.delete_file(fixture.environment, fixture.task.cwd, "/app/public.py")
    assert File.read!(Path.join(source, "public.py")) == "public"

    for {env, grader?} <- [{fixture.environment, false}, {fixture.grader_environment, true}] do
      assert Environment.credentials(env) == {:scrub, []}

      assert {:ok, stream} =
               Environment.run(env, "python3 -m pytest",
                 cwd: fixture.task.cwd,
                 timeout_ms: 10_000
               )

      events = Enum.to_list(stream)
      assert {:exit_status, 0} in events
      assert {:data, "recorded\n"} in events
      assert ["create", "--name", name | _] = argv = recorded(bin, "create")
      assert_isolated(argv)
      assert {"--volume", fixture.task.cwd <> ":/app:rw"} in pairs(argv)
      assert {"--volume", private <> ":/tests:ro"} in pairs(argv) == grader?
      assert Enum.take(argv, -4) == [@image, "sh", "-c", "ulimit -f 4096; python3 -m pytest"]
      assert recorded(bin, "start") == ["start", "--attach", "--interactive", name]
      assert recorded(bin, "rm") == ["rm", "--force", name]
    end
  end

  test "unsealed sources and invalid contracts fail before any command starts", %{
    tmp_dir: dir,
    bin: bin
  } do
    {path, _, private} = manifest(dir)
    File.write!(Path.join(private, "check.py"), "changed")

    assert_raise MatchError, fn ->
      Repositories.materialize(path, Path.join(dir, "destination"))
    end

    refute File.exists?(Path.join(bin, "create"))
    refute Container.sandboxed?(%{image: "tag", user: "1:1", workdir: "/app"})

    assert {:error, :invalid_verification_paths} =
             Repositories.verification_notice(dir, [nil], nil)

    assert {:error, :invalid_verification_contract} =
             Repositories.verification_notice(dir, ["test"], false)
  end

  defp recorded(bin, command),
    do: Path.join(bin, command) |> File.read!() |> String.split("\n", trim: true)

  defp pairs(argv), do: Enum.zip(argv, tl(argv))

  defp assert_isolated(argv) do
    assert "--read-only" in argv

    for pair <- [
          {"--network", "none"},
          {"--cap-drop", "ALL"},
          {"--security-opt", "no-new-privileges"},
          {"--pids-limit", "128"},
          {"--memory", "512m"},
          {"--cpus", "1"}
        ] do
      assert pair in pairs(argv)
    end
  end

  defp manifest(dir) do
    source = Path.join(dir, "source")
    private = Path.join(dir, "private")
    File.mkdir_p!(source)
    File.mkdir_p!(private)
    File.write!(Path.join(source, "public.py"), "public")
    File.write!(Path.join(private, "check.py"), "private")
    {:ok, public_id} = Leases.source_digest(source)
    {:ok, private_id} = Leases.source_digest(private)

    task = %{
      "id" => "sample",
      "cluster" => "test",
      "phase" => "learning",
      "image" => @image,
      "prompt" => "Repair the example.",
      "source" => source,
      "source_sha256" => public_id,
      "private_tests" => private,
      "private_tests_sha256" => private_id,
      "public_pytest_args" => ["public.py"],
      "immutable_paths" => ["public.py"]
    }

    path = Path.join(dir, "manifest.json")

    File.write!(
      path,
      JSON.encode!(%{
        "schema_version" => 1,
        "metadata" => %{"exposure" => "developer_exposed"},
        "tasks" => [task]
      })
    )

    {path, source, private}
  end
end
