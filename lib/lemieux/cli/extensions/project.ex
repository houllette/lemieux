defmodule Lemieux.CLI.Extensions.Project do
  @moduledoc """
  Writes a small standalone Mix project, runnable against released Lemieux.
  No Git checkout, network request, process or publication accompanies
  scaffolding. The publisher owns the name, license and release credentials.
  """

  alias Lemieux.CLI.Extensions.Package

  @doc "Creates a starter extension project in the requested directory."
  @spec create(directory :: Path.t(), name :: String.t()) :: :ok | {:error, String.t()}
  def create(directory, name) do
    with nil <- Package.pin_error(%{"hex" => name, "version" => "0.1.0"}),
         :ok <- File.mkdir_p(directory),
         {:ok, []} <- File.ls(directory) do
      write(directory, files(name, Macro.camelize(name) <> "Extension"))
    else
      message when is_binary(message) -> {:error, message}
      {:ok, _} -> {:error, "That directory already contains files. Choose an empty one."}
      _ -> {:error, "Cannot create the project directory."}
    end
  end

  defp write(directory, files) do
    Enum.reduce_while(files, :ok, fn {file, content}, :ok ->
      path = Path.join(directory, file)

      with :ok <- File.mkdir_p(Path.dirname(path)),
           :ok <- File.write(path, content, [:exclusive]) do
        {:cont, :ok}
      else
        _ -> {:halt, {:error, "Could not write #{file}."}}
      end
    end)
  end

  defp files(name, module) do
    [
      {"mix.exs", format(mix(name, module))},
      {"lib/#{name}.ex", format(source(module))},
      {"test/#{name}_test.exs", format(test(module))},
      {"test/test_helper.exs", "ExUnit.start()\n"},
      {".formatter.exs", ~s([inputs: ["{mix,.formatter}.exs", "{lib,test}/**/*.{ex,exs}"]]\n)},
      {".gitignore", "/_build/\n/deps/\n/doc/\n/tmp/\n/lmx/\n/*.tar\n/.env\n"},
      {"README.md", guide(name)},
      {".github/workflows/ci.yml", ci()}
    ]
  end

  defp format(code), do: [Code.format_string!(code), "\n"]

  defp source(module) do
    """
    defmodule #{module} do
      @moduledoc "Append a short project note to the system prompt."
      @behaviour Lemieux.Extension
      import Kernel, except: [apply: 2]

      @impl true
      def init(opts) do
        config = Keyword.get(opts, :config, %{})
        note = Keyword.get(opts, :note, Map.get(config, "note", "Summarize the checks you ran."))
        if is_binary(note) and String.trim(note) != "", do: {:ok, note}, else: {:error, "Use a non-empty note."}
      end

      @impl true
      def apply(harness, note) do
        Lemieux.Harness.update_system(harness, fn prompt ->
          Enum.join(Enum.reject([prompt, note], &is_nil/1), "\\n\\n")
        end)
      end

      @impl true
      def describe(_note), do: %{"revision" => 1}
    end
    """
  end

  defp test(module) do
    """
    defmodule #{module}Test do
      use ExUnit.Case, async: true
      alias Lemieux.Harness

      test "the host and personal JSON settings both preserve the original prompt" do
        for options <- [[note: "Review"], [config: %{"note" => "Review"}]] do
          assert {:ok, harness} = Harness.assemble(Harness.new(system: "Original"), [{#{module}, options}])
          assert harness.system == "Original\\n\\nReview"
        end

        assert {:error, _} = #{module}.init(config: %{"note" => ""})
      end
    end
    """
  end

  defp mix(name, module) do
    """
    defmodule #{module}.MixProject do
      use Mix.Project

      def project do
        [
          app: :#{name},
          version: "0.1.0",
          elixir: "~> 1.19",
          description: "A prompt note extension for Lemieux",
          package: [
            files: ~w(lib mix.exs README.md lmx),
            licenses: [],
            links: %{"Lemieux" => "https://github.com/houllette/lemieux"}
          ],
          aliases: [bundle: ["compile", &bundle/1]],
          deps: [{:lemieux, "~> 1.4"}]
        ]
      end

        # Lemieux 1.4 supports local bundles. The package-aware builder also
        # records the runtime requirements. Keep the 1.4 path only for projects
        # whose sole runtime dependency is Lemieux.
        defp bundle(_) do
          if match?({:ok, _}, Mix.Tasks.Lmx.Extension.Build.options(["--package"])) do
            Mix.Task.run("lmx.extension.build", ["--package"])
          else
            config = project()
            range = legacy_requirement()
            output = Path.join("lmx", "otp-\#{System.otp_release()}")
            Mix.Task.run("lmx.extension.build", ["--output", output])
            file = Path.join(output, "extension.json")
            manifest = JSON.decode!(File.read!(file))

            package = %{
              "name" => Atom.to_string(config[:app]),
              "version" => config[:version],
              "lemieux" => range,
              "requires" => %{}
            }

            # The Docs chunk also records the absolute source path. Strip only the staged copy.
            ebin = Path.join(output, hd(manifest["ebin"]))

            for file <- File.ls!(ebin), String.ends_with?(file, ".beam") do
              path = Path.join(ebin, file)
              {:ok, _, chunks} = :beam_lib.all_chunks(String.to_charlist(path))
              kept = Enum.reject(chunks, &(elem(&1, 0) in [~c"CInf", ~c"Dbgi", ~c"Docs"]))
              {:ok, bytes} = :beam_lib.build_module(kept)
              File.write!(path, bytes)
            end

            File.write!(file, JSON.encode!(Map.put(manifest, "package", package)))
          end
        end

        # A development tool such as ExDoc should not change the production
        # bundle. The 1.4 fallback cannot describe extra runtime dependencies.
        defp legacy_requirement do
          case Enum.filter(Mix.Dep.cached(), &(&1.top_level and &1.opts[:runtime] != false)) do
            [%{app: :lemieux, requirement: range}] when is_binary(range) -> range
            _ -> Mix.raise("Use a Lemieux builder with --package support for extra runtime dependencies.")
          end
        end
    end
    """
  end

  defp ci do
    """
    name: Test and package
    on: [push, pull_request]
    permissions:
      contents: read
    jobs:
      test:
        runs-on: ubuntu-24.04
        timeout-minutes: 15
        steps:
          - uses: actions/checkout@v7
            with:
              persist-credentials: false
          - uses: erlef/setup-beam@54075bcc5e249e4758d363f27d099f55d843f124
            with:
              otp-version: "#{System.otp_release()}"
              elixir-version: "#{System.version()}"
          - run: mix deps.get --check-locked
          - run: mix format --check-formatted
          - run: mix test --warnings-as-errors
          - run: MIX_ENV=prod mix bundle
          - run: MIX_ENV=prod mix hex.build
    """
  end

  defp guide(name) do
    """
    # #{name}

    This extension appends a note to the system prompt. Edit `lib/#{name}.ex`
    and its test, then run these commands and commit `mix.lock`.

    ```sh
    mix deps.get
    mix test
    MIX_ENV=prod mix bundle
    MIX_ENV=prod mix hex.build
    lmx extension add #{name}@0.1.0 --archive #{name}-0.1.0.tar
    lmx extension doctor
    lmx explain
    ```

    Set `extension_options.#{name}.note` in your personal config. Remove
    the selection with `lmx extension remove #{name}`. For older lmx,
    use `mix lmx.extension.build` and `lmx explain --extension #{name}`.

    Before publishing, choose a license and add it to `licenses` and
    `files` in `mix.exs`. Link your repository, check your package name
    and version, and review `MIX_ENV=prod mix hex.build --unpack`.
    Use the package-aware builder when adding runtime dependencies. Test each OTP
    target with the installed binary and combine the matching `lmx/otp-*`
    directories in one release. Never include credentials in a bundle or
    an extension description. The CI job only builds and tests.

    This project has no `mix docs` task. Check the package without uploading
    it with `MIX_ENV=prod mix hex.publish package --dry-run`. When ready to
    publish, omit `--dry-run`. For HexDocs, add
    `{:ex_doc, "~> 0.40", only: :dev, runtime: false}` to `deps`. Run
    `mix deps.get`, `mix docs` and `mix hex.publish docs` in development.
    Test the public release in a fresh profile with
    `lmx extension add #{name}@0.1.0` followed by `lmx extension doctor`.
    """
  end
end
