defmodule Lemieux.CLI.Extensions.ProjectTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  alias Lemieux.CLI

  @moduletag :tmp_dir

  test "CLI writes a self-contained package with a repeatable test and no automatic publishing",
       %{tmp_dir: dir} do
    args = ["extension", "new", "lemieux_greeting", "--project", "--dir", dir]
    assert capture_io(fn -> assert :ok = CLI.run(args) end) =~ "mix test"
    project = File.read!(Path.join(dir, "mix.exs"))
    assert project =~ "app: :lemieux_greeting"
    assert project =~ "lmx.extension.build"
    assert File.read!(Path.join(dir, "lib/lemieux_greeting.ex")) =~ "Lemieux.Extension"
    assert File.read!(Path.join(dir, "test/lemieux_greeting_test.exs")) =~ "Harness.assemble"
    ci = File.read!(Path.join(dir, ".github/workflows/ci.yml"))
    assert ci =~ "mix hex.build"
    refute ci =~ "hex.publish"
    assert capture_io(:stderr, fn -> assert {:error, 1} = CLI.run(args) end) =~ "already"
    assert File.read!(Path.join(dir, "mix.exs")) == project
  end

  test "rejects names that cannot be Hex applications", %{tmp_dir: dir} do
    for name <- ["../outside", "MyApp", "not-valid", "_bad", "lemieux"] do
      assert capture_io(:stderr, fn ->
               assert {:error, 1} = CLI.run(["extension", "new", name, "--dir", dir, "--project"])
             end) =~ "Hex"
    end

    assert File.ls!(dir) == []
  end
end
