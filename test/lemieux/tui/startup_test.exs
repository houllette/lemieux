defmodule Lemieux.TUI.StartupTest do
  @moduledoc false
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias ExRatatui.Frame
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Widgets.Clear
  alias ExRatatui.Widgets.Paragraph
  alias Lemieux.Providers.Scripted
  alias Lemieux.TUI
  alias Lemieux.TUI.Notices
  alias Lemieux.TUITest.HostStatus
  alias Lemieux.TUITest.ReadCard
  alias LemieuxTest.SessionFixtures

  @frame %Frame{width: 80, height: 24}

  describe "asynchronous startup" do
    test "a catalog slower than the default call timeout still publishes the resume command" do
      {:ok, tasks} = Task.Supervisor.start_link()
      owner = self()

      session =
        fake_session(snapshot("02SLOWCATALOG"),
          before_listing: fn ->
            send(owner, :listing)

            receive do
              :listed -> :ok
            after
              :timer.minutes(1) -> exit(:catalog_not_released)
            end
          end
        )

      {:ok, app} =
        TUI.start_link(
          test_mode: {80, 24},
          name: nil,
          start_async: fn _ -> {:ok, session, []} end,
          task_supervisor: tasks,
          program_resume: fn record -> send(owner, {:resume, record}) end
        )

      assert_receive :listing
      ExRatatui.Runtime.inject_event(app, key("x"))
      # Cross GenServer's five-second call deadline while the catalog is held.
      Process.sleep(5_100)
      loading = :sys.get_state(app).user_state
      painted = screen_at(loading, @frame)
      assert painted =~ "Build model picker"
      refute painted =~ "unknown · unknown"
      assert typed(loading) == "x"
      send(session, :listed)
      assert_receive {:resume, {"02SLOWCATALOG", _}}
      assert :sys.get_state(app).user_state.catalog.models == ["test:model", "test:other"]
    end

    test "draws before session preparation finishes and applies the resolved harness" do
      {:ok, tasks} = Task.Supervisor.start_link()
      owner = self()
      session = fake_session(snapshot("02ASYNCSTART"))

      start = fn app ->
        send(owner, {:preparing, app})

        receive do
          :finish_preparing -> :ok
        end

        {:ok, session,
         [
           status_line: HostStatus,
           processing: ["Deking"],
           welcome: "ready",
           notices: ["resolved workspace notice"]
         ]}
      end

      {:ok, app} =
        TUI.start_link(
          test_mode: {80, 24},
          name: nil,
          start_async: start,
          task_supervisor: tasks
        )

      assert_receive {:preparing, ^app}

      loading = :sys.get_state(app).user_state
      assert loading.session == nil
      assert loading.lines == []

      # The banner moves on its own 110 ms timer, so the frame `loading` holds
      # depends on how long this test took to read it: under load it had
      # already reached "GO HABS " (2026-10-01). What a frame draws is checked
      # on a pinned frame, and that the frames move on the live process.
      first = put_in(loading.overlay.frame, 0)

      assert [{%Clear{}, area}, {%Paragraph{text: banner}, banner_area}, {_boot, _boot_area}] =
               TUI.render(first, @frame)

      assert area == %Rect{x: 0, y: 0, width: 80, height: 24}
      assert banner_area.height == 10
      assert first.overlay.text == "GO HABS GO"

      assert Enum.any?(banner, fn line ->
               Enum.any?(line.spans, &String.contains?(&1.content, "█"))
             end)

      assert loading.terminal.cursor_blink.tick == nil

      resized_frame = %Frame{width: 42, height: 17}

      assert [
               {%Clear{}, resized_area},
               {%Paragraph{text: "GO HABS GO"}, resized_banner_area},
               {_boot, _boot_area}
             ] =
               TUI.render(first, resized_frame)

      assert resized_area == %Rect{x: 0, y: 0, width: 42, height: 17}
      assert resized_banner_area.height == 1

      # Different rather than later: by the time the test looks, the frames
      # may have wrapped round past the last.
      shown = loading.overlay.frame
      send(app, {:habs_tick, loading.overlay.tick})

      assert :ok =
               LemieuxTest.Sync.state(app, fn state ->
                 state.user_state.overlay.frame != shown
               end)

      assert {:noreply, moving} = TUI.handle_info({:habs_tick, first.overlay.tick}, first)
      assert moving.overlay.frame == 1

      assert [
               {%Clear{}, _area},
               {%Paragraph{text: moving_banner}, _banner_area},
               {_boot, _boot_area}
             ] =
               TUI.render(moving, @frame)

      assert moving_banner != banner

      last_visible = %{loading | overlay: %{loading.overlay | frame: 8}}

      assert {:noreply, looped} =
               TUI.handle_info({:habs_tick, loading.overlay.tick}, last_visible)

      assert looped.overlay.frame == 0

      ExRatatui.Runtime.inject_event(app, key("left"))
      assert :ok = LemieuxTest.Sync.state(app, & &1.user_state.status.update.interacted?)
      send(app, {:version_notice, "version 0.2.0 available"})
      send(app, {:models_discovered, ["ollama:local"]})
      send(loading.resume.initial_task.pid, :finish_preparing)

      assert :ok =
               LemieuxTest.Sync.state(app, fn state ->
                 state.user_state.id == "02ASYNCSTART"
               end)

      ready = :sys.get_state(app).user_state
      assert ready.status.update.interacted?
      assert ready.status.line == HostStatus
      assert ready.status.words == ["Deking"]
      assert is_reference(ready.terminal.cursor_blink.tick)

      # Startup ends with real readiness, even if the marquee has just begun.
      assert ready.overlay == nil
      assert screen(ready) =~ "ready"
      assert screen(ready) =~ "version 0.2.0 available"
      assert screen(ready) =~ "resolved workspace notice"

      assert [{:notice_box, notice_id, items}] =
               Enum.filter(ready.lines, &match?({:notice_box, _, _}, &1))

      assert notice_id == ready.terminal.notices.id
      assert items == Notices.items(ready)
      assert Enum.filter(press(ready, "esc").lines, &match?({:notice_box, _, _}, &1)) == []

      assert {:noreply, expired} =
               TUI.handle_info({:notices_expired, ready.terminal.notices.token}, ready)

      refute Enum.any?(expired.lines, &match?({:notice_box, _, _}, &1))
      assert "ollama:local" in ready.catalog.discovered
      refute screen(ready) =~ "Starting session"
      assert {:noreply, ^ready} = TUI.handle_info({:habs_tick, loading.overlay.tick}, ready)
    end

    test "an update notice expired during preparation is not restored on hydration" do
      tasks = start_supervised!({Task.Supervisor, []})
      owner = self()
      session = fake_session(snapshot("02EXPIREDSTART"))

      {:ok, app} =
        TUI.start_link(
          test_mode: {80, 24},
          name: nil,
          task_supervisor: tasks,
          start_async: fn _app ->
            send(owner, {:preparing, self()})
            receive do: (:ready -> :ok)
            {:ok, session, [notices: ["workspace ready"]]}
          end
        )

      assert_receive {:preparing, starter}
      send(app, {:version_notice, "early update"})
      assert :ok = LemieuxTest.Sync.state(app, &(&1.user_state.terminal.notices.id != nil))
      token = :sys.get_state(app).user_state.terminal.notices.token
      send(app, {:notices_expired, token})
      assert :ok = LemieuxTest.Sync.state(app, &(&1.user_state.terminal.notices.id == nil))
      send(starter, :ready)
      assert :ok = LemieuxTest.Sync.state(app, &(&1.user_state.id == "02EXPIREDSTART"))
      ready = :sys.get_state(app).user_state
      assert [%{text: "workspace ready"}] = Notices.items(ready)
      refute screen(ready) =~ "early update"
      assert [{:notice_box, _, _}] = ready.lines
      GenServer.stop(app)
    end

    test "shows preparation errors without accepting a prompt into a missing session" do
      {:ok, tasks} = Task.Supervisor.start_link()

      {:ok, app} =
        TUI.start_link(
          test_mode: {80, 24},
          name: nil,
          start_async: fn _app -> {:error, "provider unavailable"} end,
          task_supervisor: tasks
        )

      assert :ok =
               LemieuxTest.Sync.state(app, fn state ->
                 state.user_state.resume.startup_status == :failed
               end)

      ExRatatui.Runtime.inject_event(app, key("enter"))
      failed = :sys.get_state(app).user_state
      assert failed.session == nil

      assert hint(failed) ==
               "Session could not start · /model NAME or /provider NAME tries again · /quit"

      assert :bold in painted_cursor(failed).modifiers
      assert failed.terminal.cursor_blink.tick == nil
      assert failed.overlay == nil
      assert screen(failed) =~ "could not start session: provider unavailable"

      submit(app, "still here")
      refused = :sys.get_state(app).user_state
      assert refused.session == nil
      assert refused.history.queued == []
      assert ExRatatui.textarea_get_value(refused.input) == "still here"
      assert refused.terminal.feedback.text =~ "no session"
      assert Process.alive?(app)
      GenServer.stop(app)
    end

    test "a two-argument starter, the kind lmx passes, starts the first session without overrides" do
      {:ok, tasks} = Task.Supervisor.start_link()
      owner = self()
      session = fake_session(snapshot("02TWOARGSTART"))

      {:ok, app} =
        TUI.start_link(
          test_mode: {80, 24},
          name: nil,
          start_async: fn app, overrides ->
            send(owner, {:starting, app, overrides})
            {:ok, session, []}
          end,
          task_supervisor: tasks
        )

      assert_receive {:starting, ^app, []}

      assert :ok =
               LemieuxTest.Sync.state(app, fn state -> state.user_state.session == session end)
    end

    test "stopping during preparation cancels the startup task" do
      {:ok, tasks} = Task.Supervisor.start_link()
      owner = self()

      {:ok, app} =
        TUI.start_link(
          test_mode: {80, 24},
          name: nil,
          start_async: fn _app ->
            send(owner, {:preparing, self()})

            receive do
              :never -> :ok
            end
          end,
          task_supervisor: tasks
        )

      assert_receive {:preparing, task}
      assert Process.alive?(task)
      GenServer.stop(app)
      refute Process.alive?(task)
    end
  end

  describe "under the real runtime" do
    @describetag :tmp_dir
    setup {SessionFixtures, :runtime}

    test "enables local mouse capture for modified link clicks" do
      handler = {__MODULE__, self(), make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:ex_ratatui, :transport, :connect, :start],
          &__MODULE__.forward_connect_event/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, app} =
        TUI.start_link(test_mode: {80, 24}, name: nil, id: "copyable", model: "test:model")

      assert_receive {:local_connect, ^app, %{mod: TUI, transport: :local, mouse_capture: true}}

      GenServer.stop(app)
    end

    # `mount/1` is the only path a real sitting takes to `new/1`, so this is
    # what proves the two options survive `start_link/1`.
    test "themes and renderers reach the screen through start_link" do
      {:ok, app} =
        TUI.start_link(
          test_mode: {80, 24},
          name: nil,
          id: "seamed",
          model: "test:model",
          themes: %{"sepia" => sepia()},
          renderers: %{"read" => ReadCard}
        )

      assert :ok =
               LemieuxTest.Sync.state(app, fn state ->
                 state.user_state.status.renderers["read"] == ReadCard and
                   Map.has_key?(state.user_state.appearance.themes, "sepia")
               end)

      GenServer.stop(app)
    end

    # The painter is the only thing that checks a style holds a colour, and
    # it does so on every frame. A session on 2026-09-18 drew nothing from
    # the moment `delegate` ran: the heading for a tool of no
    # particular kind carried a whole theme group in its accent, every
    # `render/2` test passed because none of them paints, and the screen
    # logged a render error per frame instead. This paints.
    @tag :capture_log
    test "paints a tool of no particular kind and the model's blocks without a render error",
         context do
      defmodule Elsewhere do
        @moduledoc false
        @behaviour Lemieux.Tool
        @impl Lemieux.Tool
        def name, do: "elsewhere"
        @impl Lemieux.Tool
        def description, do: "Does something the screen has no verb for."
        @impl Lemieux.Tool
        def schema, do: %{"type" => "object"}
        @impl Lemieux.Tool
        def run(_arguments, _context), do: {:ok, "done elsewhere"}
      end

      script = [
        Scripted.tool_call("t1", "elsewhere", %{"what" => "it"}),
        Scripted.complete(
          "# Done\n\n> quietly\n\n- one\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```elixir\n:ok\n```\n"
        )
      ]

      start = starter(context, script, tools: [Elsewhere])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, app} = TUI.start_link(test_mode: {80, 24}, name: nil, start: start)

          submit(app, "go")

          assert :ok =
                   LemieuxTest.Sync.state(app, fn state ->
                     Enum.any?(state.user_state.lines, &match?({:model_table, _table}, &1)) and
                       Enum.any?(
                         state.user_state.lines,
                         &match?({:tool_heading, "t1", :other, _verb, _subject}, &1)
                       )
                   end)

          # A few more frames in every palette, since each one is painted.
          for name <- ["light", "mono", "dark"] do
            before = ExRatatui.Runtime.snapshot(app).render_count
            submit(app, "/theme " <> name)
            ExRatatui.Runtime.inject_event(app, key("enter"))

            assert :ok =
                     LemieuxTest.Sync.state(app, fn state ->
                       state.user_state.appearance.theme.name == name and
                         state.render_count > before
                     end)
          end

          assert ExRatatui.Runtime.snapshot(app).render_count > 3
          GenServer.stop(app)
        end)

      refute log =~ ~r/(?:render|draw) error/, log
    end

    test "mounts, takes typed keys, and prompts the session with them", context do
      test = self()

      script = [
        fn request ->
          send(test, {:asked, request})
          [{:text_delta, "hello there"}, {:done, :stop}]
        end
      ]

      start = starter(context, script)

      {:ok, app} = TUI.start_link(test_mode: {80, 24}, name: nil, start: start)

      submit(app, "say hi")

      # It reached the session, through the app's own `perform/2`.
      assert_receive {:asked, request}
      assert Enum.any?(request.entries, &(&1.payload["text"] == "say hi"))

      # And the answer came back the other way, into the transcript — which
      # only works if the app is the subscriber, which only works because
      # `mount/1` started the session rather than being handed one.
      assert :ok =
               LemieuxTest.Sync.state(app, fn state ->
                 {:model, "hello there"} in state.user_state.lines
               end)

      GenServer.stop(app)
    end

    test "forwards a caller-owned byte-stream transport" do
      session = ExRatatui.Session.new(80, 24)
      caller = self()
      writer = fn bytes -> send(caller, {:drawn, IO.iodata_to_binary(bytes)}) end

      {:ok, app} =
        TUI.start_link(
          transport: {:session, session, writer},
          size: {80, 24},
          name: nil,
          id: "embedded",
          model: "test:model"
        )

      assert_receive {:drawn, bytes}
      assert byte_size(bytes) > 0
      assert :sys.get_state(app).user_state.terminal.width == 80

      GenServer.stop(app)
    end

    test "switches models from inside the running TUI", context do
      start = starter(context, [], model: "test:first")

      {:ok, app} = TUI.start_link(test_mode: {80, 24}, name: nil, start: start)

      submit(app, "/model second")

      assert :ok =
               LemieuxTest.Sync.state(app, fn state ->
                 state.user_state.conversation.model == "test:second"
               end)

      GenServer.stop(app)
    end

    # The widgets `render/2` returns are only checked when something paints
    # them, and a field of the wrong shape is *logged* rather than raised —
    # so a screen that draws nothing at all still passes every pure test in
    # this file. This is the only thing that catches that, and it caught it:
    # `wrap` takes a boolean, and `%{trim: false}` had been read off another
    # library's API.
    test "draws without the renderer rejecting a widget", context do
      start = starter(context, [Scripted.complete("hi")])

      logged =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, app} = TUI.start_link(test_mode: {80, 24}, name: nil, start: start)

          ExRatatui.Runtime.inject_event(app, key("x"))

          # Waited on rather than slept through: a draw error is only logged
          # once something has actually been drawn.
          assert :ok = LemieuxTest.Sync.state(app, fn state -> state.render_count > 1 end)

          GenServer.stop(app)
        end)

      refute logged =~ ~r/(?:render|draw) error/, logged
    end
  end

  defp starter(context, script, opts \\ []) do
    fn ->
      {session, _provider} = SessionFixtures.start_session(context, script, opts)
      {:ok, session}
    end
  end

  defp submit(app, text) do
    Enum.each(String.graphemes(text) ++ ["enter"], &ExRatatui.Runtime.inject_event(app, key(&1)))
  end

  @doc false
  @spec forward_connect_event(
          event :: list(),
          measurements :: map(),
          metadata :: map(),
          owner :: pid()
        ) :: tuple()
  def forward_connect_event(_event, _measurements, metadata, owner) do
    send(owner, {:local_connect, self(), metadata})
  end

  # A full-screen application covers standard error, so anything a host wrote
  # there before opening the screen is read on the way out instead of on the
  # way in — which for "this repository has config I am not running" is hours
  # after the decision it was about. It goes to a temporary transcript box.
  describe "what the host noticed on the way in" do
    test "a newer version found after startup is news in the notice box" do
      state = tui()
      notice = "Lemieux v0.2.0 is available; see https://hex.pm/packages/lemieux"

      assert {:noreply, updated} = TUI.handle_info({:version_notice, notice}, state)
      assert [{:notice_box, _id, [%{kind: :info, text: ^notice}]}] = updated.lines
      assert Notices.items(updated) == [%{kind: :info, text: notice}]
      assert screen(sized(updated)) =~ "Lemieux v0.2.0 is available"
    end

    test "notices open the notice box, marked and in their own voice" do
      found = [
        ".claude/agents: repository Claude subagents are not imported",
        ".claude/settings.json: repository Claude hooks are not executed"
      ]

      assert {:ok, state} = TUI.mount(test_mode: {80, 24}, notices: found)

      assert [{:notice_box, _id, items}] = state.lines
      assert items == Notices.items(state)

      assert Enum.map(Notices.items(state), &{&1.kind, &1.text}) ==
               Enum.map(found, &{:warning, &1})

      shown = screen(sized(state))
      assert shown =~ "⚠ .claude/agents: repository Claude subagents are not imported"
      assert shown =~ "⚠ .claude/settings.json: repository Claude hooks are not executed"
    end

    test "they are amber rather than the grey the harness speaks in" do
      assert {:ok, state} = TUI.mount(test_mode: {80, 24}, notices: ["something to know"])

      {%Paragraph{text: [line | _rest]}, _rect} = notice_box(sized(state))

      assert Enum.map(line.spans, &{&1.content, &1.style.fg}) == [
               {"⚠ ", :yellow},
               {"something to know", :yellow}
             ]
    end

    # "What was found; what to pass about it" are two things to a reader, and
    # wrapped into one amber paragraph they read as something to skip.
    test "the remedy gets its own row, under the finding it belongs to" do
      assert {:ok, state} =
               TUI.mount(
                 test_mode: {80, 24},
                 notices: [
                   ".claude/settings.json: hooks are not executed; pass --hooks for trusted hooks"
                 ]
               )

      {%Paragraph{text: [found, remedy | _rest]}, _rect} = notice_box(sized(state))

      # The gutter is a glyph rather than indentation, because the wrapper
      # collapses leading whitespace — and both glyphs are two cells, so the
      # remedy's text starts in the same column as the finding's.
      assert Enum.map(found.spans, & &1.content) ==
               ["⚠ ", ".claude/settings.json: hooks are not executed"]

      assert Enum.map(remedy.spans, & &1.content) ==
               ["↳ ", "pass --hooks for trusted hooks"]
    end

    test "the greeting stays in the transcript, because it is part of the sitting" do
      assert {:ok, state} =
               TUI.mount(
                 test_mode: {80, 24},
                 start: fn -> {:ok, fake_session(snapshot("02NOTICED"))} end,
                 welcome: "welcome to lemieux",
                 notices: ["a repository file that is not run"]
               )

      assert [{:notice_box, _id, _items}, {:lmx, "welcome to lemieux"}] = state.lines
      assert %{kind: :warning, text: "a repository file that is not run"} in Notices.items(state)
    end

    test "a host with nothing to say adds nothing" do
      assert {:ok, state} = TUI.mount(test_mode: {80, 24}, notices: [])
      assert state.lines == []
      assert Notices.items(state) == []
      assert notice_box(sized(state)) == nil

      assert {:ok, silent} = TUI.mount(test_mode: {80, 24})
      assert silent.lines == []
    end
  end
end
