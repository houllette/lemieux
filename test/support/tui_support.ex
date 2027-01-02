defmodule Lemieux.TUI.TestSupport do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias ExRatatui.CellSession
  alias ExRatatui.Event.Key
  alias ExRatatui.Event.Mouse
  alias ExRatatui.Frame
  alias ExRatatui.Widgets.List
  alias ExRatatui.Widgets.Paragraph
  alias ExRatatui.Widgets.Textarea
  alias Lemieux.Context
  alias Lemieux.Entry
  alias Lemieux.Extensions.A2UI
  alias Lemieux.Provider.Priority
  alias Lemieux.TUI
  alias Lemieux.TUI.Theme

  defmodule TaskResults do
    @moduledoc false

    alias Lemieux.TUI.TaskPanel

    @spec loaded(state :: TUI.t()) :: TUI.t()
    def loaded(state) do
      session = state.session
      token = TaskPanel.cache(state).token
      assert_receive {:tasks_result, ^session, ^token, :snapshot, {:ok, _}} = reply
      assert {:noreply, state} = TUI.handle_info(reply, state)
      state
    end

    @spec updated(state :: TUI.t()) :: TUI.t()
    def updated(state) do
      session = state.session
      token = state.modal.operation
      assert_receive {:tasks_result, ^session, ^token, :action, :ok} = reply
      assert {:noreply, state} = TUI.handle_info(reply, state)
      loaded(state)
    end
  end

  @doc "Reads all stored lmx rows in display order, including rows above the viewport."
  @spec lmx_text(state :: TUI.t()) :: String.t()
  def lmx_text(state) do
    lines = for {:lmx, text} when is_binary(text) <- Enum.reverse(state.lines), do: text
    Enum.join(lines, "\n")
  end

  @doc "Deliver just the deferred read for this inspector, through the application's real router."
  @spec report_reply(state :: TUI.t()) :: TUI.t()
  def report_reply(%{modal: %{token: token}} = state) do
    assert_receive {:inspector_result, ^token, _} = message
    assert {:noreply, result} = TUI.handle_info(message, state)
    result
  end

  @spec command(state :: TUI.t(), line :: String.t()) :: TUI.t()
  def command(state, line), do: state |> type(line) |> press("enter")

  @doc "Deliver one session-bound workflow answer exactly as the terminal runtime does."
  @spec workflow_reply(state :: TUI.t()) :: {term(), TUI.t()}
  def workflow_reply(%{history: %{dispatch: %{waiting: {:workflow, task}}}} = state) do
    ref = task.ref
    assert_receive {^ref, answer}
    assert {:noreply, next} = TUI.handle_info({ref, answer}, state)
    {answer, next}
  end

  @spec first_run_panel(first_run :: map(), session :: pid() | nil) :: TUI.t()
  def first_run_panel(first_run, session \\ nil) do
    [
      id: "01FIRSTRUN",
      model: "test:model",
      test_mode: {80, 24},
      first_run: first_run,
      session: session
    ]
    |> TUI.new()
    |> sized()
    |> TUI.FirstRun.open()
  end

  @spec provider_row(id :: String.t(), fields :: keyword()) :: map()
  def provider_row(id, fields \\ []),
    do:
      Map.merge(
        %{
          id: id,
          label: id,
          env: String.upcase(id) <> "_API_KEY",
          model: id <> ":m",
          credential: :missing
        },
        Map.new(fields)
      )

  @spec sepia() :: map()
  def sepia do
    Theme.dark()
    |> Theme.to_map()
    |> Map.put("name", "sepia")
    |> Map.put("accent", "#c08040")
  end

  @spec events(state :: TUI.t(), events :: [{String.t(), integer(), integer()}]) :: TUI.t()
  def events(state, events) do
    Enum.reduce(events, state, fn {kind, x, y}, state ->
      assert {:noreply, state} =
               TUI.handle_event(%Mouse{kind: kind, button: "left", x: x, y: y}, state)

      state
    end)
  end

  @spec said(count :: non_neg_integer()) :: [{:lmx, String.t()}]
  def said(n), do: for(i <- 1..n, do: {:lmx, "line #{i}"})

  @spec info(state :: TUI.t(), event :: term()) :: TUI.t()
  def info(state, event) do
    assert {:noreply, state} = TUI.handle_info({:lemieux, state.id, event}, state)
    state
  end

  @frame %Frame{width: 80, height: 24}

  @spec a2ui_source(id :: String.t(), nodes :: [map()]) :: String.t()
  def a2ui_source(id, nodes) do
    [
      %{
        "version" => "v0.9.1",
        "createSurface" => %{
          "surfaceId" => id,
          "catalogId" => A2UI.catalog_id()
        }
      },
      %{
        "version" => "v0.9.1",
        "updateComponents" => %{"surfaceId" => id, "components" => nodes}
      }
    ]
    |> Enum.map_join("\n", &JSON.encode!/1)
  end

  @spec questionnaire() :: map()
  def questionnaire do
    %{
      call_id: "ask-2",
      ask_user: true,
      questionnaire: true,
      question: "Which database?",
      options: [],
      questions: [
        %{
          question_id: "database",
          question: "Which database?",
          options: [%{id: "pg", label: "Postgres"}, %{id: "sqlite", label: "SQLite"}],
          multiple: false
        },
        %{
          question_id: "region",
          question: "Which region?",
          options: [%{id: "east", label: "East"}, %{id: "west", label: "West"}],
          multiple: false
        }
      ]
    }
  end

  @spec database_call(id :: String.t()) :: map()
  def database_call(id) do
    %{
      id: id,
      name: "ask_user",
      arguments: %{
        "question" => "which database?",
        "options" => [
          %{"label" => "Postgres", "description" => "Use the existing service"},
          %{"label" => "SQLite"}
        ]
      }
    }
  end

  @spec read_assistant(content :: [map()]) :: Entry.t()
  def read_assistant(content) do
    Entry.new(:assistant, %{
      "content" => content,
      "tool_calls" => [
        %{"id" => "read-1", "name" => "read", "arguments" => %{"path" => "lib/x.ex"}}
      ]
    })
  end

  @spec read_result(output :: String.t()) :: Entry.t()
  def read_result(output \\ "12345678") do
    successful_result(%{id: "read-1", name: "read", arguments: %{"path" => "lib/x.ex"}}, output)
  end

  @spec successful_result(call :: map(), output :: String.t()) :: Entry.t()
  def successful_result(call, output) do
    Entry.new(:tool_result, %{
      "call_id" => call.id,
      "name" => call.name,
      "arguments" => call.arguments,
      "output" => output,
      "error" => false
    })
  end

  @spec mount_pending(id :: String.t(), pending :: [map()]) :: TUI.t()
  def mount_pending(id, pending) do
    session = fake_session(%{snapshot(id) | status: :busy, pending: pending})

    assert {:ok, state} =
             TUI.mount(test_mode: {80, 24}, start: fn -> {:ok, session} end, size: {80, 24})

    state
  end

  @spec working() :: TUI.t()
  def working do
    state = tui(session: fake_session(snapshot("01SESSION"))) |> sized()
    put_in(state.conversation.busy?, true)
  end

  # A follow-up can start immediately. Stop at one finish, even if the
  # screen still shows the conversation as busy.
  @spec through_finish(state :: TUI.t()) :: TUI.t()
  def through_finish(%{id: id} = state) do
    assert_receive {:lemieux, ^id, event}
    state = info(state, event)
    if match?({:finished, _}, event), do: state, else: through_finish(state)
  end

  @spec titling() :: (String.t() -> :ok)
  def titling, do: recording(:titled)

  @spec copying() :: (String.t() -> :ok)
  def copying, do: recording(:copied)

  defp recording(tag) do
    owner = self()

    fn text ->
      send(owner, {tag, text})
      :ok
    end
  end

  @spec widget_cells(widgets :: list(), frame :: Frame.t()) :: [CellSession.Cell.t()]
  def widget_cells(widgets, frame \\ @frame) do
    session = CellSession.new(frame.width, frame.height)

    try do
      :ok = CellSession.draw(session, widgets)
      CellSession.take_cells(session).cells
    after
      :ok = CellSession.close(session)
    end
  end

  @spec painted_cells(state :: TUI.t(), frame :: Frame.t()) :: [CellSession.Cell.t()]
  def painted_cells(state, frame \\ @frame),
    do: widget_cells(TUI.render(state, frame), frame)

  @spec screen_at(state :: TUI.t(), frame :: Frame.t()) :: String.t()
  def screen_at(state, frame), do: Enum.map_join(painted_cells(state, frame), & &1.symbol)

  @doc "The first painted cell of a label, independent of widget and span boundaries."
  @spec label_cell(cells :: [CellSession.Cell.t()], label :: String.t()) :: CellSession.Cell.t()
  def label_cell(cells, label) do
    cells
    |> Enum.chunk_by(& &1.row)
    |> Enum.find_value(fn row ->
      case String.split(Enum.map_join(row, & &1.symbol), label, parts: 2) do
        [prefix, _] -> Enum.at(row, String.length(prefix))
        [_] -> nil
      end
    end) || flunk("Missing label #{inspect(label)}")
  end

  @spec app_label() :: String.t()
  def app_label, do: "lemieux (v#{Lemieux.version()})"

  @doc "Opens the first frame in a buffer without claiming a terminal or starting a session."
  @spec initial_screen(app :: keyword()) :: TUI.t()
  def initial_screen(app) do
    {:ok, screen} = TUI.start_link(app ++ [test_mode: {80, 24}, name: nil])

    try do
      :sys.get_state(screen).user_state
    after
      GenServer.stop(screen)
    end
  end

  @spec screen(state :: TUI.t()) :: String.t()
  def screen(state) do
    state
    |> TUI.render(@frame)
    |> Enum.map_join("\n", fn
      {%Paragraph{text: text, block: block}, _rect} ->
        "#{titles(block)}\n#{rendered_text(text)}"

      {%Textarea{state: ref, block: block}, _rect} ->
        "#{titles(block)}\n#{ExRatatui.textarea_get_value(ref)}"

      {_widget, _rect} ->
        ""
    end)
  end

  @doc "The visible inline notice box's body, projected from the transcript widget, or `nil`."
  @spec notice_box(state :: TUI.t()) :: {Paragraph.t(), term()} | nil
  def notice_box(state) do
    state
    |> TUI.render(@frame)
    |> Enum.find_value(fn
      {%Paragraph{text: lines} = paragraph, rect} when is_list(lines) ->
        case Enum.drop_while(lines, &(not String.starts_with?(line_text(&1), "╭─ lmx"))) do
          [_header | body] ->
            body =
              body
              |> Enum.take_while(&(not String.starts_with?(line_text(&1), "╰")))
              |> Enum.map(&%{&1 | spans: &1.spans |> Enum.drop(1) |> Enum.drop(-1)})

            {%{paragraph | text: body}, rect}

          [] ->
            nil
        end

      _widget ->
        nil
    end)
  end

  defp line_text(line), do: Enum.map_join(line.spans, & &1.content)

  # A block carries a main title and any number of extra ones placed around
  # the border. Reading only the first would make the scrollback marker
  # invisible to every test here.
  defp titles(nil), do: ""

  defp titles(block),
    do:
      Enum.map_join(
        [block.title | Enum.map(block.titles || [], & &1.content)],
        " ",
        &title_text/1
      )

  defp title_text(%ExRatatui.Text.Line{spans: spans}), do: Enum.map_join(spans, & &1.content)
  defp title_text(value), do: to_string(value)

  @spec rendered_text(text :: String.t() | [ExRatatui.Text.Line.t()]) :: String.t()
  def rendered_text(text) when is_binary(text), do: text

  def rendered_text(lines) when is_list(lines) do
    Enum.map_join(lines, "\n", fn line -> Enum.map_join(line.spans, & &1.content) end)
  end

  # What a terminal does when it opens, and what `mount/1` asks for when it
  # can. Without it the paging keys work from the struct's default size while
  # the frame is a different one, and every assertion about how far a page
  # goes is measuring the mismatch.
  @spec sized(state :: TUI.t()) :: TUI.t()
  def sized(state),
    do: put_in(state.terminal, %{state.terminal | width: @frame.width, height: @frame.height})

  @spec key(code :: String.t(), modifiers :: [String.t()]) :: Key.t()
  def key(code, modifiers \\ []),
    do: %Key{code: code, kind: "press", modifiers: modifiers}

  @spec press(state :: TUI.t(), code :: String.t(), modifiers :: [String.t()]) :: TUI.t()
  def press(state, code, modifiers \\ []) do
    assert {:noreply, state} = TUI.handle_event(key(code, modifiers), state)

    state
  end

  # What is in the input box. The box is the library's editor widget, so this
  # reads through the reference rather than out of the struct.
  @spec typed(state :: TUI.t()) :: String.t()
  def typed(state), do: ExRatatui.textarea_get_value(state.input)

  # The status precedes the empty composer hint, the other unframed paragraph.
  @spec status_row(state :: TUI.t()) :: term()
  def status_row(state) do
    state
    |> TUI.render(@frame)
    |> Enum.find_value(fn
      {%Paragraph{block: nil, text: text}, _rect} -> text
      _other -> nil
    end)
  end

  # The screen with its soft wraps taken back out. The live row wraps like any
  # other transcript row, and a phase long enough to need two of them is still
  # one sentence to assert on.
  @spec unwrapped(state :: TUI.t()) :: String.t()
  def unwrapped(state), do: state |> screen() |> String.replace(~r/\s+/, " ")

  # The grey text the empty box offers is drawn over the textarea's cursor
  # cell, so its first letter has the same column as typed text.
  @spec hint(state :: TUI.t()) :: String.t() | nil
  def hint(state) do
    state
    |> TUI.render(@frame)
    |> Enum.find_value(fn
      {%Paragraph{wrap: true, text: lines}, _rect} -> rendered_text(lines)
      _other -> nil
    end)
  end

  # Where the cursor is, as `{row, column}`.
  @spec caret(state :: TUI.t()) :: {non_neg_integer(), non_neg_integer()}
  def caret(state), do: ExRatatui.textarea_cursor(state.input)

  @spec painted_cursor(state :: TUI.t()) :: term()
  def painted_cursor(state) do
    widgets = TUI.render(state, @frame)
    {%Textarea{}, rect} = Enum.at(widgets, 2)
    {row, col} = caret(state)

    Enum.find(widget_cells(widgets), &(&1.row == rect.y + row + 1 and &1.col == rect.x + col + 1))
  end

  @spec type(state :: TUI.t(), text :: String.t()) :: TUI.t()
  def type(state, text),
    do: text |> String.graphemes() |> Enum.reduce(state, &press(&2, &1))

  # Folds the session's own events back into the screen until the turn ends,
  # which is what the running app does with them. Without it the conversation
  # stays busy and every command is refused.
  @spec settle(state :: TUI.t()) :: TUI.t()
  def settle(%{conversation: %{busy?: false}} = state), do: state

  def settle(state) do
    assert_receive {:lemieux, _id, _event} = event
    assert {:noreply, next} = TUI.handle_info(event, state)
    settle(next)
  end

  @spec tui(fields :: keyword()) :: TUI.t()
  def tui(fields \\ []) do
    # Everything `TUI.new/1` already knows how to place, handed to it rather
    # than written over the struct afterwards. The completion menus' lists
    # are in that group because they live in one `:catalog` map, and a test
    # writing the map directly would have to restate the keys it does not
    # care about.
    # A state built here is never drawn on a terminal anybody watches, so it
    # is built the way ExRatatui's headless `test_mode` builds one: the
    # clipboard, notification, editor and image-paste defaults are inert
    # rather than acting on the machine running the suite.
    fields = Keyword.put_new(fields, :test_mode, {80, 24})

    {start_opts, state_fields} =
      Keyword.split(fields, [
        :test_mode,
        :notify,
        :editor,
        :paste_image,
        :standard_tools,
        :tool_statuses,
        :command_policy,
        :elixir_decision,
        :clipboard,
        :open_link,
        :title,
        :cwd,
        :mcp_config,
        :config_path,
        :environment,
        :providers,
        :models,
        :model_metadata,
        :model_now,
        :preferred_models,
        :preferred_efforts,
        :discovered_models,
        :efforts,
        :fast_modes,
        :priority_tiers,
        :mcp_servers,
        :sessions,
        :list_sessions,
        :resume_session,
        :new_session,
        :theme,
        :themes,
        :processing,
        :status_line,
        :followups,
        :renderers,
        :commands,
        :harness,
        :keys,
        :layout,
        :scroll_coalesce?
      ])

    state_fields = Keyword.update(state_fields, :lines, [], &Enum.reverse/1)

    # `:started_at` and `:frame` name the turn's own fields rather than the
    # struct's: they live inside one `:turn` map, and a test that wrote the
    # whole map would have to restate every other key in it.
    {turn_fields, state_fields} = Keyword.split(state_fields, [:started_at, :frame])

    # `history: ["what was typed"]` reads better in a test than the struct's
    # `%{entries: …, index: …, draft: …}`, so the helper builds the unit.
    state_fields =
      Keyword.replace_lazy(state_fields, :history, fn
        entries when is_list(entries) -> %{TUI.History.loaded(nil) | entries: entries}
        history -> history
      end)

    state =
      [id: "01SESSION", model: "test:model"]
      |> Keyword.merge(start_opts)
      |> TUI.new()
      |> struct!(state_fields)

    %{state | turn: Enum.into(turn_fields, state.turn)}
  end

  @spec suggestions(state :: TUI.t()) :: term()
  def suggestions(state) do
    state
    |> TUI.render(@frame)
    |> Enum.find_value(fn
      {%List{} = list, _rect} ->
        # Most callers inspect labels and selection. Keep those assertions
        # independent of row tinting; rendering tests inspect the real widget.
        items =
          Enum.map(list.items, fn
            %ExRatatui.Text.Line{spans: [%ExRatatui.Text.Span{content: label}]} ->
              label

            %ExRatatui.Text.Line{spans: [%ExRatatui.Text.Span{content: "/" <> _} | _]} = line ->
              line_text(line) |> String.trim_trailing()

            item ->
              item
          end)

        %{list | items: items}

      _other ->
        nil
    end)
  end

  # What the menu actually paints, as opposed to what it holds: the widget
  # carries every match, and the rect decides how many of them a person can
  # see at once.
  @spec suggestion_rect(state :: TUI.t()) :: term()
  def suggestion_rect(state) do
    state
    |> TUI.render(@frame)
    |> Enum.find_value(fn
      {%List{}, rect} -> rect
      _other -> nil
    end)
  end

  @spec painted_row(state :: TUI.t(), row :: integer()) :: String.t()
  def painted_row(state, row) do
    painted_cells(state)
    |> Enum.filter(&(&1.row == row))
    |> Enum.sort_by(& &1.col)
    |> Enum.map_join(& &1.symbol)
  end

  @spec snapshot(id :: String.t(), entries :: [term()]) :: map()
  def snapshot(id, entries \\ []) do
    %{
      id: id,
      status: :idle,
      model: "test:model",
      provider: "test",
      reasoning_effort: "default",
      reasoning_efforts: ["default", "high"],
      cwd: File.cwd!(),
      pending: [],
      entries: entries,
      context: %Context{}
    }
  end

  @spec fake_session(snapshot :: map(), choices :: keyword()) :: pid()
  def fake_session(snapshot, choices \\ []) do
    owner = self()

    pid =
      spawn(fn ->
        fake_session_loop(%{
          owner: owner,
          snapshot: snapshot,
          models: Keyword.get(choices, :models, ["test:model", "test:other"]),
          before_listing: Keyword.get(choices, :before_listing, fn -> :ok end),
          model_metadata: Keyword.get(choices, :model_metadata, %{}),
          efforts: Keyword.get(choices, :efforts, ["default", "high"]),
          fast_modes: Keyword.get(choices, :fast_modes, []),
          priorities: Priority.choices(Keyword.get(choices, :priority_tiers, [])),
          tool_statuses:
            Keyword.get(choices, :tool_statuses, [
              %{name: "read", source: :local, enabled?: true},
              %{name: "bash", source: :local, enabled?: true}
            ]),
          mcp_statuses: Keyword.get(choices, :mcp_statuses, []),
          mcp_inspections: Keyword.get(choices, :mcp_inspections, %{}),
          refresh: Keyword.get(choices, :refresh, {:ok, 0}),
          compact_result: Keyword.get(choices, :compact_result, {:error, :nothing_to_do}),
          steers: [],
          unavailable_providers: Keyword.get(choices, :unavailable_providers, [])
        })
      end)

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    pid
  end

  # The shape `Lemieux.Session.handle_call(:info, …)` replies with, taken from
  # the stand-in's snapshot and choices. `ready?` is true: a stand-in has no
  # MCP servers still connecting, so the screen reads the catalog it answers.
  defp fake_info(state) do
    snapshot = state.snapshot

    %{
      id: snapshot.id,
      status: Map.get(snapshot, :status, :idle),
      model: snapshot.model,
      provider: Map.get(snapshot, :provider),
      reasoning_effort: Map.get(snapshot, :reasoning_effort, "default"),
      reasoning_efforts: state.efforts,
      fast_modes: state.fast_modes,
      priority_tiers: state.priorities,
      tools: for(%{source: :local, name: name} <- state.tool_statuses, do: name),
      cwd: Map.get(snapshot, :cwd),
      pending: Map.get(snapshot, :pending, []),
      queued_steers: Enum.reverse(state.steers),
      queued_follow_ups: [],
      request_id: nil,
      requests: 0,
      max_requests: nil,
      spent_usd: nil,
      max_cost_usd: nil,
      usage: %{},
      context: Map.get(snapshot, :context),
      context_window_known?: true,
      ready?: true,
      mcp: state.mcp_statuses
    }
  end

  defp fake_provider(state, provider, preferred, models) do
    cond do
      provider in state.unavailable_providers ->
        send(state.owner, {:set_provider, provider})
        {:error, {:provider_unavailable, provider}}

      preferred in models ->
        send(state.owner, {:set_model, preferred})
        {:ok, preferred}

      true ->
        send(state.owner, {:set_provider, provider})
        first = Enum.find(models, &(Lemieux.ModelSpec.provider(&1) == provider))
        {:ok, first || "#{provider}:model"}
    end
  end

  defp fake_session_loop(state) do
    receive do
      {:"$gen_call", from, :snapshot} ->
        GenServer.reply(from, state.snapshot)
        fake_session_loop(state)

      # `Lemieux.Session.info/2`, the entries-free summary the screen reads at
      # startup. A stand-in that did not answer it made the screen ask whether
      # its session was a real one before asking it anything.
      {:"$gen_call", from, :info} ->
        GenServer.reply(from, fake_info(state))
        fake_session_loop(state)

      # `Lemieux.Session.mcp_clients/2`, which the `@` picker's resource
      # listing asks. A stand-in has no MCP servers; answering keeps that
      # listing from waiting out a call timeout behind a test.
      {:"$gen_call", from, :mcp_clients} ->
        GenServer.reply(from, [])
        fake_session_loop(state)

      {:"$gen_call", from, {:prompt, text, _contexts, opts}} when is_list(opts) ->
        send(state.owner, {:prompted, text})
        GenServer.reply(from, :ok)
        fake_session_loop(state)

      {:"$gen_call", from, {:prompt, text, _contexts}} ->
        send(state.owner, {:prompted, text})
        GenServer.reply(from, :ok)
        fake_session_loop(state)

      {:"$gen_call", from, {:steer, text}} ->
        send(state.owner, {:steered, text})
        GenServer.reply(from, :ok)
        fake_session_loop(%{state | steers: [text | state.steers]})

      {:"$gen_call", from, {:steer_running, text}} ->
        id = Lemieux.ID.generate()
        send(state.owner, {:steered, text})
        GenServer.reply(from, {:ok, id})
        fake_session_loop(%{state | steers: [{id, text} | state.steers]})

      {:"$gen_call", from, {:revoke_steer, {:id, id}}} ->
        remaining = Elixir.List.keydelete(state.steers, id, 0)
        result = if remaining == state.steers, do: {:error, :already_sent}, else: :ok
        GenServer.reply(from, result)
        fake_session_loop(%{state | steers: remaining})

      {:"$gen_call", from, {:revoke_steer, text}} ->
        remaining = Elixir.List.delete(state.steers, text)
        result = if remaining == state.steers, do: {:error, :already_sent}, else: :ok
        GenServer.reply(from, result)
        fake_session_loop(%{state | steers: remaining})

      {:"$gen_call", from, :available_models} ->
        state.before_listing.()
        GenServer.reply(from, state.models)
        fake_session_loop(state)

      {:"$gen_call", from, :model_metadata} ->
        GenServer.reply(from, state.model_metadata)
        fake_session_loop(state)

      {:"$gen_call", from, :model_options} ->
        GenServer.reply(from, %{
          reasoning_efforts: state.efforts,
          fast_modes: state.fast_modes,
          priority_tiers: state.priorities
        })

        fake_session_loop(state)

      {:"$gen_call", from, :priority_tiers} ->
        GenServer.reply(from, state.priorities)
        fake_session_loop(state)

      {:"$gen_call", from, {:set_priority, tier}} ->
        send(state.owner, {:set_priority, tier})
        GenServer.reply(from, {:ok, tier})
        fake_session_loop(%{state | snapshot: Map.put(state.snapshot, :priority, tier)})

      {:"$gen_call", from, {:set_fast_mode, mode}} ->
        send(state.owner, {:set_fast_mode, mode})
        current = Map.get(state.snapshot, :fast_mode, "off")

        mode =
          case {mode, current} do
            {"toggle", "off"} -> "fast"
            {"toggle", _} -> "off"
            {"on", _} -> "fast"
            _ -> mode
          end

        GenServer.reply(from, {:ok, mode})
        fake_session_loop(%{state | snapshot: Map.put(state.snapshot, :fast_mode, mode)})

      {:"$gen_call", from, {:tool_decision, _tool}} ->
        GenServer.reply(from, :allow)
        fake_session_loop(state)

      {:"$gen_call", from, :tool_equipment} ->
        GenServer.reply(from, %{tools: Map.get(state, :tools, [])})
        fake_session_loop(state)

      {:"$gen_call", from, {:refresh_tools, _, %{tools: tools, retain: _}}} ->
        names = Enum.map(tools, &Lemieux.Tool.name/1)
        send(state.owner, {:set_tools, names})
        GenServer.reply(from, {:ok, names})
        fake_session_loop(Map.put(state, :tools, tools))

      {:"$gen_call", from, :tools} ->
        GenServer.reply(from, Map.get(state, :tools, []))
        fake_session_loop(state)

      {:"$gen_call", from, {:set_provider, provider, preferred, offered}} ->
        reply = fake_provider(state, provider, preferred, offered || state.models)
        GenServer.reply(from, reply)
        fake_session_loop(state)

      {:"$gen_call", from, {:set_model, model}} ->
        send(state.owner, {:set_model, model})
        GenServer.reply(from, {:ok, model})
        fake_session_loop(state)

      {:"$gen_call", from, {:set_reasoning_effort, effort}} ->
        send(state.owner, {:set_reasoning_effort, effort})
        GenServer.reply(from, {:ok, effort})
        fake_session_loop(state)

      {:"$gen_call", from, {:set_tools, tools}} ->
        names = Enum.map(tools, &Lemieux.Tool.name/1)
        send(state.owner, {:set_tools, names})
        GenServer.reply(from, {:ok, names})
        fake_session_loop(state)

      {:"$gen_call", from, :tool_status} ->
        GenServer.reply(from, state.tool_statuses)
        fake_session_loop(state)

      {:"$gen_call", from, :mcp_status} ->
        GenServer.reply(from, state.mcp_statuses)
        fake_session_loop(state)

      {:"$gen_call", from, {:inspect_mcp, name}} ->
        GenServer.reply(from, Map.get(state.mcp_inspections, name, {:error, :unknown_server}))
        fake_session_loop(state)

      {:"$gen_call", from, {:reconnect_mcp, name}} ->
        send(state.owner, {:reconnected_mcp, name})
        GenServer.reply(from, :ok)
        fake_session_loop(state)

      {:"$gen_call", from, {:set_mcp_enabled, name, enabled?}} ->
        send(state.owner, {:mcp_enabled, name, enabled?})

        statuses =
          Enum.map(state.mcp_statuses, fn
            %{name: ^name} = status -> Map.put(status, :enabled?, enabled?)
            status -> status
          end)

        GenServer.reply(from, :ok)
        fake_session_loop(%{state | mcp_statuses: statuses})

      {:"$gen_call", from, {:add_mcp_servers, servers, options}} ->
        send(state.owner, {:mcp_add_options, options})
        send(state.owner, {:added_mcp, servers})

        statuses =
          Enum.map(servers, fn server ->
            %{
              name: server["name"],
              transport: server["transport"],
              tool_count: 0,
              enabled?: true,
              error: "the server offered no tools"
            }
          end)

        GenServer.reply(from, :ok)
        fake_session_loop(%{state | mcp_statuses: state.mcp_statuses ++ statuses})

      {:"$gen_call", from, {:remove_mcp_server, name}} ->
        send(state.owner, {:removed_mcp, name})
        GenServer.reply(from, :ok)

        fake_session_loop(%{
          state
          | mcp_statuses: Enum.reject(state.mcp_statuses, &(&1.name == name))
        })

      {:"$gen_call", from, :refresh} ->
        send(state.owner, {:refreshed, self()})
        GenServer.reply(from, state.refresh)
        fake_session_loop(state)

      {:"$gen_call", from, {:set_tool_access, names, enabled?}} ->
        send(state.owner, {:set_tool_access, names, enabled?})
        GenServer.reply(from, {:ok, names})
        fake_session_loop(state)

      {:"$gen_call", from, {:resolve, call_id, {:answer, answer}}} ->
        send(state.owner, {:answered, call_id, answer})
        GenServer.reply(from, :ok)
        fake_session_loop(state)

      {:"$gen_call", from, {:cancel, _reason}} ->
        send(state.owner, :cancelled)
        GenServer.reply(from, :ok)
        fake_session_loop(state)

      {:"$gen_call", from, {:resolve, call_id, {:decision, decision}}} ->
        send(state.owner, {:resolved, call_id, decision})
        GenServer.reply(from, :ok)
        fake_session_loop(state)

      {:"$gen_call", from, :compact} ->
        send(state.owner, :compacting)
        GenServer.reply(from, state.compact_result)
        fake_session_loop(state)
    end
  end
end
