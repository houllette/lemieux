defmodule Lemieux.CLI.BrowserTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO

  alias Lemieux.CLI
  alias Lemieux.CLI.Browser.Install
  alias Lemieux.CLI.Browser.Settings
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.Extensions.Browser.Local
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL
  alias Lemieux.Tool
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @origin "http://127.0.0.1:4100"
  @flags ["--browser-origin", @origin]

  defp config(dir, values) do
    path = Path.join(dir, "settings.json")
    File.write!(path, JSON.encode!(values))
    ["--config", path]
  end

  test "public Blood is ready for a standard session without flags or a download at startup", c do
    host = [provider: Scripted.new([]), cwd: c.tmp_dir, state_dir: c.tmp_dir]
    assert {:ok, plain} = Options.parse(~w(--config none --no-delegate))
    assert {:ok, prepared} = Runtime.prepare(plain, host)
    assert {:ok, action} = Tool.fetch(prepared.harness.tools, "browser_act")
    assert action.config.origins == :public
    assert action.config.input and action.config.render
    assert action.config.engine == :blood
    assert prepared.harness.max_requests == nil

    if Install.target() do
      assert is_function(action.config.provision, 0)
      assert {:ok, asset} = Install.asset(c.tmp_dir)
      assert action.config.executable == asset.executable
      assert action.config.sha256 == asset.sha256
      refute File.exists?(Path.join(c.tmp_dir, "browsers"))
    end

    assert {:ok, tools} = Runtime.standard_tools(plain, host)
    assert {:ok, _} = Tool.fetch(tools, "browser_open")

    for args <- [
          ~w(--no-browser-input --no-browser-render --no-browser-install),
          ~w(--browser chromium --no-browser-input --no-browser-render)
        ] do
      assert {:ok, parsed} = Options.parse(~w(--config none) ++ args)
      assert {:ok, limited} = Runtime.prepare(parsed, host)
      assert {:ok, open} = Tool.fetch(limited.harness.tools, "browser_open")
      assert open.config.origins == :public
      refute open.config.render
      refute open.config.provision
      assert :error = Tool.fetch(limited.harness.tools, "browser_act")
    end
  end

  test "disabled or reduced catalogs never acquire a default browser", c do
    host = [provider: Scripted.new([]), cwd: c.tmp_dir]
    assert {:ok, plain} = Options.parse(~w(--config none))
    assert {:ok, tools} = Runtime.standard_tools(plain, Keyword.put(host, :tools, []))
    assert :error = Tool.fetch(tools, "browser_open")

    for flags <- [
          ~w(--config none --browser none),
          config(c.tmp_dir, %{"disabled_extensions" => ["browser"]})
        ] do
      assert {:ok, options} = Options.parse(flags)
      assert {:ok, tools} = Runtime.standard_tools(options, host)
      assert :error = Tool.fetch(tools, "browser_open")
    end
  end

  test "explicit grants compose with coding tools and status", %{
    tmp_dir: dir
  } do
    host = [provider: Scripted.new([]), cwd: dir]
    flags = ~w(--config none) ++ @flags ++ ~w(--browser-input --browser-executable /missing/blood)
    assert {:ok, parsed} = Options.parse(flags, command: :run)
    assert {:ok, tools} = Runtime.standard_tools(parsed, host)
    assert {:ok, action} = Tool.fetch(tools, "browser_act")
    assert action.config.engine == :blood
    assert action.config.origins == [@origin]
    assert {:ok, _} = Tool.fetch(tools, "bash")
    output = capture_io(fn -> assert :ok = CLI.run(["status" | flags], host) end)
    assert output =~ "browser: unavailable"
    assert output =~ "blood executable missing"
    assert {:ok, selected} = Options.parse(flags ++ ["--browser", "chromium"])
    assert Settings.options(selected)[:engine] == :chromium
  end

  test "a disabled session stays disabled when resumed with restrictive flags", c do
    host = [
      provider: Scripted.new([]),
      supervisor: SessionFixtures.new_runtime(),
      store: JSONL.new(c.tmp_dir),
      cwd: c.tmp_dir
    ]

    flags = ~w(--config none --no-delegate)
    assert {:ok, disabled} = Options.parse(flags ++ ~w(--browser none))
    assert {:ok, session} = Runtime.start_session(disabled, host)
    id = SessionFixtures.stop_and_return_id(session)
    resume = flags ++ ["--resume", id]

    for extra <- [[], ~w(--no-browser-install), ~w(--no-browser-input)] do
      assert {:ok, options} = Options.parse(resume ++ extra)
      assert {:ok, prepared} = Runtime.prepare(options, host)
      assert :error = Tool.fetch(prepared.harness.tools, "browser_open")
    end

    assert {:ok, enabled} = Options.parse(resume ++ ~w(--browser blood))
    assert {:ok, again} = Runtime.prepare(enabled, host)
    assert {:ok, _} = Tool.fetch(again.harness.tools, "browser_open")
  end

  test "a public status query and a denied public check never install Blood", c do
    flags = config(c.tmp_dir, %{"permissions" => %{"deny" => ["browser_open"]}})
    assert {:ok, options} = Options.parse(flags)
    state = options.host.state_dir

    if Install.target() && state == c.tmp_dir do
      report =
        capture_io(fn -> assert :ok = CLI.run(["browser", "status", "--json"] ++ flags) end)

      assert %{
               "enabled" => true,
               "auto_install" => true,
               "integrity" => "missing",
               "origins" => "public"
             } = JSON.decode!(report)

      host = [provider: Scripted.new([]), cwd: c.tmp_dir]
      output = capture_io(fn -> assert :ok = CLI.run(["status" | flags], host) end)
      assert output =~ "installs on first use"
      assert output =~ "public web"

      path = Path.join(c.tmp_dir, "plan.json")

      File.write!(
        path,
        JSON.encode!(%{
          "schema_version" => 1,
          "url" => "https://example.org/",
          "steps" => [%{"action" => "verify", "text" => "Home"}]
        })
      )

      result =
        capture_io(fn ->
          assert {:error, 1} =
                   CLI.run(["browser", "verify", path] ++ flags,
                     supervisor: SessionFixtures.new_runtime()
                   )
        end)

      assert JSON.decode!(result)["status"] == "denied"
      refute File.exists?(Path.join(c.tmp_dir, "browsers"))
    end
  end

  test "disabling the browser preserves the selected engine in offline status", c do
    flags = config(c.tmp_dir, %{"browser" => %{"engine" => "chromium"}})

    status =
      capture_io(fn ->
        assert :ok = CLI.run(~w(browser status --json --browser none) ++ flags)
      end)

    assert %{
             "enabled" => false,
             "engine" => "chromium",
             "input" => false,
             "render" => false,
             "auto_install" => false
           } = JSON.decode!(status)
  end

  test "a CLI without managed storage never takes an unpinned Blood from PATH", c do
    assert {:ok, plain} = Options.parse(~w(--config none))
    host = [provider: Scripted.new([]), cwd: c.tmp_dir, state_dir: nil]
    assert {:ok, tools} = Runtime.standard_tools(plain, host)
    assert {:ok, open} = Tool.fetch(tools, "browser_open")
    assert open.config.executable == :unavailable
    refute open.config.provision

    assert {:error, :missing_executable} =
             Local.resolve(:blood, open.config.executable, nil)
  end

  test "a default session keeps public browsing on resume and obeys a new opt-out", c do
    host = [
      provider: Scripted.new([]),
      supervisor: SessionFixtures.new_runtime(),
      store: JSONL.new(c.tmp_dir),
      cwd: c.tmp_dir
    ]

    # No recording wrapper should be necessary for catalog continuity.
    flags =
      config(c.tmp_dir, %{"disabled_extensions" => ~w(checkpoints watches capture agent_memory)}) ++
        ~w(--no-delegate --agent-memory off)

    assert {:ok, options} = Options.parse(flags)
    assert {:ok, session} = Runtime.start_session(options, host)
    id = SessionFixtures.stop_and_return_id(session)
    resume = flags ++ ["--resume", id]
    assert {:ok, options} = Options.parse(resume)
    assert {:ok, resumed} = Runtime.prepare(options, host)
    assert {:ok, open} = Tool.fetch(resumed.harness.tools, "browser_open")
    assert open.config.origins == :public
    assert {:ok, options} = Options.parse(resume ++ ~w(--browser none))
    assert {:ok, off} = Runtime.prepare(options, host)
    assert :error = Tool.fetch(off.harness.tools, "browser_open")
  end

  test "a resumed session rebuilds authority from current grants and cannot inherit input", c do
    supervisor = SessionFixtures.new_runtime()

    host = [
      supervisor: supervisor,
      store: JSONL.new(c.tmp_dir),
      provider: Scripted.new([]),
      cwd: c.tmp_dir
    ]

    flags = ~w(--config none --no-delegate)

    assert {:ok, options} =
             Options.parse(flags ++ @flags ++ ~w(--browser-input --max-requests 10))

    assert {:ok, prepared} = Runtime.prepare(options, host)
    assert {:ok, _} = Tool.fetch(prepared.harness.tools, "browser_act")
    assert prepared.harness.max_requests == 10
    assert {:ok, session} = Runtime.start(prepared)
    id = SessionFixtures.stop_and_return_id(session)
    resume = flags ++ ["--resume", id]
    assert {:ok, plain} = Options.parse(resume)
    assert {:ok, resumed} = Runtime.prepare(plain, host)
    assert :error = Tool.fetch(resumed.harness.tools, "browser_open")
    refute resumed.harness.system =~ "Use browser_open"
    assert {:ok, read_only} = Options.parse(resume ++ @flags)
    assert {:ok, read} = Runtime.prepare(read_only, host)
    assert {:ok, _} = Tool.fetch(read.harness.tools, "browser_open")
    assert :error = Tool.fetch(read.harness.tools, "browser_act")
    assert read.harness.max_requests == 10
  end

  test "unattended public opens get to the local engine only when permitted", c do
    supervisor = SessionFixtures.new_runtime()

    for {args, denied?} <- [
          {~w(--config none), false},
          {~w(--config none --browser-origin https://example.org), false},
          {~w(--config none --permission-mode ask), true},
          {~w(--config none --permission-mode read_only), true},
          {config(c.tmp_dir, %{"capture" => false, "permissions" => %{"ask" => ["browser_open"]}}),
           true}
        ] do
      script = [
        Scripted.tool_call("open", "browser_open", %{"url" => "https://example.org/"}),
        Scripted.complete("done")
      ]

      host = [
        supervisor: supervisor,
        store: JSONL.new(c.tmp_dir),
        provider: Scripted.new(script),
        cwd: c.tmp_dir
      ]

      assert {:ok, options} =
               Options.parse(
                 args ++ ~w(--no-delegate --browser-executable /missing/blood),
                 command: :run
               )

      assert {:ok, session} = Runtime.start_session(options, host)
      assert :stop = SessionFixtures.prompt_and_wait(session, "Inspect")
      result = SessionFixtures.tool_result(host[:provider])

      if denied? do
        assert result["outcome"] == "denied"
      else
        assert result["output"] =~ "browser executable unavailable"
      end

      GenServer.stop(session)
    end
  end

  test "ordinary agent sessions get no unattended allow from a direct origin flag", c do
    script = [
      Scripted.tool_call("open", "browser_open", %{"url" => @origin}),
      Scripted.complete("stopped")
    ]

    host = [
      supervisor: SessionFixtures.new_runtime(),
      store: JSONL.new(c.tmp_dir),
      provider: Scripted.new(script),
      cwd: c.tmp_dir
    ]

    assert {:ok, options} =
             Options.parse(
               ~w(--config none --no-delegate --browser-executable /missing/blood) ++ @flags,
               command: :run
             )

    assert {:ok, session} = Runtime.start_session(options, host)
    assert :stop = SessionFixtures.prompt_and_wait(session, "Inspect")
    assert SessionFixtures.tool_result(host[:provider])["outcome"] == "denied"
  end

  test "public render is separate from agent input and does not follow changed origins", c do
    settings = %{"browser" => %{"origins" => ["https://docs.example.org"], "render" => true}}
    flags = config(c.tmp_dir, settings) ++ ~w(--web-fetch)
    assert {:ok, options} = Options.parse(flags)
    assert Settings.options(options)[:render]
    host = [provider: Scripted.new([]), cwd: c.tmp_dir]
    assert {:ok, tools} = Runtime.standard_tools(options, host)
    assert {:ok, %Lemieux.Extensions.Browser.Fetch{}} = Tool.fetch(tools, "web_fetch")
    assert :error = Tool.fetch(tools, "web_fetch_render")
    assert :error = Tool.fetch(tools, "browser_act")

    assert {:ok, overridden} =
             Options.parse(flags ++ ~w(--browser-origin https://app.example.org))

    refute Settings.options(overridden)[:render]
    assert {:ok, tools} = Runtime.standard_tools(overridden, host)
    assert {:ok, %Lemieux.Tools.WebFetch{}} = Tool.fetch(tools, "web_fetch")
    assert {:ok, profile} = Options.parse(flags ++ ~w(--elixir))
    assert {:ok, prepared} = Runtime.prepare(profile, host)
    assert :error = Tool.fetch(prepared.harness.tools, "browser_open")
  end

  test "configuration is personal, narrowable and can be disabled", %{tmp_dir: dir} do
    settings = %{
      "origins" => [@origin],
      "engine" => "chromium",
      "input" => true,
      "max_steps" => 12,
      "viewport" => [375, 800]
    }

    flags = config(dir, %{"browser" => settings})
    assert {:ok, options} = Options.parse(flags ++ ~w(--no-browser-input))
    assert Settings.enabled?(options)
    opts = Settings.options(options)
    assert opts[:viewport] == {375, 800}
    assert opts[:max_steps] == 12
    refute opts[:input]
    assert {:ok, overridden} = Options.parse(flags ++ ~w(--browser-origin http://localhost:1234))
    refute Settings.options(overridden)[:input]
    assert {:ok, disabled} = Options.parse(flags ++ ~w(--browser none))
    refute Settings.enabled?(disabled)
    flags = config(dir, %{"browser" => settings, "disabled_extensions" => ["browser"]})
    assert {:ok, disabled} = Options.parse(flags)
    refute Settings.enabled?(disabled)
    flags = config(dir, %{"browser" => Map.put(settings, "profile", "/private")})
    assert {:error, message} = Options.parse(flags)
    assert message =~ "browser"
  end

  test "personal settings can narrow the public default without naming origins", c do
    settings = %{"input" => false, "render" => false, "auto_install" => false, "max_steps" => 9}
    assert {:ok, options} = Options.parse(config(c.tmp_dir, %{"browser" => settings}))
    assert Settings.enabled?(options)
    opts = Settings.options(options)
    assert opts[:origins] == :public
    assert opts[:max_steps] == 9
    refute opts[:input]
    refute opts[:render]
    refute opts[:provision]

    for invalid <- [
          %{"origins" => []},
          %{"origins" => nil},
          %{"origins" => "*"},
          %{"auto_install" => "yes"}
        ] do
      assert {:error, _} = Options.parse(config(c.tmp_dir, %{"browser" => invalid}))
    end
  end

  test "an explicit environment cannot inherit the CLI's implicit local launch grant", c do
    assert {:ok, options} = Options.parse(~w(--config none) ++ @flags)
    host = [provider: Scripted.new([]), cwd: c.tmp_dir, environment: Lemieux.Environment.local()]
    assert {:ok, tools} = Runtime.standard_tools(options, host)
    assert {:ok, open} = Tool.fetch(tools, "browser_open")
    refute open.config.local_process
  end

  test "named checks require their browser grants and refuse competing shell commands", c do
    plan = %{
      "schema_version" => 1,
      "url" => @origin,
      "steps" => [%{"action" => "verify", "text" => "Ready"}]
    }

    check = %{"browser" => %{"plan" => plan, "name" => "app"}}
    opts = %{"browser" => %{"origins" => [@origin]}, "verify" => check}
    assert {:ok, _} = Options.parse(config(c.tmp_dir, opts))
    assert {:error, _} = Options.parse(config(c.tmp_dir, Map.delete(opts, "browser")))

    assert {:error, _} =
             Options.parse(config(c.tmp_dir, put_in(opts, ["verify", "command"], "true")))
  end

  test "malformed settings fail without launching a browser" do
    for extra <- [
          ~w(--browser none --browser-input),
          ~w(--browser safari),
          ~w(--browser-origin file:///tmp),
          ~w(--browser-origin https://*.example.org),
          @flags ++ ~w(--browser-render),
          @flags ++ ~w(--browser-executable ./browser)
        ] do
      assert {:error, _} = Options.parse(~w(--config none) ++ extra)
    end
  end

  test "status, help and invalid invocation stay offline" do
    help = capture_io(fn -> CLI.run(~w(browser --help)) end)
    assert help =~ "lmx browser install blood"
    assert help =~ "/browser to turn browsing on or off"
    assert help =~ "public web by default"
    assert help =~ "--no-browser-install"
    command = ~w(browser status --json --config none --browser-executable /missing/test)
    output = capture_io(fn -> assert :ok = CLI.run(command) end)

    assert %{
             "engine" => "blood",
             "enabled" => true,
             "origins" => "public",
             "input" => true,
             "render" => true,
             "auto_install" => false,
             "executable" => nil
           } = JSON.decode!(output)

    assert capture_io(fn -> CLI.run(~w(browser status --config none)) end) =~ "public web"

    assert capture_io(fn -> CLI.run(~w(browser status --config none --browser none)) end) =~
             "(off)"

    assert capture_io(fn -> CLI.run(~w(browser status --config none)) end) =~ "Blood pin"

    for args <- [~w(browser unknown), ~w(browser verify /missing/app), ~w(browser --bad)] do
      assert capture_io(:stderr, fn ->
               assert {:error, 2} = CLI.run(args ++ ~w(--config none))
             end) =~ "lmx browser"
    end
  end

  test "the direct command respects host hooks and configured deny rules under auto", %{
    tmp_dir: dir
  } do
    supervisor = SessionFixtures.new_runtime()
    path = Path.join(dir, "check.json")

    File.write!(
      path,
      JSON.encode!(%{
        "schema_version" => 1,
        "url" => @origin,
        "steps" => [%{"action" => "verify", "text" => "Done"}]
      })
    )

    args = ["browser", "verify", path] ++ @flags
    flags = config(dir, %{"permissions" => %{"deny" => ["browser_open"]}})
    host = [cwd: dir, supervisor: supervisor]
    denied = capture_io(fn -> assert {:error, 1} = CLI.run(args ++ flags, host) end)
    assert JSON.decode!(denied)["status"] == "denied"
    hook = fn _, _ -> {:deny, "policy rejected"} end

    refused =
      capture_io(fn ->
        assert {:error, 1} =
                 CLI.run(args ++ ~w(--config none), [{:hooks, [before_tool_call: hook]} | host])
      end)

    assert refused =~ "policy rejected"
  end

  test "both status commands detect a replaced executable before running it", c do
    if Install.target() do
      {:ok, asset} = Install.asset(c.tmp_dir)
      File.mkdir_p!(Path.dirname(asset.executable))
      File.write!(asset.executable, "#!/bin/sh\nexit 1\n")
      File.chmod!(asset.executable, 0o700)
      args = config(c.tmp_dir, %{"browser" => %{"origins" => [@origin]}})
      report = capture_io(fn -> assert :ok = CLI.run(~w(browser status --json) ++ args) end)
      assert %{"executable" => nil, "integrity" => "mismatch"} = JSON.decode!(report)

      host = [provider: Scripted.new([]), cwd: c.tmp_dir]
      status = capture_io(fn -> assert :ok = CLI.run(["status" | args], host) end)
      assert status =~ "browser: unavailable"
      assert status =~ "digest"
    end
  end

  test "an installer never accepts an unpinned or locally replaced build", %{tmp_dir: dir} do
    assert {:error, _} = Install.asset(nil)
    assert {:error, _} = Install.asset(dir, "windows-x64")

    for platform <- ~w(macos-arm64 linux-x64 linux-arm64) do
      assert {:ok, asset} = Install.asset(dir, platform)
      assert asset.url =~ "v#{Install.version()}/blood-browser-#{platform}.gz"
      assert byte_size(asset.compressed) == 64
      assert byte_size(asset.sha256) == 64
    end

    if Install.target() do
      assert {:error, _} = Install.install(dir, fn _ -> {:ok, "tampered"} end)
      {:ok, asset} = Install.asset(dir)
      refute File.exists?(asset.executable)
      File.mkdir_p!(Path.dirname(asset.executable))
      File.write!(asset.executable, "local executable")
      assert {:error, _} = Install.install(dir, fn _ -> flunk("unexpected network") end)
      assert File.read!(asset.executable) == "local executable"
    end
  end
end
