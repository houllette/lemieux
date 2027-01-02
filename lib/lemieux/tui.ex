# `ex_ratatui` is an optional dependency — `mix.exs` says why a Rust NIF is not
# something to impose on an embedder — so without it this file compiles to
# nothing, and `Lemieux.CLI.TUI.available/0` turns that absence into a sentence.
if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI do
    @moduledoc """
    A full-screen terminal UI for a session.

    Every decision about what a line *means* — prompt, steer, answer, command
    — is `Lemieux.Conversation`'s; what is here
    is a transcript that scrolls, an input box that shows what you typed, a
    live row under the conversation saying what the turn is doing, and a status
    line under that which can afford to be permanently visible.

    Those last two are the point of the whole exercise, and the split between
    them is deliberate. A row that is always on screen costs nothing to keep
    current. What the turn is doing
    costs nothing to keep current either, but it is not permanently true, so it
    goes where the tool calls and the answer it describes already are. See
    `Lemieux.TUI.Activity` and `Lemieux.TUI.Status`.

    ## Why the callback runtime

    `ex_ratatui` offers a LiveView-shaped runtime and an Elm-shaped one. A
    session is a `GenServer` that sends `{:lemieux, id, event}` to its
    subscribers, and the callback runtime's `handle_info/2` receives exactly
    that with nothing in between. The TUI process must be one subscriber; a
    host may watch the same stream through another. Under the reducer runtime
    the same messages arrive as subscriptions, which is a second concept
    describing a mailbox that already worked.

    ## Where each part lives

    This module is the app: the state struct, and `handle_event/2` and
    `handle_info/2` as routing tables whose clause order is the precedence
    between a modal, a pending scroll and an ordinary key. What each route
    does belongs to one module per concern, so a feature has one obvious home:

      * `Lemieux.TUI.Setup` builds the state from options and the harness.
      * `Lemieux.TUI.Lifecycle` starts, hydrates, switches and stops the
        session the screen shows — startup, `/new`, `/resume`, clearing, exit.
      * `Lemieux.TUI.Composer` turns keys into edits, completions and history
        moves in the input box; `Lemieux.TUI.History` owns what was typed
        before and the staged-message queue.
      * `Lemieux.TUI.Submission` sends what was typed: skills, echoes, steers,
        and the queue behind them.
      * `Lemieux.TUI.Events` applies the session's own events: the live row's
        phase, tool calls, approvals, questions, compaction.
      * `Lemieux.TUI.Effects` performs `Lemieux.Conversation` effects, with
        `Lemieux.TUI.Appearance` for `/name`, `/color`, `/theme` and
        `Lemieux.TUI.Choices` for what the menus and the command policy offer.
      * `Lemieux.TUI.Pointer` handles the mouse and the transcript viewport;
        `Lemieux.TUI.Flash` is the one-line feedback in the status row, and
        `Lemieux.TUI.Notices` the box of startup and update notices that
        closes itself.

    ## The callbacks are called directly, terminal or no terminal

    `render/2`, `handle_event/2` and `handle_info/2` are called straight from
    the tests, which assert on the widgets that come back rather than on a
    screen. No TTY is involved and no terminal is started, which is what lets
    this run in CI — `docs/terminal-ui.md` records why that mattered enough to
    shape the design.

    They are not, however, *pure*. Two things reach outside the struct: a
    `Lemieux.Conversation` effect performed against the session — the shared
    ones through `Lemieux.Conversation.Dispatch`, with the screen's callbacks
    and its own effects in `Lemieux.TUI.Effects`; and the input box.

    ## The input box is the library's editor, and it is a reference

    `:input` is a handle on state that lives in Rust. Shift+Enter inserts a
    newline at its caret; every other key this module does not claim is
    forwarded to it, so the editing vocabulary — cursor, word
    motion, selection with shift, kill and yank, undo — is whatever the
    underlying editor supports rather than whatever this file remembered to
    reimplement. Selection in particular is not something worth hand-rolling
    twice.

    What it costs is worth stating plainly, because it is the one place where
    `%{state | ...}` does not mean what it says: two copies of this struct
    share one buffer, and clearing the box mutates the buffer rather than
    replacing the field. `Lemieux.TUI.Submission` says so where it does it.
    The NIF was already a hard requirement of this suite — the real-runtime
    tests start an actual app — so what this gives up is smaller than it
    first looks.

    ## Scrolling back

    `Lemieux.TUI.Window` owns the viewport, and owns it from the bottom: the
    offset is a distance in rows from the newest one, so following the newest
    line is the number `0` and holding still while the model streams is a
    number that grows by exactly as many rows as arrive. It also does the
    wrapping, exactly rather than by estimate, walking back from the newest
    line only as far as the window needs. Transcript rows are kept newest-first.
    A width-and-theme-bound row cache keeps repeated deep scrolls from
    reformatting the same text, and wheel bursts paint once per frame.

    That module is deliberately outside this one, and outside the
    `Code.ensure_loaded?` guard below, so the arithmetic most likely to be
    wrong is tested on a machine with no terminal and no NIF.

    ## Blocks, and what is still not Markdown

    Model answers render inline bold, italic and code spans, and the blocks
    `Lemieux.TUI.Blocks` recognises: fenced code highlighted by language and
    `diff` fences drawn as diffs, pipe tables, block quotes, headings, list
    items and rules. Every one of them has an exact height, which is the
    condition the bottom-pinned viewport and the transcript-anchored
    selection put on anything drawn here — and the reason the answer is not
    handed to `ExRatatui.Widgets.Markdown`, which reflows for itself. The
    line being streamed is classified the moment the next line begins, so a
    block is drawn as a block while the model is still writing it; `Blocks`
    says why nothing can be known about a line before then. Images, nested
    lists and setext headings are still plain text. Mouse capture is
    enabled for link clicks and scrollback; unmodified drags select
    transcript text and copy it through the host's clipboard callback.

    Colours come from a `Lemieux.TUI.Theme`: one colour per *meaning* rather
    than one accent, so a question is still one colour and an edit another
    under every palette. `/theme` switches between the dark default, a light
    palette and a colourless one for the sitting; `"theme"` in the config
    file chooses the one a sitting starts with, and with none a terminal that
    reports a light background starts in the light one. `/color` overrides
    the one accent — the transcript rails, the input cursor, the highlighted
    completion — on top of whichever theme is showing.

    `docs/terminal-ui.md` describes the rendering and native packaging
    contract. The scrollback design was informed by ex_athena; source credit
    is retained in `docs/why-lemieux.md`.
    """

    @behaviour ExRatatui.App

    alias Lemieux.Conversation
    alias Lemieux.Environment
    alias Lemieux.Extensions.Workspace.Skill
    alias Lemieux.Session
    alias Lemieux.TUI.Appearance
    alias Lemieux.TUI.Background
    alias Lemieux.TUI.Boot
    alias Lemieux.TUI.BrowserPanel
    alias Lemieux.TUI.CatalogState
    alias Lemieux.TUI.CheckpointPicker
    alias Lemieux.TUI.Choices
    alias Lemieux.TUI.Chrome
    alias Lemieux.TUI.Composer
    alias Lemieux.TUI.DiffPanel
    alias Lemieux.TUI.Effects
    alias Lemieux.TUI.Events
    alias Lemieux.TUI.FeedbackWizard
    alias Lemieux.TUI.Flash
    alias Lemieux.TUI.Hover
    alias Lemieux.TUI.Inspector
    alias Lemieux.TUI.Keys
    alias Lemieux.TUI.Lifecycle
    alias Lemieux.TUI.MCPInteraction
    alias Lemieux.TUI.Modal
    alias Lemieux.TUI.Notices
    alias Lemieux.TUI.Pointer
    alias Lemieux.TUI.ProgramStatus
    alias Lemieux.TUI.PromptDispatch
    alias Lemieux.TUI.PromptPicker
    alias Lemieux.TUI.QuestionInteraction
    alias Lemieux.TUI.Renderer
    alias Lemieux.TUI.Replies
    alias Lemieux.TUI.Reports
    alias Lemieux.TUI.ResumePicker
    alias Lemieux.TUI.Screen
    alias Lemieux.TUI.Selection
    alias Lemieux.TUI.Setup
    alias Lemieux.TUI.SkillLoading
    alias Lemieux.TUI.Submission
    alias Lemieux.TUI.Suggestions
    alias Lemieux.TUI.TaskPanel
    alias Lemieux.TUI.TeamLaunch
    alias Lemieux.TUI.TeamReview
    alias Lemieux.TUI.Theme
    alias Lemieux.TUI.ToolsPanel
    alias Lemieux.TUI.Turn
    alias Lemieux.TUI.Types
    alias Lemieux.TUI.Updates

    @doc """
    Starts the TUI over a local terminal or a caller-owned ex_ratatui transport.

    `:transport` defaults to `:local`, and mouse capture defaults to true so
    link clicks and scroll-wheel events reach the TUI. Unmodified drags select
    and copy transcript text. A host that owns an
    `ExRatatui.Session` may pass `{:session, session, writer_fn}` and carry the
    rendered bytes anywhere it chooses. A shared host passes
    `command_policy: fn parsed_action -> :allow | {:deny, message} end`; denied
    commands are omitted from help and completion and checked again when the
    parsed action is dispatched. The action is an effect such as
    `{:mcp_add, path}` or `{:attach, target}`, never terminal text.
    A server added without writing a file uses `{:mcp_add, :session}`.

    `:hover_pointer`, off by default for embedders, declares OSC 22 pointer
    support on a local terminal. The CLI selects it automatically for direct
    Ghostty/Kitty terminal identities, with `LMX_HOVER_POINTER=0` as its opt-out.
    ExRatatui owns pointer writes and resets the default arrow
    on cleanup; it does not restore a prior override. Cell hosts receive
    pointer/restore intents instead. Remote and unknown transports remain
    inert. See `Lemieux.TUI.Hover` for the capability and lifecycle contract.

    `:theme` names the `Lemieux.TUI.Theme` a sitting starts in — `"dark"`,
    `"light"` or `"mono"`, a name from `:themes`, or a theme struct — and
    `/theme` changes it after. `:themes` is a map of name to theme, as a
    struct or as the map form `Lemieux.TUI.Theme.from_map/1` reads, merged
    over the shipped three: what `/theme NAME` finds and Tab offers. A
    theme that cannot be read raises, because it came from code.

    Two modules replace what the screen says on its own account:
    `:status_line` draws the row under the transcript (`Lemieux.TUI.Status`),
    and `:followups` guesses the next prompt offered in the empty input box
    (`Lemieux.TUI.Followup`). Each defaults to the shipped implementation.
    A host can opt into asynchronous hints with `:suggest_prompt`. This
    function receives the session pid, model and last answer id after a
    completed turn and returns a suggestion or `nil`. It replaces the local
    guess and runs outside the screen process.
    `:renderers` maps tool names to `Lemieux.TUI.Renderer` modules, merged
    over the built-ins, and is how a host's own tool or an MCP tool gets a
    receipt of its own rather than `Ran NAME`. `:commands` is a list of
    `Lemieux.Conversation.Command` modules, put ahead of the built-in slash
    commands; `Lemieux.Conversation.new/1` says how a host's module shadows
    a built-in.

    `:keys` says which key does what: a module implementing
    `Lemieux.TUI.Keys`, or the map form that module reads —
    `%{"ctrl-j" => "submit", "enter" => "forward"}` — merged over the
    shipped bindings key by key. A map that cannot be read raises, because
    it came from code; the config file's `"keys"` is checked before it gets
    here. `:layout` is a module implementing `Lemieux.TUI.Layout`, which
    says where the three panes go; one that breaks that module's invariants
    is drawn as the shipped arrangement, with the reason on the transcript's
    lower rail.

    `:harness` is a `Lemieux.Harness`, and each of `:theme`, `:themes`,
    `:keys`, `:layout`, `:status_line`, `:followups`, `:processing`, `:startup_animation`,
    `:skills`, `:notices`, `:renderers` and `:commands` is read from it when
    the option itself is absent — so a host that assembled a harness for the session passes it
    once, and the screen cannot disagree with the session it shows about
    which skills exist or whose status line is drawn. An option given
    explicitly still wins, which is what lets a test pin one thing without
    building a harness around it.

    `:home` optionally supplies the home directory used to abbreviate the
    header's working directory. It defaults to the local home at setup, then
    stays cached so rendering never makes a synchronous VM lookup for it.

    `:personal_dir` supplies the directory containing the personal `MEMORY.md`
    read at startup. It defaults to `~/.lmx`. Pass `:disabled` when personal
    files are excluded from workspace discovery, so `/memory` cannot write
    instructions that the host would ignore.

    On the local terminal the screen also adapts to the terminal it is on.
    With no theme chosen it asks the terminal whether its background is
    light, before taking it over, and starts in the light palette if so
    (`Lemieux.TUI.Background`); `:background` — `:light`, `:dark` or
    `:unknown` — answers for it and skips the question. It draws RGB colours
    as their nearest 256-colour equivalents unless `COLORTERM` says the
    terminal has 24-bit colour (`Lemieux.TUI.Colour`); `:colours` —
    `:truecolor` or `:ansi256` — overrides that. With `trap_signals: true`
    it also traps SIGTERM for as long as it runs, so a `kill` leaves the
    terminal restored rather than inside the alternate screen
    (`Lemieux.TUI.Signals`); it is off by default, because how the VM stops
    is the host's decision.

    `:prompt` is a first message to send for the person: staged in the
    queue from the first frame, so it can be revised or dropped like
    anything typed ahead, and sent, echoed as if typed, once the session is
    up and the questions a sitting opens with — the `:first_run` provider
    setup and the `:mcp_trust` question — are answered
    (`Lemieux.TUI.History.hold/2`). It is how `lmx --prompt TEXT` opens an
    interactive session with a task.

    `:on_session_title` is an optional callback for a ready session's caption
    (or `nil`), displayed name and working directory. It must return promptly.

    `:program_status_title`, off by default, includes the displayed session
    label in OSC 7501 reports. `:program_status` can replace the transport's
    writer: a one-argument function receives state changes, and a two-argument
    function receives the state and `[]` or `[title: label]` when either
    changes. Headless test screens default to an inert callback.

    `:on_exit` is an optional host callback taking the final screen's
    `%{id: session_id, name: local_caption, cwd: directory, restart?: boolean}`
    when the app terminates. `restart?` is true only after the host prepared an
    update restart. The CLI uses the receipt to print a resume hint for that
    exact session; scanning recent history can instead choose another session,
    since the picker omits idle new sessions. The callback must return promptly.

    Local terminals negotiate the enhanced keyboard protocol by default so
    Shift+Enter reaches the composer with its modifier. Hosts can override
    this with `:keyboard_enhancement`.

    All options are also passed to `mount/1`; pass `:size` so paging is correct
    before the first resize event.
    """
    @spec start_link(opts :: keyword()) :: GenServer.on_start()
    def start_link(opts \\ []) when is_list(opts) do
      opts = opts |> Keyword.put_new(:mouse_capture, true) |> Keyword.put(:mod, __MODULE__)

      case Keyword.get(opts, :transport, :local) do
        :local ->
          opts
          |> Keyword.put_new(:keyboard_enhancement, true)
          |> with_background()
          |> ExRatatui.App.dispatch_start()

        transport when transport in [:ssh, :distributed] ->
          ExRatatui.App.dispatch_start(opts)

        _caller_owned ->
          ExRatatui.Transport.start_server(opts)
      end
    end

    # Asked here, before the server below takes the terminal: the answer
    # arrives as input, and once the screen reads input it would be typed
    # into the box. The BEAM's own terminal reader is parked for the length
    # of the question for the same reason. Skipped wherever the answer could
    # not change the palette: a host that said, a theme already chosen,
    # `NO_COLOR`, or the headless test terminal.
    defp with_background(opts) do
      env = Keyword.get_lazy(opts, :env, &System.get_env/0)

      if Keyword.has_key?(opts, :background) or Keyword.has_key?(opts, :test_mode) or
           chosen_theme?(opts) or Map.get(env, "NO_COLOR", "") != "" do
        opts
      else
        Keyword.put(opts, :background, background(env))
      end
    end

    defp chosen_theme?(opts), do: not is_nil(Keyword.get(Setup.with_harness(opts), :theme))

    defp background(env) do
      reader = ExRatatui.LocalInput.detach()

      try do
        detected(env)
      after
        ExRatatui.LocalInput.reattach(reader)
      end
    end

    # In a process of its own, because asking runs `stty` (and `ps`, and on
    # macOS `defaults`) through ports, and each port's exit goes to the
    # process that opened it. `Lemieux.CLI.TUI` traps exits for the length of
    # this call, so every one of them was left in its mailbox for the rest of
    # the sitting.
    defp detected(env) do
      caller = self()
      {asker, ref} = spawn_monitor(fn -> send(caller, {self(), Background.detect(env: env)}) end)

      receive do
        {^asker, background} ->
          Process.demonitor(ref, [:flush])
          background

        {:DOWN, ^ref, :process, ^asker, _reason} ->
          :unknown
      end
    end

    @doc false
    def child_spec(opts) do
      %{
        id: __MODULE__,
        start: {__MODULE__, :start_link, [opts]},
        type: :worker,
        restart: :transient
      }
    end

    # Each state group's shape and its reasoning live in `Lemieux.TUI.Types`;
    # these keep the public names (`t:Lemieux.TUI.line/0` and the rest).
    @typedoc "See `t:Lemieux.TUI.Types.line/0`."
    @type line :: Types.line()

    @typedoc "See `t:Lemieux.TUI.Types.processing_usage/0`."
    @type processing_usage :: Types.processing_usage()

    @typedoc "See `t:Lemieux.TUI.Types.history/0`."
    @type history :: Types.history()

    @typedoc "See `t:Lemieux.TUI.Types.turn/0`."
    @type turn :: Types.turn()

    @typedoc "See `t:Lemieux.TUI.Types.phase/0`."
    @type phase :: Types.phase()

    @typedoc "See `t:Lemieux.TUI.Types.catalog/0`."
    @type catalog :: Types.catalog()

    @typedoc "See `t:Lemieux.TUI.Types.appearance/0`."
    @type appearance :: Types.appearance()

    @typedoc "See `t:Lemieux.TUI.Types.resume/0`."
    @type resume :: Types.resume()

    @typedoc "See `t:Lemieux.TUI.Types.session_view/0`."
    @type session_view :: Types.session_view()

    @typedoc "See `t:Lemieux.TUI.Types.modal/0`."
    @type modal :: Types.modal()

    @typedoc "See `t:Lemieux.TUI.Types.in_flight/0`."
    @type in_flight :: Types.in_flight()

    @type t :: %__MODULE__{
            session: pid() | nil,
            id: String.t() | nil,
            conversation: Conversation.t(),
            lines: [line()],
            input: reference(),
            # The optional keys are what `Lemieux.TUI.Lifecycle.mount/1` learns
            # about a terminal; a state built by `new/1` alone has none of them.
            terminal: %{
              optional(:background) => Lemieux.TUI.Background.t(),
              optional(:colours) => Lemieux.TUI.Colour.depth(),
              optional(:signal_traps) => Lemieux.TUI.Signals.traps(),
              width: pos_integer(),
              height: non_neg_integer(),
              cursor_blink: %{visible?: boolean(), tick: reference() | nil},
              chrome_since: integer(),
              chrome_timer: %{timer: reference(), token: reference(), deadline: integer()} | nil,
              status_rotation: %{anchor: atom() | nil, next_at: integer() | nil},
              pastes: Lemieux.TUI.Pastes.t() | nil,
              draft_press: {non_neg_integer(), non_neg_integer()} | nil,
              link_press: {String.t(), {non_neg_integer(), non_neg_integer()}} | nil,
              hover: %{
                enabled?: boolean(),
                native?: boolean(),
                suspended?: boolean(),
                shape: :pointer | :restore,
                event: term()
              },
              feedback: %{text: String.t(), token: reference()} | nil,
              notices: Lemieux.TUI.Notices.t(),
              row_cache: %{width: pos_integer(), theme: Theme.t(), rows: map()} | nil,
              boot: %{steps: [map()], animation: term()},
              scroll_coalesce?: boolean(),
              scroll_pending: %{token: reference()} | nil,
              clipboard: (String.t() -> :ok | {:error, term()}),
              open_link: (String.t() -> :ok | {:error, term()}),
              title: (String.t() -> :ok | {:error, term()}),
              on_session_title: (String.t() | nil, String.t(), Path.t() | nil -> term()) | nil,
              on_exit: (map() -> term()),
              notify: (String.t() -> :ok | {:error, term()}),
              notifications?: boolean(),
              program_status:
                (Lemieux.Terminal.program_status() -> term())
                | (Lemieux.Terminal.program_status(), keyword() -> term()),
              program_status_title?: boolean(),
              last_program_status: Lemieux.Terminal.program_status() | nil,
              last_program_status_title: String.t() | nil,
              program_resume: (:clear | {String.t(), Path.t() | nil} -> term()) | nil,
              editor: (String.t() -> {:ok, String.t()} | {:error, term()}) | nil,
              paste_image: (-> {:ok, binary()} | {:error, term()}) | nil,
              repaint: non_neg_integer()
            },
            catalog: catalog(),
            appearance: appearance(),
            skills: [Skill.t()],
            tool_choices: %{
              standard: [Lemieux.Tool.t()],
              browser: map() | nil,
              statuses: [Session.tool_status()],
              command_policy: Conversation.command_policy(),
              elixir: :allow | {:deny, Lemieux.Tool.Profile.denial()},
              permissions: term() | nil,
              checkpoints: Path.t() | nil
            },
            resume: resume(),
            feedback_opts: keyword(),
            elixir_mode?: boolean(),
            turn: turn(),
            overlay:
              %{
                optional(:boot?) => boolean(),
                frame: non_neg_integer(),
                tick: reference(),
                frames: pos_integer(),
                time: float(),
                animation: term(),
                art: map() | nil,
                text: String.t(),
                background: String.t() | nil
              }
              | nil,
            clock: (-> integer()),
            tools: in_flight(),
            references: %{
              cwd: Path.t() | nil,
              home: Path.t() | nil,
              personal_dir: Path.t() | nil | :disabled,
              mcp_config: Path.t() | nil,
              environment: Environment.t() | nil,
              directory: String.t() | nil,
              entries: [Environment.directory_entry()],
              refreshed_at: integer() | nil,
              index: %{files: [String.t()], at: integer()} | :loading | nil,
              fuzzy: %{query: String.t(), matches: [String.t()]} | nil,
              config_path: Path.t() | nil,
              before_prompt: (pid() -> :ok | {:error, term()}) | nil,
              skill_load: %{task: Task.t(), session: Session.session()} | nil
            },
            status: %{
              line: module() | nil,
              compact_at: number() | nil,
              words: [String.t()] | nil,
              startup_animation: map() | false,
              followups: module() | nil,
              suggest_prompt: Suggestions.callback() | nil,
              renderers: Renderer.registry() | nil,
              keys: module() | Keys.t() | nil,
              layout: module() | nil,
              update: Updates.t()
            },
            command_index: non_neg_integer(),
            model_tab: String.t(),
            command_tab: String.t(),
            command_menu?: boolean(),
            history: history(),
            exit_armed: {reference(), integer()} | nil,
            scroll: non_neg_integer(),
            selection: Selection.t() | nil,
            session_view: session_view(),
            modal: modal()
          }

    # Keep defaults that depend on other modules at runtime to avoid
    # compile-time dependencies (see `Lemieux.Conversation`'s `:context`).
    # `Lemieux.TUI.Setup.new/1` builds the conversation and idle turn.
    #
    # The groups below (`terminal`, `catalog`, `tools`, `history` and the rest)
    # are state that is written together, and new state belongs in the group
    # whose lifecycle it shares rather than in a field of its own. Credo's
    # `StructFieldAmount` caps this struct at 31 fields — the size past which
    # the BEAM stops representing a map compactly — so a field is not free.
    defstruct session: nil,
              id: nil,
              conversation: nil,
              lines: [],
              # A handle on the editor widget's own state, which lives in Rust.
              # `new/1` fills it in — see the @moduledoc on what that costs and
              # buys.
              input: nil,
              # What the completion menus offer. See `t:catalog/0`.
              catalog: %{
                providers: [],
                models: [],
                models_by_provider: %{},
                choice_model: nil,
                discovery_ref: nil,
                model_choices: [],
                team_model_choices: [],
                model_tabs: [],
                model_tab_rows: 0,
                model_metadata: %{},
                preferred_models: %{},
                preferred_efforts: %{},
                recent_models: [],
                model_now: nil,
                discovered: [],
                efforts: [],
                mcp: []
              },
              # See `t:appearance/0`. `Lemieux.TUI.Screen` supplies the
              # fallback theme and registry.
              appearance: %{name: nil, colour: nil, theme: nil, themes: nil},
              skills: [],
              tool_choices: %{
                standard: [],
                browser: nil,
                statuses: [],
                command_policy: nil,
                elixir: :allow,
                # The host's `Lemieux.Extensions.Permissions` handle and
                # checkpoint directory, or nil when the feature is off.
                permissions: nil,
                checkpoints: nil
              },
              # `/resume`'s list, the session-start callbacks, and whether one is in
              # flight. See `t:resume/0`.
              resume: %{
                sessions: [],
                list: nil,
                list_all: nil,
                start: nil,
                new: nil,
                team_setup: nil,
                team_request: nil,
                busy?: false,
                initial_task: nil,
                startup_status: :idle,
                start_async: nil,
                task_supervisor: nil,
                monitor: nil,
                down: nil
              },
              # Where `/feedback` and `/reflect opportunities` write. Carried
              # rather than derived at the call site so a host that moved its
              # sessions directory moves the ledger with it, exactly as
              # `lmx feedback` does.
              feedback_opts: [],
              elixir_mode?: false,
              turn: nil,
              # A frame of the optional startup animation or a replay of
              # the default via `/habs`. Otherwise nil.
              overlay: nil,
              clock: nil,
              # Announced calls, the output streaming into them, and the
              # approval cards waiting on a decision, keyed by call id. See
              # `t:in_flight/0`.
              tools: %{
                calls: %{},
                outputs: %{},
                approvals: %{},
                denial_target: nil,
                permissions: %{},
                question_flow: nil,
                mcp_flow: nil,
                pending_steer: nil,
                systemone: nil
              },
              # Tab resolves paths against the session's working directory.
              # `Lemieux.TUI.Composer` supplies the default environment and
              # caches one directory listing so frames need no filesystem reads.
              references: %{
                cwd: nil,
                home: nil,
                personal_dir: nil,
                mcp_config: nil,
                environment: nil,
                directory: nil,
                entries: [],
                refreshed_at: nil,
                # Bounded, refreshable fuzzy index. See `Lemieux.TUI.FileIndex`.
                index: nil,
                fuzzy: nil,
                config_path: nil,
                before_prompt: nil,
                skill_load: nil
              },
              # Host settings. `Lemieux.TUI.Setup` also builds the renderer
              # registry, startup animation and update state. See
              # `Lemieux.TUI.Status`, `Lemieux.TUI.Processing`,
              # `Lemieux.TUI.Followup`, `Lemieux.TUI.Renderer`,
              # `Lemieux.TUI.Keys` and `Lemieux.TUI.Layout`.
              status: %{
                line: nil,
                compact_at: nil,
                words: nil,
                followups: nil,
                suggest_prompt: nil,
                renderers: nil,
                keys: nil,
                layout: nil,
                update: %{
                  host: nil,
                  phase: :idle,
                  task: nil,
                  pending: nil,
                  requested?: false,
                  restart_session: nil,
                  timer: nil,
                  installed: nil,
                  interacted?: false,
                  announced: nil
                }
              },
              command_index: 0,
              model_tab: "Automatic",
              command_tab: "Quick",
              command_menu?: true,
              # Input history, where you are in it, and the staged queue. One
              # field: `draft` exists only while `index` does, and the queue is
              # edited by the same keys. See `Lemieux.TUI.History`.
              history: %{
                entries: [],
                index: nil,
                draft: nil,
                queued: [],
                queued_selected: 1,
                revising: nil,
                revising_original: nil,
                file: nil,
                global: []
              },
              exit_armed: nil,
              # Rows from the newest, so `0` is following the transcript. See
              # `Lemieux.TUI.Window`.
              scroll: 0,
              # An in-progress or finished drag over the transcript, as
              # depth-and-column rather than a screen position, or nil. See
              # `Lemieux.TUI.Selection` for why, and for what still drops one.
              selection: nil,
              # What the session has reported about itself. See
              # `t:session_view/0`.
              session_view: %{
                assistants: %{active: nil, ids: %{}},
                team_models: nil,
                team_review: nil,
                suggestion: nil,
                requested_access_program: nil,
                confirmed_access_program: nil,
                access_request_id: nil,
                standard_access?: false,
                mcp: %{},
                mcp_ready?: true,
                mcp_announced?: false,
                plan: nil,
                plan_revision: 0,
                dismissed_plan: nil,
                planning: nil,
                plan_brief: nil,
                plan_collapsed?: false,
                plan_progress: nil,
                requests: 0,
                throughput: {0, 0},
                request_cap: nil,
                sandbox: nil,
                mcp_trust: nil,
                first_run: nil,
                banner?: false,
                outputs: [],
                noticed: []
              },
              # The panel holding the keyboard, if any. See `t:modal/0`.
              modal: nil,
              # Setup seeds dimensions for paging before the first resize.
              # Screen.panes/1 recomputes the layout from the current size.
              terminal: nil

    @doc """
    Builds the initial state.

    Public because `mount/1` is not the only caller: the tests build a state
    directly rather than standing up a terminal to get one.
    """
    @spec new(opts :: keyword()) :: t()
    def new(opts \\ []), do: Setup.new(opts)

    @impl ExRatatui.App
    def mount(opts), do: opts |> Lifecycle.mount() |> ProgramStatus.mounted()

    # Between frames, use `Lemieux.TUI.Screen.panes/1` for the current layout.
    @impl ExRatatui.App
    def render(state, frame) do
      visible = Composer.preview(state)
      Screen.render(visible, frame, fn panes -> Composer.autocomplete(visible, panes) end)
    end

    @doc """
    The accent colours `/color` offers, as `/color` spells them.

    Exposed so tests can check that the completion menu offers exactly
    the names the parser accepts.
    """
    @spec accents() :: [String.t()]
    def accents, do: Appearance.accents()

    # Activation blocks all but resizes. Settle pending scroll before
    # routing ordinary input, then give modals first claim on keys.
    @impl ExRatatui.App
    def handle_event(event, %{status: %{update: %{phase: phase}}} = state)
        when phase in [:apply, :restarting] and not is_struct(event, ExRatatui.Event.Resize),
        do:
          Hover.transition(Chrome.transition({:noreply, Updates.interact(state, event)}), event)
          |> ProgramStatus.transition(state, event)

    def handle_event(event, state),
      do:
        Hover.transition(
          Chrome.transition(route_event(event, Updates.interact(state, event))),
          event
        )
        |> ProgramStatus.transition(state, event)

    defp route_event(%ExRatatui.Event.FocusGained{}, state),
      do: {:noreply, Lifecycle.report_resume(state)}

    defp route_event(event, %{terminal: %{scroll_pending: %{}}} = state)
         when not is_struct(event, ExRatatui.Event.Mouse),
         do: handle_event(event, Pointer.flush_scroll(state))

    defp route_event(
           %ExRatatui.Event.Mouse{kind: kind} = event,
           %{terminal: %{scroll_pending: %{}}} = state
         )
         when kind not in ["scroll_up", "scroll_down"],
         do: handle_event(event, Pointer.flush_scroll(state))

    # Enhanced keyboard protocols also report releases. A released Shift+Enter
    # may arrive without Shift; treating it as another press submits the draft
    # immediately after inserting its newline.
    defp route_event(%ExRatatui.Event.Key{kind: "release"}, state), do: {:noreply, state}

    # The marquee hides the editor. Reveal it on the first key or paste,
    # leaving the boot log visible until session preparation finishes.
    defp route_event(%kind{} = event, %__MODULE__{overlay: %{}} = state)
         when kind in [ExRatatui.Event.Key, ExRatatui.Event.Paste],
         do: route_event(event, %{state | overlay: nil})

    # Keep learning the real terminal size during slow provider discovery.
    # The review uses the last resize to decide whether approval is visible.
    defp route_event(event, %{modal: %{kind: :team_setup, launching: _}} = state)
         when not is_struct(event, ExRatatui.Event.Resize),
         do: TeamLaunch.waiting(event, state)

    defp route_event(%ExRatatui.Event.Key{} = event, %__MODULE__{modal: %{}} = state),
      do: Modal.key(event, state)

    defp route_event(
           %ExRatatui.Event.Key{} = event,
           %__MODULE__{resume: %{startup_status: status}} = state
         )
         when status in [:loading, :failed],
         do: Lifecycle.starting_key(event, state)

    defp route_event(%ExRatatui.Event.Key{} = event, %{tools: %{question_flow: flow}} = state)
         when not is_nil(flow),
         do: QuestionInteraction.key(event, state, %{edit: &Composer.edit/2, run: &Effects.run/2})

    defp route_event(%ExRatatui.Event.Key{} = event, %{tools: %{mcp_flow: flow}} = state)
         when not is_nil(flow) do
      MCPInteraction.key(event, state, mcp_context(state))
    end

    # Cmd-Z takes back a pending steer where the terminal reports the Command
    # key, which only the kitty keyboard protocol does: Terminal.app, iTerm2
    # and VS Code keep Cmd-Z for their own Undo. The key map cannot name the
    # Command key, so it is caught here; Alt-Z, its stand-in for everyone
    # whose Option key sends Alt, is the key map's (`:revoke_steer`), so it
    # can be rebound like any other. `/unsteer` works everywhere.
    defp route_event(%ExRatatui.Event.Key{code: "z", modifiers: modifiers} = event, state) do
      if "super" in modifiers or "meta" in modifiers,
        do: Submission.revoke_steer(event, state),
        else: Composer.key(event, state)
    end

    defp route_event(%ExRatatui.Event.Key{code: "back_tab"} = event, state),
      do: Composer.cycle_tab_or_edit(event, state)

    defp route_event(%ExRatatui.Event.Key{code: "tab", modifiers: modifiers} = event, state)
         when is_list(modifiers) do
      if "shift" in modifiers,
        do: Composer.cycle_tab_or_edit(event, state),
        else: Composer.key(event, state)
    end

    defp route_event(%ExRatatui.Event.Key{code: code} = event, state) when is_binary(code),
      do: Composer.key(event, state)

    defp route_event(%ExRatatui.Event.Mouse{}, %{overlay: %{}} = state), do: {:noreply, state}

    defp route_event(%ExRatatui.Event.Mouse{} = event, %{modal: %{}} = state),
      do: Modal.mouse(event, state)

    defp route_event(%ExRatatui.Event.Mouse{} = event, %{tools: %{question_flow: flow}} = state)
         when not is_nil(flow), do: QuestionInteraction.mouse(event, state, flow)

    defp route_event(%ExRatatui.Event.Mouse{} = event, %{tools: %{mcp_flow: flow}} = state)
         when not is_nil(flow), do: MCPInteraction.mouse(event, state, mcp_context(state))

    defp route_event(%ExRatatui.Event.Mouse{} = event, state), do: Pointer.mouse(event, state)

    # Pasted text goes in whole. Re-dispatched as keystrokes it would be
    # indistinguishable from typing, and a pasted newline would send the
    # message half-written.
    defp route_event(%ExRatatui.Event.Paste{} = event, %__MODULE__{modal: %{}} = state),
      do: Modal.paste(event, state)

    defp route_event(%ExRatatui.Event.Paste{} = event, state), do: Composer.paste(event, state)

    # `render/2` is handed the frame and cannot write anything down, so the
    # size is learned here. Paging happens between frames and has to know how
    # tall a page is and how wide a row wraps.
    defp route_event(%ExRatatui.Event.Resize{width: width, height: height}, state),
      do:
        {:noreply,
         put_in(
           state.terminal,
           %{state.terminal | width: max(width, 1), height: max(height, 1)}
         )
         |> DiffPanel.resize()}

    defp route_event(_event, state), do: {:noreply, state}

    defp mcp_context(state) do
      %{
        edit: &Composer.edit/2,
        interrupt: &Composer.interrupt/1,
        continue: &Submission.continue_queued/1,
        policy: Choices.command_policy(state)
      }
    end

    # See `Lemieux.TUI.Replies`, which routes each to its module.
    @replies [
      :file_index,
      :image_pasted,
      :mcp_resources,
      :mcp_settled,
      :mcp_trust_check,
      :mcp_trust_result,
      :first_run_saved,
      :session_catalog,
      :write_preimage
    ]

    # Two-tuple replies handled directly by Effects.answer/2.
    @answers [
      :reflection_result,
      :retry_result,
      :opportunities_result,
      :refresh_result,
      :clear_result,
      :diff_result,
      :export_result,
      :copy_result,
      :command_answer,
      :doctor_result,
      :extension_result,
      :team_result,
      :undo_result,
      :rewind_result,
      :mcp_prompts_result,
      :mcp_listing,
      :said
    ]

    # Settle pending scroll before ordinary messages. Match the startup
    # task by reference before handling replies from other tasks.
    @impl ExRatatui.App
    def handle_info(message, state) do
      flushed? = not is_nil(state.terminal.scroll_pending)
      hover_event = if flushed?, do: nil, else: message

      route_info(message, state)
      |> Chrome.transition()
      |> Hover.transition(hover_event)
      |> ProgramStatus.transition(state, message)
    end

    defp route_info({:scroll_flush, token}, state), do: Pointer.scroll_flush(state, token)

    defp route_info(message, %{terminal: %{scroll_pending: %{}}} = state) do
      case route_info(message, Pointer.flush_scroll(state)) do
        {:noreply, next, opts} ->
          case Keyword.delete(opts, :render?) do
            [] -> {:noreply, next}
            rest -> {:noreply, next, rest}
          end

        other ->
          other
      end
    end

    defp route_info(:terminal_continued, state), do: {:noreply, Lifecycle.report_resume(state)}

    defp route_info(:begin_startup, state),
      do: {:noreply, Lifecycle.begin_startup(state), render?: false}

    defp route_info(:external_edit, state),
      do: {:noreply, state |> Composer.external_edit() |> Lifecycle.report_resume()}

    defp route_info(
           {ref, {:ok, details, ready_opts}},
           %__MODULE__{resume: %{initial_task: %Task{ref: ref}}} = state
         ),
         do: Lifecycle.started(state, ref, details, ready_opts)

    defp route_info(
           {ref, {:error, reason}},
           %__MODULE__{resume: %{initial_task: %Task{ref: ref}}} = state
         ),
         do: Lifecycle.start_failed(state, ref, reason)

    defp route_info(
           {:DOWN, ref, :process, _pid, reason},
           %__MODULE__{resume: %{initial_task: %Task{ref: ref}}} = state
         ),
         do: {:noreply, Lifecycle.startup_failed(state, reason)}

    defp route_info(
           {:DOWN, ref, :process, _pid, reason},
           %__MODULE__{resume: %{monitor: ref}} = state
         ),
         do: {:noreply, Lifecycle.session_down(state, reason)}

    defp route_info(
           {ref, result},
           %__MODULE__{references: %{skill_load: %{task: %Task{ref: ref}}}} = state
         ),
         do: {:noreply, SkillLoading.answer(state, result)}

    defp route_info(
           {:DOWN, ref, :process, _pid, _reason},
           %__MODULE__{references: %{skill_load: %{task: %Task{ref: ref}}}} = state
         ),
         do: {:noreply, SkillLoading.failed(state)}

    # Replies from the tasks the screen sends off so it never waits.
    defp route_info(message, state)
         when is_tuple(message) and elem(message, 0) in @replies,
         do: {:noreply, Replies.handle(message, state)}

    defp route_info({:tasks_result, session, token, kind, result}, state),
      do: TaskPanel.answer_reply(state, session, token, kind, result)

    defp route_info({:tasks_tick, session, token}, state),
      do: TaskPanel.tick_reply(state, session, token)

    defp route_info({:team_launch, session, result}, state),
      do: TeamLaunch.answer(state, session, result)

    defp route_info({:team_review, session, result}, state),
      do: TeamReview.answer(state, session, result)

    # A workflow can return a turn, a status line or a team review. Only
    # the screen still awaiting that task may act on the result.
    defp route_info(
           {ref, result},
           %{history: %{dispatch: %{waiting: {:workflow, %Task{ref: ref}}} = dispatch}} = state
         ) do
      Process.demonitor(ref, [:flush])
      dispatch_result(state, dispatch, result)
    end

    defp route_info(
           {:DOWN, ref, :process, _pid, _reason},
           %{history: %{dispatch: %{waiting: {:workflow, %Task{ref: ref}}}}} = state
         ),
         do: route_info({ref, {:said, "Workflow command stopped."}}, state)

    defp route_info({:prompt_picker_result, session, token, result}, state),
      do: {:noreply, PromptPicker.loaded(state, session, token, result)}

    defp route_info({:inspector_result, token, result}, state),
      do: {:noreply, Reports.loaded(state, token, result)}

    defp route_info({:inspector_copied, token, result}, state),
      do: {:noreply, Inspector.copied(state, token, result)}

    defp route_info({:browser_panel_result, session, token, result}, state),
      do: {:noreply, BrowserPanel.answer(state, session, token, result)}

    defp route_info({:tools_panel_result, session, token, result}, state),
      do: {:noreply, ToolsPanel.answer(state, session, token, result)}

    defp route_info(:repaint_done, state), do: {:noreply, put_in(state.terminal.repaint, 0)}

    # The last opening question was answered with something staged, or a
    # session started before the screen left a `:prompt` to send; see
    # `Lemieux.TUI.History.answered/2`.
    defp route_info({:suggest_prompt, token}, state),
      do: {:noreply, Suggestions.request(state, token)}

    defp route_info({:prompt_suggestion, token, text}, state),
      do: {:noreply, Suggestions.arrive(state, token, text)}

    defp route_info(:continue_queued, state), do: Submission.continue_queued(state)

    # SIGTERM, through the trap a host asked `mount/1` to set: leave as
    # Ctrl-C twice does, so the terminal is restored. See
    # `Lemieux.TUI.Signals`.
    defp route_info({:terminal_signal, signal}, state), do: Lifecycle.signalled(state, signal)

    defp route_info({:version_notice, notice}, state) when is_binary(notice),
      do: {:noreply, Notices.say(state, :info, notice)}

    defp route_info(:check_update, state), do: {:noreply, Updates.check(state)}
    defp route_info({:update_check, token}, state), do: {:noreply, Updates.poll(state, token)}

    defp route_info(:restart_update, %{status: %{update: %{phase: :restarting}}} = state),
      do: Lifecycle.stopping(state, :restart)

    defp route_info(:update_idle, state), do: {:noreply, Updates.tick(state)}

    defp route_info({ref, result}, %{status: %{update: %{task: %Task{ref: ref}}}} = state) do
      Process.demonitor(ref, [:flush])
      {:noreply, Updates.result(state, result)}
    end

    defp route_info(
           {:DOWN, ref, :process, _pid, reason},
           %{status: %{update: %{task: %Task{ref: ref}}}} = state
         ),
         do: {:noreply, Updates.result(state, {:error, reason})}

    defp route_info({:open_link_result, result}, state),
      do: Pointer.open_link_result(state, result)

    defp route_info({:feedback_expired, token}, state), do: Flash.expire(state, token)
    defp route_info({:notices_expired, token}, state), do: Notices.expire(state, token)
    defp route_info({:compact_tick, tick}, state), do: Events.compact_tick(state, tick)

    defp route_info({:lemieux, id, event}, %__MODULE__{id: id} = state),
      do: Events.handle(state, event)

    # Effects forwards replies to `Lemieux.Conversation.Dispatch`.
    # Compaction also needs local error cleanup and queue continuation.
    defp route_info({:compaction_result, {:error, _reason}} = message, state) do
      state
      |> Events.remove_compact_row()
      |> Effects.answer(message)
      |> Submission.continue_queued()
    end

    defp route_info({:compaction_result, _result} = message, state),
      do: state |> Effects.answer(message) |> Submission.continue_queued()

    defp route_info({tag, _result} = message, state) when tag in @answers,
      do: {:noreply, Effects.answer(state, message)}

    defp route_info({:provider_lookup, ref, answer}, %{catalog: %{discovery_ref: ref}} = state)
         when is_reference(ref) do
      state = put_in(state.catalog.discovery_ref, nil)
      {:noreply, Effects.answer(state, answer)}
    end

    defp route_info({:provider_lookup, _stale, _answer}, state), do: {:noreply, state}

    # Answers carrying what was asked beside the result, such as a `!cmd`
    # and the command line it ran or an MCP prompt and its server.
    defp route_info({tag, _first, _second} = message, state)
         when tag in [
                :shell_result,
                :mcp_prompt_result,
                :account_usage_result
              ],
         do: {:noreply, Effects.answer(state, message)}

    defp route_info({:mcp_result, _action, _result, _statuses} = message, state),
      do: {:noreply, Effects.answer(state, message)}

    defp route_info({:mcp_inspection, session, name, token, result}, state),
      do: MCPInteraction.inspection_result(state, session, name, token, result)

    defp route_info({:mcp_authorize, url}, %{tools: %{mcp_flow: flow}} = state)
         when not is_nil(flow),
         do:
           {:noreply,
            put_in(state.tools.mcp_flow.notice, "Finish sign-in in your browser: " <> url)}

    defp route_info({:mcp_authorize, _url}, state), do: {:noreply, state}

    defp route_info(
           {:mcp_ui_result, session, token, action, result, statuses, tool_statuses},
           state
         ),
         do:
           MCPInteraction.ui_result(
             state,
             session,
             token,
             action,
             result,
             statuses,
             tool_statuses
           )

    # The automatic refresh speaks only when it re-attached something: nobody asked
    # for it, so "every attached file is current" is a line about nothing, and a
    # failure is not news either. The typed `/refresh` still reports all three
    # outcomes, through the answer clause above.
    defp route_info({:refresh_result, :automatic, {:ok, count}}, state) when count > 0,
      do: {:noreply, Effects.fold(state, {:refresh_result, {:ok, count}})}

    defp route_info({:refresh_result, :automatic, _result}, state), do: {:noreply, state}

    defp route_info({:models_discovered, models}, state) when is_list(models),
      do: {:noreply, Choices.discovered(state, models)}

    defp route_info({:model_catalog, provider, models, notice}, state) when is_list(models) do
      catalog =
        CatalogState.replace(
          state.catalog,
          provider,
          models,
          state.conversation.model
        )

      state = %{state | catalog: catalog}
      texts = if is_binary(notice), do: [notice], else: []
      {:noreply, Notices.replace(state, {:model_catalog, provider}, :warning, texts)}
    end

    defp route_info({:resume_result, _reference, {:ok, details, sessions}}, state),
      do: {:noreply, Lifecycle.switched(state, details, sessions, "resumed")}

    defp route_info({:recent_sessions, session, sessions}, %__MODULE__{session: session} = state) do
      models = for %{model: model} <- sessions, is_binary(model), do: model
      recent = Enum.uniq(state.catalog.recent_models ++ models)

      {:noreply,
       %{
         state
         | resume: %{state.resume | sessions: sessions},
           catalog: %{state.catalog | recent_models: recent}
       }}
    end

    defp route_info({:recent_sessions, _, _}, state), do: {:noreply, state}

    defp route_info({:resume_picker_index, ref, result}, state),
      do: {:noreply, ResumePicker.loaded(state, ref, result)}

    defp route_info({:new_result, {:ok, details, sessions}}, state),
      do: {:noreply, Lifecycle.switched(state, details, sessions, nil)}

    defp route_info({:resume_result, _id, {:error, reason}}, state),
      do: {:noreply, Lifecycle.resume_failed(state, reason)}

    defp route_info({:new_result, {:error, reason}}, state),
      do: {:noreply, Lifecycle.new_failed(state, reason)}

    defp route_info({:ctrl_c_expired, token}, state), do: Composer.exit_expired(state, token)
    defp route_info({:cursor_blink, tick}, state), do: Composer.blink(state, tick)
    defp route_info({:chrome_tick, token}, state), do: Chrome.tick(state, token)
    defp route_info({:habs_tick, token}, state), do: Lifecycle.habs_tick(state, token)

    defp route_info({:startup_step, id, text, status}, state),
      do: {:noreply, Boot.observe(state, id, text, status)}

    defp route_info({kind, _token, _result} = message, state)
         when kind in [:diff_files, :diff_preview],
         do: {:noreply, DiffPanel.answer(state, message)}

    defp route_info({:activity_tick, token}, state), do: Turn.tick(state, token)

    defp route_info({:config_reload_notice, session, kind, texts}, %{session: session} = state),
      do: {:noreply, Notices.replace(state, :config_reload, kind, texts)}

    defp route_info(message, %{history: %{dispatch: %{} = dispatch}} = state) do
      case PromptDispatch.receive_reply(state, message) do
        {:retry_result, _} = result -> dispatch_result(state, dispatch, result)
        next -> {:noreply, next}
      end
    end

    defp route_info(_message, state), do: {:noreply, state}

    defp dispatch_result(state, dispatch, result) do
      state = %{state | history: Map.delete(state.history, :dispatch)}

      if state.session == dispatch.session and not state.resume.busy? do
        workflow_result(state, result)
      else
        {:noreply, state}
      end
    end

    defp workflow_result(state, {:team_review, session, result}),
      do: TeamReview.answer(state, session, result)

    defp workflow_result(state, {:checkpoint, token, result}),
      do: state |> CheckpointPicker.answer(token, result) |> Submission.continue_queued()

    defp workflow_result(%{modal: %{kind: :checkpoints}} = state, {:said, _} = result),
      do: state |> Modal.close() |> Effects.answer(result) |> Submission.continue_queued()

    defp workflow_result(%{modal: %{kind: :feedback}} = state, {:said, text}),
      do: state |> FeedbackWizard.failed(text) |> Submission.continue_queued()

    defp workflow_result(%{conversation: %{bug_report: %{phase: phase}}} = state, {:said, text})
         when phase in [:preparing, :submitting] do
      tag = if phase == :submitting, do: :bug_submit_result, else: :bug_report_result
      state |> Effects.answer({tag, {:error, text}}) |> Submission.continue_queued()
    end

    defp workflow_result(%{conversation: %{busy?: true}} = state, {:send_prompt, _, _}),
      do: {:noreply, Effects.answer(state, {:said, "Busy · retry the command when idle"})}

    defp workflow_result(state, result),
      do: state |> Effects.answer(result) |> Submission.continue_queued()

    @impl ExRatatui.App
    def terminate(reason, state) do
      ProgramStatus.terminate(reason, state)
      Lifecycle.terminate(reason, state)
    end
  end
end
