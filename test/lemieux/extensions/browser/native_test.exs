defmodule Lemieux.Extensions.Browser.NativeTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport, only: [command: 2, press: 2]

  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.CLI.TUI, as: Host
  alias Lemieux.Extensions.Browser
  alias Lemieux.Extensions.Verify
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Session.Document
  alias Lemieux.Store
  alias Lemieux.Store.JSONL
  alias Lemieux.Tool
  alias Lemieux.Tools
  alias Lemieux.TUI
  alias LemieuxTest.CLI
  alias LemieuxTest.HTTPAgent
  alias LemieuxTest.Shell
  alias LemieuxTest.VerifyFixtures

  @moduletag :browser
  @moduletag capture_log: true
  @moduletag :tmp_dir

  setup context do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})

    engine =
      case System.fetch_env!("LEMIEUX_TEST_ENGINE") do
        "blood" -> :blood
        "chromium" -> :chromium
      end

    executable = System.fetch_env!("LEMIEUX_TEST_BROWSER")
    pid = self()

    other =
      HTTPAgent.start(fn _, path, _, _ ->
        send(pid, {:outside, path})
        html("other site")
      end)

    origin =
      HTTPAgent.start(fn
        _, "/", _, _ ->
          html(app(other))

        _, "/change", _, _ ->
          send(pid, {:change, self()})

          receive do
            {:go, mutation} -> html(mutation)
          after
            60_000 -> html("late")
          end

        _, "/changing", _, _ ->
          html(changing())

        _, "/changed", _, _ ->
          send(pid, :changed)
          html("OK")

        _, "/wrapped", _, _ ->
          html("""
          <!doctype html>
          <style>
            section { position:relative; font:16px/40px monospace; width:25ch }
            code { font:inherit }
            aside { position:absolute; top:44px; left:0; right:0; height:32px; background:white }
          </style>
          <section><code>lmx --browser-origin https://elixir-lang.org</code></section>
          <section>Next departure time boarding cancelled<aside>Notice</aside></section>
          """)

        _, "/dialog", _, _ ->
          html("""
          <!doctype html>
          <main><h1>Ticket reserved</h1><button>Purchase</button></main>
          <section role="dialog" style="position:fixed;inset:0;background:white;z-index:2">
            <p>Sold out</p>
            <button onclick="this.parentElement.remove()">Dismiss</button>
          </section>
          """)

        _, "/narrow", _, _ ->
          html("""
          <!doctype html><meta charset="UTF-8"><title>Orders</title>
          <style>@media(min-width: 500px) { a { display:none } }</style>
          <a href="/guide">Read guide</a><button disabled>Unavailable</button>
          <a href="https://example.org/">Outside</a>
          """)

        _, "/guide", _, _ ->
          html("""
          <!doctype html><meta charset="UTF-8"><title>Guide</title>
          <main aria-busy="true">Loading...</main>
          <script>
          setTimeout(() => {
            const main = document.querySelector('main');
            main.innerHTML = '<h1>Order status</h1><div style="height:1700px"></div><p>Below viewport ✨</p><input value="ignored">';
            main.removeAttribute('aria-busy');
          }, 100);
          </script>
          """)

        _, "/redirect", _, _ ->
          {302, %{"location" => other <> "/redirected"}, nil}

        _, _, _, _ ->
          html("not found")
      end)

    opts = [
      engine: engine,
      executable: executable,
      origins: [origin],
      input: true,
      artifacts_dir: context.tmp_dir
    ]

    {:ok, harness} = Harness.assemble(Harness.new(tools: []), [{Browser, opts}])

    ctx = %{
      environment: Lemieux.Environment.local(),
      cwd: context.tmp_dir,
      supervisor: __MODULE__,
      session: self(),
      input_modalities: [:image],
      tool_output_bytes: 64_000
    }

    %{tools: harness.tools, context: ctx, origin: origin, opts: opts}
  end

  defp html(body), do: {200, "text/html; charset=utf-8", [body], 0}

  defp app(other) do
    """
    <!doctype html><meta charset="utf-8"><title>Local shop</title>
    <h1>Shipping</h1>
    <label>Destination<input id="dest"></label>
    <label>Method<select id="method"><option>Air</option><option>Rail</option></select></label>
    <input type="password" aria-label="Secret field" value="hidden">
    <button id="save" onclick="save()">Save</button><output id="result">Waiting</output>
    <script>
      function save() {
        setTimeout(() => document.getElementById("result").textContent =
          "Sent by " + document.getElementById('method').value + " to " + document.getElementById('dest').value, 100);
      }
      fetch("#{other}/cross").catch(()=>{});
      fetch("/redirect").catch(()=>{});
      try { new WebSocket("#{String.replace_prefix(other, "http", "ws")}/socket"); } catch(e) {}
    </script>
    <iframe src="#{other}/frame"></iframe><img src="#{other}/image" alt="">
    <div style="height:2000px"></div><p>End of shipping page</p>
    """
  end

  defp changing do
    """
    <!doctype html><meta charset="utf-8">
    <input aria-label="City" id="city"><button onclick="this.textContent='Dispatched'" id="save">Save</button>
    <script>
    fetch('/change').then(r => r.text()).then(action => {
      const save = document.querySelector('#save');
      if (action === 'cover') {
        const overlay = document.createElement('div');
        overlay.style = 'position:fixed;inset:0;background:white;z-index:2';
        document.body.appendChild(overlay);
      }
      if (action === 'replace') save.replaceWith(save.cloneNode(true));
      if (action === 'edit') document.querySelector('#city').value = 'Changed';
      if (action === 'disable') save.disabled = true;
      fetch('/changed');
    });
    </script>
    """
  end

  defp call(c, name, args) do
    Tools.run(c.tools, [], %{id: "step", name: "browser_" <> name, arguments: args}, c.context)
  end

  defp ok(c, name, args \\ %{}) do
    result = call(c, name, args)
    refute result.error?, result.output
    result
  end

  defp control(c, operation, label) do
    page = ok(c, "snapshot").structured_content

    assert action =
             Enum.find(page["actions"], &(&1["operation"] == operation and &1["label"] == label)),
           inspect(page)

    Map.take(action, ["operation", "ref", "label"])
  end

  test "enabling from /browser opens a real page and disabling retires the process and profile",
       c do
    path = Path.join(c.tmp_dir, "config.json")

    File.write!(
      path,
      JSON.encode!(%{"version" => 1, "disabled_extensions" => ["browser"], "capture" => false})
    )

    args =
      ~w(--no-delegate --model test:model --config) ++
        [
          path,
          "--browser",
          to_string(c.opts[:engine]),
          "--browser-executable",
          c.opts[:executable],
          "--browser-origin",
          c.origin
        ]

    {:ok, options} = Options.parse(args)
    tasks = Lemieux.Supervisor.task_supervisor(__MODULE__)
    provider = Scripted.new([])

    opts = [
      provider: provider,
      cwd: c.tmp_dir,
      store: JSONL.new(Path.join(c.tmp_dir, "sessions")),
      supervisor: __MODULE__,
      state_dir: c.tmp_dir,
      interactive?: true
    ]

    assert {:ok, session, ready} = Host.prepare_start(options, opts, self(), tasks)
    state = TUI.new(ready ++ [session: session, id: Session.id(session), test_mode: {80, 24}])
    assert :error = Tool.fetch(Session.tools(session), "browser_open")

    enabled = switch_browser(state)
    assert {:ok, open} = Tool.fetch(Session.tools(session), "browser_open")
    assert open.config.engine == c.opts[:engine]
    assert open.config.origins == [c.origin]
    assert open.config.executable == c.opts[:executable]
    page = %{c | tools: Session.tools(session), context: %{c.context | session: session}}
    assert ok(page, "open", %{"url" => c.origin <> "/"}).output =~ "Destination"

    registry = Lemieux.Supervisor.background_registry(__MODULE__)
    [{owner, _}] = Registry.lookup(registry, {Browser.Owner, session, open.config.id})
    %{port: port, profile: profile} = :sys.get_state(owner)
    {:os_pid, child} = Port.info(port, :os_pid)
    monitor = :erlang.monitor(:port, port)
    assert File.dir?(profile)
    switch_browser(enabled)
    assert :error = Tool.fetch(Session.tools(session), "browser_open")
    assert_receive {:DOWN, ^monitor, :port, ^port, _}
    assert :ok = Shell.wait_for_exit(Integer.to_string(child))
    refute File.exists?(profile)
    assert Scripted.requests(provider) == []
    Runtime.stop_session(session)
  end

  defp switch_browser(state) do
    state |> command("/browser") |> answered() |> press(" ") |> press("a") |> answered()
  end

  defp answered(state) do
    %{session: session, token: token} = state.modal
    assert_receive {:browser_panel_result, ^session, ^token, _} = reply
    assert {:noreply, next} = TUI.handle_info(reply, state)
    next
  end

  test "observed references, async form state, PNG and positive and negative checks", c do
    opened = ok(c, "open", %{"url" => c.origin <> "/"})
    assert opened.output =~ "Destination"
    refute opened.output =~ "Secret field"
    refute opened.output =~ "hidden"
    ok(c, "act", Map.put(control(c, "fill", "Destination"), "text", "São Paulo"))
    ok(c, "act", control(c, "select", "Method → Rail"))
    ok(c, "act", control(c, "click", "Save"))
    assertion = %{"text" => "Sent by Rail to São Paulo"}
    ok(c, "wait", assertion)
    result = ok(c, "verify", assertion)
    assert result.structured_content["status"] == "passed"
    assert [png, trace] = result.artifacts
    assert File.read!(png["locator"]) =~ <<137, 80, 78, 71>>
    assert File.exists?(trace["locator"])
    assert call(c, "verify", %{"text" => "Sent by Air"}).error?
    assert [%{"media_type" => "image/png"}] = ok(c, "screenshot").attachments
    ok(c, "act", control(c, "scroll", "Scroll down"))
    assert ok(c, "snapshot").output =~ "Scroll up"
    ok(c, "close")
    refute_received {:outside, _}
  end

  test "cross-origin navigation, redirected requests, frames and sockets are denied", c do
    ok(c, "open", %{"url" => c.origin <> "/"})
    ok(c, "wait", %{"control" => "Save"})
    ok(c, "close")
    assert call(c, "open", %{"url" => c.origin <> "/redirect"}).error?
    refute_received {:outside, _}
  end

  test "input rechecks replacement, covering, form state and disabled controls", c do
    for mutation <- ~w(replace cover edit disable) do
      ok(c, "open", %{"url" => c.origin <> "/changing"})
      action = control(c, "click", "Save")
      assert_receive {:change, responder}
      send(responder, {:go, mutation})
      assert_receive :changed
      result = call(c, "act", action)
      assert result.error?, mutation
      assert result.output =~ "stale"
      refute ok(c, "snapshot").output =~ "Dispatched"
      ok(c, "close")
    end
  end

  test "the CLI runs an authorized named check on a real browser after a scripted edit", c do
    path = Path.join(c.tmp_dir, "config.json")

    plan = %{
      "schema_version" => 1,
      "url" => c.origin <> "/",
      "steps" => [%{"action" => "verify", "text" => "Shipping", "control" => "Save"}]
    }

    config = %{
      "browser" => %{"origins" => [c.origin], "engine" => to_string(c.opts[:engine])},
      "verify" => %{"browser" => %{"name" => "shipping", "plan" => plan}},
      "permissions" => %{"allow" => ~w(write browser_open browser_verify browser_close)}
    }

    File.write!(path, JSON.encode!(config))
    workspace = Path.join(c.tmp_dir, "checkout")
    File.mkdir!(workspace)

    args =
      ["--config", path, "--browser-executable", c.opts[:executable]] ++
        ~w(--no-delegate --max-requests 2)

    provider = Scripted.new(VerifyFixtures.edit_then("Done"))
    store = JSONL.new(Path.join(c.tmp_dir, "store"))
    context = %{supervisor: __MODULE__, store: store, tmp_dir: workspace}

    # A cold browser can still be running when a short subscriber wait ends.
    # Let the CLI wait on its real check deadline and inspect what survived exit.
    result = CLI.lmx(["run", "Write" | args], context, provider: provider)
    assert result.status == :ok, result.stderr
    assert result.stdout == "Done\n"
    assert File.read!(Path.join(workspace, "notes.txt")) == "hello\n"
    assert {:ok, [id]} = Store.list_sessions(store)
    assert {:ok, entries} = Store.read(store, id)

    assert {:ok, %{value: %{"last" => last}}} =
             Document.read(Enum.reverse(entries), Verify.namespace())

    assert last["status"] == "passed", inspect(last)
    assert last["command"] == "browser shipping"

    assert %{"engine" => engine, "model_requests" => 0, "artifacts" => [png, trace]} =
             last["browser"]

    assert engine == to_string(c.opts[:engine])
    assert File.exists?(png["locator"])
    assert File.exists?(trace["locator"])
    assert length(Scripted.requests(provider)) == 2
  end

  test "a wrapped command can be read across line gaps but a covered line cannot pass", c do
    page = ok(c, "open", %{"url" => c.origin <> "/wrapped"})
    command = "lmx --browser-origin https://elixir-lang.org"
    assert page.structured_content["text"] =~ command
    assert ok(c, "verify", %{"text" => command}).structured_content["status"] == "passed"
    refute page.structured_content["text"] =~ "boarding cancelled"
    blocked = call(c, "verify", %{"text" => "boarding cancelled"})
    assert blocked.error?
    assert blocked.structured_content["failures"] == ["text did not match"]
  end

  test "a blocking dialog cannot turn covered text or controls into a pass", c do
    page = ok(c, "open", %{"url" => c.origin <> "/dialog"})
    assert page.output =~ "Sold out"
    refute page.output =~ "Ticket reserved"
    refute page.output =~ "Purchase"

    for condition <- [%{"text" => "Ticket reserved"}, %{"control" => "Purchase"}] do
      failed = call(c, "verify", condition)
      assert failed.error?
      assert failed.structured_content["status"] == "failed"
    end

    ok(c, "act", control(c, "click", "Dismiss"))
    ok(c, "verify", %{"text" => "Ticket reserved", "control" => "Purchase"})
    ok(c, "close")
  end

  test "a visible link exposes a reusable absolute URL only inside the current scope", c do
    opts = Keyword.put(c.opts, :viewport, {375, 800})
    {:ok, harness} = Harness.assemble(Harness.new(tools: []), [{Browser, opts}])
    c = %{c | tools: harness.tools}
    result = ok(c, "open", %{"url" => c.origin <> "/narrow"})
    actions = result.structured_content["actions"]
    assert Enum.find(actions, &(&1["label"] == "Read guide"))["href"] == c.origin <> "/guide"
    assert outside = Enum.find(actions, &(&1["label"] == "Outside"))
    refute Map.has_key?(outside, "href")
    ok(c, "close")
  end

  test "a narrow layout can follow a link and wait for a new document", c do
    plan = %{
      "schema_version" => 1,
      "url" => c.origin <> "/narrow",
      "steps" => [
        %{"action" => "click", "label" => "Read guide"},
        %{"action" => "wait", "text" => "Order status"},
        %{"action" => "verify", "text" => "Order status", "url" => c.origin <> "/guide"}
      ]
    }

    opts = Keyword.put(c.opts, :viewport, {375, 800})

    assert {:ok, %{"viewport" => [375, 800], "status" => "passed", "artifacts" => [image, _]}} =
             Browser.verify(plan, opts, c.context)

    assert <<_::binary-size(16), 375::32, 800::32, _::binary>> = File.read!(image["locator"])
  end

  test "the driver's document projection waits for JS and includes offscreen text", c do
    config = hd(c.tools).config
    url = c.origin <> "/guide"

    assert {:ok, %{"html" => html, "url" => ^url, "ready" => true}} =
             Browser.Owner.call(config, "web_fetch_render", %{"url" => url}, c.context)

    assert html =~ "Below viewport ✨"
    refute html =~ "ignored"
    refute html =~ "<script>"
    assert call(c, "snapshot", %{}).error?
  end

  test "cancellation during navigation closes the actual port and cleans the profile", c do
    stalled(c, fn task, _worker -> Task.shutdown(task, :brutal_kill) end)
  end

  test "a worker exit during navigation cannot orphan the browser process", c do
    stalled(c, fn task, worker ->
      Process.exit(worker, :kill)
      assert Task.await(task).error?
    end)
  end

  # A cold Chromium launch can take longer than a mailbox assertion. Accept
  # the actual request under the browser's own deadline and deliberately hold
  # the response. Both interruption paths must close the connection themselves.
  defp start_navigation(c) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, packet: :http_bin])

    {:ok, port} = :inet.port(listener)
    origin = "http://127.0.0.1:#{port}"
    opts = Keyword.put(c.opts, :origins, [origin])
    {:ok, harness} = Harness.assemble(Harness.new(tools: []), [{Browser, opts}])
    c = %{c | tools: harness.tools, origin: origin, opts: opts}

    # Exercise both forms of speculative connection even on engines that never
    # preconnect. Neither a closed nor an idle socket is the navigation.
    {:ok, unused} = :gen_tcp.connect({127, 0, 0, 1}, port, active: false)
    :ok = :gen_tcp.close(unused)
    {:ok, idle} = :gen_tcp.connect({127, 0, 0, 1}, port, active: false)

    task = Task.async(fn -> call(c, "open", %{"url" => origin <> "/slow"}) end)
    socket = navigation_socket(listener, hd(c.tools).config.startup_timeout_ms)
    :ok = :gen_tcp.close(listener)
    :ok = :gen_tcp.close(idle)
    :ok = :inet.setopts(socket, packet: :raw, active: true)
    {c, task, socket}
  end

  # A speculative connection can stay idle past the entire test. Read in
  # parallel and transfer only the socket that actually requested the page.
  # Halting the stream stops the other acceptors and closes their sockets.
  defp navigation_socket(listener, timeout) do
    owner = self()

    Stream.repeatedly(fn -> listener end)
    |> Task.async_stream(&request_socket(&1, owner),
      ordered: false,
      max_concurrency: 4,
      timeout: timeout
    )
    |> Enum.find_value(fn {:ok, socket} -> socket end)
  end

  defp request_socket(listener, owner) do
    {:ok, socket} = :gen_tcp.accept(listener)

    case :gen_tcp.recv(socket, 0) do
      {:ok, {:http_request, :GET, {:abs_path, "/slow"}, _}} ->
        :ok = :gen_tcp.controlling_process(socket, owner)
        socket

      {:error, :closed} ->
        nil
    end
  end

  defp stalled(c, interrupt) do
    {c, task, socket} = start_navigation(c)
    registry = Lemieux.Supervisor.background_registry(__MODULE__)
    key = {Browser.Owner, self(), hd(c.tools).config.id}
    [{owner, _}] = Registry.lookup(registry, key)
    %{port: port, profile: profile, task: worker} = :sys.get_state(owner)
    {:os_pid, child} = Port.info(port, :os_pid)
    {:connected, controller} = Port.info(port, :connected)
    monitor = :erlang.monitor(:port, port)
    assert File.dir?(profile)
    interrupt.(task, worker.pid)
    assert_receive {:DOWN, ^monitor, :port, ^port, _}
    assert_receive {:tcp_closed, ^socket}
    assert call(c, "snapshot", %{}).error?
    assert :ok = Shell.wait_for_exit(Integer.to_string(child))
    refute File.exists?(profile)
    assert controller == owner
  end
end
