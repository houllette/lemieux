defmodule Lemieux.Extensions.BrowserTest do
  use ExUnit.Case, async: true

  alias Lemieux.Extensions.Browser
  alias Lemieux.Extensions.Browser.Policy
  alias Lemieux.Harness
  alias Lemieux.Tool

  @local "http://127.0.0.1:4000"

  test "an embedded host can equip a bounded, input-free Blood browser without launching it" do
    assert {:ok, harness} =
             Harness.assemble(Harness.new(tools: [], system: "Test"), [
               {Browser, origins: [@local]}
             ])

    assert Enum.map(harness.tools, &Tool.name/1) ==
             ~w(browser_open browser_snapshot browser_wait browser_screenshot browser_verify browser_close)

    assert :ok = Tool.validate_all(harness.tools)
    request = Lemieux.Request.new("test", system: harness.system, tools: harness.tools)
    refute request.system =~ "browser_verify"
    assert {:ok, prepared} = Lemieux.Hooks.prepare_next_turn(harness.hooks, request, %{})
    assert prepared.system =~ "browser_verify"
    assert {:ok, ^prepared} = Lemieux.Hooks.prepare_next_turn(harness.hooks, prepared, %{})
    restricted = %{request | tools: []}
    assert {:ok, ^restricted} = Lemieux.Hooks.prepare_next_turn(harness.hooks, restricted, %{})

    for tool <- harness.tools do
      descriptor = Tool.descriptor(tool)
      assert descriptor.effects["class"] == "external"
      refute descriptor.effects["retryable"]
      refute descriptor.effects["idempotent"]
      refute Tool.parallel_safe?(tool)
      assert descriptor.runtime["timeout_ms"] > 0
    end

    assert {:ok, state} = Browser.init(origins: [@local])

    assert %{"engine" => "blood", "input" => false, "origins" => [@local]} =
             Browser.describe(state)
  end

  test "only cold local launches get extra time and an explicit limit always takes precedence" do
    for {opts, cold} <- [
          {[], 45_000},
          {[engine: :chromium], 45_000},
          {[driver: {__MODULE__, nil}], 15_000},
          {[timeout_ms: 15_000], 15_000},
          {[timeout_ms: 950], 950}
        ] do
      assert {:ok, config} = Browser.init(opts)
      assert Browser.describe(config)["startup_timeout_ms"] == cold
      tools = Browser.apply(Harness.new(tools: []), config).tools
      assert {:ok, open} = Tool.fetch(tools, "browser_open")
      assert {:ok, snapshot} = Tool.fetch(tools, "browser_snapshot")
      assert Tool.descriptor(open).runtime["timeout_ms"] == cold + 1_000

      assert Tool.descriptor(snapshot).runtime["timeout_ms"] ==
               Keyword.get(opts, :timeout_ms, 15_000) + 1_000
    end
  end

  test "input needs a host grant, and neither executable nor driver state goes into provenance" do
    opts = [origins: [@local], input: true, driver: {__MODULE__, "secret"}]
    assert {:ok, state} = Browser.init(opts)
    refute inspect(Browser.describe(state)) =~ "secret"
    harness = Browser.apply(Harness.new(system: nil, tools: []), state)
    assert harness.system == nil
    assert {:ok, action} = Tool.fetch(harness.tools, "browser_act")
    refute Map.has_key?(Tool.schema(action)["properties"], "script")
    assert Enum.count(Browser.apply(harness, state).tools, &(Tool.name(&1) == "browser_act")) == 1
  end

  test "omitting origins selects the public web and leaves the host's request ceiling alone" do
    assert {:ok, state} = Browser.init([])
    assert state.origins == :public
    assert %{"engine" => "blood", "origins" => "public"} = Browser.describe(state)
    assert {:ok, %{}} = Policy.resolve(state.origins)
    refute Policy.local?(state.origins)

    harness = Browser.apply(Harness.new(tools: []), state)
    assert harness.max_requests == nil
    assert {:ok, open} = Tool.fetch(harness.tools, "browser_open")
    assert Tool.description(open) =~ "public web"

    for url <- [
          "https://example.org/docs",
          "http://example.com:8080/?q=a%20b",
          "https://1.1.1.1/"
        ] do
      assert :ok = Policy.allow(:public, url)
    end

    for url <- [
          @local,
          "http://localhost/",
          "http://localhost.localhost/",
          "http://service.local/",
          "http://10.0.0.1/",
          "http://169.254.169.254/",
          "http://[::1]/",
          "file:///tmp",
          "https://user@example.org/",
          "ws://example.org",
          "data:text/html,hi",
          "http://example.org:0"
        ] do
      assert {:error, _} = Policy.allow(:public, url)
    end
  end

  test "rejects malformed or empty lists, invalid budgets, profiles and mistyped options" do
    for opts <- [
          [origins: nil],
          [origins: "public"],
          [provision: :invalid],
          [origins: []],
          [origins: ["*"]],
          [origins: [@local], input: "true"],
          [origins: [@local], profile: "/home/private"],
          [origins: [@local], max_steps: 0],
          [origins: [@local], timeout_ms: :infinity],
          [origins: [@local], lifetime_ms: -1],
          [origins: [@local], executable: "relative"],
          [origins: [@local], engine: :firefox],
          [origins: [@local], driver: :invalid],
          [origins: [@local], viewport: {100_000, 100_000}]
        ] do
      assert {:error, _} = Browser.init(opts)
    end
  end

  test "grants exact canonical web origins with separate socket scope" do
    assert {:ok, [@local, "ws://127.0.0.1:4000"]} =
             Policy.origins([@local, "ws://127.0.0.1:4000"])

    assert {:ok, ["https://example.org"]} = Policy.origins(["https://Example.org:443/"])
    assert :ok = Policy.allow([@local], @local <> "/docs?lang=en#install")

    for url <- [
          "file:///tmp/file",
          "https://example.org/path",
          "https://*.example.org",
          "https://example.org?test",
          "https://a@foo.test",
          "http://127.1",
          "http://127.0.0.1:0",
          "http://169.254.169.254",
          "http://10.0.1.2",
          "http://192.168.1.22",
          "http://foo.test\\@example.org",
          "http://localhost:4,42"
        ] do
      assert {:error, _} = Policy.origins([url])
    end

    for url <- [
          "http://127.0.0.1:40001",
          "http://user@127.0.0.1:4000",
          "ws://127.0.0.1:4000",
          "https://127.0.0.1:4000",
          @local <> "/\n",
          @local <> "\\evil",
          nil
        ] do
      assert {:error, _} = Policy.allow([@local], url)
    end

    assert {:error, _} = Policy.origins([@local, "https://example.org"])
    assert {:error, _} = Policy.origins(["ws://127.0.0.1:4000"])
  end
end
