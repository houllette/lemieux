defmodule Lemieux.Conversation.Command.HelpTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias Lemieux.Conversation.Command.Help
  alias Lemieux.Conversation.Command.Permissions
  alias Lemieux.Conversation.Dispatch

  doctest Help

  describe "the terminal UI's /help" do
    # It printed the key map's grammar: "back_tab, shift-back_tab  cycle
    # mode" and "page_up  page up".
    test "names keys as a person says them" do
      keys = tui() |> command("/help") |> press("tab")
      text = Enum.map_join(keys.modal.rows, "\n", &"#{&1.label} #{&1.summary}")
      assert text =~ ~r/shift-tab\s+switch tabs in a menu or cycle permission modes/
      assert text =~ "--permission-mode ask"
      assert text =~ ~r/page up\s+page up in a menu or the transcript/
      assert text =~ ~r/page down\s+page down in a menu or the transcript/
      refute text =~ "back_tab"
      refute text =~ "page_up"
    end

    test "keeps the docs and support destinations on the Links tab" do
      links = tui() |> command("/help") |> press("back_tab")
      assert links.modal.tab == "Links"

      assert Enum.map(links.modal.rows, &{&1.label, &1.summary}) == [
               {"Docs", "https://hexdocs.pm/lemieux"},
               {"Issues", "https://github.com/houllette/lemieux/issues"},
               {"Questions", "https://github.com/houllette/lemieux/discussions"}
             ]
    end
  end

  describe "with permissions off" do
    test "shift-tab says how to turn them on" do
      state = press(tui(), "back_tab")

      assert state.terminal.feedback.text =~ "permissions are off"
      assert state.terminal.feedback.text =~ "--permission-mode ask"
    end

    test "/permissions names the flag before the config key" do
      unused = fn said, _other -> said end

      host =
        Dispatch.new(
          say: fn said, text -> [text | said] end,
          write: unused,
          fold: unused,
          run: unused,
          react: unused,
          permissions: nil
        )

      [text] = Permissions.perform([], host, :permissions_status)

      assert text =~ "permissions are off in this session"
      assert text =~ "start lmx with --permission-mode ask to be asked first"
      assert text =~ "\"permissions\" in ~/.lmx/config.json"
    end
  end

  describe "key_label/1" do
    test "leaves modifiers and plain keys as they are" do
      assert Help.key_label("ctrl-c") == "ctrl-c"
      assert Help.key_label("alt-1") == "alt-1"
      assert Help.key_label("ctrl-shift-back_tab") == "ctrl-shift-tab"
      assert Help.key_label("ctrl-back_tab") == "ctrl-shift-tab"
    end

    # `_` and `-` are keys too; only a named key's underscores are spaces.
    test "a punctuation key keeps its character" do
      assert Help.key_label("_") == "_"
      assert Help.key_label("ctrl--") == "ctrl--"
      assert Help.key_label("alt-caps_lock") == "alt-caps lock"
    end
  end
end
