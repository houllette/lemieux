defmodule Lemieux.Extensions.Browser.FetchTest do
  use ExUnit.Case, async: true

  alias Lemieux.Extensions.Browser
  alias Lemieux.Extensions.Permissions
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tool
  alias Lemieux.Tool.Descriptor
  alias Lemieux.Tools
  alias Lemieux.Tools.ResearchCheck
  alias Lemieux.Tools.WebFetch
  alias LemieuxTest.BrowserDriver
  alias LemieuxTest.HTTPAgent
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @shell "<html><body><div id='root'>Loading...</div><script src='/app.js'></script></body></html>"

  setup %{tmp_dir: dir} do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__}, id: __MODULE__)

    url =
      HTTPAgent.start(fn
        "/shell", _ -> {200, "text/html", [@shell], 0}
        "/long", _ -> {200, "text/html", [@shell <> String.duplicate(" ", 5000)], 0}
        "/plain", _ -> {200, "text/html", ["<main>Short guide</main>"], 0}
        _, _ -> {404, "not found"}
      end)

    origin = String.replace(url, "127.0.0.1", "public.test")

    http =
      WebFetch.new(
        unsafe_allow_loopback_for_tests: true,
        max_body_bytes: 1024,
        resolver: fn _ -> {:ok, [{127, 0, 0, 1}]} end
      )

    options = [origins: [origin], driver: {BrowserDriver, self()}, render: true]

    context = %{
      supervisor: __MODULE__,
      session: self(),
      tool_output_bytes: 80_000,
      cwd: dir,
      environment: Lemieux.Environment.local(),
      call_id: "fetch"
    }

    %{context: context, origin: origin, options: options, http: http}
  end

  test "the HTTP fallback includes one cold launch in the declared budget", c do
    for {opts, timeout} <- [{[], 45_000}, {[timeout_ms: 2_000], 2_000}] do
      assert {:ok, config} = Browser.init([render: true] ++ opts)
      tool = Browser.Fetch.wrap(c.http, config)
      http = WebFetch.metadata(c.http).runtime.timeout_ms
      assert Tool.descriptor(tool).runtime["timeout_ms"] == http + timeout

      assert Tool.descriptor(%{tool | url: "https://public.test/"}).runtime["timeout_ms"] ==
               timeout
    end
  end

  defp catalog(c) do
    {:ok, harness} =
      Harness.assemble(Harness.new(tools: [c.http, ResearchCheck]), [{Browser, c.options}])

    harness.tools
  end

  defp fetch(c, path, hooks \\ []) do
    call = %{id: "fetch", name: "web_fetch", arguments: %{"url" => c.origin <> path}}
    Tools.run(catalog(c), hooks, call, c.context)
  end

  test "HTTP is sufficient for ordinary pages and errors and cuts are final", c do
    assert fetch(c, "/plain").structured_content["source"] == "http"
    assert fetch(c, "/long").structured_content["truncated"]
    assert fetch(c, "/missing").error?
    refute_received {:started, _, _}
    assert :error = Tool.fetch(catalog(c), "web_fetch_render")
    refute Tool.parallel_safe?(hd(catalog(c)))
    assert hd(catalog(%{c | options: Keyword.put(c.options, :render, false)})) == c.http
  end

  test "public rendering uses one step budget across sites and separate disposable profiles", c do
    options = [driver: {BrowserDriver, self()}, render: true, max_steps: 2]
    tools = catalog(%{c | options: options})

    call = fn host ->
      url = String.replace(c.origin, "public.test", host) <> "/shell"

      Tools.run(
        tools,
        [],
        %{id: "fetch", name: "web_fetch", arguments: %{"url" => url}},
        c.context
      )
    end

    assert call.("public.test").structured_content["source"] == "browser"
    assert_received {:started, _, dir}
    assert call.("another.test").structured_content["source"] == "browser"
    assert_received {:started, _, other}
    refute dir == other
    assert call.("third.test").structured_content["rendering"]["outcome"] == "error"
    refute_received {:started, _, _}
  end

  test "automatic page rendering leaves HTTP access and explicit approval rules intact", c do
    local = hd(catalog(%{c | options: [render: true]}))
    render = %{local | url: c.origin <> "/shell"}

    check = fn tool, opts ->
      {:ok, policy} = Permissions.init([mode: :auto] ++ opts)
      descriptor = tool |> Tool.descriptor() |> Descriptor.to_map()
      call = %{id: "fetch", name: Tool.name(tool), arguments: %{"url" => render.url}}
      Permissions.check(policy, call, Map.put(c.context, :tool_descriptor, descriptor))
    end

    assert {:pending, _} = check.(local, [])
    assert :allow = check.(render, [])
    assert {:deny, _} = check.(render, deny: ["web_fetch_render"])
    assert {:pending, _} = check.(render, ask: ["web_fetch_render"])
    assert {:pending, _} = check.(%{hd(catalog(c)) | url: render.url}, [])
  end

  test "local rendering shares the zero external cost limit, custom drivers declare unknown", c do
    local = hd(catalog(%{c | options: Keyword.delete(c.options, :driver)}))
    assert Tool.descriptor(local).effects["external_cost"] == %{"maximum_usd" => 0}
    assert Tool.descriptor(hd(catalog(c))).effects["external_cost"] == "unknown"
  end

  test "the final policy sees a separate render and can deny or rewrite it", c do
    for answer <- [{:deny, "no"}, {:rewrite, %{"url" => c.origin <> "/different"}}] do
      hook = fn
        %{name: "web_fetch_render"}, _ -> answer
        _, _ -> :allow
      end

      result = fetch(c, "/shell", before_tool_call: hook)
      refute result.error?
      assert result.structured_content["source"] == "http"
      assert result.structured_content["rendering"]["outcome"] in ["denied", "error"]
    end

    refute_received {:started, _, _}
  end

  test "a failed render or an unauthorized final URL preserves the HTTP receipt", c do
    for mode <- [:cross, :block] do
      opts = Keyword.merge(c.options, driver: {BrowserDriver, {self(), mode}}, timeout_ms: 300)
      result = fetch(%{c | options: opts}, "/shell")
      assert result.structured_content["source"] == "http"
      assert result.structured_content["rendering"]["outcome"] == "error"
      refute result.output =~ "refused"
    end

    config = Keyword.put(c.options, :origins, ["https://other.test"])
    assert fetch(%{c | options: config}, "/shell").structured_content["source"] == "http"
  end

  test "a rendered passage remains usable by research_check in an actual session", c do
    url = c.origin <> "/shell"

    claim = %{
      "fact" => "Source",
      "url" => url,
      "passage" => "Rendered text from a primary source"
    }

    script = [
      Scripted.tool_call("fetch-1", "web_fetch", %{"url" => url}),
      Scripted.tool_call("check-1", "research_check", %{"claims" => [claim]}),
      Scripted.complete("done")
    ]

    {session, _} =
      SessionFixtures.start_session(SessionFixtures.runtime(c), script, tools: catalog(c))

    assert {:lemieux, _, {:finished, :stop}} = SessionFixtures.say(session, "Verify")

    [fetch, check] =
      for entry <- Session.snapshot(session).entries,
          entry.type == :tool_result,
          do: entry.payload

    assert %{
             "source" => "browser",
             "http_fetch" => %{"source" => "http"},
             "browser_network_bytes" => nil
           } = fetch["structured_content"]

    assert check["structured_content"]["all_passages_found"]
    assert_receive {:closed, _}
  end
end
