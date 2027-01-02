# Like `Lemieux.TUI`, this adapter exists only when the optional terminal UI
# dependency does. Keeping the guard here prevents the library's core from
# acquiring a dependency on a Rust NIF that embedders did not ask for.
if Code.ensure_loaded?(ExRatatui.Text.Line) do
  defmodule Lemieux.TUI.RichText do
    @moduledoc """
    Turns transcript rows into wrapped `ExRatatui` rich text.

    Model rows understand a deliberately small inline vocabulary: bold,
    italic, and inline code. It is small because this module also owns exact
    wrapping; pretending to implement all of Markdown would create a second,
    subtly different Markdown renderer beside `ExRatatui.Widgets.Markdown`.
    The block vocabulary — headings, quotes, rules, list items, fenced code
    and tables — is `Lemieux.TUI.Blocks`'s to recognise and this module's to
    draw, and every block row here has an exact height for the same reason
    every other row does: `Lemieux.TUI.Window` pins the viewport by counting
    rows, and a renderer that could not say how tall a row is would make the
    pane drift while the model streams.

    User input is always literal. Rendering what somebody typed as markup
    would make the transcript differ from the text actually sent to the
    session. Lemieux's own rows use semantic colours so questions, tool
    activity, and errors can be found without reading every line.

    ## Colours come from a theme

    Every colour is a slot of `Lemieux.TUI.Theme`, named by what the row
    means rather than by hue, so the transcript stays legible across palettes:
    an edit is `theme.tools.edit` on a dark terminal, a light one, or none. The
    default is the palette the screen has always drawn. Callers that pass no
    theme get it.

    ## Copying stays clean

    Terminal-native selection copies cells exactly as drawn, so nothing here
    puts a glyph beside code that would end up in a pasted command: a code
    row is tinted, not gutter-marked, and starts in the first column.
    """

    alias ExRatatui.Style
    alias ExRatatui.Text.{Line, Span}
    alias Lemieux.Context
    alias Lemieux.TUI.A2UI.Layout, as: A2UILayout
    alias Lemieux.TUI.Art
    alias Lemieux.TUI.Blocks
    alias Lemieux.TUI.CommandResult
    alias Lemieux.TUI.Diagrams
    alias Lemieux.TUI.Notices
    alias Lemieux.TUI.RichText.Inline
    alias Lemieux.TUI.RichText.Table
    alias Lemieux.TUI.RichText.Wrap
    alias Lemieux.TUI.Snippets
    alias Lemieux.TUI.Theme
    alias Lemieux.TUI.TodoText
    alias Lemieux.TUI.Width

    @typedoc """
    A part of the context window, as `/context` colours it.

    The keys are `Lemieux.Context.composition/2`'s, and the mapping to
    colours is here rather than there because a token count has no colour —
    only a screen does.
    """
    @type context_key :: :system | :tools | :conversation | :sent | :output | :free

    @typedoc """
    One delegated child, as its own row.

    `activity` is the last tool it announced and `count` how many times in a
    row, so a stuck scout is one line with a number rather than a screenful
    of identical reads. `text` is that call rendered for a person. `tokens`
    is cumulative reported usage, including caches, rather than context size;
    nil means usage has not been reported.
    """
    @type child :: %{
            optional(:tokens) => non_neg_integer() | nil,
            id: String.t(),
            name: String.t(),
            kind: String.t() | nil,
            goal: String.t() | nil,
            status: String.t(),
            activity: String.t() | nil,
            count: pos_integer(),
            text: String.t() | nil
          }

    @typedoc "A transcript row that can be stored and rendered."
    @type transcript_row ::
            {:lmx
             | :you
             | :space
             | :summary
             | :notice
             | :interrupted
             | :hook, String.t()}
            | {:summary, [String.t()]}
            | {:command, CommandResult.result()}
            | {:you, :first | :body | :last, String.t()}
            | {:verification, term(), String.t()}
            | {:handoff, :task | :review | :settled, String.t()}
            | {:bug_hint | :bug_summary, String.t(), String.t()}
            | {:compacting, reference(), String.t()}
            | {:compact_space, reference()}
            | {:compact_result, String.t()}
            | {:steer, :pending | :sent | :not_sent | :revoked, String.t()}
            | {:assistant_start, String.t()}
            | Blocks.row()
            | {:subagent_child, child()}
            | {:subagent_summary, String.t(), String.t()}
            | {:context_bar, [{context_key(), float()}]}
            | {:context_key, [{context_key(), String.t()}]}
            | Lemieux.TUI.ToolText.row()
            | {:notice_box, reference(), [Notices.item()]}
            | {:background_result, map()}

    @typedoc "A transcript row or the live activity drawn below it."
    @type row :: transcript_row() | {:activity, String.t(), String.t()}

    @doc """
    Renders rows as rich-text lines no wider than `width` visible graphemes.

    Wrapping happens after inline markers have been removed, and styles are
    carried across a wrap. Unclosed markers are rendered literally.
    """
    @spec lines(rows :: [row()], width :: pos_integer(), theme :: Theme.t()) :: [Line.t()]
    def lines(rows, width, theme \\ Theme.default())

    def lines(rows, width, %Theme{} = theme)
        when is_list(rows) and is_integer(width) and width > 0 do
      Enum.flat_map(rows, fn
        {:assistant_start, _id} ->
          []

        {:notice_box, _id, items} ->
          Notices.lines(items, width, theme)

        {:command, result} ->
          CommandResult.lines(result, width, theme)

        {:summary, text} ->
          summary(text, width, theme)

        {:you, text} ->
          message(:single, text, width, theme)

        {:you, edge, text} ->
          message(edge, text, width, theme)

        {:notice, text} ->
          notice(text, width, theme)

        {:background_result, result} ->
          task_result(result, width, theme)

        {:tool_task, _, _, _, _} = row ->
          Wrap.hanging(
            styled(row, theme),
            {"  └ ", gutter_style(theme)},
            {"    ", gutter_style(theme)},
            width
          )

        {:tool_output, _id, _position, _tone, _text} = row ->
          styled(row, theme) |> Wrap.preserve(width)

        {:tool_code, _id, _change, _spans} = row ->
          styled(row, theme) |> Wrap.preserve(width)

        {:tool_code, _id, _change, _number, _spans} = row ->
          styled(row, theme) |> Wrap.preserve(width)

        {:tool_heading, _id, :run, _verb, _subject, _spans} = row ->
          styled(row, theme) |> Wrap.preserve(width)

        {:activity, _glyph, _text} = row ->
          activity_lines(row, width, theme)

        {:subagent_child, child} ->
          child_lines(child, width, theme)

        {:subagent_summary, status, text} ->
          Wrap.hanging(
            [{text, status_style(status, theme)}],
            {"└ ", gutter_style(theme)},
            {"  ", gutter_style(theme)},
            width
          )

        {:todo_item, _id, status, title} ->
          {label, style} = TodoText.status(status, theme)

          Wrap.hanging(
            [{label, style}, {" · " <> title, %Style{fg: theme.text.plain}}],
            {"  ", gutter_style(theme)},
            {"  ", gutter_style(theme)},
            width
          )

        {:context_bar, segments} ->
          context_bar(segments, width, theme)

        {:model_art, animation, description} ->
          Art.lines(animation, description, width, theme)

        {:model_diagram, prepared} ->
          Diagrams.lines(prepared, width, theme)

        {:model_ui, tree} ->
          A2UILayout.lines(tree, width, theme)

        {:model_drawing, drawing} ->
          styled({:tool_heading, nil, :explore, "Drawing", drawing.description}, theme)
          |> Wrap.wrap(width)

        {:model_drawing_error, message} ->
          styled(
            {:tool_heading, nil, :explore, "Drawing unavailable", message <> " · /copy source"},
            theme
          )
          |> Wrap.wrap(width)

        {:context_key, entries} ->
          context_key(entries, width, theme)

        {:model_heading, level, text} ->
          heading(level, text, width, theme)

        {:model_quote, text} ->
          quote_lines(text, width, theme)

        {:model_rule, _text} ->
          [rule(width, theme)]

        {:model_item, indent, marker, text} ->
          item(indent, marker, text, width, theme)

        {:model_fence, edge, language, _fence} ->
          [Map.put(fence(edge, language, width, theme), :copy, :decoration)]

        {:model_code, _language, text, spans} ->
          Snippets.render(text, spans, width, theme.blocks.code_bg)

        {:model_table, table} ->
          Table.render(table, width, theme)

        {:steer, status, text} ->
          steer_lines(status, text, width, theme)

        row ->
          styled(row, theme) |> Wrap.wrap(width)
      end)
    end

    @doc false
    @spec literal(text :: String.t(), width :: pos_integer(), style :: Style.t()) :: [Line.t()]
    def literal(text, width, style), do: Wrap.preserve([{text, style}], width)

    defp task_result(result, width, theme) do
      success? = result["status"] == "Completed"
      colour = if success?, do: theme.children.ok, else: theme.children.fail

      heading = [
        {"Task update · ", %Style{fg: theme.voices.activity}},
        {if(success?, do: "✓ ", else: "! "), %Style{fg: colour, modifiers: [:bold]}},
        {result["name"], %Style{fg: theme.children.name, modifiers: [:bold]}},
        {"  " <> result["status"], %Style{fg: colour, modifiers: [:bold]}},
        {if(result["elapsed"], do: " · " <> result["elapsed"], else: ""),
         %Style{fg: theme.text.muted}}
      ]

      Wrap.wrap(heading ++ [{" · " <> result["summary"], %Style{fg: theme.text.plain}}], width)
    end

    defp message(edge, text, width, theme) do
      style = %Style{fg: theme.voices.you, modifiers: [:bold]}

      frame = fn label ->
        Line.new([Span.new(ruled(label, width), style: style)]) |> Map.put(:copy, :decoration)
      end

      top = if edge in [:single, :first], do: [frame.("╭─ You ")], else: []
      body = Snippets.prose(text, width, %Style{fg: theme.text.plain, bg: theme.blocks.code_bg})
      bottom = if edge in [:single, :last], do: [frame.("╰")], else: []
      top ++ body ++ bottom
    end

    defp styled({:model, text}, theme), do: Inline.parse(text, %Style{}, theme)
    defp styled({:space, ""}, _theme), do: [{"", %Style{}}]
    defp styled({:compact_space, _tick}, _theme), do: [{"", %Style{}}]

    defp styled({:tool_answer, _id, text}, theme) do
      [
        {"› ", %Style{fg: theme.voices.you, modifiers: [:bold]}},
        {text, %Style{fg: theme.voices.you_text}}
      ]
    end

    defp styled({:lmx, text}, theme), do: [{text, lmx_style(text, theme)}]

    defp styled({:bug_hint, _id, text}, theme),
      do: [{text, %Style{fg: theme.text.muted, modifiers: [:italic]}}]

    defp styled({:bug_summary, _id, text}, theme),
      do: [{text, %Style{fg: theme.text.error, modifiers: [:bold]}}]

    # What the model had said when its stream broke off: on the record, dimmed
    # and marked, so it is not read as the answer that follows it.
    defp styled({:interrupted, text}, theme),
      do: [
        {"⎿ ", %Style{fg: theme.text.muted}},
        {text, %Style{fg: theme.text.muted, modifiers: [:italic, :dim]}}
      ]

    defp styled({:verification, {:pending, _id}, command}, theme),
      do:
        styled(
          {:verification, nil,
           "Answer pending · verifying #{command} · F6 Tasks to inspect or stop"},
          theme
        )

    defp styled({:verification, _id, text}, theme),
      do: [{text, %Style{fg: theme.voices.activity}}]

    defp styled({:handoff, _kind, text}, theme),
      do: [{text, %Style{fg: theme.voices.activity, modifiers: [:bold]}}]

    # Any other stop hook sending the model back to work — an unfinished plan,
    # an answer cut off, a host's own rule — in the same voice, with a mark
    # that says the turn goes round again.
    defp styled({:hook, text}, theme),
      do: [
        {"↻ ", %Style{fg: theme.voices.activity, modifiers: [:bold]}},
        {text, %Style{fg: theme.voices.activity}}
      ]

    defp styled({:compacting, _tick, text}, theme),
      do: [{text, %Style{fg: theme.voices.activity, modifiers: [:bold]}}]

    defp styled({:compact_result, text}, theme),
      do: [{text, %Style{fg: theme.voices.activity, modifiers: [:bold]}}]

    defp styled({:tool_heading, _id, kind, verb, subject}, theme)
         when kind in [:todo, :subagents, :team] do
      colour = if kind == :todo, do: theme.voices.activity, else: theme.children.name
      [{verb, %Style{fg: colour, modifiers: [:bold]}}] ++ subject_span(subject, theme)
    end

    defp styled({:tool_heading, _id, kind, verb, subject}, theme) do
      accent = accent(kind, theme)

      [{"• ", %Style{fg: accent}}, {verb, %Style{fg: accent, modifiers: [:bold]}}] ++
        subject_span(subject, theme)
    end

    defp styled({:tool_heading, _id, :run, verb, subject, spans}, theme) do
      heading = styled({:tool_heading, nil, :run, verb, ""}, theme)
      gap = if subject == "", do: [], else: [{" ", %Style{}}]

      heading ++ gap ++ Enum.map(spans, &{&1.content, &1.style})
    end

    defp styled({:tool_task, _id, name, summary, status}, theme) do
      [
        {if(name, do: name <> "  ", else: ""),
         %Style{fg: theme.children.name, modifiers: [:bold]}},
        {String.capitalize(status) <> " — ", %Style{fg: theme.text.muted, modifiers: [:dim]}},
        {summary, %Style{fg: theme.text.plain}}
      ]
    end

    defp styled({:tool_detail, _id, :explore, text}, theme),
      do: [
        {"  └ ", gutter_style(theme)},
        {text, %Style{fg: accent(:explore, theme), modifiers: [:dim]}}
      ]

    defp styled({:tool_detail, _id, _kind, text}, theme),
      do: [{"  └ ", gutter_style(theme)}, {text, %Style{fg: theme.text.muted}}]

    defp styled({:tool_output, _id, :first, tone, text}, theme),
      do: [{"  └ ", gutter_style(theme)}, {text, output_style(tone, theme)}]

    defp styled({:tool_output, _id, :rest, tone, text}, theme),
      do: [{"    ", %Style{}}, {text, output_style(tone, theme)}]

    defp styled({:tool_question, _id, text}, theme),
      do: [{"? ", question_style(theme)}, {text, question_style(theme)}]

    defp styled({:tool_option, _id, index, label, description}, theme) do
      [
        {"  #{index}. ", %Style{fg: theme.voices.question}},
        {label, %Style{fg: theme.text.plain, modifiers: [:bold]}}
      ] ++
        option_description(description, theme)
    end

    defp styled({:tool_code, _id, change, spans}, theme) do
      {marker, style} = diff_marker(change, theme)

      [
        {"  #{marker} ", style}
        | Enum.map(spans, &{&1.content, diff_style(&1.style, change, theme)})
      ]
    end

    # A diff line: its number in the file, right-aligned in a gutter of its
    # own, then the change marker, then the code. Context lines are drawn
    # plain, so the eye goes to the tinted ones.
    defp styled({:tool_code, _id, change, number, spans}, theme) do
      {marker, style} = diff_marker(change, theme)
      gutter = if number, do: String.pad_leading(Integer.to_string(number), 4), else: "    "

      [
        {"  #{gutter} ", %Style{fg: theme.text.muted}},
        {"#{marker} ", style}
        | Enum.map(spans, &{&1.content, diff_style(&1.style, change, theme)})
      ]
    end

    defp steer_lines(status, text, width, theme) do
      border = %Style{fg: theme.text.muted}
      content = %Style{fg: theme.voices.you_text}
      title = "╭─ Steer · #{steer_status(status)} "
      title_style = %Style{fg: theme.text.muted, modifiers: [:italic]}

      body =
        text
        |> String.split("\n")
        |> Enum.flat_map(fn part ->
          Wrap.hanging([{part, content}], {"│ ", border}, {"│ ", border}, width)
        end)

      [
        Line.new([
          Span.new(title, style: title_style),
          Span.new(String.duplicate("─", max(width - String.length(title), 0)), style: border)
        ])
        | body
      ] ++
        [Line.new([Span.new(ruled("╰", width), style: border)])]
    end

    # Says how to take it back while that is still possible: the key that
    # used to be the only way (Cmd+Z) never reaches most terminals.
    defp steer_status(:pending), do: "queued for parent’s next request · /unsteer takes it back"
    defp steer_status(:sent), do: "included in parent model request"
    defp steer_status(:revoked), do: "revoked before delivery"
    defp steer_status(:not_sent), do: "turn stopped before delivery"

    # The live row, drawn under everything the turn has said so far — see
    # `Lemieux.TUI.Activity` for why it is there rather than on the status line.
    defp activity_lines({:activity, glyph, text}, width, theme) do
      style = %Style{fg: theme.voices.activity}

      Wrap.hanging(
        [{text, style}],
        {glyph <> " ", %Style{fg: theme.voices.activity, modifiers: [:bold]}},
        {"  ", style},
        width
      )
    end

    defp notice(text, width, theme) do
      case String.split(text, "; ", parts: 2) do
        [found, remedy] ->
          notice_row("⚠ ", found, width, theme) ++ notice_row("↳ ", remedy, width, theme, [:dim])

        [found] ->
          notice_row("⚠ ", found, width, theme)
      end
    end

    defp notice_row(gutter, text, width, theme, modifiers \\ [:bold]) do
      Wrap.wrap(
        [
          {gutter, %Style{fg: theme.voices.notice, modifiers: modifiers}},
          {text, %Style{fg: theme.voices.notice}}
        ],
        width
      )
    end

    defp summary(variants, width, theme) do
      text =
        case Enum.find(List.wrap(variants), &(Width.of(&1) + 6 <= width)) do
          nil -> String.duplicate("─", width)
          stats -> "── " <> stats <> " " <> String.duplicate("─", width - Width.of(stats) - 4)
        end

      [Line.new([Span.new(text, style: output_style(:ok, theme))])]
    end

    defp heading(level, text, width, theme) do
      modifiers = if level == 1, do: [:bold, :underlined], else: [:bold]

      text
      |> Inline.parse(%Style{fg: theme.blocks.heading, modifiers: modifiers}, theme)
      |> Wrap.wrap(width)
    end

    defp quote_lines(text, width, theme) do
      bar = {"▎ ", %Style{fg: theme.blocks.quote}}

      text
      |> Inline.parse(%Style{fg: theme.text.muted, modifiers: [:italic]}, theme)
      |> Wrap.hanging(bar, bar, width)
    end

    defp rule(width, theme),
      do: Line.new([Span.new(String.duplicate("─", width), style: %Style{fg: theme.blocks.rule})])

    defp item(indent, marker, text, width, theme) do
      lead = String.duplicate(" ", indent)
      bullet = if marker in ["-", "*", "+"], do: "•", else: marker
      first = {lead <> bullet <> " ", %Style{fg: theme.text.gutter}}
      rest = {String.duplicate(" ", String.length(lead <> bullet) + 1), %Style{}}

      text
      |> Inline.parse(%Style{}, theme)
      |> Wrap.hanging(first, rest, width)
    end

    defp fence(:open, language, width, theme) do
      label = if language, do: "╭─ #{language} ", else: "╭"
      Line.new([Span.new(ruled(label, width), style: %Style{fg: theme.blocks.rule})])
    end

    defp fence(:close, _language, width, theme),
      do: Line.new([Span.new(ruled("╰", width), style: %Style{fg: theme.blocks.rule})])

    defp ruled(text, width) do
      length = String.length(text)

      if length >= width,
        do: String.slice(text, 0, width),
        else: text <> String.duplicate("─", width - length)
    end

    defp context_key(entries, width, theme) do
      entries
      |> Enum.map(fn {key, label} -> {context_glyph(key) <> " " <> label, key} end)
      |> packed(width, [], [])
      |> Enum.flat_map(fn group ->
        if used(group) <= width do
          [Line.new(spans(group, theme))]
        else
          group |> spans(theme) |> Enum.map(&{&1.content, &1.style}) |> Wrap.wrap(width)
        end
      end)
    end

    defp packed([], _width, [], lines), do: Enum.reverse(lines)
    defp packed([], _width, current, lines), do: packed([], 0, [], [current | lines])

    defp packed([{text, key} | rest], width, current, lines) do
      separator = if current == [], do: "", else: " · "
      grown = used(current) + String.length(separator) + String.length(text)

      if current != [] and grown > width,
        do: packed([{text, key} | rest], width, [], [current | lines]),
        else: packed(rest, width, current ++ [{separator, text, key}], lines)
    end

    defp used(current) do
      Enum.reduce(current, 0, fn {separator, text, _key}, total ->
        total + String.length(separator) + String.length(text)
      end)
    end

    defp spans(current, theme) do
      Enum.flat_map(current, fn {separator, text, key} ->
        {glyph, label} = String.split_at(text, 2)

        [
          Span.new(separator, style: gutter_style(theme)),
          Span.new(glyph, style: %Style{fg: context_colour(key, theme)}),
          Span.new(label, style: %Style{fg: theme.text.muted})
        ]
      end)
    end

    defp child_lines(child, width, theme),
      do: Wrap.wrap(headline(child, theme), width) ++ activity(child, width, theme)

    defp headline(child, theme) do
      [
        {"├─ ", gutter_style(theme)},
        {child.name, %Style{fg: theme.children.name, modifiers: [:bold]}},
        {" (#{child_tokens(child)})", %Style{fg: theme.text.muted}},
        {" · ", gutter_style(theme)},
        {child.status, status_style(child.status, theme)}
      ] ++ goal(child, theme)
    end

    defp child_tokens(%{tokens: tokens}) when is_integer(tokens),
      do: "#{Context.abbreviate(tokens)} tokens"

    defp child_tokens(%{status: status})
         when status in ["ok", "failed", "timeout", "cancelled", "budget_exhausted", "finished"],
         do: "tokens unavailable"

    defp child_tokens(_child), do: "tokens pending"

    defp goal(%{goal: goal}, theme) when is_binary(goal) and goal != "",
      do: [{" · ", gutter_style(theme)}, {goal, %Style{fg: theme.text.muted, modifiers: [:dim]}}]

    defp goal(_child, _theme), do: []

    defp activity(%{text: text, count: count}, width, theme)
         when is_binary(text) and text != "" do
      suffix = if count > 1, do: " ×#{count}", else: ""

      Wrap.wrap(
        [
          {"│ └ ", gutter_style(theme)},
          {text <> suffix, %Style{fg: theme.voices.activity, modifiers: [:dim]}}
        ],
        width
      )
    end

    defp activity(_child, _width, _theme), do: []

    defp status_style(status, theme) when status in ["failed", "timeout"],
      do: %Style{fg: theme.children.fail, modifiers: [:bold]}

    defp status_style(status, theme)
         when status in ["cancelled", "cancelling", "budget_exhausted", "stalled", "partial"],
         do: %Style{fg: theme.children.warn}

    defp status_style("ok", theme), do: %Style{fg: theme.children.ok}
    defp status_style(_status, theme), do: %Style{fg: theme.text.muted, modifiers: [:dim]}

    defp context_bar(segments, width, theme) do
      spans =
        segments
        |> cells(width)
        |> Enum.reject(fn {_key, cells} -> cells <= 0 end)
        |> Enum.map(fn {key, cells} ->
          Span.new(String.duplicate(context_glyph(key), cells),
            style: %Style{fg: context_colour(key, theme)}
          )
        end)

      [Line.new(spans)]
    end

    defp cells(segments, width) do
      {counts, used} =
        Enum.map_reduce(segments, 0, fn {key, fraction}, used ->
          cells = fraction |> Kernel.*(width) |> trunc() |> max(0) |> min(width)
          {{key, fraction, cells}, used + cells}
        end)

      counts
      |> pad(width - used)
      |> Enum.map(fn {key, _fraction, cells} -> {key, cells} end)
    end

    defp pad(counts, remaining) when remaining <= 0, do: counts
    defp pad([], _remaining), do: []

    defp pad(counts, remaining) do
      largest =
        counts
        |> Enum.with_index()
        |> Enum.max_by(fn {{_key, fraction, _cells}, _index} -> fraction end)
        |> elem(1)

      List.update_at(counts, largest, fn {key, fraction, cells} ->
        {key, fraction, cells + remaining}
      end)
    end

    defp context_colour(:system, theme), do: theme.context.system
    defp context_colour(:tools, theme), do: theme.context.tools
    defp context_colour(:conversation, theme), do: theme.context.conversation
    defp context_colour(:sent, theme), do: theme.context.conversation
    defp context_colour(:output, theme), do: theme.context.output
    defp context_colour(_free, theme), do: theme.context.free

    defp context_glyph(:free), do: "░"
    defp context_glyph(_key), do: "█"

    defp output_style(:error, theme), do: %Style{fg: theme.text.error}
    defp output_style(_tone, theme), do: %Style{fg: theme.text.muted, modifiers: [:dim]}
    defp gutter_style(theme), do: %Style{fg: theme.text.gutter}
    defp question_style(theme), do: %Style{fg: theme.voices.question, modifiers: [:bold]}

    defp accent(:explore, theme), do: theme.tools.explore
    defp accent(:search, theme), do: theme.tools.search
    defp accent(:run, theme), do: theme.tools.run
    defp accent(:edit, theme), do: theme.tools.edit
    defp accent(:write, theme), do: theme.tools.write
    defp accent(:eval, theme), do: theme.tools.eval
    defp accent(:approval, theme), do: theme.voices.question
    defp accent(_kind, theme), do: theme.text.plain

    defp subject_span("", _theme), do: []
    defp subject_span(subject, theme), do: [{" " <> subject, %Style{fg: theme.text.plain}}]

    defp option_description(nil, _theme), do: []

    defp option_description(description, theme) when is_binary(description),
      do: [{" — #{description}", %Style{fg: theme.text.muted, modifiers: [:dim]}}]

    defp diff_marker(:add, theme), do: {"+", %Style{fg: theme.blocks.add, modifiers: [:bold]}}

    defp diff_marker(:delete, theme),
      do: {"-", %Style{fg: theme.blocks.delete, modifiers: [:bold]}}

    defp diff_marker(:context, theme), do: {" ", %Style{fg: theme.text.muted}}

    defp diff_style(style, :add, theme), do: %{style | bg: theme.blocks.add_bg}
    defp diff_style(style, :delete, theme), do: %{style | bg: theme.blocks.delete_bg}
    defp diff_style(style, :context, _theme), do: %{style | bg: nil}

    defp lmx_style(text, theme) do
      cond do
        String.starts_with?(text, ["error:", "stopped:", "cancelled", "— cancelled"]) ->
          %Style{fg: theme.voices.alert, modifiers: [:bold]}

        String.starts_with?(text, "?") ->
          %Style{fg: theme.voices.question, modifiers: [:bold]}

        text |> String.trim_leading() |> String.starts_with?("·") ->
          %Style{fg: theme.voices.activity, modifiers: [:dim]}

        true ->
          %Style{fg: theme.voices.remark, modifiers: [:italic]}
      end
    end
  end
end
