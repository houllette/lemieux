# Run after examples/portable_asset.exs. Uses only the owner-written example
# and the compiled application from its fresh Mix consumer. No publication,
# profile changes or model calls.
defmodule PortableArchive do
  @moduledoc false
  alias Lemieux.CLI.Extensions.Archive
  alias Lemieux.CLI.Extensions.Build, as: Bundle
  alias Lemieux.CLI.Extensions.Cache
  alias Lemieux.CLI.Extensions.Registry
  alias Lemieux.Contract
  alias Lemieux.Learning.Extension.{Build, Export, Tree}

  @pin %{"hex" => "portable_procedure", "version" => "0.1.0"}
  @archive "portable_procedure-0.1.0.tar"
  @owner ~w(LICENSE lemieux-extension.json lib/portable_procedure.ex lib/receiver.ex mix.exs)
  @data ~w(priv/learned/asset.json priv/learned/files/SKILL.md priv/learned/files/references/rules.json)
  @compiled ~w(Elixir.PortableProcedure.Receiver.beam Elixir.PortableProcedure.beam portable_procedure.app)

  @spec run(options :: keyword()) :: :ok
  def run(options) do
    root = Path.expand(Keyword.fetch!(options, :review))
    expected = Keyword.fetch!(options, :sha256)
    output = Path.expand(Keyword.fetch!(options, :output))
    package = Path.join(root, "package")
    lib = Path.join(root, "consumer/_build/lib")
    ebin = Path.join(lib, "portable_procedure/ebin")
    review = check_review(root, expected, ebin)
    inventory = check_source(package, review)
    File.mkdir!(output)
    File.chmod!(output, 0o700)

    # Copy only reviewed files. Mix must never see a substituted project
    # definition, extra compiler inputs or a build tree from the export.
    project = Path.join(output, "project")

    for {file, hash} <- inventory["files"] do
      target = Path.join(project, file)
      File.mkdir_p!(Path.dirname(target))
      File.cp!(Path.join(package, file), target)
      ^hash = sha(target)
    end

    prefix = "lmx/otp-#{System.otp_release()}"

    {:ok, %{directory: bundle, manifest: manifest}} =
      Bundle.build(
        app: :portable_procedure,
        lib: lib,
        deps_tree: %{portable_procedure: [:lemieux]},
        module: "PortableProcedure.Receiver",
        host: options[:host],
        package: {@pin["version"], "~> 1.5"},
        output: Path.join(project, prefix)
      )

    distributed = check_bundle(bundle, ebin, inventory)
    tar = build_archive(project, output)
    {:ok, bytes, digest} = Archive.read(tar)
    {:ok, unpacked} = Registry.unpack(bytes)

    archive_files =
      Map.new(unpacked.contents, fn {path, data} ->
        {List.to_string(path), Contract.sha256(data)}
      end)

    compiled = Map.new(distributed, fn {path, hash} -> {Path.join(prefix, path), hash} end)
    ^archive_files = Map.merge(inventory["files"], compiled)
    cache = Path.join(output, "cache")
    {:ok, receipt} = Archive.install(@pin, cache, bytes, digest)
    :ok = Cache.verify(cache, digest, receipt["bundle"])
    ^inventory = check_source(package, review)
    ^review = check_review(root, expected, ebin)

    record = %{
      "schema_version" => 1,
      "kind" => "portable_archive_rehearsal",
      "review_sha256" => expected,
      "source_sha256" => inventory["sha256"],
      "adapted_build_sha256" => review["adapted_build_sha256"],
      "baseline_build_sha256" => review["baseline_build_sha256"],
      "asset_sha256" => review["asset_sha256"],
      "consumer_lock_sha256" => review["installed_consumer"]["mix_lock_sha256"],
      "ebin" => review["installed_consumer"]["ebin"],
      "bundle_files" => distributed,
      "manifest" => manifest,
      "host_sha256" => if(options[:host], do: sha(options[:host])),
      "bundle_sha256" => receipt["bundle"],
      "archive_sha256" => digest,
      "driver_sha256" => sha(__ENV__.file),
      "qualification" => "unassessed",
      "missing_code_gate_evidence" => review["missing_code_gate_evidence"],
      "production_active" => false,
      "independent_confirmation" => false
    }

    :ok =
      Tree.write(
        Path.join(output, "archive.json"),
        Map.put(record, "sha256", Contract.digest(record))
      )

    IO.puts("Checked unassessed local archive #{tar} (SHA-256 #{digest})")
  end

  defp check_review(root, expected, ebin) do
    {:ok,
     %{
       "sha256" => ^expected,
       "qualification" => "unassessed",
       "production_active" => false,
       "installed_consumer" => consumer
     } = review} =
      Tree.read(Path.join(root, "review.json"))

    :ok = Contract.verify_digest(review, "sha256")
    true = sha(Path.join(__DIR__, "portable_asset.exs")) == review["driver_sha256"]
    true = sha(Path.join(__DIR__, "portable_use.exs")) == review["observer_sha256"]
    :ok = Contract.verify_digest(review["applied"]["procedure_use"], "sha256")
    true = review["applied"]["procedure_use"]["asset_sha256"] == review["asset_sha256"]
    true = sha(Path.join(root, "consumer/mix.lock")) == consumer["mix_lock_sha256"]
    true = consumer["rolled_back"] and consumer["records"] == ["alpha", "", "beta"]
    @compiled = Enum.sort(File.ls!(ebin))
    true = consumer["ebin"] == Map.new(@compiled, &{&1, sha(Path.join(ebin, &1))})

    for name <- ~w(baseline adapted) do
      path = Path.join(root, name <> "-build")
      {:ok, build} = Build.open(path, review[name <> "_build_sha256"])
      {:ok, profile} = Build.profile(build)
      true = profile["options"]["asset_sha256"] == review["asset_sha256"]
      true = profile["options"]["enabled"] == (name == "adapted")
      {:ok, frozen} = Tree.read(Path.join(path, "build.json"))
      true = frozen["source_sha256"] == review["package_sha256"]
    end

    review
  end

  defp check_source(package, review) do
    :ok = Export.verify(package)
    {:ok, inventory} = Tree.read(Path.join(package, "lemieux-extension-export.json"))
    true = inventory["sha256"] == review["package_sha256"]
    files = inventory["files"]
    true = Enum.sort(Map.keys(files)) == Enum.sort(@owner ++ @data)
    template = Path.join(__DIR__, "extensions/portable_procedure")
    for path <- @owner, do: true = files[path] == sha(Path.join(template, path))

    for path <- ~w(SKILL.md references/rules.json) do
      true = files["priv/learned/files/" <> path] == sha(Path.join([template, "procedure", path]))
    end

    inventory
  end

  defp check_bundle(bundle, ebin, inventory) do
    app = "lib/portable_procedure/"
    # The standard builder removes paths and debug information. Compare
    # every remaining chunk with the BEAM from the exercised consumer.
    for file <- @compiled do
      original = Path.join(ebin, file)
      target = Path.join(bundle, app <> "ebin/" <> file)

      if String.ends_with?(file, ".beam") do
        {:ok, module, chunks} = :beam_lib.all_chunks(File.read!(original))
        kept = Enum.reject(chunks, &(elem(&1, 0) in [~c"CInf", ~c"Dbgi", ~c"Docs"]))
        {:ok, ^module, ^kept} = :beam_lib.all_chunks(File.read!(target))
      else
        true = sha(original) == sha(target)
      end
    end

    for path <- @data, do: true = sha(Path.join(bundle, app <> path)) == inventory["files"][path]
    {:ok, files} = Tree.files(bundle)
    hashes = for {path, %{"sha256" => digest}} <- files, into: %{}, do: {path, digest}

    expected = [
      "extension.json" | Enum.map(@data ++ Enum.map(@compiled, &("ebin/" <> &1)), &(app <> &1))
    ]

    true = Enum.sort(Map.keys(hashes)) == Enum.sort(expected)
    hashes
  end

  defp build_archive(project, output) do
    env = [
      {"MIX_ENV", "prod"},
      {"MIX_BUILD_PATH", nil},
      {"MIX_DEPS_PATH", nil},
      {"LEMIEUX_EXTENSION_BASE", nil},
      {"HEX_OFFLINE", "1"}
    ]

    {log, status} =
      System.cmd("mix", ["hex.build"], cd: project, env: env, stderr_to_stdout: true)

    File.write!(Path.join(output, "build.log"), log)
    if status != 0, do: raise("mix hex.build failed. See build.log in the output directory.")
    archive = Path.join(output, @archive)
    File.rename!(Path.join(project, @archive), archive)
    archive
  end

  defp sha(path), do: Contract.sha256(File.read!(path))
end

switches = [review: :string, sha256: :string, output: :string, host: :string]
{options, [], []} = OptionParser.parse(System.argv(), strict: switches)
PortableArchive.run(options)
