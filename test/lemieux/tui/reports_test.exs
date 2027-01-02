defmodule Lemieux.TUI.ReportsTest do
  use ExUnit.Case, async: true
  import Lemieux.TUI.TestSupport

  alias ExRatatui.Event.{Mouse, Paste}
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Extensions.{Permissions, Verify}
  alias Lemieux.{Harness, TUI}
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir

  defmodule HostDoctor do
    @moduledoc false
    @behaviour Lemieux.Conversation.Command
    @impl true
    def spec, do: %{name: "doctor", description: "Host health", action: :doctor}
    @impl true
    def parse(_, _), do: [:doctor]
    @impl true
    def perform(acc, host, :doctor), do: Dispatch.say(acc, host, "Host is healthy")
  end

  test "a replacement using the same effect still owns its action" do
    state = tui(commands: [HostDoctor]) |> command("/doctor")
    assert state.modal == nil
    assert screen(state) =~ "Host is healthy"
    denied = tui(commands: [HostDoctor], command_policy: fn _ -> {:deny, "Offline"} end)
    result = command(denied, "/doctor")
    assert screen(result) =~ "Offline"
    refute screen(result) =~ "Host is healthy"
  end

  test "removing every allowed choice while a report is in flight closes the loading view" do
    waiting = command(tui(clock: fn -> 0 end), "/doctor")
    assert_receive {:inspector_result, token, _}
    panel = {:panel, [{"Items", [%{label: "Hidden", requires: :doctor}]}]}
    restricted = put_in(waiting.tool_choices.command_policy, fn _ -> {:deny, "Offline"} end)
    assert {:noreply, result} = TUI.handle_info({:inspector_result, token, panel}, restricted)
    assert result.modal == nil
    refute screen(result) =~ "Hidden"
    assert screen(result) =~ "No options available"
  end

  test "doctor opens searchable facts with an exact copy of the original text and no chat rows" do
    session = fake_session(snapshot("01SESSION"))
    waiting = command(tui(session: session, clock: fn -> 0 end), "/doctor")
    assert waiting.modal.kind == :inspector
    assert screen(waiting) =~ "Reading"
    assert {:noreply, ^waiting} = TUI.handle_event(%Paste{content: "x"}, waiting)
    assert {:noreply, ^waiting} = TUI.handle_event(%Mouse{kind: "scroll_down"}, waiting)
    assert press(waiting, "a").modal == waiting.modal

    loaded = report_reply(waiting)
    assert loaded.lines == []
    assert loaded.modal.title == "Doctor"
    assert screen(type(loaded, "model")) =~ "test:model"
    assert screen(type(loaded, "directory")) =~ File.cwd!()
    raw = press(loaded, "tab")
    assert screen(raw) =~ "lmx doctor"
    assert hd(raw.modal.rows).copy =~ "test:model"
    assert press(raw, "esc").lines == []
  end

  test "report copy is scoped to the displayed source even if results arrive after a tab change" do
    parent = self()

    copy = fn text ->
      send(parent, {:copied_text, text})
      :ok
    end

    report =
      tui(session: fake_session(snapshot("01SESSION")), clock: fn -> 0 end, clipboard: copy)
      |> command("/doctor")
      |> report_reply()

    raw = press(report, "tab")
    text = hd(raw.modal.rows).copy
    assert screen(raw) =~ "Enter Copy"
    pending = press(raw, "enter")
    assert_receive {:copied_text, ^text}
    assert_receive {:inspector_copied, _, :ok} = reply
    facts = press(pending, "tab")
    assert {:noreply, late} = TUI.handle_info(reply, facts)
    assert late.modal.notice == nil

    active = press(raw, "c", ["ctrl", "shift"])
    assert_receive {:copied_text, ^text}
    assert_receive {:inspector_copied, _, :ok} = current
    assert {:noreply, done} = TUI.handle_info(current, active)
    assert done.modal.notice == "Copied"
    assert done.lines == []
    refute_received {:copied_text, _}
  end

  test "one outstanding copy at a time gives a retryable clipboard error" do
    parent = self()

    copy = fn text ->
      send(parent, {:copy_attempt, text})
      {:error, :unavailable}
    end

    raw =
      tui(session: fake_session(snapshot("01SESSION")), clock: fn -> 0 end, clipboard: copy)
      |> command("/doctor")
      |> report_reply()
      |> press("tab")

    pending = press(raw, "enter")
    assert_receive {:copy_attempt, _}
    assert_receive {:inspector_copied, _, {:error, :unavailable}} = reply
    assert press(pending, "enter").modal == pending.modal
    assert {:noreply, failed} = TUI.handle_info(reply, pending)
    assert failed.modal.notice =~ "Could not copy"
    retried = press(failed, "enter")
    assert retried.modal.notice == "Copying…"
    assert_receive {:copy_attempt, _}
    assert_receive {:inspector_copied, _, _} = retry
    assert {:noreply, _} = TUI.handle_info(retry, retried)
    refute_received {:copy_attempt, _}
  end

  test "old results cannot replace a different panel, even for the same session" do
    waiting = command(tui(), "/doctor")
    token = waiting.modal.token
    other = waiting |> press("esc") |> command("/help")
    assert_receive {:inspector_result, ^token, _} = reply
    assert {:noreply, ^other} = TUI.handle_info(reply, other)
    changed = %{waiting | id: "another"}
    assert {:noreply, ^changed} = TUI.handle_info(reply, changed)
  end

  test "the doctor command respects a host refusal before reading any facts" do
    denied =
      tui(
        command_policy: fn
          :doctor -> {:deny, "Unavailable here"}
          _ -> :allow
        end
      )
      |> command("/doctor")

    assert denied.modal == nil
    assert screen(denied) =~ "Unavailable here"
    refute_receive {:inspector_result, _, _}, 20
  end

  test "memory shows both destinations, fills only, then writes at the repository root", %{
    tmp_dir: root
  } do
    File.mkdir!(Path.join(root, ".git"))
    cwd = Path.join(root, "lib")
    File.mkdir!(cwd)
    path = Path.join(root, "MEMORY.md")
    state = tui(cwd: cwd) |> command("/memory") |> report_reply()
    assert [%{label: "Personal"}, %{label: "Project"} = project] = state.modal.rows
    assert screen(state) =~ "Personal"
    assert project.copy == path
    assert state.conversation.pending_context == []
    assert state.lines == []

    inspected = state |> press("down") |> press("right")
    assert screen(inspected) =~ "MEMORY.md"
    assert screen(inspected) =~ "shared"
    chosen = press(inspected, "enter")
    assert typed(chosen) == "/memory --project "
    assert screen(chosen) =~ "Project instruction"
    refute File.exists?(path)
    done = chosen |> type("Run the tests first") |> press("enter")
    assert File.read!(path) =~ "Run the tests first"
    assert [{:command, %{value: ^path}}] = done.lines
    assert [note] = done.conversation.pending_context
    assert note =~ "Run the tests first"
    refute File.exists?(Path.join(cwd, "MEMORY.md"))
  end

  test "memory follows the selected scope and omits disallowed destinations", %{tmp_dir: cwd} do
    first = tui(cwd: cwd) |> command("/memory --project") |> report_reply()
    assert hd(first.modal.rows).label == "Project"
    assert press(first, "esc").modal == nil
    refute File.exists?(Path.join(cwd, "MEMORY.md"))

    state =
      tui(
        cwd: cwd,
        command_policy: fn
          {:memory, :project, _} -> {:deny, "No project memory"}
          _ -> :allow
        end
      )

    loaded = state |> command("/memory") |> report_reply()
    assert [%{label: "Personal"}] = loaded.modal.rows
    filled = press(loaded, "enter")
    assert typed(filled) == "/memory "
    assert screen(filled) =~ "Personal instruction"
    refute screen(filled) =~ "--project"
    refute File.exists?(Path.join(cwd, "MEMORY.md"))
  end

  test "disabled personal discovery cannot fall back to the home or project file", %{tmp_dir: cwd} do
    state = TUI.new(test_mode: {80, 24}, cwd: cwd, personal_dir: :disabled)
    assert state.references.personal_dir == :disabled
    loaded = state |> command("/memory") |> report_reply()
    assert [personal, project] = loaded.modal.rows
    assert personal.label == "Personal"
    refute Map.has_key?(personal, :fill)
    refute Map.has_key?(personal, :copy)
    assert screen(loaded) =~ "unavailable"
    assert project.fill == "/memory --project "
    blocked = loaded |> press("esc") |> command("/memory Prefer small steps")
    assert screen(blocked) =~ "Personal instructions are unavailable"
    assert blocked.conversation.pending_context == []
    refute File.exists?(Path.join(cwd, "MEMORY.md"))
  end

  test "a host's personal instruction path is used for both preview and append", %{tmp_dir: dir} do
    path = Path.join(dir, "MEMORY.md")
    state = TUI.new(test_mode: {80, 24}, personal_dir: dir)
    assert state.references.personal_dir == dir
    loaded = state |> command("/memory") |> report_reply()
    assert hd(loaded.modal.rows).copy == path
    refute File.exists?(path)
    done = loaded |> press("esc") |> command("/memory Use numbered steps")
    assert File.read!(path) =~ "Use numbered steps"
    assert [{:command, %{value: ^path}}] = done.lines
  end

  test "the configured verify default is honored until a session override is set", ctx do
    {:ok, harness} =
      Harness.assemble(Harness.new(), [{Verify, enabled: false, command: "mix test"}])

    {session, provider} =
      SessionFixtures.start_session(SessionFixtures.runtime(ctx), [], harness: harness)

    state = tui(session: session)
    off = state |> command("/verify") |> report_reply()
    assert screen(off) =~ "Verify  Off"
    assert screen(off) =~ "mix test"
    assert screen(off) =~ "No check recorded"
    assert off.modal == nil
    assert [{:command, _}] = off.lines
    changed = command(state, "/verify on")
    assert_receive {:command_answer, _} = reply
    assert {:noreply, enabled} = TUI.handle_info(reply, changed)
    assert [{:command, %{label: "/verify", value: "On", hint: hint}}] = enabled.lines
    assert hint =~ "after the agent edits files"
    on = state |> command("/verify status") |> report_reply()
    assert screen(on) =~ "Verify  On"
    assert Scripted.requests(provider) == []
  end

  test "permissions opens at the current mode and only fills a possible change", ctx do
    {:ok, handle} = Permissions.new(mode: :read_only, store: Path.join(ctx.tmp_dir, "rules.json"))
    :ok = Permissions.remember(handle, "Bash(mix test)")
    state = TUI.new(test_mode: {80, 24}, permissions: handle)
    loaded = state |> command("/permissions") |> report_reply()
    assert loaded.lines == []
    assert hd(loaded.modal.rows).label == "read-only"
    assert screen(loaded) =~ "Current"
    assert screen(loaded) =~ "sandbox"
    assert screen(press(loaded, "tab")) =~ "Bash(mix test)"
    assert Permissions.mode(handle) == :read_only
    filled = loaded |> type("ask") |> press("enter")
    assert typed(filled) == "/permissions ask"
    assert Permissions.mode(handle) == :read_only
    changed = press(filled, "enter")
    assert Permissions.mode(handle) == :ask
    assert screen(changed) =~ "/permissions  ask, from the next tool call"
    assert screen(changed) =~ "commands are not sandboxed"
    assert Permissions.remembered(handle) == ["Bash(mix test)"]
  end

  test "a mode denied by the host is not offered", ctx do
    {:ok, handle} = Permissions.new(mode: :auto, store: Path.join(ctx.tmp_dir, "rules.json"))

    state =
      TUI.new(
        test_mode: {48, 16},
        permissions: handle,
        command_policy: fn
          {:set_permission_mode, "full_auto"} -> {:deny, "No"}
          _ -> :allow
        end
      )

    loaded = state |> command("/permissions") |> report_reply()
    refute Enum.any?(loaded.modal.rows, &(&1.label == "full-auto"))
    assert Enum.any?(loaded.modal.rows, &(&1.label == "ask"))
    assert press(loaded, "esc").lines == []
  end

  defmodule Local do
    @behaviour Lemieux.Contribution

    def status(_parent, _ctx),
      do: %{state: :pending, pending: 3, badge: "jobs", message: "Processing files"}

    def command(parent, name, args, _ctx) do
      send(parent, {:performed, name, args})
      %{state: :ready, message: "Finished inspection"}
    end
  end

  test "extension actions come from the live registry and fill rather than execute", ctx do
    source =
      Lemieux.Contribution.new!("files", Local, self(),
        commands: %{"peek" => :observe, "stop" => :cancel}
      )

    {session, provider} =
      SessionFixtures.start_session(SessionFixtures.runtime(ctx), [], contributions: [source])

    state =
      tui(
        session: session,
        command_policy: fn
          {:extension_command, "files", "stop", _} -> {:deny, "Cannot stop"}
          _ -> :allow
        end
      )

    loaded = state |> command("/status") |> report_reply()
    assert loaded.lines == []
    assert screen(loaded) =~ "Processing files"
    assert screen(loaded) =~ "Pending  3"
    assert screen(loaded) =~ "jobs"
    actions = press(loaded, "tab")
    assert actions.modal.tab == "Actions"
    assert length(actions.modal.rows) == 1
    filled = press(actions, "enter")
    assert typed(filled) == "/status files peek"
    refute_received {:performed, _, _}

    sent = command(filled, " path/to/file")
    assert_receive {:performed, "peek", "path/to/file"}
    assert_receive {:extension_result, _} = result
    assert {:noreply, done} = TUI.handle_info(result, sent)
    assert screen(done) =~ "Finished inspection"
    assert Scripted.requests(provider) == []
  end

  test "empty contributions give a compact answer, and unregistered verification has a remedy",
       ctx do
    {session, _} = SessionFixtures.start_session(SessionFixtures.runtime(ctx), [])
    state = tui(session: session)
    shown = state |> command("/status") |> report_reply()
    assert screen(shown) =~ "No extension status"
    assert shown.modal == nil
    missing = state |> command("/verify") |> report_reply()
    assert screen(missing) =~ "verify is not part"
    assert screen(missing) =~ "config.json"
    assert missing.modal == nil
  end

  test "browser evidence stays accessible when a skipped turn follows a previous run" do
    refs = for n <- 1..8, do: %{"locator" => "captures/tab-#{n}.png"}

    report = %{
      enabled: true,
      command: "browser checkout",
      last: %{"status" => "skipped", "reason" => "no edits"},
      previous: %{"status" => "passed", "browser" => %{"build" => "123", "artifacts" => refs}}
    }

    assert {:panel, [{"Overview", [overview]}, {"Text", [text]}]} =
             TUI.VerifyReport.present(report)

    assert {:field, "Prior", "Passed"} in overview.detail
    assert text.copy =~ "captures/tab-8.png"
    assert text.copy =~ "no edits"
  end
end
