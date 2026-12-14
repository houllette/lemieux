defmodule Lemieux.CLI.Extensions.InstallerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  alias Lemieux.CLI
  alias Lemieux.CLI.{Config, Extensions, Options, Runtime}
  alias Lemieux.CLI.Extensions.{Cache, Installer, Manager, Registry}
  alias Lemieux.CLI.Runtime.Assembly
  alias Lemieux.Contract
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.ExtensionRegistry

  @moduletag :tmp_dir
  @name "lemieux_test_count"
  @pin %{"hex" => @name, "version" => "1.0.0"}

  setup %{tmp_dir: dir} do
    config = Path.join(dir, "config.json")
    File.write!(config, JSON.encode!(%{"version" => 1, "unknown_future" => "kept"}))
    root = Path.join(dir, "extensions")
    module = Module.concat(__MODULE__, "Count#{System.unique_integer([:positive])}")

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)

      for path <- :code.get_path(),
          String.starts_with?(to_string(path), dir),
          do: :code.del_path(path)
    end)

    %{config: config, root: root, module: module}
  end

  defp archive(module, opts \\ []) do
    name = Keyword.get(opts, :name, @name)
    version = Keyword.get(opts, :version, "1.0.0")

    body =
      if opts[:policy],
        do:
          "Lemieux.Harness.update_tools(harness, fn tools -> Enum.reject(tools, &(Lemieux.Tool.name(&1) == \"bash\")) end)",
        else: "harness"

    source = """
    defmodule #{inspect(module)} do
      import Kernel, except: [apply: 2]
      def apply(harness, _), do: #{body}
      def revision, do: #{inspect(version)}
    end
    """

    [{^module, beam}] = Code.compile_string(source)
    :code.purge(module)
    :code.delete(module)
    project = %{"name" => name, "version" => version}

    manifest = %{
      "schema_version" => 1,
      "name" => name,
      "module" => inspect(module),
      "extension_api" => 1,
      "versions" => Extensions.versions(),
      "ebin" => ["lib/#{name}/ebin" | Keyword.get(opts, :ebin, [])],
      "package" => Map.merge(project, %{"requires" => %{}, "lemieux" => "~> 1.4"})
    }

    app =
      ~s({application,#{name},[{vsn,"#{version}"},{applications,[kernel,stdlib,elixir,lemieux]}]}.)

    files = [
      {"extension.json", JSON.encode!(manifest)},
      {"lib/#{name}/ebin/#{module}.beam", beam},
      {"lib/#{name}/ebin/#{name}.app", Keyword.get(opts, :app, app)},
      {"lib/#{name}/priv/note.txt", "original"} | Keyword.get(opts, :extra, [])
    ]

    prefix = "lmx/otp-#{System.otp_release()}/"
    entries = for {path, data} <- files, do: {String.to_charlist(prefix <> path), data}
    {:ok, tar} = :hex_tarball.create(project, [{~c"mix.exs", "raise :never_executed"} | entries])
    tar.tarball
  end

  defp command(ctx, args, opts \\ []) do
    CLI.run(["extension" | args] ++ ["--config", ctx.config], [extensions_dir: ctx.root] ++ opts)
  end

  defp install(ctx, tar) do
    archive = Path.join(Path.dirname(ctx.config), "local.tar")
    File.write!(archive, tar)

    capture_io(fn ->
      assert :ok = command(ctx, ["add", @name <> "@1.0.0", "--yes", "--archive", archive])
    end)
  end

  defp load(ctx) do
    {:ok, options} = Options.parse(["--config", ctx.config])

    Extensions.load_all(options.extensions,
      root: ctx.root,
      config_path: ctx.config,
      options: Config.get(options.config, "extension_options", %{})
    )
  end

  test "an archive installs without executing code, loads offline and preserves options", ctx do
    tar = archive(ctx.module)
    assert install(ctx, tar) =~ @name
    refute :code.is_loaded(ctx.module)
    assert capture_io(fn -> assert :ok = command(ctx, ["list"]) end) =~ "1.0.0"

    assert capture_io(fn -> assert :ok = command(ctx, ["info", @name]) end) =~
             Contract.sha256(tar)

    assert capture_io(fn -> assert :ok = command(ctx, ["doctor"]) end) =~ @name
    refute :code.is_loaded(ctx.module)
    lock = Installer.lock_path(ctx.config)
    assert File.read!(lock) =~ Contract.sha256(tar)
    assert File.read!(ctx.config) =~ "unknown_future"

    Config.update(
      ctx.config,
      &Map.put(&1, "extension_options", %{@name => %{"private" => "hidden"}})
    )

    assert {:ok, [%{provenance: provenance, spec: {module, [config: settings]}}]} = load(ctx)
    assert module == ctx.module
    assert module.revision() == "1.0.0"
    assert settings["private"] == "hidden"
    assert provenance["package"]["sha256"] == Contract.sha256(tar)
    refute inspect(provenance) =~ "hidden"
    capture_io(fn -> assert :ok = command(ctx, ["remove", @name]) end)
    assert {:ok, []} = load(ctx)
    assert File.read!(ctx.config) =~ "hidden"
  end

  test "a bad checksum, native file or wrong identity cannot activate a selection", ctx do
    File.write!(ctx.config, JSON.encode!(%{"extensions" => [@pin]}))

    for {tar, checksum} <- [
          {archive(ctx.module), String.duplicate("f", 64)},
          {archive(ctx.module, extra: [{"lib/#{@name}/priv/nif.so", "native"}]), nil},
          {archive(ctx.module, name: "another"), nil},
          {"bad", nil}
        ] do
      source = fn @pin -> {:ok, tar, checksum || Contract.sha256(tar)} end
      assert {:error, _} = Installer.sync(ctx.config, [@pin], ctx.root, package_source: source)
      refute File.exists?(Installer.lock_path(ctx.config))
      refute :code.is_loaded(ctx.module)
    end
  end

  test "missing pins fail closed and a locked install can be restored on a fresh machine", ctx do
    tar = archive(ctx.module)
    File.write!(ctx.config, JSON.encode!(%{"extensions" => [@pin]}))
    assert {:error, missing} = load(ctx)
    assert missing =~ "extension sync"
    source = fn _ -> {:ok, tar, Contract.sha256(tar)} end

    assert {:error, _} =
             Installer.sync(ctx.config, [@pin], ctx.root, locked: true, package_source: source)

    assert :ok = Installer.sync(ctx.config, [@pin], ctx.root, package_source: source)
    lock = File.read!(Installer.lock_path(ctx.config))
    fresh = ctx.root <> "2"
    changed = archive(ctx.module, extra: [{"lib/#{@name}/priv/added.txt", "other"}])

    assert {:error, _} =
             Installer.sync(ctx.config, [@pin], fresh,
               locked: true,
               package_source: fn _ -> {:ok, changed, Contract.sha256(changed)} end
             )

    assert :ok = Installer.sync(ctx.config, [@pin], fresh, locked: true, package_source: source)
    assert File.read!(Installer.lock_path(ctx.config)) == lock
    assert {:ok, [_]} = load(%{ctx | root: fresh})
  end

  test "offline verification covers priv files and refuses symlinks", ctx do
    install(ctx, archive(ctx.module))
    [file] = Path.wildcard(Path.join(ctx.root, "**/priv/note.txt"), match_dot: true)
    File.write!(file, "changed")
    assert {:error, message} = load(ctx)
    assert message =~ "integrity"
    refute :code.is_loaded(ctx.module)
    File.rm!(file)
    File.ln_s!(ctx.config, file)
    assert {:error, _} = load(ctx)
    refute :code.is_loaded(ctx.module)
  end

  test "a first launch asks before fetching and a warm or disabled launch does neither", ctx do
    tar = archive(ctx.module)
    File.write!(ctx.config, JSON.encode!(%{"extensions" => [@pin]}))
    {:ok, options} = Options.parse(["--config", ctx.config])
    owner = self()

    source = fn @pin ->
      send(owner, :fetched)
      {:ok, tar, Contract.sha256(tar)}
    end

    opts = [extensions_dir: ctx.root, interactive?: true, package_source: source]

    decline = fn question ->
      send(owner, {:prompt, question})
      "\n"
    end

    out =
      capture_io(fn ->
        assert {:error, msg} = Manager.startup(options, [read: decline] ++ opts)
        assert msg =~ "--no-user-extensions"
      end)

    assert out =~ "trusted code"
    assert out =~ "#{@name}@1.0.0"
    assert_receive {:prompt, question}
    assert question =~ "[y/N]"
    refute_received :fetched
    refute File.exists?(ctx.root)
    assert {:error, msg} = Manager.startup(options, [interactive?: false] ++ opts)
    assert msg =~ "sync --yes"
    assert :ok = Manager.startup(%{options | extensions: []}, [read: decline] ++ opts)
    refute_received {:prompt, _}
    refute_received :fetched

    capture_io(fn ->
      assert :ok = Manager.startup(options, [read: fn _ -> "yes\n" end] ++ opts)
    end)

    assert_receive :fetched
    assert :ok = Manager.startup(options, [read: decline] ++ opts)
    refute_received {:prompt, _}
    refute_received :fetched
    refute :code.is_loaded(ctx.module)
  end

  test "a broken update or concurrent edit preserves the active config and lock", ctx do
    install(ctx, archive(ctx.module))
    lock = Installer.lock_path(ctx.config)
    original = File.read!(lock)
    config = File.read!(ctx.config)
    new = archive(ctx.module, version: "2.0.0")
    wrong = archive(ctx.module, version: "1.5.0")
    command = ["update", "#{@name}@2.0.0", "--yes"]

    capture_io(:stderr, fn ->
      assert {:error, 1} =
               command(ctx, command,
                 package_source: fn _ -> {:ok, wrong, Contract.sha256(wrong)} end
               )
    end)

    assert File.read!(lock) == original
    assert File.read!(ctx.config) == config

    source = fn _ ->
      Config.update(ctx.config, &Map.put(&1, "extensions", []))
      {:ok, new, Contract.sha256(new)}
    end

    assert capture_io(:stderr, fn ->
             assert {:error, 1} = command(ctx, command, package_source: source)
           end) =~ "changed"

    assert File.read!(lock) == original
    assert JSON.decode!(File.read!(ctx.config))["extensions"] == []

    File.write!(ctx.config, config)

    capture_io(fn ->
      assert :ok =
               command(ctx, command, package_source: fn _ -> {:ok, new, Contract.sha256(new)} end)
    end)

    assert File.read!(lock) =~ Contract.sha256(new)
    refute File.read!(lock) =~ Contract.sha256(wrong)
    assert {:ok, [%{spec: {module, _}}]} = load(ctx)
    assert module.revision() == "2.0.0"
  end

  test "a collision across packages stops the whole set before loading either", ctx do
    second = %{"hex" => "another_count", "version" => "2.0.0"}
    first = archive(ctx.module)
    second_tar = archive(ctx.module, name: second["hex"], version: second["version"])

    fetch = fn pin ->
      bytes = if pin == @pin, do: first, else: second_tar
      {:ok, bytes, Contract.sha256(bytes)}
    end

    assert {:error, reason} =
             Installer.sync(ctx.config, [@pin, second], ctx.root, package_source: fetch)

    assert reason =~ "conflict"
    refute File.exists?(Installer.lock_path(ctx.config))
    refute :code.is_loaded(ctx.module)
  end

  test "private applications cannot shadow the host even with different modules", ctx do
    tar =
      archive(ctx.module,
        ebin: ["lib/elixir/ebin"],
        extra: [{"lib/elixir/ebin/elixir.app", "fake"}]
      )

    fetch = fn _ -> {:ok, tar, Contract.sha256(tar)} end
    assert {:error, reason} = Installer.sync(ctx.config, [@pin], ctx.root, package_source: fetch)
    assert reason =~ "elixir"
    refute File.exists?(Installer.lock_path(ctx.config))
  end

  test "archive receipts never fall back to a registry on another machine", ctx do
    tar = archive(ctx.module)
    install(ctx, tar)
    source = fn _ -> flunk("the local archive was not approved for a Hex lookup") end
    fresh = ctx.root <> "-new"

    assert {:error, reason} =
             Installer.sync(ctx.config, [@pin], fresh, locked: true, package_source: source)

    assert reason =~ "--archive"
    file = Path.join(Path.dirname(ctx.config), "local.tar")
    assert :ok = Installer.sync(ctx.config, [@pin], fresh, locked: true, archive: file)
    assert {:ok, [_]} = load(%{ctx | root: fresh})
  end

  test "changing an archive pin in config does not silently disclose its name to Hex", ctx do
    install(ctx, archive(ctx.module))
    pin = %{@pin | "version" => "2.0.0"}
    never = fn _ -> flunk("archive name reached the public registry") end
    assert {:error, msg} = Installer.sync(ctx.config, [pin], ctx.root, package_source: never)
    assert msg =~ "--archive"

    assert capture_io(:stderr, fn ->
             assert {:error, 1} = command(ctx, ["update", @name])
           end) =~ "--archive"

    assert {:ok, [%{"version" => "1.0.0"}]} = Installer.receipts(ctx.config)
  end

  test "--archive stays offline even when another pin is missing", ctx do
    other = %{"hex" => "another", "version" => "1.0.0"}
    tar = archive(ctx.module)
    local = Path.join(Path.dirname(ctx.config), "bundle.tar")
    File.write!(local, tar)
    source = fn _ -> flunk("offline installation must not fall back to Hex") end

    assert {:error, message} =
             Installer.sync(ctx.config, [other, @pin], ctx.root,
               archive: local,
               target: @name,
               package_source: source
             )

    assert message =~ "another"
    refute File.exists?(Installer.lock_path(ctx.config))
  end

  test "a broken application spec cannot be installed as a different release", ctx do
    for spec <- [
          "app",
          ~s({application,other,[{vsn,"1.0.0"}]}.),
          ~s({application,#{@name},[{vsn,"2.0.0"}]}.),
          ~s({application,#{@name},[{vsn,"1.0.0"},{applications,[missing_app]}]}.)
        ] do
      tar = archive(ctx.module, app: spec)
      fetch = fn _ -> {:ok, tar, Contract.sha256(tar)} end
      assert {:error, why} = Installer.sync(ctx.config, [@pin], ctx.root, package_source: fetch)
      assert why =~ @name
    end

    refute File.exists?(Installer.lock_path(ctx.config))
    refute :code.is_loaded(ctx.module)
  end

  test "receipt must match the selected bundle's shared dependencies", ctx do
    install(ctx, archive(ctx.module))
    lock = Installer.lock_path(ctx.config)
    record = JSON.decode!(File.read!(lock))["packages"] |> hd()

    for malformed <- [%{"other" => 42}, %{"missing" => "0.1.0"}] do
      updated = %{record | "requires" => malformed}
      File.write!(lock, JSON.encode!(%{"schema_version" => 1, "packages" => [updated]}))
      assert {:error, _} = load(ctx)
      refute :code.is_loaded(ctx.module)
    end
  end

  test "ask for the missing local archive before proposing any public download", ctx do
    install(ctx, archive(ctx.module))
    fresh = ctx.root <> "-fresh"
    public = %{"hex" => "lemieux_public", "version" => "1.0.0"}
    :ok = Config.update(ctx.config, &Map.put(&1, "extensions", [public, @pin]))
    {:ok, options} = Options.parse(["--config", ctx.config])
    never = fn _ -> flunk("missing archive must stop the plan before a prompt or fetch") end

    opts = [extensions_dir: fresh, read: never, interactive?: true, package_source: never]
    assert {:error, why} = Manager.startup(options, opts)
    assert why =~ @name
    assert why =~ "sync --archive"
    assert why =~ "--no-user-extensions"

    assert capture_io(:stderr, fn ->
             assert {:error, 1} =
                      command(%{ctx | root: fresh}, ["sync", "--yes"], package_source: never)
           end) =~ "--archive"

    refute File.exists?(fresh)
  end

  test "a second process changing the lock during consent requires a new review", ctx do
    install(ctx, archive(ctx.module))
    path = Installer.lock_path(ctx.config)
    {:ok, [current]} = Installer.receipts(ctx.config)

    other =
      JSON.encode!(%{"schema_version" => 1, "packages" => [%{current | "source" => "hexpm"}]})

    read = fn _ ->
      File.write!(path, other)
      "y"
    end

    {result, _} =
      with_io(fn ->
        Manager.run(["update", "#{@name}@2.0.0"], [config: ctx.config],
          extensions_dir: ctx.root,
          read: read,
          interactive?: true,
          package_source: fn _ -> flunk("changing lock must abort before fetching") end
        )
      end)

    assert {:error, message} = result
    assert message =~ "lock changed"
    assert File.read!(path) == other
    assert JSON.decode!(File.read!(ctx.config))["extensions"] == [@pin]
  end

  test "a directory restores multiple archives in order without changing the lock", ctx do
    other = %{"hex" => "another_count", "version" => "1.0.0"}
    archives = Path.dirname(ctx.config)
    another_module = Module.concat(ctx.module, "Other")
    File.write!(Path.join(archives, "#{@name}-1.0.0.tar"), archive(ctx.module))

    File.write!(
      Path.join(archives, "another_count-1.0.0.tar"),
      archive(another_module, name: "another_count")
    )

    :ok = Config.update(ctx.config, &Map.put(&1, "extensions", [other, @pin]))
    args = ["sync", "--archive", archives, "--yes"]

    assert capture_io(fn -> assert :ok = command(ctx, args) end) =~
             "another_count@1.0.0, #{@name}@1.0.0"

    before = File.read!(Installer.lock_path(ctx.config))
    fresh = %{ctx | root: ctx.root <> "-empty"}
    assert capture_io(fn -> assert :ok = command(fresh, args ++ ["--locked"]) end) =~ "Ready"
    assert File.read!(Installer.lock_path(ctx.config)) == before
    assert capture_io(fn -> assert :ok = command(fresh, ["doctor"]) end) =~ "checks passed"
    refute :code.is_loaded(ctx.module)
    refute :code.is_loaded(another_module)
  end

  test "catalog offers the published personal packages and distinguishes bundled compaction" do
    catalog = capture_io(fn -> assert :ok = CLI.run(["extension", "catalog"]) end)
    assert catalog =~ "System One"
    refute catalog =~ "extension add lemieux_systemone_compaction"
    assert catalog =~ "lmx extension add lemieux_word_count@0.1.0"
    assert catalog =~ "lmx extension add lemieux_arcana_client@0.1.0"
    assert catalog =~ "personal MCP server"
  end

  test "inspection distinguishes installed, pending and tampered pins without activation", ctx do
    inventory =
      capture_io(fn -> assert :ok = CLI.run(["extension", "inventory"]) end) |> JSON.decode!()

    assert inventory["applications"]["lemieux"] == Lemieux.version()
    assert "knowledge" in inventory["capabilities"]
    assert capture_io(fn -> assert :ok = command(ctx, ["list"]) end) =~ "extension catalog"

    assert capture_io(:stderr, fn -> assert {:error, 1} = command(ctx, ["info", @name]) end) =~
             "No such"

    :ok = Config.update(ctx.config, &Map.put(&1, "extensions", [@pin]))
    assert capture_io(fn -> assert :ok = command(ctx, ["list"]) end) =~ "extension sync"
    tar = archive(ctx.module)
    source = fn @pin -> {:ok, tar, Contract.sha256(tar)} end
    capture_io(fn -> assert :ok = command(ctx, ["sync", "--yes"], package_source: source) end)

    assert capture_io(fn -> assert :ok = command(ctx, ["info", @name]) end) =~
             Contract.sha256(tar)

    path = Path.join(Cache.directory(ctx.root, Contract.sha256(tar)), "extension.json")
    File.write!(path, "changed")
    assert capture_io(fn -> assert :ok = command(ctx, ["list"]) end) =~ "integrity"
    refute :code.is_loaded(ctx.module)
  end

  test "a concurrent edit during the first download leaves no lock behind", ctx do
    bytes = archive(ctx.module)

    source = fn _ ->
      :ok = Config.update(ctx.config, &Map.put(&1, "extensions", ["new_script"]))
      {:ok, bytes, Contract.sha256(bytes)}
    end

    assert capture_io(:stderr, fn ->
             assert {:error, 1} =
                      command(ctx, ["add", "#{@name}@1.0.0", "--yes"], package_source: source)
           end) =~ "Config changed"

    refute File.exists?(Installer.lock_path(ctx.config))
    assert JSON.decode!(File.read!(ctx.config))["extensions"] == ["new_script"]
  end

  test "an interactive update reviews the exact newest stable release before download", ctx do
    initial = archive(ctx.module, version: "0.9.0")
    source = fn _ -> {:ok, initial, Contract.sha256(initial)} end

    capture_io(fn ->
      assert :ok = command(ctx, ["add", "#{@name}@0.9.0", "--yes"], package_source: source)
    end)

    repo = ExtensionRegistry.repository(ExtensionRegistry.new(), @name, archive(ctx.module))
    latest = fn name, root -> Registry.latest(name, root, repo) end
    fetch = fn pin -> Registry.fetch(pin, ctx.root, repo) end
    opts = [extensions_dir: ctx.root, interactive?: true, package_latest: latest]
    update = fn extra -> Manager.run(["update", @name], [config: ctx.config], extra ++ opts) end

    assert {:error, why} = update.(yes: true)
    assert why =~ "NAME@VERSION"
    before = File.read!(Installer.lock_path(ctx.config))
    decline = [read: fn _ -> :eof end, package_source: fn _ -> flunk("approval required") end]
    {result, prompt} = with_io(fn -> update.(decline) end)
    assert {:error, _} = result
    assert prompt =~ "#{@name}@0.9.0"
    assert prompt =~ "#{@name}@1.0.0"
    refute prompt =~ "1.1.0"
    refute prompt =~ "2.0.0-rc.1"
    assert File.read!(Installer.lock_path(ctx.config)) == before

    approve = [read: fn _ -> "y" end, package_source: fetch]
    assert capture_io(fn -> assert :ok = update.(approve) end) =~ "#{@name}@1.0.0"
    assert {:ok, [%{"version" => "1.0.0", "source" => "hexpm"}]} = Installer.receipts(ctx.config)
    assert {:error, no_change} = update.(approve)
    assert no_change =~ "No newer stable release"
  end

  test "removal respects a sync in progress", ctx do
    install(ctx, archive(ctx.module))
    lock = Installer.lock_path(ctx.config)
    File.mkdir!(lock <> ".sync")

    assert capture_io(:stderr, fn ->
             assert {:error, 1} = command(ctx, ["remove", @name])
           end) =~ "sync"

    assert File.read!(ctx.config) =~ @name
    assert File.read!(lock) =~ @name
  end

  test "unsafe paths, case aliases, executables and cache links stay out", ctx do
    hash = Contract.sha256("a")

    for path <- [
          "../escape",
          "/escape",
          "foo\\bar",
          "C:evil",
          "a//b",
          "a/aux.txt",
          "a.",
          "a.exe",
          "a.so.42",
          "a.DLL"
        ] do
      assert {:error, _} = Cache.store(ctx.root, hash, [{path, "bad"}])
    end

    assert {:error, _} = Cache.store(ctx.root, hash, [{"A", ""}, {"a", ""}])
    refute File.exists?(ctx.root)
    File.mkdir_p!(ctx.root)
    other = ctx.root <> "-other"
    File.mkdir!(other)
    File.ln_s!(other, Cache.home(ctx.root))
    assert {:error, _} = Cache.store(ctx.root, hash, [{"safe", "data"}])
    assert File.ls!(other) == []
  end

  test "signed release metadata must have an outer hash and no known reason to withhold it" do
    hash = :crypto.strong_rand_bytes(32)
    release = %{version: "1.0.0", outer_checksum: hash}
    assert {:ok, ^hash} = Registry.checksum([release], "1.0.0")

    for other <- [
          Map.delete(release, :outer_checksum),
          %{release | version: "1.1.0"},
          Map.put(release, :retired, %{reason: :security}),
          Map.put(release, :advisory_indexes, [0])
        ] do
      assert {:error, _} = Registry.checksum([other], "1.0.0")
    end
  end

  test "explain reports an exact package receipt, leaving the config and cache path private",
       ctx do
    tar = archive(ctx.module)
    install(ctx, tar)

    Config.update(
      ctx.config,
      &Map.put(&1, "extension_options", %{@name => %{"private" => "secret-note"}})
    )

    report =
      capture_io(fn ->
        assert :ok =
                 CLI.run(["explain", "--config", ctx.config, "--model", "test:scripted"],
                   provider: Scripted.new([]),
                   cwd: Path.dirname(ctx.config),
                   extensions_dir: ctx.root
                 )
      end)

    assert [%{"sha256" => hash, "hex" => @name, "version" => "1.0.0", "source" => "archive"}] =
             JSON.decode!(report)["packages"]

    assert hash == Contract.sha256(tar)
    refute report =~ "secret-note"
    # The diagnostics intentionally name the sandbox's hidden directories,
    # including the cache root and lock. The package's internal build path
    # and personal options must never become part of the portable identity.
    [receipt] = JSON.decode!(report)["packages"]
    assert Enum.sort(Map.keys(receipt)) == ~w(bundle hex sha256 source version)
    refute report =~ Cache.directory(ctx.root, hash)
  end

  test "a package that changed existing tools must match on resume, even under the same module",
       ctx do
    tar = archive(ctx.module, policy: true)
    install(ctx, tar)
    assert {:ok, options} = Options.parse(["--config", ctx.config])

    assert {:ok, prepared} =
             Runtime.prepare(options,
               provider: Scripted.new([]),
               extensions_dir: ctx.root,
               cwd: Path.dirname(ctx.config)
             )

    assert {:ok, [one]} = load(ctx)
    [provenance] = prepared.harness.harness_context["extensions"]["loaded"]
    refute Map.has_key?(provenance, "directory")
    assembly = prepared.harness.harness_context["assembly"]
    assert inspect(ctx.module) in assembly["required"]
    assert assembly["packages"][inspect(ctx.module)]["sha256"] == Contract.sha256(tar)
    assert {:ok, _} = Assembly.seed(%{"harness_assembly" => assembly}, [one.spec], [one])
    changed = put_in(one, [:provenance, "package", "bundle"], String.duplicate("a", 64))

    assert {:error, message} =
             Assembly.seed(%{"harness_assembly" => assembly}, [one.spec], [changed])

    assert message =~ "restore"
    assert {:error, _} = Assembly.seed(%{"harness_assembly" => assembly}, [one.spec], [])
    legacy = Map.delete(assembly, "packages")
    assert {:ok, _} = Assembly.seed(%{"harness_assembly" => legacy}, [one.spec])
  end

  test "a signed registry install survives offline startup and rejects rollback, wrong origin and corruption",
       ctx do
    tar = archive(ctx.module)
    keys = ExtensionRegistry.new()
    repo = ExtensionRegistry.repository(keys, @name, tar)
    assert {:ok, "1.0.0"} = Registry.latest(@name, ctx.root, repo)
    source = fn pin -> Registry.fetch(pin, ctx.root, repo) end

    capture_io(fn ->
      assert :ok = command(ctx, ["add", "#{@name}@1.0.0", "--yes"], package_source: source)
    end)

    assert {:ok, [%{"source" => "hexpm"}]} = Installer.receipts(ctx.config)
    refute :code.is_loaded(ctx.module)

    for bad <- [
          [sequence: 3],
          [name: "wrong"],
          [repository: "wrong"],
          [wrong_signer: true],
          [expires: System.system_time(:second) - 100]
        ] do
      other = ExtensionRegistry.repository(keys, @name, tar, bad)
      assert {:error, _} = Registry.fetch(@pin, ctx.root, other)
    end

    tampered = ExtensionRegistry.repository(keys, @name, tar, bytes: tar <> "extra")
    fresh = ctx.root <> "-fresh"

    assert {:error, message} =
             Installer.sync(ctx.config, [@pin], fresh,
               locked: true,
               package_source: &Registry.fetch(&1, fresh, tampered)
             )

    assert message =~ "checksum"
    assert {:ok, [one]} = load(ctx)
    assert one.provenance["package"]["source"] == "hexpm"
  end
end
