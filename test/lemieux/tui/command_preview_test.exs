defmodule Lemieux.TUI.CommandPreviewTest do
  use ExUnit.Case, async: true
  import Lemieux.TUI.TestSupport

  alias Lemieux.Providers.Scripted
  alias Lemieux.{Session, TUI}
  alias Lemieux.TUI.ReviewReport
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    {session, provider} =
      SessionFixtures.start_session(SessionFixtures.runtime(tmp), [Scripted.complete("hi")])

    state =
      tui(
        clock: fn -> 0 end,
        session: session,
        id: Session.id(session),
        cwd: tmp,
        feedback_opts: [sessions_dir: Path.join(tmp, "sessions")]
      )

    %{state: state, provider: provider, exports: Path.join(tmp, "exports")}
  end

  test "a stored report groups evidence by priority and keeps an exact copy of the original",
       %{state: state} do
    findings =
      for {priority, path} <- [{"P3", "other.ex"}, {"P1", "auth.ex"}] do
        %{
          "severity" => priority,
          "file" => path,
          "line" => 19,
          "explanation" => "Missing check",
          "evidence" => ["  if active\n    send()"]
        }
      end

    report = %{
      "target" => "staged",
      "status" => "validated",
      "value" => %{"summary" => "Two issues", "findings" => findings},
      "diff_sha256" => "abc"
    }

    raw = [{:model, JSON.encode!(report["value"])}]
    assert [{:command, result}] = ReviewReport.project(raw, report)
    assert result.value == "staged · 2 findings"
    assert {"Summary", "Two issues"} in result.fields
    assert {"First", "P1 · auth.ex:19 · Missing check"} in result.fields
    assert result.hint =~ "Model reported"
    assert result.hint =~ "/review report"

    shown = ReviewReport.open(state, report)
    assert screen(shown) =~ "staged · 2 findings"
    assert shown.lines == []
    list = press(shown, "tab")
    assert hd(list.modal.rows).label == "P1 · auth.ex:19"
    assert screen(list) =~ "Missing check"
    assert screen(list) =~ "send()"
    assert [found] = type(list, "other").modal.rows
    assert found.label == "P3 · other.ex:19"
    assert [raw] = press(list, "tab").modal.rows
    assert JSON.decode!(raw.copy) == report

    failed = ReviewReport.open(state, %{"status" => "invalid", "reason" => "invalid_json"})
    assert screen(failed) =~ "invalid_json"
    refute screen(failed) =~ "0 findings"
    assert press(failed, "tab").modal.tab == "Raw JSON"
  end

  test "only the matching validated review can replace a model's JSON on screen" do
    answer = [{:model, ~s({"summary":"OK",)}, {:model, ~s("findings":[]})}]
    value = %{"summary" => "OK", "findings" => []}
    report = %{"status" => "validated", "value" => value, "target" => "working"}

    assert [{:command, %{value: "working · 0 findings"}}] = ReviewReport.project(answer, report)
    assert ReviewReport.project(answer, %{report | "status" => "invalid"}) == answer
    assert ReviewReport.project(answer, put_in(report, ["value", "summary"], "Bad")) == answer
    assert ReviewReport.project([{:model, "Not JSON"}], report) == [{:model, "Not JSON"}]
    mixed = [{:lmx, "Something else"} | answer]
    assert ReviewReport.project(mixed, report) == mixed
    assert ReviewReport.project([], report) == []
  end

  test "export freezes the destination for review and never writes on cancel or repeat", %{
    state: state,
    exports: dir
  } do
    shown = command(state, "/export")
    assert shown.modal.kind == :inspector
    assert screen(shown) =~ "Markdown"
    assert shown.lines == []
    assert {:noreply, ^shown} = TUI.handle_event(%{key("enter") | kind: "repeat"}, shown)
    assert press(shown, "esc").modal == nil
    refute File.exists?(dir)

    open = command(state, "/export") |> press("right")
    assert %{run: {{:export, path}, "Save"}} = hd(open.modal.rows)
    assert Path.dirname(path) == dir
    assert Path.extname(path) == ".md"
    assert press(open, "enter").modal == nil
    assert_receive {:export_result, {:ok, ^path}}
    assert File.exists?(path)
  end

  test "choosing an export destination explains the empty field before any write", %{
    state: state,
    exports: dir
  } do
    filled = state |> command("/export") |> press("down") |> press("enter")
    assert typed(filled) == "/export "
    assert screen(filled) =~ "/export notes/session.md"
    refute File.exists?(dir)
  end

  test "a selected target is checked again at the time of use", %{state: state, exports: dir} do
    preview = command(state, "/export") |> press("right")

    policy = fn
      {:export, path} when is_binary(path) -> {:deny, "This destination is locked"}
      _ -> :allow
    end

    denied = put_in(preview.tool_choices.command_policy, policy) |> press("enter")
    assert screen(denied) =~ "This destination is locked"
    refute File.exists?(dir)

    stale = command(state, "/export") |> press("right")
    closed = press(%{stale | id: "01DIFFERENT"}, "enter")
    assert closed.modal == nil
    assert screen(closed) =~ "Session changed"
    refute File.exists?(dir)
  end

  test "reflection does not start a turn or mark a mode while browsing", %{
    state: state,
    provider: provider
  } do
    shown = command(state, "/reflect")
    refute shown.conversation.busy?
    assert shown.conversation.reflecting == nil
    assert screen(shown) =~ "Assessment"
    assert screen(press(shown, "down")) =~ "feedback"
    assert press(shown, "esc").lines == []
    assert Scripted.requests(provider) == []
  end

  test "a clipped confirmation cannot start a request after a window resize", %{
    state: state,
    provider: provider
  } do
    shown = state |> command("/reflect") |> press("down") |> press("right")
    narrow = %ExRatatui.Event.Resize{width: 22, height: 24}
    assert {:noreply, small} = TUI.handle_event(narrow, shown)
    assert screen_at(small, %ExRatatui.Frame{width: 22, height: 24}) =~ "Enlarge"
    assert press(small, "enter").modal == shown.modal
    assert Scripted.requests(provider) == []
    assert {:noreply, restored} = TUI.handle_event(%{narrow | width: 80}, small)
    assert screen(restored) =~ "Ask and record"
  end

  test "the viewer keeps control bytes out of display text while preserving exact source", %{
    state: state
  } do
    source = "界\e[31m\n  á\a"

    row = %{
      label: "Name\a",
      summary: "Help\e",
      copy: source,
      detail: [{:focus, "About\e"}, {:field, "ID\a", "42\e"}, {:raw, source}]
    }

    panel = TUI.Inspector.open(state, "Report", [{"Info", [row, row]}])
    text = screen(panel)
    refute String.contains?(text, ["\a", "\e"])
    assert text =~ "Name?"
    assert text =~ "界?[31m"
    assert text =~ "42?"
    assert hd(panel.modal.rows).copy == source
  end

  test "review targets explain model use, offer editable revisions and skip denied actions", %{
    state: state,
    provider: provider
  } do
    state =
      put_in(state.tool_choices.command_policy, fn
        {:review, "staged"} -> {:deny, "No staging area"}
        _ -> :allow
      end)

    shown = command(state, "/review")
    assert shown.modal.title == "Review"
    assert hd(shown.modal.rows).label == "Working tree"
    refute Enum.any?(shown.modal.rows, &(&1.label == "Staged"))
    assert screen(shown) =~ "model"
    filled = shown |> press("down") |> press("enter")
    assert typed(filled) == "/review commit "
    assert screen(filled) =~ "/review commit HEAD"
    assert screen(filled) =~ "model"
    assert filled.lines == []
    assert filled.modal == nil
    assert Scripted.requests(provider) == []
  end
end
