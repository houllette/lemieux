defmodule Lemieux.CLI.Extensions.PackageTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Extensions
  alias Lemieux.CLI.Extensions.Package
  alias Lemieux.CLI.Options

  @moduletag :tmp_dir
  @pin %{"hex" => "lemieux_word_count", "version" => "0.1.0"}

  test "pins stay in recipe order and are only resolved when enabled", %{tmp_dir: dir} do
    file = Path.join(dir, "config.json")
    File.write!(file, JSON.encode!(%{"extensions" => ["audit", @pin]}))
    args = ["--config", file, "--extension", "last"]
    assert {:ok, options} = Options.parse(args)
    assert options.extensions == [{:name, "audit"}, {:hex, @pin}, {:name, "last"}]
    assert {:ok, %{extensions: []}} = Options.parse(args ++ ["--no-user-extensions"])
    assert {:ok, %{extensions: []}} = Options.parse(["--config", "none"])
  end

  test "invalid package selections fail while reading config", %{tmp_dir: dir} do
    file = Path.join(dir, "config.json")

    for selections <- [
          [@pin, @pin],
          ["lemieux_word_count", @pin],
          [Map.put(@pin, "module", "Other")],
          [%{@pin | "version" => "~> 0.1"}],
          [%{@pin | "hex" => "../bad"}],
          [%{@pin | "hex" => "lemieux_systemone_compaction"}],
          [%{@pin | "version" => "latest"}],
          [%{@pin | "version" => "1.0.0+other"}],
          [%{@pin | "hex" => 1}]
        ] do
      File.write!(file, JSON.encode!(%{"extensions" => selections}))
      assert {:error, message} = Config.load(file)
      assert message =~ "extensions"
    end
  end

  test "a host application cannot be selected or scaffolded as a personal package", %{
    tmp_dir: dir
  } do
    file = Path.join(dir, "config.json")
    project = Path.join(dir, "project")

    for name <- ~w(lemieux lmx lemieux_systemone_compaction) do
      File.write!(file, JSON.encode!(%{"extensions" => []}))
      original = File.read!(file)

      for args <- [
            ["add", name, "--config", file],
            ["add", "#{name}@0.1.0", "--config", file],
            ["new", name, "--project", "--dir", project]
          ] do
        error =
          ExUnit.CaptureIO.capture_io(:stderr, fn ->
            assert {:error, 1} = Lemieux.CLI.run(["extension" | args])
          end)

        assert error =~ "#{name} is reserved"
        assert error =~ "lmx extension catalog"
      end

      assert File.read!(file) == original
      refute File.exists?(project)
      refute File.exists?(Path.join(dir, "extensions.lock"))

      File.write!(file, JSON.encode!(%{"extensions" => [%{@pin | "hex" => name}]}))
      assert {:error, reason} = Config.load(file)
      assert reason =~ "extensions"
      assert reason =~ "#{name} is reserved"
    end
  end

  test "pin errors distinguish invalid names from inexact versions" do
    assert {:error, name} = Package.parse("Bad-Name@1.0.0")
    assert name =~ "lowercase"
    assert {:error, version} = Package.parse("lemieux_greeting@~> 1.4")
    assert version =~ "exact"
  end

  test "package metadata carries a minimum runtime even for extension API 1" do
    package = %{
      "name" => @pin["hex"],
      "version" => @pin["version"],
      "lemieux" => ">= 1.4.0 and < 2.0.0",
      "requires" => %{}
    }

    manifest = %{
      "name" => @pin["hex"],
      "package" => package,
      "extension_api" => 1,
      "ebin" => ["lib/lemieux_word_count/ebin"]
    }

    assert :ok = Package.compatible(manifest, @pin)

    needs = fn wanted -> put_in(manifest, ["package", "capabilities"], wanted) end
    assert :ok = Package.compatible(needs.(["knowledge", "mcp"]), @pin)
    assert {:error, missing} = Package.compatible(needs.(["unavailable_service"]), @pin)
    assert missing =~ "unavailable_service"

    for malformed <- [nil, ["knowledge", "knowledge"], %{}, [9], ["x\ny"]] do
      assert {:error, _} = Package.compatible(needs.(malformed), @pin)
    end

    assert {:error, _} = Package.compatible(%{manifest | "extension_api" => 300}, @pin)
    assert {:error, _} = Package.compatible(Map.put(manifest, "script", "h.exs"), @pin)

    assert {:error, version} =
             Package.compatible(put_in(manifest, ["package", "lemieux"], ">= 99.0.0"), @pin)

    assert version =~ "99.0.0"
    assert {:error, _} = Package.compatible(manifest, %{@pin | "version" => "0.2.0"})
    assert {:error, _} = Package.compatible(Map.delete(manifest, "package"), @pin)
    assert {:error, _} = Package.compatible(Map.delete(manifest, "ebin"), @pin)

    assert {:error, missing} =
             Package.compatible(
               put_in(manifest, ["package", "requires"], %{"unavailable" => "1.0.0"}),
               @pin
             )

    assert missing =~ "unavailable"

    assert {:error, _} =
             Package.compatible(
               put_in(manifest, ["package", "requires"], %{"req" => "0.0.1"}),
               @pin
             )

    assert %{"lemieux" => ours} = Package.inventory()
    assert ours == Extensions.versions()["lemieux"]
  end
end
