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

  defp run(c, engine, mode \\ "ok") do
    dir = c.tmp_dir
    exe = Path.join(dir, "browser fixture")
    log = Path.join(dir, "calls-#{engine}.jsonl")
    args = [System.find_executable("python3"), @fixture, log, mode]
    cmd = Enum.map_join(args, " ", &Shell.quoted/1)
    File.write!(exe, "#!/bin/sh\nexec #{cmd} \"$@\"\n")
    File.chmod!(exe, 0o700)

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
