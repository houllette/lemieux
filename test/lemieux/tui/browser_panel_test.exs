defmodule Lemieux.TUI.BrowserPanelTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.Mouse
  alias ExRatatui.Frame
  alias Lemieux.CLI.Config
  alias Lemieux.CLI.ConfigReload
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.CLI.TUI, as: Host
  alias Lemieux.Conversation
  alias Lemieux.Extensions.Browser.Fetch
  alias Lemieux.Providers.Scripted
  alias Lemieux.{Session, Tool, TUI}
  alias Lemieux.TUI.BrowserPanel.View
  alias Lemieux.TUI.{Choices, Lifecycle, Screen}
  alias LemieuxTest.SessionFixtures
  alias LemieuxTest.Sync

  @moduletag :tmp_dir
  @origin "http://127.0.0.1:4100"

  defp start(ctx, flags, opts \\ []) do
    {options, opts, tasks} = startup(ctx, flags, opts)
    assert {:ok, session, ready} = Host.prepare_start(options, opts, self(), tasks)
    state = TUI.new(ready ++ [session: session, id: Session.id(session), test_mode: {80, 24}])
    {state, opts[:provider]}
  end

  defp startup(ctx, flags, opts) do
    %{runtime: runtime, store: store} = SessionFixtures.runtime(ctx)
    tasks = Lemieux.Supervisor.task_supervisor(runtime)
    provider = Scripted.new([Scripted.complete("Done")])
    {:ok, options} = Options.parse(~w(--no-delegate --model test:model) ++ flags)
    options = put_in(options.config.settings["capture"], false)

    opts =
      Keyword.merge(
        [
          provider: provider,
          cwd: ctx.tmp_dir,
          store: store,
          supervisor: runtime,
          state_dir: ctx.tmp_dir,
          interactive?: true
        ],
        opts
      )

    {options, opts, tasks}
  end

  defp answered(state) do
    %{session: session, token: token} = state.modal
    assert_receive {:browser_panel_result, ^session, ^token, _} = reply
    assert {:noreply, next} = TUI.handle_info(reply, state)
    next
  end

  defp panel(state) do
    state = command(state, "/browser")
    assert %{kind: :browser} = state.modal
    answered(state)
  end

  defp tool(session, name), do: Tool.fetch(Session.tools(session), name)

  defp config(ctx, extra) do
    path = Path.join(ctx.tmp_dir, "settings.json")
    File.write!(path, JSON.encode!(Map.merge(%{"version" => 1, "capture" => false}, extra)))
    path
  end

  test "the CLI offers /browser even when disabled and equips the current session without a request",
       ctx do
    {state, provider} = start(ctx, ~w(--config none --browser none))
    assert Enum.any?(Conversation.commands(state.conversation), &(&1.name == "browser"))
    session = state.session
    assert :error = tool(session, "browser_open")
    entries = Session.snapshot(session).entries
    open = panel(state)
    assert screen(open) =~ "Blood"
    assert screen(open) =~ "Public web"
    assert screen(open) =~ "Off"
    assert open.lines == state.lines
    refute screen(open) =~ "Save as default"
    assert Session.snapshot(session).entries == entries
    assert press(open, "esc").modal == nil

    changed = open |> press(" ") |> press("a") |> answered()
    assert changed.session == session
    assert changed.modal == nil
    assert {:ok, action} = tool(session, "browser_act")
    assert action.config.engine == :blood
    assert action.config.origins == :public
    assert Enum.any?(changed.tool_choices.statuses, &(&1.name == "browser_act" and &1.enabled?))
    assert Enum.any?(Session.extension_status(session), &(&1["namespace"] == "browser"))
    assert Scripted.requests(provider) == []
    refute File.exists?(Path.join(ctx.tmp_dir, "browsers"))
  end

  test "stage a list, reject a bad origin and apply without altering unrelated tools or settings",
       ctx do
    path = config(ctx, %{"web_fetch" => true})
    {state, provider} = start(ctx, ["--config", path, "--max-requests", "9"])
    session = state.session
    {:ok, _} = Session.disable_tools(session, ["read"])
    assert {:ok, %Fetch{}} = tool(session, "web_fetch")
    before = File.read!(path)
    open = panel(state)
    edit = open |> press("down") |> press("enter") |> press("down") |> press("enter")
    invalid = edit |> type("http://localhost:4000/private") |> press("enter")
    assert screen(invalid) =~ "origin"
    assert {:ok, %{config: %{origins: :public}}} = tool(session, "browser_open")

    state =
      invalid
      |> press("u", ["ctrl"])
      |> type(@origin)
      |> press("enter")
      |> press("a")
      |> answered()

    assert state.modal == nil
    assert {:ok, %{config: cfg}} = tool(session, "browser_open")
    assert cfg.engine == :chromium
    assert cfg.origins == [@origin]
    assert :error = tool(session, "browser_act")
    assert {:ok, %Lemieux.Tools.WebFetch{}} = tool(session, "web_fetch")
    assert Session.info(session).max_requests == 9
    assert :error = Tool.fetch(Session.catalog(session), "read")
    assert File.read!(path) == before
    assert Scripted.requests(provider) == []
  end

  test "save re-enables just the browser in the selected private config and keeps unrelated edits",
       ctx do
    path =
      config(ctx, %{
        "disabled_extensions" => ["browser", "web"],
        "browser" => %{"max_steps" => 17}
      })

    {state, _} = start(ctx, ["--config", path])
    assert :error = tool(state.session, "browser_open")
    staged = panel(state) |> press(" ")
    :ok = Config.update(path, &Map.put(&1, "mouse", false))
    saved = staged |> press("s") |> answered()
    assert saved.modal == nil
    assert {:ok, %{config: %{max_steps: 17}}} = tool(saved.session, "browser_open")
    assert {:ok, config} = Config.load(path)
    assert config.settings["disabled_extensions"] == ["web"]
    assert config.settings["browser"]["max_steps"] == 17
    assert config.settings["mouse"] == false
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    assert {:ok, new} = saved.resume.new.(self())
    assert {:ok, _} = tool(new, "browser_open")
    SessionFixtures.stop_and_return_id(new)
  end

  test "saving a browser opt-out also applies to new team leads", ctx do
    path = config(ctx, %{})
    {state, provider} = start(ctx, ["--config", path, "--delegate"])
    assert {:ok, _} = tool(state.session, "browser_open")
    saved = state |> panel() |> press(" ") |> press("s") |> answered()
    assert :error = tool(saved.session, "browser_open")
    spec = %{mode: "orchestrated", lead: "test:model", member: "auto"}
    assert {:ok, lead} = saved.resume.team_setup.start.(self(), spec)
    assert {:ok, _} = tool(lead, "team")
    assert :error = tool(lead, "browser_open")
    assert Scripted.requests(provider) == []
    Runtime.stop_session(lead)
  end

  test "pasted origins stay in the field and are validated as a single list", ctx do
    {state, _} = start(ctx, ~w(--config none))
    edit = state |> panel() |> press("down") |> press("down") |> press("enter")

    assert {:noreply, pasted} =
             TUI.handle_event(
               %ExRatatui.Event.Paste{content: @origin <> "\nws://127.0.0.1:4100"},
               edit
             )

    staged = press(pasted, "enter")
    assert staged.modal.draft.settings["origins"] == [@origin, "ws://127.0.0.1:4100"]
    assert typed(staged) == ""
    refute staged.modal.draft.settings["input"]
    refute staged.modal.draft.settings["render"]
    assert press(staged, "esc").modal == nil
    assert {:ok, %{config: %{origins: :public}}} = tool(state.session, "browser_open")
  end

  test "a session change rebinds the editor and the standard catalog to the new session", ctx do
    path = config(ctx, %{})
    {state, provider} = start(ctx, ["--config", path])

    first =
      state
      |> panel()
      |> press("down")
      |> press("enter")
      |> press("down")
      |> press("enter")
      |> type(@origin)
      |> press("enter")
      |> press("a")
      |> answered()

    assert {:ok, %{config: %{engine: :chromium}}} = tool(first.session, "browser_open")
    assert first.session_view.request_cap == 64
    id = first.id
    assert_receive {:lemieux, ^id, {:tools_changed, _, _}} = changed
    assert {:noreply, switched} = TUI.handle_info(changed, first)
    refute screen(switched) =~ "Elixir mode off"

    waiting = command(switched, "/new")
    assert_receive {:new_result, {:ok, _, _}} = msg
    assert {:noreply, second} = TUI.handle_info(msg, waiting)
    refute first.session == second.session

    assert {:ok, %{config: %{engine: :blood, origins: :public}}} =
             tool(second.session, "browser_open")

    assert {:ok, %{config: %{engine: :blood, origins: :public}}} =
             Tool.fetch(second.tool_choices.standard, "browser_open")

    assert panel(second).modal.draft.settings["engine"] == "blood"
    refute screen(second) =~ "chromium · this session"
    refute panel(second).modal.draft.settings["origins"]
    refute second.session_view.request_cap
    assert Scripted.requests(provider) == []
  end

  test "a denied tools view hides the editor and a denied input change leaves the grant intact",
       ctx do
    {state, _} = start(ctx, ~w(--config none))

    hidden =
      put_in(state.tool_choices.command_policy, fn
        :tools_status -> {:deny, "private catalog"}
        _ -> :allow
      end)

    commands = Conversation.commands(hidden.conversation, Choices.command_policy(hidden))
    refute Enum.any?(commands, &(&1.name == "browser"))
    assert command(hidden, "/browser").modal == nil

    guarded =
      put_in(state.tool_choices.command_policy, fn
        {:disable_tools, ["browser_act"]} -> {:deny, "host manages input"}
        _ -> :allow
      end)

    rejected =
      guarded
      |> panel()
      |> press("down")
      |> press("down")
      |> press("down")
      |> press(" ")
      |> press("a")

    assert rejected.modal.notice == "host manages input"
    assert rejected.modal.token == nil
    assert {:ok, _} = tool(guarded.session, "browser_act")
  end

  test "refuses stale writes before changing the current browser and offers session-only apply",
       ctx do
    path = config(ctx, %{})
    {state, _} = start(ctx, ["--config", path])
    open = panel(state) |> press(" ")
    :ok = Config.update(path, &Map.put(&1, "browser", %{"origins" => [@origin]}))
    refused = open |> press("s") |> answered()
    assert screen(refused) =~ "changed on disk"
    assert {:ok, _} = tool(state.session, "browser_open")
    assert (refused |> press("a") |> answered()).modal == nil
    assert :error = tool(state.session, "browser_open")
    assert {:ok, config} = Config.load(path)
    assert config.settings["browser"] == %{"origins" => [@origin]}
  end

  test "invalidating a saved check never applies half of a save, even with the browser off",
       ctx do
    plan = %{
      "schema_version" => 1,
      "url" => @origin,
      "steps" => [%{"action" => "verify", "text" => "Ready"}]
    }

    path =
      config(ctx, %{
        "browser" => %{"origins" => [@origin]},
        "verify" => %{"browser" => %{"plan" => plan, "name" => "app"}}
      })

    {state, _} = start(ctx, ["--config", path])
    previous = File.read!(path)

    refused =
      state
      |> panel()
      |> press(" ")
      |> press("down")
      |> press("down")
      |> press("down")
      |> press("enter")
      |> press("s")
      |> answered()

    assert screen(refused) =~ "verify.browser"
    assert File.read!(path) == previous
    assert {:ok, _} = tool(state.session, "browser_open")
  end

  test "the editor cannot replace the catalog of an embedding host", ctx do
    {state, _} = start(ctx, ~w(--config none), tools: [Lemieux.Tools.Read])
    refute state.tool_choices.browser
    refute Enum.any?(Conversation.commands(state.conversation), &(&1.name == "browser"))
  end

  test "a delayed result belongs only to its opening and a disconnect closes the editor", ctx do
    {state, _} = start(ctx, ~w(--config none --browser none))
    first = command(state, "/browser")
    %{token: token} = first.modal
    assert_receive {:browser_panel_result, _, ^token, _} = late
    second = first |> press("esc") |> panel()
    assert {:noreply, ^second} = TUI.handle_info(late, second)
    down = Lifecycle.session_down(second, :normal)
    assert down.modal == nil
  end

  test "the running terminal equips a disabled browser for the very next scripted request", ctx do
    {options, opts, tasks} = startup(ctx, ~w(--config none --browser none), [])

    {:ok, app} =
      TUI.start_link(
        name: nil,
        test_mode: {80, 24},
        task_supervisor: tasks,
        start_async: fn app -> Host.prepare_start(options, opts, app, tasks) end
      )

    try do
      assert :ok = Sync.state(app, &(&1.user_state.resume.startup_status == :ready))
      session = :sys.get_state(app).user_state.session
      assert :ok = Session.subscribe(session, self())

      for code <- String.graphemes("/browser") ++ ["enter"] do
        assert :ok = ExRatatui.Runtime.inject_event(app, key(code))
      end

      assert :ok =
               Sync.state(
                 app,
                 &match?(%{kind: :browser, draft: %{enabled: false}}, &1.user_state.modal)
               )

      assert :ok = ExRatatui.Runtime.inject_event(app, key(" "))
      assert :ok = ExRatatui.Runtime.inject_event(app, key("a"))
      assert :ok = Sync.state(app, &is_nil(&1.user_state.modal))
      assert Scripted.requests(opts[:provider]) == []
      assert :ok = Session.prompt(session, "Answer")
      assert_receive {:lemieux, _, {:finished, :stop}}
      assert [request] = Scripted.requests(opts[:provider])

      assert {:ok, %{config: %{engine: :blood, origins: :public}}} =
               Tool.fetch(request.tools, "browser_open")

      assert {:ok, _} = Tool.fetch(request.tools, "browser_act")
    after
      GenServer.stop(app)
      Runtime.stop_sessions(opts[:supervisor])
    end
  end

  test "disabling a browser that wrapped web_fetch also permits a clean resume", ctx do
    path = config(ctx, %{"web_fetch" => true})
    {state, _} = start(ctx, ["--config", path])
    assert {:ok, %Fetch{}} = tool(state.session, "web_fetch")
    off = state |> panel() |> press(" ") |> press("s") |> answered()
    assert off.modal == nil
    assert :error = tool(state.session, "browser_open")
    assert {:ok, %Lemieux.Tools.WebFetch{}} = tool(state.session, "web_fetch")
    id = SessionFixtures.stop_and_return_id(state.session)
    assert {:ok, resumed} = off.resume.start.(id, self())
    assert :error = tool(resumed, "browser_open")
    assert {:ok, %Lemieux.Tools.WebFetch{}} = tool(resumed, "web_fetch")
    SessionFixtures.stop_and_return_id(resumed)
  end

  test "a session-only allowlist cannot become public access when it is resumed", ctx do
    path = config(ctx, %{"web_fetch" => true})
    {state, _} = start(ctx, ["--config", path])
    staged = state |> panel() |> press("down") |> press("down") |> press("enter")
    applied = staged |> type(@origin) |> press("enter") |> press("a") |> answered()
    assert {:ok, %{config: %{origins: [@origin]}}} = tool(state.session, "browser_open")
    id = SessionFixtures.stop_and_return_id(state.session)
    assert {:ok, resumed} = applied.resume.start.(id, self())
    assert :error = tool(resumed, "browser_open")
    SessionFixtures.stop_and_return_id(resumed)
  end

  defp click(state, rect, offset \\ 0) do
    event = %Mouse{kind: "down", button: "left", x: rect.x, y: rect.y + offset}
    assert {:noreply, changed} = TUI.handle_event(event, state)
    changed
  end

  defp geometry(state), do: View.geometry(state.modal, Screen.panes(state))

  test "the narrow panel scrolls, shows position and applies with the pointer", ctx do
    path = config(ctx, %{})
    {state, _} = start(ctx, ["--config", path])
    frame = %Frame{width: 38, height: 12}

    open =
      state
      |> put_in([Access.key!(:terminal), :width], 38)
      |> put_in([Access.key!(:terminal), :height], 12)
      |> panel()

    assert screen_at(open, frame) =~ "1/7"
    assert screen_at(open, frame) =~ "[a] Session"
    assert screen_at(open, frame) =~ "[s] Save default"

    assert {:noreply, scrolled} = TUI.handle_event(%Mouse{kind: "scroll_up"}, open)
    assert screen_at(scrolled, frame) =~ "7/7"
    assert screen_at(scrolled, frame) =~ "Limits"

    engine = click(open, geometry(open).list, 1)
    assert engine.modal.draft.settings["engine"] == "chromium"
    session = engine |> click(geometry(engine).apply) |> answered()
    assert {:ok, %{config: %{engine: :chromium}}} = tool(session.session, "browser_open")
    {:ok, config} = Config.load(path)
    refute Map.has_key?(config.settings, "browser")
    staged = panel(session)
    assert (staged |> click(geometry(staged).save) |> answered()).modal == nil
    {:ok, config} = Config.load(path)
    assert config.settings["browser"]["engine"] == "chromium"
  end

  defp field(state, value),
    do: state |> press("enter") |> press("u", ["ctrl"]) |> type(value) |> press("enter")

  test "limits use the same bounds as the CLI and clearing an override restores its default",
       ctx do
    {state, _} = start(ctx, ~w(--config none --no-browser-install))
    advanced = state |> panel() |> press("up") |> press(" ") |> press("down")
    invalid = field(advanced, "319x240")
    assert screen(invalid) =~ "Invalid value"
    assert invalid.modal.edit.key == "viewport"
    back = press(invalid, "esc")
    assert is_nil(back.modal.edit)
    viewport = field(back, "375x812")
    steps = viewport |> press("tab") |> field("21")
    timeout = steps |> press("tab") |> field("1234")
    lifetime = timeout |> press("tab") |> field("167000")
    applied = lifetime |> press("a") |> answered()
    assert {:ok, %{config: cfg}} = tool(applied.session, "browser_open")
    assert cfg.viewport == {375, 812}
    assert cfg.max_steps == 21
    assert cfg.timeout_ms == 1234
    assert cfg.startup_timeout_ms == 1234
    assert cfg.lifetime_ms == 167_000
    refute cfg.provision

    cleared =
      applied
      |> panel()
      |> press("up")
      |> press("enter")
      |> press("down")
      |> press("down")
      |> press("down")
      |> field("")
      |> press("a")
      |> answered()

    assert {:ok, %{config: %{timeout_ms: 15_000, startup_timeout_ms: 45_000}}} =
             tool(cleared.session, "browser_open")
  end

  test "a local origin requires an explicit return to public, and enablement preserves /tools",
       ctx do
    {state, _} = start(ctx, ~w(--config none --browser-origin) ++ [@origin])
    assert {:ok, _} = Session.disable_tools(state.session, ["browser_snapshot"])
    access = state |> panel() |> press("down") |> press("down")
    empty = field(access, "")
    assert empty.modal.edit.key == :origins
    assert screen(empty) =~ "expected exact"
    remove = empty |> press("esc") |> press("down")
    denied = remove |> press("down") |> press("down") |> press("enter")
    assert screen(denied) =~ "Rendering requires public"
    refute denied.modal.draft.settings["render"]

    public =
      remove |> press("enter") |> press("down") |> press("enter") |> press("a") |> answered()

    assert {:ok, %{config: %{origins: :public, input: true}}} =
             tool(public.session, "browser_act")

    assert :error = Tool.fetch(Session.catalog(public.session), "browser_snapshot")
    assert Session.info(public.session).max_requests == 64
  end

  test "saving a grant acknowledges only its own fields and live reload keeps the guide", ctx do
    path = config(ctx, %{"systemone_compaction" => %{"mode" => "off"}})
    {state, _} = start(ctx, ["--config", path])
    staged = state |> panel() |> press("down") |> press("down") |> field(@origin)
    saved = staged |> press("s") |> answered()
    assert saved.modal == nil
    session = state.session
    assert :ok = ConfigReload.before_prompt(session)
    assert_receive {:config_reload_notice, ^session, :info, []}

    :ok =
      Config.update(path, fn config ->
        config
        |> put_in(["systemone_compaction", "max_evaluations"], 7)
        |> Map.put("mouse", false)
      end)

    assert :ok = ConfigReload.before_prompt(session)
    assert_receive {:config_reload_notice, ^session, :warning, messages}
    assert "Config changed. Restart lmx to apply: mouse." in messages
    hooks = Session.request_hooks(session)

    assert Enum.count(
             hooks,
             &(:erlang.fun_info(&1, :module) == {:module, Lemieux.Extensions.Browser})
           ) == 1
  end

  test "a trusted launch path stays on its engine and never enters saved defaults", ctx do
    path = config(ctx, %{})
    custom = Path.join(ctx.tmp_dir, "custom-browser")
    flags = ["--config", path, "--browser", "chromium", "--browser-executable", custom]
    {state, _} = start(ctx, flags)
    opened = panel(state)
    assert screen(opened) =~ "Chromium · custom"
    refute screen(opened) =~ "Auto-install"
    assert {:ok, %{config: %{executable: ^custom}}} = tool(state.session, "browser_open")
    saved = opened |> press("down") |> press("enter") |> press("s") |> answered()
    assert saved.modal == nil

    assert {:ok, %{config: %{engine: :blood, executable: executable}}} =
             tool(state.session, "browser_open")

    refute executable == custom
    refute File.read!(path) =~ custom
    assert {:ok, new} = saved.resume.new.(self())

    assert {:ok, %{config: %{engine: :blood, executable: ^executable}}} =
             tool(new, "browser_open")

    SessionFixtures.stop_and_return_id(new)
  end

  test "disable and re-enable replace just the browser check and offer one request guide", ctx do
    plan = %{
      "schema_version" => 1,
      "url" => @origin,
      "steps" => [%{"action" => "verify", "text" => "Ready"}]
    }

    path =
      config(ctx, %{
        "browser" => %{"origins" => [@origin]},
        "verify" => %{"browser" => %{"plan" => plan, "name" => "app"}}
      })

    {state, _} = start(ctx, ["--config", path])
    session = state.session
    modules = ["Lemieux.Extensions.Browser", "Lemieux.Extensions.Verify"]
    applied = fn -> Session.snapshot(session).harness_context["extensions"]["applied"] end
    others = Enum.reject(applied.(), &(&1["module"] in modules))
    initial = Session.request_hooks(session)
    assert Enum.count(applied.(), &(&1["module"] in modules)) == 2
    disabled = state |> panel() |> press(" ") |> press("a") |> answered()
    assert applied.() == others
    assert length(Session.request_hooks(session)) == length(initial) - 1

    assert Enum.any?(
             Session.extension_status(session),
             &(&1["namespace"] == "browser" and &1["state"] == "unavailable")
           )

    restored =
      disabled |> panel() |> press(" ") |> press("down") |> press(" ") |> press("a") |> answered()

    assert restored.modal == nil
    assert Session.request_hooks(session) |> Enum.sort() == Enum.sort(initial)
    assert Enum.reject(applied.(), &(&1["module"] in modules)) == others

    assert [
             %{"options" => %{"engine" => "chromium"}},
             %{"options" => %{"command" => "browser app"}}
           ] =
             Enum.filter(applied.(), &(&1["module"] in modules))
  end

  test "a busy session refuses a staged save without changing the file or tools", ctx do
    owner = self()

    provider =
      Scripted.new([
        fn _ ->
          send(owner, {:working, self()})

          receive do
            :finish -> [{:done, :stop}]
          after
            60_000 -> [{:done, :stop}]
          end
        end
      ])

    path = config(ctx, %{})
    {state, _} = start(ctx, ["--config", path], provider: provider)
    open = state |> panel() |> press(" ")
    before = File.read!(path)
    :ok = Session.prompt(state.session, "Wait")
    assert_receive {:working, worker}
    refused = open |> press("s") |> answered()
    assert screen(refused) =~ "Wait for this turn"
    assert {:ok, _} = tool(state.session, "browser_open")
    assert File.read!(path) == before
    send(worker, :finish)
    assert_receive {:lemieux, _, {:finished, :stop}}
  end

  test "a read-only config keeps the application explicit and the failed save visible", ctx do
    dir = Path.join(ctx.tmp_dir, "readonly")
    File.mkdir!(dir)
    path = config(%{ctx | tmp_dir: dir}, %{})
    {state, _} = start(ctx, ["--config", path])
    original = File.read!(path)
    draft = panel(state) |> press(" ")
    File.chmod!(dir, 0o500)

    failed =
      try do
        draft |> press("s") |> answered()
      after
        File.chmod!(dir, 0o700)
      end

    assert screen(failed) =~ "Save failed"
    assert File.read!(path) == original
    assert :error = tool(state.session, "browser_open")
    assert failed.modal.original.choice == failed.modal.draft
    assert (failed |> press("s") |> answered()).modal == nil
    {:ok, config} = Config.load(path)
    assert "browser" in config.settings["disabled_extensions"]
  end

  test "the tool filter points to /browser even when there are no browser tools", ctx do
    {state, _} = start(ctx, ~w(--config none --browser none))
    tray = command(state, "/tools")
    assert_receive {:tools_panel_result, _, _, _} = message
    assert {:noreply, shown} = TUI.handle_info(message, tray)

    assert {:noreply, filtered} =
             TUI.handle_event(%ExRatatui.Event.Paste{content: "browser"}, shown)

    assert filtered.modal.rows == []
    assert screen(filtered) =~ "Use /browser"
  end

  test "an Elixir session keeps the standard browser choice for switching back", ctx do
    {state, _} = start(ctx, ~w(--config none --elixir --browser chromium))
    assert :error = tool(state.session, "browser_open")
    waiting = command(state, "/new")
    assert_receive {:new_result, {:ok, _, _}} = msg
    assert {:noreply, session} = TUI.handle_info(msg, waiting)
    assert session.elixir_mode?
    assert command(session, "/browser").modal == nil
    regular = command(session, "/elixir")
    assert {:ok, %{config: %{engine: :chromium}}} = tool(regular.session, "browser_open")
    assert panel(regular).modal.draft.enabled
  end
end
