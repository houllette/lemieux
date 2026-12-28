defmodule Lemieux.Tools.GlobTest do
  use ExUnit.Case, async: true

  import LemieuxTest.ToolFixtures, only: [backends: 1, context: 2]
  alias Lemieux.Tool.Result
  alias Lemieux.Tools.Glob
  alias Lemieux.Tools.Search.Files

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    for name <- [
          "mix.exs",
          "lib/a.ex",
          "lib/sub/b.ex",
          "test/a_test.exs",
          ".github/workflows/ci.yml",
          "node_modules/pkg/index.js",
          "build/out.ex"
        ] do
      LemieuxTest.Paths.write(tmp_dir, name, "x\n")
    end

    File.write!(Path.join(tmp_dir, ".gitignore"), "build/\nnode_modules/\n")
    %{ctx: context(tmp_dir, Lemieux.Environment.local())}
  end

  defp glob(args, ctx) do
    case Glob.run(args, ctx) do
      {:ok, %Result{} = result} -> {:ok, result.model_text}
      {:error, message} -> {:error, message}
    end
  end

  test "a pattern without a slash finds names at any depth, sorted", %{ctx: ctx} do
    assert {:ok, text} = glob(%{"pattern" => "*.ex"}, ctx)
    assert text == "lib/a.ex\nlib/sub/b.ex\n\n[2 files]"
  end

  test "full paths determine the order and the capped prefix on every backend", %{tmp_dir: root} do
    File.mkdir!(Path.join(root, "lib/a"))
    File.write!(Path.join(root, "lib/a/child.ex"), "x\n")
    File.write!(Path.join(root, "lib/a0.ex"), "x\n")

    for {name, environment} <- backends(root) do
      assert {:ok, %Result{} = result} =
               Glob.run(%{"pattern" => "**/*.ex", "path" => "lib"}, context(root, environment))

      assert result.model_text == "lib/a.ex\nlib/a/child.ex\nlib/a0.ex\nlib/sub/b.ex\n\n[4 files]"
      assert result.metadata["backend"] == Atom.to_string(name)

      assert {:ok, %{files: ["a.ex"], complete?: false, backend: ^name}} =
               Files.list(environment, root, "lib", max_files: 1)
    end
  end

  test "a pattern with a slash is anchored at path", %{ctx: ctx} do
    assert {:ok, "lib/a.ex\n\n[1 file]"} = glob(%{"pattern" => "lib/*.ex"}, ctx)

    assert {:ok, "lib/sub/b.ex\n\n[1 file]"} =
             glob(%{"pattern" => "sub/*.ex", "path" => "lib"}, ctx)

    assert {:ok, text} = glob(%{"pattern" => "**/*.{ex,exs}"}, ctx)
    assert text == "lib/a.ex\nlib/sub/b.ex\nmix.exs\ntest/a_test.exs\n\n[4 files]"
  end

  test "dotfiles are found and ignored directories are not, on every backend", %{
    tmp_dir: tmp_dir
  } do
    answers =
      for {name, environment} <- backends(tmp_dir) do
        assert {:ok, result} = Glob.run(%{"pattern" => "*"}, context(tmp_dir, environment))
        assert result.metadata["backend"] == Atom.to_string(name)
        result.model_text
      end

    assert [first | _rest] = answers
    assert Enum.uniq(answers) == [first], inspect(answers, pretty: true)
    assert first =~ ".github/workflows/ci.yml"
    refute first =~ "node_modules"
    refute first =~ "build/out.ex"
  end

  test "a capped listing says how many there were", %{ctx: ctx} do
    assert {:ok, text} = glob(%{"pattern" => "*", "max_results" => 2}, ctx)
    assert text =~ "[showing 2 of"
    assert length(String.split(text, "\n")) == 4
  end

  test "no match, a file as path and escaping paths are reported", %{ctx: ctx} do
    assert {:ok, "No files match \"*.rs\" in the working directory."} =
             glob(%{"pattern" => "*.rs"}, ctx)

    assert {:ok, "No files match \"*.rs\" in lib."} =
             glob(%{"pattern" => "*.rs", "path" => "lib"}, ctx)

    assert {:error, message} = glob(%{"pattern" => "*", "path" => "mix.exs"}, ctx)
    assert message =~ "is a file"
    assert {:error, message} = glob(%{"pattern" => "*", "path" => ".."}, ctx)
    assert message =~ "outside the working directory"
  end

  test "is read-only and parallel-safe" do
    assert Lemieux.Tool.read_only?(Glob)
    assert Lemieux.Tool.parallel_safe?(Glob)
    assert :ok = Lemieux.Tool.validate_all([Glob])
  end
end
