if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Pastes do
    @moduledoc """
    Large pastes in the main composer. The native editor holds the short
    labels. Only the ranges we inserted carry text, so a literal label or
    another paste of the same length cannot stand in for someone else's text.

    Offsets are bytes in the displayed draft. The editor reports a logical
    line and a code-point column, and the labels themselves are ASCII.
    """

    alias Lemieux.TUI
    alias Lemieux.TUI.Editor
    alias Lemieux.TUI.Flash

    @threshold 1_000
    @repeat_ms 750

    @typep item :: {non_neg_integer(), non_neg_integer(), String.t()}
    @type t :: %{
            draft: String.t(),
            items: [item()],
            repeat: {item(), integer()} | nil,
            cursor: non_neg_integer(),
            anchor: non_neg_integer() | nil,
            yank: {String.t(), [item()]} | nil,
            undo: [{non_neg_integer(), [item()]}],
            redo: [{non_neg_integer(), [item()]}]
          }

    @doc "The source for submission, staging and external editing."
    @spec text(state :: TUI.t()) :: String.t()
    def text(state) do
      draft = ExRatatui.textarea_get_value(state.input)

      case state.terminal.pastes do
        %{draft: ^draft, items: items} -> expand(draft, items)
        _ -> draft
      end
    end

    @doc "Reveal a command in full before it can run or go into the queue."
    @spec dispatch(state :: TUI.t(), send_input :: (String.t(), TUI.t() -> reply)) ::
            reply | {:noreply, TUI.t()}
          when reply: term()
    def dispatch(state, send_input) do
      source = text(state)

      if match?(%{items: [_ | _]}, state.terminal.pastes) and
           String.starts_with?(String.trim_leading(source), ["!", "/"]) do
        :ok = Editor.replace(state.input, source)
        {:noreply, state |> clear() |> Flash.show("review the expanded command before sending")}
      else
        send_input.(source, state)
      end
    end

    defp expand(draft, items) do
      {parts, offset} =
        Enum.map_reduce(items, 0, fn {first, last, text}, offset ->
          {[binary_part(draft, offset, first - offset), text], last}
        end)

      IO.iodata_to_binary([parts, binary_part(draft, offset, byte_size(draft) - offset)])
    end

    @doc false
    @spec clear(state :: TUI.t()) :: TUI.t()
    def clear(state), do: put_in(state.terminal.pastes, nil)

    @doc false
    @spec sync(state :: TUI.t(), draft :: String.t()) :: TUI.t()
    def sync(%{terminal: %{pastes: nil}} = state, _draft), do: state
    def sync(%{terminal: %{pastes: %{draft: same}}} = state, same), do: state
    def sync(state, _draft), do: changed(state)

    @doc "Keeps indentation and trailing lines of large prompts after the command parser trims its input."
    @spec authored(text :: String.t()) :: String.t()
    def authored(text),
      do: if(String.length(text) > @threshold, do: text, else: String.trim(text))

    @doc "Pastes from the terminal, expanding an immediately repeated paste in place."
    @spec insert(state :: TUI.t(), content :: String.t()) :: TUI.t()
    def insert(state, content) do
      count = String.length(content)
      now = state.clock.()

      case repeat(state) do
        {{first, last, ^content}, until} when now <= until ->
          select(state.input, "left", last - first)
          insert_text(state, content)

        _ when count > @threshold ->
          insert_marker(state, content, count, now)

        _ ->
          insert_text(state, content)
      end
    end

    defp repeat(
           %{terminal: %{pastes: %{repeat: {{_, last, _}, _} = repeat, draft: draft}}} = state
         ) do
      if ExRatatui.textarea_get_value(state.input) == draft and cursor(state.input, draft) == last,
        do: repeat
    end

    defp repeat(_state), do: nil

    defp insert_marker(state, content, count, now) do
      number = Regex.replace(~r/(\d)(?=(\d{3})+$)/, Integer.to_string(count), "\\1,")
      label = "[#{number} Characters]"
      state = insert_text(state, label)
      draft = ExRatatui.textarea_get_value(state.input)
      last = cursor(state.input, draft)
      item = {last - byte_size(label), last, content}

      data =
        state.terminal.pastes ||
          %{
            draft: draft,
            items: [],
            cursor: last,
            anchor: nil,
            repeat: nil,
            yank: nil,
            undo: [],
            redo: []
          }

      items = Enum.sort([item | data.items])
      put_in(state.terminal.pastes, %{data | items: items, repeat: {item, now + @repeat_ms}})
    end

    defp insert_text(state, content) do
      :ok = ExRatatui.textarea_insert_str(state.input, content)
      reconcile(state, nil, false, {:insert, byte_size(content)})
    end

    @doc "Apply a native edit, moving or selecting across a whole label in one keypress."
    @spec key(state :: TUI.t(), code :: String.t(), modifiers :: [String.t()]) :: TUI.t()
    def key(state, code, modifiers) do
      action = action(code, modifiers -- ["shift", "super", "meta", "hyper"])
      {code, modifiers} = deletion(state, code, modifiers, action)
      :ok = ExRatatui.textarea_handle_key(state.input, code, modifiers)
      reconcile(state, code, "shift" in modifiers, action)
    end

    # These are the native editor bindings after Composer remaps Ctrl-U and Ctrl-Z.
    defp action("u", ["ctrl"]), do: :undo
    defp action("r", ["ctrl"]), do: :redo
    defp action("x", ["ctrl"]), do: :cut
    defp action("c", ["ctrl"]), do: :copy
    defp action("y", ["ctrl"]), do: :yank
    defp action(key, ["ctrl"]) when key in ["j", "k"], do: :line
    defp action("w", ["ctrl"]), do: :word
    defp action(key, ["alt"]) when key in ["h", "d", "delete", "backspace"], do: :word
    defp action(key, ["ctrl"]) when key in ["h", "d"], do: :char
    defp action(key, []) when key in ["backspace", "delete"], do: :char
    defp action(<<_::utf8>> = key, []), do: {:insert, byte_size(key)}
    defp action(_key, _mods), do: :edit

    defp deletion(
           %{terminal: %{pastes: %{anchor: nil, items: [_ | _]} = data}} = state,
           code,
           mods,
           action
         )
         when action in [:word, :char] do
      pos = data.cursor
      left? = code in ["backspace", "h", "w"]
      size = if action == :word, do: word_size(data.draft, pos, left?, code, mods), else: 1
      {a, b} = if left?, do: {pos - size, pos}, else: {pos, pos + size}

      case Enum.find(data.items, fn {first, last, _} -> first < b and last > a end) do
        {first, last, _} ->
          span = binary_part(data.draft, min(first, pos), max(last, pos) - min(first, pos))

          select(
            state.input,
            if(left?, do: "left", else: "right"),
            length(String.codepoints(span))
          )

          if action == :word, do: {"x", ["ctrl"]}, else: {"backspace", []}

        nil ->
          {code, mods}
      end
    end

    defp deletion(_state, code, mods, _action), do: {code, mods}

    # Word deletion can cross whitespace and stop inside a bracket. Ask
    # the native editor how far it would go without touching the real undo
    # stack or reimplementing its word boundaries here.
    defp word_size(draft, pos, left?, code, mods) do
      scratch = ExRatatui.textarea_new()

      if left? do
        :ok = ExRatatui.textarea_insert_str(scratch, binary_part(draft, 0, pos))
      else
        :ok =
          ExRatatui.textarea_set_value(scratch, binary_part(draft, pos, byte_size(draft) - pos))
      end

      :ok = ExRatatui.textarea_handle_key(scratch, code, mods)
      size = if left?, do: pos, else: byte_size(draft) - pos
      size - byte_size(ExRatatui.textarea_get_value(scratch))
    end

    defp select(input, direction, count), do: move(input, direction, count, true)

    defp move(input, direction, count, selecting?) do
      mods = if selecting?, do: ["shift"], else: []
      Enum.each(1..count//1, fn _ -> ExRatatui.textarea_handle_key(input, direction, mods) end)
    end

    @doc "Reconcile a native insertion or snap a keyboard or mouse move to a marker boundary."
    @spec changed(state :: TUI.t(), code :: String.t() | nil, selecting? :: boolean()) :: TUI.t()
    def changed(state, code \\ nil, selecting? \\ false),
      do: reconcile(state, code, selecting?, :edit)

    defp reconcile(%{terminal: %{pastes: nil}} = state, _code, _selecting?, _action), do: state

    defp reconcile(state, code, selecting?, action) do
      data = state.terminal.pastes
      draft = ExRatatui.textarea_get_value(state.input)
      pos = cursor(state.input, draft)
      updated = edit(data, draft, pos, action)
      pos = snap(state.input, updated.items, pos, code, selecting?)
      anchor = if data.draft == draft, do: selection(data, pos, code, selecting?)
      put_in(state.terminal.pastes, %{updated | repeat: nil, cursor: pos, anchor: anchor})
    end

    # An arrow at the edge of the buffer does not cancel a native
    # selection. Moving back to the anchor leaves an empty one.
    defp selection(data, pos, _code, true) do
      anchor = data.anchor || data.cursor
      if anchor != pos, do: anchor
    end

    defp selection(%{cursor: pos} = data, pos, code, false)
         when code in ["left", "right", "up", "down", "b", "f", "p", "n"],
         do: data.anchor

    defp selection(_data, _pos, _code, false), do: nil

    defp snap(input, items, pos, code, selecting?) do
      case Enum.find(items, fn {a, b, _} -> a < pos and pos < b end) do
        {a, b, _} ->
          left? = code in ["left", "up", "b"] or (is_nil(code) and pos - a <= b - pos)

          if left? do
            move(input, "left", pos - a, selecting?)
            a
          else
            move(input, "right", b - pos, selecting?)
            b
          end

        nil ->
          pos
      end
    end

    # The native history holds 50 edits. Keep just the item lists and sizes
    # alongside it. The editor records replacing a selection as two edits,
    # even when two different pastes display exactly the same label.
    defp edit(%{draft: draft, anchor: anchor} = data, draft, _pos, :copy) when not is_nil(anchor),
      do: capture(data, min(anchor, data.cursor), max(anchor, data.cursor))

    defp edit(%{draft: draft} = data, draft, _pos, action)
         when not is_tuple(action) and action != :yank, do: data

    defp edit(%{undo: [{size, items} | rest]} = data, draft, _pos, :undo)
         when byte_size(draft) == size,
         do: %{data | draft: draft, items: items, undo: rest, redo: remember(data, data.redo)}

    defp edit(%{redo: [{size, items} | rest]} = data, draft, _pos, :redo)
         when byte_size(draft) == size,
         do: %{data | draft: draft, items: items, redo: rest, undo: remember(data, data.undo)}

    # Before the first marker there is no metadata to restore, but the
    # editor can still redo the edits leading up to it.
    defp edit(data, draft, _pos, :undo),
      do: %{data | draft: draft, items: [], undo: [], redo: remember(data, data.redo)}

    defp edit(data, draft, pos, action) do
      # Bytes after the new cursor are untouched. Clamp the prefix to that
      # boundary so two adjacent identical labels keep their own identities.
      limit = byte_size(data.draft) - (byte_size(draft) - pos)
      first = start_offset(data, draft, pos, limit, action)
      data = maybe_capture(data, first, limit, action)
      removed = splice(data, first, limit, 0, byte_size(data.draft))
      updated = splice(removed, first, first, pos - first, byte_size(draft) - (pos - first))
      items = maybe_yank(updated, first, pos, draft, action)
      %{updated | draft: draft, items: items}
    end

    defp start_offset(_data, _draft, pos, _limit, {:insert, size}), do: pos - size

    defp start_offset(%{anchor: a, cursor: b}, _draft, pos, limit, _) when not is_nil(a),
      do: min(min(a, b), min(pos, limit))

    defp start_offset(data, draft, pos, limit, _),
      do: min(:binary.longest_common_prefix([data.draft, draft]), min(pos, limit))

    defp splice(data, same, same, 0, _before), do: data

    defp splice(data, from, to, size, before) do
      delta = size - (to - from)

      items =
        Enum.flat_map(data.items, fn
          {_, last, _} = item when last <= from -> [item]
          {first, last, text} when first >= to -> [{first + delta, last + delta, text}]
          _removed -> []
        end)

      %{data | items: items, undo: remember(data.items, before, data.undo), redo: []}
    end

    defp remember(data, stack), do: remember(data.items, byte_size(data.draft), stack)
    defp remember(items, size, stack), do: [{size, items} | Enum.take(stack, 49)]

    # A regular selection deletion leaves the native yank buffer alone.
    # A word or line kill updates it except when merely joining two lines.
    defp maybe_capture(data, first, limit, :cut), do: capture(data, first, limit)

    defp maybe_capture(%{anchor: nil} = data, first, limit, action)
         when action in [:line, :word] do
      if binary_part(data.draft, first, limit - first) == "\n",
        do: data,
        else: capture(data, first, limit)
    end

    defp maybe_capture(data, _first, _limit, _action), do: data

    defp capture(data, first, limit) do
      items =
        for {a, b, text} <- data.items, a >= first, b <= limit, do: {a - first, b - first, text}

      yank = if items != [], do: {binary_part(data.draft, first, limit - first), items}
      %{data | yank: yank}
    end

    defp maybe_yank(%{yank: {label, items}} = data, first, pos, draft, :yank) do
      if binary_part(draft, first, pos - first) == label do
        placed = for {a, b, text} <- items, do: {a + first, b + first, text}
        Enum.sort(placed ++ data.items)
      else
        data.items
      end
    end

    defp maybe_yank(data, _first, _pos, _draft, _action), do: data.items

    defp cursor(input, draft) do
      {row, column} = ExRatatui.textarea_cursor(input)
      {before, [line | _]} = Enum.split(String.split(draft, "\n"), row)
      prefix = line |> String.codepoints() |> Enum.take(column)
      IO.iodata_length([before, prefix]) + row
    end
  end
end
