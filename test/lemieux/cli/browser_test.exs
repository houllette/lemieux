defmodule Lemieux.CLI.BrowserTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO

  alias Lemieux.CLI
  alias Lemieux.CLI.Browser.Install
  alias Lemieux.CLI.Browser.Settings
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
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

  test "no browser by default, explicit grants compose with coding tools and status", %{
    tmp_dir: dir
  } do
    host = [provider: Scripted.new([]), cwd: dir]
    {:ok, plain} = Options.parse(~w(--config none))
    assert {:ok, tools} = Runtime.standard_tools(plain, host)
    assert :error = Tool.fetch(tools, "browser_open")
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
          ~w(--browser chromium),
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
    assert capture_io(fn -> CLI.run(~w(browser --help)) end) =~ "lmx browser install blood"
    command = ~w(browser status --json --config none --browser-executable /missing/test)
    output = capture_io(fn -> assert :ok = CLI.run(command) end)
    assert %{"engine" => "blood", "enabled" => false, "executable" => nil} = JSON.decode!(output)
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
