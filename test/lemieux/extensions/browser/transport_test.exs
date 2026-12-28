defmodule Lemieux.Extensions.Browser.TransportTest do
  use ExUnit.Case, async: true

  alias Lemieux.Extensions.Browser
  alias LemieuxTest.BrowserDriver
  alias LemieuxTest.Shell

  @moduletag :tmp_dir
  @fixture Path.expand("../../../fixtures/browser_pipe.py", __DIR__)
  @origin "http://127.0.0.1:4051"
  @plan %{
    "schema_version" => 1,
    "url" => @origin <> "/",
    "steps" => [
      %{"action" => "click", "label" => "Save"},
      %{"action" => "verify", "text" => "Saved"}
    ]
  }

  setup %{tmp_dir: dir} do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    File.write!(Path.join(dir, "image.png"), BrowserDriver.image({640, 480}))
    %{context: %{supervisor: __MODULE__, environment: Lemieux.Environment.local(), cwd: dir}}
  end

  test "Blood negotiates the bounded MCP tool set and decodes text and image responses", c do
    assert {{:ok, report}, [launch, "navigate", "act", "capture"]} = run(c, :blood)
    assert report["build"] == "Blood/fixture"
    assert report["status"] == "passed"

    assert launch["args"] == [
             "mcp",
             "--tools",
             "goto,evaluate,screenshot",
             "--window-size",
             "640x480",
             "--allow-origin",
             @origin,
             "--allow-private-networks"
           ]

    assert_profile(launch, c.tmp_dir)
  end

  test "public Blood needs no private-network switch or origin flags, even on first use", c do
    plan = %{@plan | "url" => "https://example.org/"}
    {exe, log} = fixture(c, :blood, "ok")
    file = File.read!(exe)
    File.rm!(exe)
    parent = self()

    provision = fn ->
      send(parent, :install)
      File.write!(exe, file, [:exclusive])
      File.chmod!(exe, 0o700)
      {:ok, exe}
    end

    opts = [
      executable: exe,
      provision: provision,
      sha256: Lemieux.Contract.sha256(file),
      input: true,
      artifacts_dir: c.tmp_dir,
      viewport: {640, 480}
    ]

    denied = Map.put(c.context, :hooks, before_tool_call: fn _, _ -> {:deny, "stop"} end)
    assert {:error, %{"status" => "denied"}} = Browser.verify(plan, opts, denied)
    assert {:error, %{"status" => "invalid"}} = Browser.verify(@plan, opts, c.context)
    refute_received :install
    refute File.exists?(exe)

    assert {:ok, %{"status" => "passed"}} = Browser.verify(plan, opts, c.context)
    assert_received :install
    assert {:ok, %{"status" => "passed"}} = Browser.verify(plan, opts, c.context)
    refute_received :install

    assert [launch, "navigate", "act", "capture", _, "navigate", "act", "capture"] =
             Enum.map(File.stream!(log), &JSON.decode!/1)

    assert launch["args"] == [
             "mcp",
             "--tools",
             "goto,evaluate,screenshot",
             "--window-size",
             "640x480"
           ]

    File.write!(exe, "different")
    assert {:error, report} = Browser.verify(plan, opts, c.context)
    assert hd(report["failures"]) =~ "pinned digest"
    refute_received :install
    assert File.read!(exe) == "different"
  end

  test "provisioning failures are actionable and cannot substitute a different executable", c do
    file = Path.join(c.tmp_dir, "missing")
    plan = %{@plan | "url" => "https://example.org/"}

    opts = [
      input: true,
      executable: file,
      sha256: String.duplicate("0", 64),
      artifacts_dir: c.tmp_dir
    ]

    for provision <- [fn -> {:error, "private details"} end, fn -> {:ok, "/other"} end] do
      assert {:error, report} =
               Browser.verify(plan, Keyword.put(opts, :provision, provision), c.context)

      assert hd(report["failures"]) =~ "install"
      refute inspect(report) =~ "private details"
      refute File.exists?(file)
    end
  end

  test "Blood rejects a changed tool set before navigating", c do
    assert {{:error, report}, [launch]} = run(c, :blood, "extra")
    assert report["artifacts"] == []
    assert_profile(launch, c.tmp_dir)
  end

  test "Chromium handles events and split DevTools frames over the private pipe", c do
    assert {{:ok, report}, [launch, "navigate", "act", "capture", "close"]} = run(c, :chromium)
    assert report["build"] == "Chrome/fixture"
    assert report["status"] == "passed"
    assert "--remote-debugging-pipe" in launch["args"]
    assert ("--proxy-bypass-list=<-loopback>;" <> @origin) in launch["args"]
    assert ("--user-data-dir=" <> launch["home"]) in launch["args"]
    assert_profile(launch, c.tmp_dir)
  end

  test "public Chromium routes every site through the browser-owned public address check", c do
    {exe, log} = fixture(c, :chromium, "ok")

    opts = [
      engine: :chromium,
      executable: exe,
      input: true,
      artifacts_dir: c.tmp_dir,
      viewport: {640, 480}
    ]

    assert {:ok, _} = Browser.verify(%{@plan | "url" => "https://example.org/"}, opts, c.context)
    [launch | _] = Enum.map(File.stream!(log), &JSON.decode!/1)
    assert "--proxy-bypass-list=<-loopback>" in launch["args"]
    assert "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1" in launch["args"]

    assert ["--proxy-server=socks5://127.0.0.1:" <> port] =
             Enum.filter(launch["args"], &String.starts_with?(&1, "--proxy-server="))

    assert {:error, _} =
             :gen_tcp.connect({127, 0, 0, 1}, String.to_integer(port), [:binary], 5_000)
  end

  test "neither engine can pass on a matching assertion with a corrupt image", c do
    for engine <- [:blood, :chromium] do
      assert {{:error, report}, _} = run(c, engine, "bad-image")
      assert report["status"] == "failed"
      assert [%{"passed" => true}] = report["assertions"]
      assert [%{"kind" => "browser_trace"}] = report["artifacts"]
      assert hd(report["failures"]) =~ "PNG"
    end
  end

  test "a lost input reply is uncertain and never triggers a second dispatch", c do
    for engine <- [:blood, :chromium] do
      assert {{:error, report}, [launch, "navigate", "act"]} = run(c, engine, "exit")
      assert report["status"] == "uncertain"
      assert_profile(launch, c.tmp_dir)
    end
  end

  defp assert_profile(launch, dir) do
    assert Path.expand(launch["home"]) == Path.expand(launch["temporary"])
    refute launch["home"] in [dir, System.user_home!()]
    refute File.exists?(launch["home"])
  end

  defp fixture(c, engine, mode) do
    dir = c.tmp_dir
    exe = Path.join(dir, "browser fixture")
    log = Path.join(dir, "calls-#{engine}.jsonl")
    args = [System.find_executable("python3"), @fixture, log, mode]
    cmd = Enum.map_join(args, " ", &Shell.quoted/1)
    File.write!(exe, "#!/bin/sh\nexec #{cmd} \"$@\"\n")
    File.chmod!(exe, 0o700)
    {exe, log}
  end

  defp run(c, engine, mode \\ "ok") do
    dir = c.tmp_dir
    {exe, log} = fixture(c, engine, mode)

    opts = [
      engine: engine,
      executable: exe,
      sha256: Lemieux.Contract.sha256(File.read!(exe)),
      origins: [@origin],
      input: true,
      viewport: {640, 480},
      artifacts_dir: dir
    ]

    result = Browser.verify(@plan, opts, c.context)
    {result, Enum.map(File.stream!(log), &JSON.decode!/1)}
  end
end
