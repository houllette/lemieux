defmodule Lemieux.TUI.DiffPanelTest do
  use ExUnit.Case, async: true
  import Lemieux.TUI.TestSupport
  alias ExRatatui.Event.{Mouse, Resize}
  alias ExRatatui.Frame
  alias Lemieux.Conversation.Command.Diff
  alias Lemieux.TUI
  alias Lemieux.TUI.DiffPanel
  alias LemieuxTest.GitFixture

  @moduletag :tmp_dir
  setup_all do
    GitFixture.seed(%{"lib/a.ex" => "before\n"})
  end

  test "status retains rename pairs and unusual filenames; previews use literal root paths",
       ctx do
    dir = GitFixture.checkout(ctx, "repo")
    GitFixture.git(dir, ["mv", "lib/a.ex", "lib/b.ex"])
    File.write!(Path.join(dir, "lib/b.ex"), "before\nafter\n")
    strange = ":(glob)'$()\nnew.txt"
    File.write!(Path.join(dir, strange), "fresh\n")
    environment = Lemieux.Environment.local()
    assert {:ok, %{files: files, omitted: 0}} = Diff.files(environment, Path.join(dir, "lib"))
    renamed = Enum.find(files, &(&1.path == "lib/b.ex"))
    assert renamed.previous == "lib/a.ex"
    assert {:ok, patch} = Diff.preview(environment, Path.join(dir, "lib"), renamed)
    assert patch =~ "+after"
    fresh = Enum.find(files, &(&1.path == strange))
    assert fresh.status == "??"
    assert {:ok, patch} = Diff.preview(environment, Path.join(dir, "lib"), fresh)
    assert patch =~ "+fresh"
    assert {:error, _reason} = Diff.preview(environment, dir, %{path: "../outside", status: "??"})
  end

  test "the command opens a navigable tree, preserves the draft, and rejects late replies", ctx do
    dir = GitFixture.checkout(ctx, "repo")
    File.write!(Path.join(dir, "lib/a.ex"), "after\n")
    tasks = start_supervised!({Task.Supervisor, []})

    state =
      TUI.new(test_mode: {80, 24}, cwd: dir, task_supervisor: tasks)
      |> sized()
      |> command("/diff")

    assert %{kind: :diff, token: token, loading?: true} = state.modal
    assert_receive {:diff_files, ^token, {:ok, _result}} = reply
    assert {:noreply, state} = TUI.handle_info(reply, state)
    assert state.modal.tree.options.walk == false
    refute Enum.any?(state.lines, &match?({:you, "/diff"}, &1))
    assert screen(state) =~ "a.ex"
    assert {:noreply, narrow} = TUI.handle_event(%Resize{width: 48, height: 16}, state)
    footer = screen_at(narrow, %Frame{width: 48, height: 16})
    assert footer =~ "[Enter Patch]  Esc close · ↑↓ move"
    refute footer =~ "←→ folde…"
    state = press(state, "enter")
    assert state.modal.view == :preview
    pending = state.modal.pending
    assert_receive {:diff_preview, ^pending, {:ok, patch}} = preview
    assert patch =~ "+after"
    assert {:noreply, state} = TUI.handle_info(preview, state)
    assert screen(state) =~ "+after"
    state = press(state, "tab")
    assert state.modal.view == :tree
    state = press(state, "q") |> type("my draft") |> DiffPanel.open()
    token = state.modal.token
    assert_receive {:diff_files, ^token, {:ok, _}} = reopened
    assert {:noreply, state} = TUI.handle_info(reopened, state)
    assert typed(state) == "my draft"
    state = state |> press("down") |> press("q")
    assert state.modal == nil
    assert typed(state) == "my draft"
    assert DiffPanel.answer(state, reply) == state
    assert DiffPanel.answer(state, preview) == state
  end

  test "narrow and short panels stay inside the terminal; resize adjusts tree scrolling" do
    files = for i <- 1..40, do: %{path: "lib/測試#{i}.ex", status: " M"}
    {state, token} = waiting()

    state = DiffPanel.answer(state, {:diff_files, token, {:ok, %{files: files, omitted: 3}}})
    assert state.modal.notice == "40 files · 3 omitted"
    assert {:noreply, fallback} = DiffPanel.key(key("down"), put_in(state.modal.tree, nil))
    assert fallback.modal.selected == Enum.at(fallback.modal.files, 1).tree_path

    for {width, height} <- [{1, 1}, {20, 8}, {42, 17}, {100, 30}] do
      assert {:noreply, resized} = TUI.handle_event(%Resize{width: width, height: height}, state)
      area = TUI.Takeover.area(TUI.Screen.panes(resized), 104)
      assert resized.modal.tree.rows == max(min(area.height - 4, 100), 4)

      for {_widget, rect} <- DiffPanel.render(resized, TUI.Screen.panes(resized)) do
        assert rect.x >= 0 and rect.y >= 0
        assert rect.x + rect.width <= width
        assert rect.y + rect.height <= height
      end

      assert is_list(TUI.render(resized, %Frame{width: width, height: height}))
    end
  end

  test "tree and plain navigation keep long or escaped filenames distinct" do
    {state, token} = waiting()
    prefix = String.duplicate("a", 230)
    files = for name <- ["x\e", prefix <> "1", prefix <> "2"], do: %{path: name, status: " M"}
    state = DiffPanel.answer(state, {:diff_files, token, {:ok, %{files: files, omitted: 0}}})
    [first, second, last] = state.modal.files
    assert first.display == "x\\x1B"
    assert second.tree_path != last.tree_path
    assert String.length(second.tree_path) < 221
    assert last.path == prefix <> "2"
    assert press(state, "down").modal.selected != first.tree_path
    assert press(state, "z").modal.selected == first.tree_path
    fallback = put_in(state.modal.tree, nil)
    assert press(fallback, "end").modal.selected == last.tree_path
    assert press(fallback, "page_down").modal.selected == last.tree_path
    previous = fallback |> press("end") |> press("up")
    assert previous.modal.selected == second.tree_path
    assert press(fallback, "page_up").modal.selected == first.tree_path
    assert press(fallback, "home").modal.selected == first.tree_path
    assert press(fallback, "z").modal.selected == first.tree_path
  end

  test "a whitespace-sensitive Git path uses a literal list rather than a normalized cursor" do
    {state, token} = waiting()
    files = for name <- ["file", " file"], do: %{path: name, status: " M"}

    state =
      DiffPanel.answer(sized(state), {:diff_files, token, {:ok, %{files: files, omitted: 0}}})

    assert is_nil(state.modal.tree)
    assert state.modal.selected == "file [M]"
    next = press(state, "down")
    assert next.modal.selected == " file [M]"
    assert screen_at(next, %Frame{width: 80, height: 24}) =~ "›  file [M]"
  end

  test "a painted tree row and the plain list select the same file, including after resize" do
    {state, token} = waiting()
    files = for n <- 101..145, do: %{path: "lib/foo#{n}.ex", status: " M"}

    state =
      DiffPanel.answer(sized(state), {:diff_files, token, {:ok, %{files: files, omitted: 0}}})

    for candidate <- [state, put_in(state.modal.tree, nil)] do
      frame = %Frame{width: 80, height: 24}
      cell = label_cell(painted_cells(candidate, frame), "foo103.ex")
      click = %Mouse{kind: "down", button: "left", x: cell.col, y: cell.row}
      assert {:noreply, selected} = TUI.handle_event(click, candidate)
      assert selected.modal.selected == "lib/foo103.ex [M]"
      assert {:noreply, next} = TUI.handle_event(%{click | kind: "scroll_down"}, selected)
      assert next.modal.selected == "lib/foo106.ex [M]"
      assert {:noreply, narrow} = TUI.handle_event(%Resize{width: 36, height: 12}, next)
      last = press(narrow, "end")
      assert screen_at(last, %Frame{width: 36, height: 12}) =~ "foo145.ex"
      assert last.modal.selected == "lib/foo145.ex [M]"
      assert {:noreply, tiny} = TUI.handle_event(%Resize{width: 15, height: 5}, last)
      assert press(tiny, "enter").modal.view == :tree
    end
  end

  test "a scrolled patch returns to the selected file, ignoring any late patch" do
    {state, token} = waiting()
    result = %{files: [%{path: "lib/foo.ex", status: " M"}], omitted: 0}
    state = DiffPanel.answer(sized(state), {:diff_files, token, {:ok, result}})
    preview = %{state.modal | view: :preview, offset: 60, pending: token}
    tree = press(%{state | modal: preview}, "left")
    assert tree.modal.view == :tree
    assert tree.modal.offset == 0
    assert screen_at(tree, %Frame{width: 80, height: 24}) =~ "foo.ex"
    assert DiffPanel.answer(tree, {:diff_preview, token, {:ok, "stale"}}) == tree
  end

  test "preview navigation clamps to the visible patch and ignores pasted input" do
    {state, token} = waiting()
    state = put_in(state.modal.view, :preview)
    state = put_in(state.modal.pending, token)
    text = Enum.map_join(1..150, "\n", &"+row #{&1}")
    state = DiffPanel.answer(state, {:diff_preview, token, {:ok, text}})
    assert press(state, "up").modal.offset == 0
    assert press(state, "down").modal.offset == 1
    page = press(state, "page_down")
    assert page.modal.offset > 1
    assert press(page, "page_up").modal.offset == 0
    last = press(page, "end")
    assert last.modal.offset > page.modal.offset
    assert press(last, "down").modal.offset == last.modal.offset
    assert press(last, "z").modal.offset == last.modal.offset
    assert press(last, "home").modal.offset == 0
    assert {:noreply, ^last} = DiffPanel.paste(%ExRatatui.Event.Paste{content: "ignored"}, last)
  end

  test "an empty or failed diff request cannot open a phantom file" do
    {state, token} = waiting()
    failed = DiffPanel.answer(state, {:diff_files, token, {:error, "unavailable"}})
    assert failed.modal.notice == "unavailable"
    refute failed.modal.loading?
    empty = DiffPanel.answer(state, {:diff_files, token, {:ok, %{files: [], omitted: 0}}})
    assert empty.modal.notice =~ "No changes"
    assert press(empty, "enter").modal.view == :tree
    pending = put_in(state.modal.pending, token)
    failure = DiffPanel.answer(pending, {:diff_preview, token, {:error, "deleted"}})
    assert failure.modal.pending == nil
    assert failure.modal.preview == [{:lmx, "deleted"}]
  end

  defp waiting do
    state = tui()
    token = make_ref()

    modal = %{
      kind: :diff,
      session: state.session,
      token: token,
      files: [],
      loading?: true,
      tree: nil,
      selected: nil,
      view: :tree,
      preview: [],
      pending: nil,
      offset: 0,
      notice: "reading"
    }

    {%{state | modal: modal}, token}
  end
end
