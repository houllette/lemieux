# CLI and terminal UI

`lmx` is an open-source terminal coding agent built on the Lemieux runtime.
This page is the reference for its commands, keys, options, environment
variables and exit statuses. [Everyday use](everyday.md) is the walk-through,
[First session with lmx](getting-started.md) gets it installed, and
[Configuration](configuration.md) covers `~/.lmx/config.json`. The
[glossary](index.md#words-you-will-meet) defines the terms these pages use,
such as host, session, transcript, harness, checkpoint and scout.

Help is built in:

```sh
lmx --help            # commands, common options, exit statuses, links
lmx help TOPIC        # one topic in full
lmx mcp --help        # a command's own topic, where it has one
```

The topics are `config`, `models`, `permissions`, `sandbox`, `mcp`,
`plugins`, `skills`, `extensions`, `sessions`, `agent-memory`, `environment`, `options` (the flags
`lmx --help` leaves out, apart from the MCP OAuth flags in `mcp` and the
builder flags in `learning`), `learning` (the experimental
harness-learning commands) and `desktop` (`lmx desktop`).

A standard interactive session can restore a relevant saved decision
after compaction. `/agent-memory why` shows the last automatic recall.
Use `lmx agent-memory enable` once per workspace to allow new interactive
sessions to save explicit project decisions and successful check totals
and share matching evidence with the configured model. Inspect with
`lmx agent-memory list`, `search QUERY` or `status`. Withdraw consent with
`lmx agent-memory disable`. See [memory controls](agent-memory.md).

Both the TUI and `lmx run` accept `--agent-memory session|project|off`.
An explicit mode overrides enrollment. Headless runs default to `off`.
With explicit `project` mode, `--memory-auto` can match a relevant key.
`--memory-embedder MODEL` allows search queries and readable candidates
to reach a local embedding service. See `lmx help agent-memory`.

## Commands

| Command | What it does |
| --- | --- |
| `lmx`, `lmx tui` | Open the full-screen [terminal UI](#terminal-ui) |
| `lmx run PROMPT` | Answer one prompt and exit, for scripts and CI ([one-shot command](#one-shot-command)) |
| `lmx agent-memory` | Inspect and manage [project decisions](agent-memory.md) offline |
| `lmx log SESSION` | Print a stored conversation ([transcripts](#transcripts-resume-and-fork)) |
| `lmx fork SESSION [CUT]` | Copy a conversation so you can branch from it |
| `lmx request SESSION ID` | Print the stored request snapshot for one model call |
| `lmx explain` | Print, as JSON, what a new session would start with, without calling a model |
| `lmx browser status\|install blood\|doctor\|verify FILE` | [Verify an application](browser.md) without model calls |
| `lmx mcp add\|list\|trust\|untrust\|import` | Manage MCP servers ([plugins, extensions and MCP](#plugins-extensions-and-mcp-servers)) |
| `lmx plugin install\|list\|remove` | Save or forget Claude Code-compatible plugins |
| `lmx extension catalog`, `list`, `info NAME`, `doctor`, `inventory` | Inspect bundled features, installed builds and compatibility without running extension code |
| `lmx extension new NAME [--project]` | Write a script or [start a Mix project](first-extension.md) |
| `lmx extension add NAME@VERSION`, `update`, `remove`, `sync [--locked]` | Manage [exact package pins](extension-packages.md) and the offline cache |
| `lmx skills` | List the Agent Skills a session finds, where each came from, and whether it is enabled |
| `lmx desktop install\|uninstall\|status` | On Linux, add `lmx` to the desktop's application launcher, or remove it ([Desktop launchers and Omarchy](desktop.md)) |
| `lmx update [--check]` | Install a newer verified release from a terminal, or say whether one is available ([Updates](releases.md#updates-from-the-tui)) |
| `lmx help [TOPIC]` | Print the help, or one topic |
| `lmx feedback`, `lmx corpus`, `lmx harness` | Experimental [harness-learning commands](#harness-learning-and-feedback-commands) |
| `lmx --version` | Print the version |

`lmx explain` reports the model and what chose it (`model_source`), route,
tools, limits, applied defaults and log file as JSON. It shows credential
status without exposing values. For Vertex, `not_required` means startup
needs no API key. OAuth happens at request time.

The command makes no model request, though extension code or a gateway
lookup can still run. `--explain-against FILE` compares with a saved report,
and `--no-user-extensions` leaves your own extensions out. If two tools share
a name, the command prints the report and exits 1 because a session would
refuse to start. See [Troubleshooting](troubleshooting.md).

`lmx skills` lists the Agent Skills and legacy commands a session started
in this directory finds: for each, where it came from (bundled, Omarchy, a
personal directory, the repository, `--skill-dir` or a plugin), whether it is
enabled, disabled in the config or invocable only one way, its path and real
path, and the copies of its name it hid. It also says whether Omarchy's
skills are read and where it looked, and prints the notices about skills.
It takes `-C DIR`, `--config`, `--skill-dir`, `--plugin-dir`,
`--marketplace` and `--plugin` as `lmx run` does, and `--json` for scripts.
[Agent Skills](configuration.md#agent-skills-and-legacy-commands) has the
order skills are read in and the `"skills"` settings.

The terminal UI and `lmx run` start a session the same way: the same model
choice, workspace, tools and defaults. [Configuration](configuration.md#defaults-lmx-turns-on-and-the-keys-that-change-them)
lists the defaults and the settings that change them, and the [trust
model](../SECURITY.md#what-lmx-trusts-by-default) says what runs without
asking.

### From a source checkout

Every command on this page also runs from a clone of the repository, through
Mix:

```sh
git clone https://github.com/houllette/lemieux
cd lemieux
mise install
mise exec -- mix deps.get
mise exec -- mix lmx                                  # the terminal UI
mise exec -- mix lmx run "Summarize this repository"
mise exec -- mix lmx -C ../my-project                 # work in another repository
mise exec -- mix lmx help models
```

`mix lmx` takes exactly the installed binary's arguments, and the hints it
prints say `mix lmx` instead of `lmx`. `mix lmx.tui` still works and is the
same as `mix lmx tui`.

The bundled [System One compaction](configuration.md#system-one-compaction) extension is
part of the release host in `dist/lmx`, a Mix project with its own
dependencies. To include it, fetch them once and run from there; the agent
still works in the repository root, not in `dist/lmx`:

```sh
cd dist/lmx
mise exec -- mix deps.get
mise exec -- mix lmx
```

To use the checkout from any directory, define a shell function (change the
path to your clone):

```sh
lmx() { mise -C ~/src/lemieux exec -- mix lmx -C "$PWD" "$@"; }
```

Mix prints compile progress on standard output, so run
`mise exec -- mix compile` once before you redirect `mix lmx run …` into a
file or a pipe. A source run from the repository root also reads the
checkout's own `.env`; a run from `dist/lmx` and the installed `lmx` read
none (see [Environment variables](#environment-variables)).

## Terminal UI

```sh
lmx [OPTIONS]
lmx tui [OPTIONS]
lmx --prompt TEXT [OPTIONS]
```

Bare `lmx` opens the full-screen terminal UI. You type a prompt; the agent
works through its tools on screen; you can steer it, queue the next message,
answer its questions, approve calls and take its changes back. The installed
binary is a native OTP release, so the screen's native library ships inside
it. A model specification that does not parse, or names a provider `lmx` does
not know, stops it before the screen opens, with `lmx run`'s sentence and
status 2.

**When it starts.** A temporary box inside the transcript shows the startup
banner, which states the actual permission mode and sandbox. The default policy
is `auto`; the banner names the active sandbox or its absence, followed by
workspace/configuration notices and the MCP servers that connected. The box closes five
seconds after its newest line, or at once on Esc. The startup never waits: MCP
servers connect in the background (`connecting NAME…` on the status line,
details in `/mcp`), and you can type while the session starts; Enter queues
the draft until it is ready. If the session cannot start, `/model`,
`/provider` and `/quit` still work, and choosing a model or provider starts
it again. If the session process crashes, a row says so and Enter on an empty
line resumes it.

**With a first prompt.** `lmx --prompt TEXT` opens the terminal UI and sends
`TEXT` as its first message, shown as if you had typed it. It waits in the
queue while the session starts, and is sent once the session is up and
these questions are answered: the provider panel below, and whether to
start the repository's MCP servers. With `-c` or `--resume`, it is that
session's next message. Write `--prompt=TEXT` when `TEXT` starts with `-`.
An empty `TEXT` is refused. `lmx run` does not take `--prompt`; its prompt
is its argument. Launchers use it to start an interactive session with a
task ([Desktop launchers and Omarchy](desktop.md#starting-lmx-from-a-launcher-or-an-agent-selector)).

**With a team or swarm.** `lmx --team` and `lmx --swarm` open the
[setup wizard](teams.md#start-a-team). Here `--prompt TEXT` prefills the
goal for editing. The lead receives the brief when you choose **Draft plan**.
You can also open setup with **F6** in an ordinary session.

**With no usable key**, a *Choose a model provider* panel opens. Pick a
provider and paste its API key; it is saved to `~/.lmx/config.json` (mode
`0600`) with that provider's model. A provider whose key is already set needs
nothing pasted, and when a local Ollama serves a model that can call tools, a
last row offers it with no key. No provider is selected unless you named the
model or resumed a session: then its provider is selected, its row carries
your model, the panel says which model has no key, and a key pasted there is
saved alone, leaving the session and your configured model as they were.
Esc closes the panel with `no key
saved · set one in your environment, or paste it here at the next start`,
followed by the `/provider` switches that work now, such as
`/provider ollama`. The panel opens again the next time `lmx` starts.
Meanwhile `/provider ollama` switches to a model the local Ollama serves,
asking Ollama again when it found none as `lmx` started (`/model NAME` then
picks another it serves). `/provider` saves no key.
[Which model lmx starts on](#which-model-lmx-starts-on) says when the panel
appears.

**When a repository's `.mcp.json` is not yet trusted**, a panel lists each
server's command or URL and the variables it reads, and asks before anything
starts; see [Repository MCP servers wait for
trust](configuration.md#repository-mcp-servers-wait-for-trust).

**On screen.** The header reads `lemieux (vX) · DIR · NAME · PROVIDER · MODEL
· effort E`, where DIR is the working directory (`~` for your home,
shortened when it is long) and NAME is the session's name. The terminal tab
or window title becomes `lmx | NAME | DIR`. The status line under the input
box shows the context use, the spend, the permission mode when permissions
are on, and `req N/M` when a request cap is set. A live row at the foot of
the transcript says what the turn is doing right now: `thinking (40s)`,
`running bash (2m)`, `waiting for your approval of bash`.

In a narrow window, the version, directory and session name stay fixed while
metadata to their right scrolls one terminal column every 250 ms. A very long
identity is shortened with an ellipsis. The status line uses stationary groups
of complete stats: each group stays for five seconds, then the next group
appears, repeating after every stat has been shown. A stat too wide for its
own page is explicitly shortened with an ellipsis. The permission mode stays
fixed, incoming transcript additions preserve progress, and a wide enough
window shows everything statically.

**When it ends.** On a clean exit, `lmx` prints where the conversation went:
``lmx: session NAME is saved · `lmx --resume NAME` resumes it`` (with `-C DIR`
when the session worked in another directory). This names the session you just
left, including an idle new session or one selected with `/resume`. A local
`/name` caption appears alongside its derived player name; the resume command
uses that player name, such as `maxime-comtois`, so you can retype it easily.

Besides the conversation, the terminal UI gives you:

- a [command palette](#slash-commands) with a short Quick list, a grouped
  catalog, and separate source tabs for Project, Personal, Claude, Codex,
  Agents, System, Plugins and `--skill-dir` when available. Typing a name
  searches commands and skills together. The model picker puts preferred
  and recent models first, then the rest by release date, with deprecated
  models marked near the end;
- a Todo List above the input while a task is open, with its revision and
  completion count; F5 or its title opens the full wrapped list, and Alt-M
  minimizes or expands the pinned view. The inspector scrolls with arrows,
  PgUp/PgDn and Home/End; M toggles the pinned view and Esc returns to the
  draft. Completed lists stay available through F5. `todo` receipts use colored Completed, In progress and
  Pending labels, and separate tool groups have a blank row between them;
- edits, writes and patches drawn as numbered diffs, and the full output of
  any recent tool call a Ctrl-O away;
- a fuzzy `@` file picker that skips ignored files, and images pasted from
  the clipboard with Ctrl-V ([Attaching files](#attaching-files));
- input history shared across sessions (`~/.lmx/history.jsonl`, private, the
  last 1,000 lines), searched with Ctrl-R;
- a desktop notification (OSC 9 and the bell) when a long turn ends or a turn
  waits for you; Alt-N turns it off until you quit, `"notifications": false`
  for good;
- program status ([OSC 7501](https://www.superlogical.com/rex/docs/build/program-status))
  for terminals and multiplexers that display agent activity: working, waiting
  for permission or an answer, finished, or failed. Reports use `app=lemieux`
  and stay enabled when desktop notifications are off. Cancellation reports
  idle; quitting clears the screen's status. Unsupported terminals ignore it;
- a follow-up hint in the empty input box after a turn, taken with Tab. It is
  guessed from what the turn's tools did, never by a model call;
- the repository's instructions, skills and legacy slash commands, and the
  plugins you selected ([Workspace discovery](configuration.md#workspace-discovery)).
  A user-invocable skill is another slash command (`/NAME [ARGUMENTS]`, or
  `/PLUGIN:NAME` for a plugin's), on the completion menu's tab for where it
  came from; the bundled `/create-extension` and `/evaluate-extension`
  skills sit with `lmx`'s own commands and help you write and check an
  extension;
- local models: when an Ollama daemon is running, its models that can call
  tools appear under `/provider ollama` and `/model`. `/provider ollama`
  switches to the Ollama model you pinned or used recently, else to the one
  `lmx` would start on by itself. `OLLAMA_API_KEY` adds Ollama Cloud's
  catalog;
- with Ixway and direct API keys both configured, `/provider` offers both
  routes and `/model` shows models for the selected provider. Ixway models
  open in the Ixway tab, with qualified provider routes in separate tabs.

**Updates.** `lmx update` installs a newer verified release from a terminal,
without a session, a key or a readable config file; `lmx update --check` only
reports ([Updates](releases.md#updates-from-the-tui)). On macOS and Linux,
the installed binary also checks the project's GitHub releases when the
terminal UI opens, after `/new` and `/resume`, and
hourly while it is open. It installs an update only after the release's
signed manifest verifies against the Ed25519 public key built into the
binary; a release whose signature is missing or does not verify is reported
in the notice box and never installed. An offline or failed check stays
silent. A compatible update may load into the running screen; otherwise it
applies at the next start. `/update` can restart the installed TUI and resume
this exact session once it is idle and its draft is empty. A new screen with
no interaction or conversation restarts automatically after installation;
otherwise it waits for you. The first start after it links that release's
changelog. `LMX_CHECK_UPDATES=0` turns the automatic checks off;
`/update` still checks. `LMX_AUTO_UPDATE=0` keeps the notices and installs
only when you run `/update`. Selecting your own extensions also turns
automatic installation off; `/update` still installs, and the update applies
at the next start. An `lmx` unpacked by hand and the experimental Windows
build show notices only. A source checkout checks nothing on its own:
`/update` fast-forwards a clean checkout from its upstream, then says to run
`mix deps.get` and restart `mix lmx`. `lmx run` and embedded hosts never
check. See [Updates from the TUI](releases.md#updates-from-the-tui).

**Request priority.** `/priority` opens the active model's service-tier picker.
Standard uses the connection's baseline and appears selected for sessions
using its implicit default. Flex, Fast, and Ultrafast appear when the catalog
or route advertises a wire mapping. The saved selection applies from the next
request, including another request in the same turn. The header shows the
requested nonstandard tier. Reasoning effort remains a separate setting.
`/fast`, `/fast on`, `/fast off`, and `/fast ultrafast` continue to work for
existing workflows and saved sessions.

Ixway uses its advertised `ixway_priority_tiers` or legacy `ixway_fast_modes`.
Catalog availability describes request compatibility. The provider determines
regional availability, account access, and the tier actually served. The
pinned catalog enables Flex for GPT-6.1 Sol and Groq GPT-OSS 120B. GPT-6.2 Sol,
GPT-6.2 Astra and Bedrock models have no Flex mapping in this catalog.
[OpenAI Flex](https://developers.openai.com/api/docs/guides/flex-processing) ·
[Bedrock service tiers](https://docs.aws.amazon.com/bedrock/latest/userguide/service-tiers-inference.html) ·
[Groq Flex](https://console.groq.com/docs/flex-processing)

**Codex account models.** The Codex subscription picker fetches visible models
for the same account and access credential used by the existing ReqLLM Codex
transport. Discovery runs in the background, caches successful results for five
minutes, and checks for changed sign-ins every 30 seconds. Explicit ReqLLM OAuth
file overrides take precedence over native Codex borrowing. Discovery reads no
refresh tokens and never refreshes credentials or runs inference. `--config none`
skips native sign-in discovery. Custom inference endpoints are not guessed.
Failures show a notice and preserve the selected model, recent choices, and
provider-scoped model/effort preferences; newly returned IDs remain selectable
even before bundled metadata knows about them. Account changes discard the
previous catalog. This uses the existing Codex backend route, whose token and
endpoint contract differs from the public [Sign in with ChatGPT catalog](https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference).

### Keys

| Key | What it does |
| --- | --- |
| Enter | Take the action shown on the highlighted suggestion. With no menu, send the input, or a [steer](#steering-and-the-queue) during a turn |
| Tab | Fill the highlighted suggestion, including while the agent works; with no menu, take the follow-up hint in an empty idle box, or queue the draft during a turn |
| Shift-Enter | New line, where the terminal reports Shift with Enter |
| Ctrl-J, or `\` at the end of a line then Enter | New line, in any terminal |
| Up / Down | Move through suggestions or the lines of a draft; Up at the first line browses history, Down on the current draft moves to its end |
| Alt-Up / Alt-Down | Browse input history |
| Ctrl-R | Search input history across sessions; Enter or Tab takes an entry, Esc restores the draft |
| Ctrl-G | Edit the draft in `$VISUAL` or `$EDITOR` (`vi` when neither is set); not on native Windows yet |
| Ctrl-V | Attach the image on the clipboard as an `@path` reference |
| Shift-Up, F6, or click Tasks | Open native background tasks: status, live logs, cancellation and observation controls; in a multiline draft use F6 or the badge |
| Shift-Up / Shift-Down in a multiline draft | Extend or shrink the text selection across visible lines, including soft-wrapped lines |
| Shift-Down / Esc in Tasks | Close the task list or output inspector and return to the draft; nested forms keep their editing keys, with Esc going back |
| F5 or click Todo List | Inspect the plan brief and all Todo items, including wrapped titles and subtasks. Esc closes |
| Alt-M | Minimize or expand the pinned Todo List to a one-row summary |
| Ctrl-O | Page through the full output of recent tool calls (less-style keys, ←/→ between outputs, q or Esc to close) |
| Page Up / Page Down | Page through the active list or report. Outside a menu, scroll the transcript |
| Ctrl-Shift-Up / Ctrl-Shift-Down | Scroll the transcript three rows |
| Esc | Clear the input, the selection and the completion menu, and close the notice box |
| Ctrl-C | Cancel the running turn; when idle, press it twice to quit |
| Shift-Tab | Cycle slash menu tabs or model routes. Outside these menus, cycle permission modes (ask → accept edits → auto → read only) when enabled |
| Alt-1 to Alt-9 | Select a queued message |
| Alt-E / Alt-U | Revise / discard the selected queued message |
| Alt-Z | Take back the steer waiting for the next model request, as `/unsteer` does |
| Alt-N | Turn desktop notifications off or on until you quit |
| `a` or `aN` on an approval card | Allow the call and remember the card's suggested rule or mode |
| Enter on an empty line after a crash | Resume the crashed session |

`/help` lists the same keys. Other editing keys (cursor and word motion,
deletion, selection with Shift, paste) belong to the input box. Among them,
Ctrl-U deletes back to the start of the line, and is what most macOS
terminals send for Cmd-Backspace; Ctrl-W and Alt-Backspace (Option-Backspace)
delete a word; Ctrl-Z undoes. Every binding
above can be changed with `"keys"` in `~/.lmx/config.json`; [Rebinding
keys](terminal-ui.md#rebinding-keys) lists the action names.

**On macOS, let Option send Alt.** Alt-1 to Alt-9, Alt-E, Alt-U, Alt-Z and
Alt-N need the Option key to act as Alt (Meta). Out of the box, macOS
terminals type characters instead: Option-1 types `¡`, and Option-E, U and N
are dead keys. Turn it on in:

- Terminal.app: Settings > Profiles > Keyboard > *Use Option as Meta key*;
- iTerm2: Settings > Profiles > Keys > *Left Option key*: Esc+;
- VS Code: `"terminal.integrated.macOptionIsMeta": true`.

On a non-US layout, keep the right Option key as Normal so you can still type
`@` and `{` (iTerm2 sets the two keys separately). Under tmux, the outer
terminal's setting is the one that counts.

**Terminal.app keeps Page Up and Page Down** for its own scrollback. Use
Shift-Page Up / Shift-Page Down (Shift-Fn-Up / Shift-Fn-Down on a laptop) or
the mouse wheel to scroll the conversation. Terminal.app also sends
Shift-Up / Shift-Down as plain arrows, which browse history there. Use the
clickable Tasks badge or F6 to open Tasks when Shift-Up is not reported.

If the session disconnects, Tasks clears pending confirmations and ignores
late replies. Reconnect and check the current task status before retrying.

In Tasks, each list row's descriptive summary and the Result/Output body use
muted grey italics. Task names, states, elapsed times, headings and controls
keep their existing appearance; expanded shell source keeps its code styling.

Select a running command or agent and click **[c Stop task]**, or press **c**
then **y** to confirm. The confirmation names the selected task and says when
the action stops an entire writer batch. The control stays first in compact
menus. Cancellation shows progress, refreshes the task state and keeps retained
output. Completed tasks cannot be stopped; external sources support observation
only. **[s Pause tracking]** pauses observation while the underlying work continues.

An answer can be followed by automatic verification. The activity row says
`verifying COMMAND`; the turn stays busy and queued questions wait until the
check and any bounded repair turn finish. **Post-answer verification** in Tasks
shows elapsed time and bounded output. **Stop task** cancels that check, keeps
the answer and ends verification without requesting a repair. Cancelling the
whole turn also stops the check and records its cancellation. Required delegate
results are collected before their tool returns; intentional later background
results are labeled **Follow-up · new results** when they start a fresh response.

### Steering and the queue

While a turn runs, typing a message shows `Enter steer · Tab queue` below it.
For slash commands, follow the highlighted action. Tab fills a suggestion.
Press Tab again once the menu closes to queue the command.

- **Enter sends a steer.** The text stays visible while it waits for the
  parent's next model request. To direct a specific child, use **Steer agent**
  in Tasks. Only one parent steer waits at a time. `/unsteer` or Alt-Z takes it
  back until the next request is assembled. Cmd-Z does the
  same only in a terminal that reports the Command key (the kitty keyboard
  protocol); Terminal.app, iTerm2 and VS Code keep Cmd-Z for their own Undo.
  A steer whose turn stopped first is marked `turn stopped before delivery`.
- **Tab queues a message** (or a slash command such as `/compact`) to send
  after the turn: up to nine, sent in order, one after each successful turn.
  They appear as numbered previews above the input. Alt-1 to Alt-9 selects
  one, Alt-E returns it to the input box for revision, and Alt-U discards it.
  A prompt stays first until the session accepts it. If a late result starts
  a follow-up, the prompt waits for that turn to finish. If the session
  refuses the prompt, fix the problem and press Enter with an empty input
  box to retry it. A cancelled turn keeps the queue. A full queue leaves
  the current draft alone. Queued work waits for an open panel to close
  and preserves any new draft, including collapsed pastes.

### Mouse, selection and copying

The mouse is captured by default, so the wheel scrolls the transcript. Left
uncaptured, terminals turn the wheel into arrow keys, which the input box
reads as history.

- **Click in a draft** to place the caret. Drag to select text, including
  across wrapped lines. Typing replaces the highlighted range and leaves
  the clipboard alone.
- **Drag across the transcript** to select; the range highlights, follows its
  text as the transcript scrolls or streams, and is copied when you release
  (the status line shows how many characters). Dragging past the top or
  bottom edge scrolls and keeps selecting. A click or Esc clears it.
- **Click a code snippet** to copy the whole source block on release, even
  while it is still streaming. Frames and fence labels are omitted; source
  whitespace is retained and visual wraps are rejoined. Drag to copy part
  of a block. A link inside the snippet keeps its click-to-open action.
- **Click a link** to open it. An http(s) address opens in the browser. A
  local file that is text opens in a text editor; a file whose type can
  launch or run code (`.app`, `.command`, `.sh`, `.exe`, `.bat`, `.ps1`,
  `.jar`, …) is not opened, and the status row says so; anything else is
  shown in its folder.
- **Click the count on the lower rail** to return to the latest rows when you
  have scrolled back.

To get the terminal's own selection back, hold a modifier while dragging
(Shift in most terminals, Fn in Terminal.app, Option in iTerm2), or start with
`--no-mouse` (`"mouse": false` for good), which costs the wheel. `/copy`
copies the latest response either way, and Page Up, Page Down and
Shift-arrows scroll either way. Copying uses the system clipboard tool
(`pbcopy` on macOS, `wl-copy`, `xclip` or `xsel` on Linux) when there is
one, and the terminal's OSC 52 sequence otherwise: over SSH, on Windows, or
when no tool works.

### Slash commands

Type `/` for **Quick**. It starts with model, resume, plan, team, diff,
tools, context and help when available. A pending approval or an active
turn can add a shortcut at the end. Press **Shift-Tab** or click **All
commands** to browse by task, then cycle through any skill sources. Start
typing to search across sources immediately. A complete name or alias
takes precedence over a longer match.

- **↑/↓**, **Page Up/Down** and the wheel move the selection. Click a row
  to select it. Press **Enter** or click the labeled action to use it.
  Read the action below the list. For example, `/mod` opens model choices,
  `/rev` opens review targets and `/qui` fills `/quit` for you to check.
- **Tab** fills without submitting. For a picker such as `/model`, the
  current option is highlighted when available. Press **Esc** to clear the
  draft and dismiss suggestions. Inside a panel, **Esc** closes the panel.
- **`/help`** opens the searchable guide. Try `/help review` or
  `/help colour`. Tab cycles through commands, skills, effective keys and
  links. Type to filter and use **Ctrl-U** to clear the filter. The guide
  can fill a command for editing. It never starts that command for you.

Short answers stay in the transcript. Longer reports such as `/doctor`
open in a viewer. Use **→** to focus details, **←** for the list and
**Page Up/Down** to read long entries. On narrow screens, choose
**Details** to open the selected row. **Copy** copies the source on rows
that offer it. Browsing and cancelling leave the chat unchanged.

The available commands depend on the current model, workspace and host.

| Command | What it does |
| --- | --- |
| `/model [SPEC]` | Show or select a model within the current provider |
| `/provider [NAME]` | Show or select a provider; switching provider is how you reach another provider's models |
| `/effort [LEVEL]` | Show or select a reasoning effort the model supports |
| `/priority [TIER]` | Compare service tiers or see the sole active tier |
| `/fast [on \| off \| ultrafast]` | Toggle or set faster service where supported. Listed with `/priority` and still searchable |
| `/new` | Start a new session: fresh name, transcript and usage totals |
| `/resume [SESSION \| all]` | Open the **This folder** picker or resume a specific session. `all` opens **All sessions** |
| `/compact` | Summarize the earlier conversation now |
| `/context` | Draw what is filling the context window |
| `/usage [refresh]` | Fetch provider account spend or subscription quota; reuse a report for up to one minute |
| `/cancel` | Stop the running turn (Ctrl-C does the same) |
| `/unsteer` | Take back the steer waiting for the next model request |
| `/retry` | Send the request that failed again, keeping everything before it |
| `/undo [--force]` | Preview taking back the last turn. [Force](everyday.md#taking-changes-back) can overwrite later edits |
| `/rewind` or `/rewind N [--force]` | Choose how many turns to undo. N preselects the count |
| `/redo [--force]` | Preview restoring the last undo |
| `/diff` | Browse the local change tree and inspect patches without a model request |
| `!COMMAND` or `/shell COMMAND` | Run a command yourself; its output is shown and handed to the model with your next message |
| `/copy [source]` | Copy the latest agent response; the TUI includes rendered diagrams, `source` keeps the original fences |
| `/export [PATH]` | Review a Markdown destination (normally under `~/.lmx/exports`). An explicit path writes directly |
| `/init` | Ask the agent to draft an `AGENTS.md` for this repository |
| `/memory [--project] [TEXT]` | Compare instruction file paths. Supplying text appends a line to the selected file |
| `/agent-memory` | Inspect [cited decisions](agent-memory.md), recall settings and project history when enabled |
| `/permissions [MODE]` | Show or switch the permission mode, and list, add or forget remembered rules |
| `/approve [CALL_ID \| all]` | Run a tool call waiting for approval; bare, the oldest one |
| `/deny [CALL_ID \| all] [REASON]` | Refuse a waiting tool call; the reason is what the model reads |
| `/verify [status \| on \| off]` | Inspect the effective post-edit check and its last result, or switch it on or off |
| `/plan [TOPIC]` | [Plan together](workflows.md#planning-with-an-approval-boundary) with read-only tools. Start with a question or give a topic. Reply in chat to revise. Use F5 or `/plan show` to inspect, `/plan approve` to execute solo, `/team` for team setup, or `/plan end` to leave |
| `/review` | Choose a [read-only model review](workflows.md#reviewing-a-selected-change). Explicit `working`, `staged`, `commit REF` or `range BASE..HEAD` runs that review directly |
| `/review report` or `/review end` | Inspect the last report locally or leave review mode |
| `/subagents [on \| off]` or `/delegate` | Offer or withhold the [repository scout](#delegated-repository-investigation) for this session |
| `/team` or `/team swarm` | [Open the wizard](teams.md#start-a-team) in an ordinary session. In a team, `/team` [shows progress](teams.md#inspect-or-direct-the-work) and `/team swarm` enables claims |
| `/team lead PROVIDER:MODEL` and `/team model PROVIDER:MODEL` | Choose the lead and new teammates independently. For teammates, `lead` follows the lead and `auto` restores role defaults |
| `/tools` | Open the tools tray: filter local and MCP tools, inspect their descriptions, and toggle them while idle |
| `/browser` | [Configure browsing](browser.md#configure-the-browser-in-the-terminal), including the engine, origin list, input, rendering and limits |
| `/mcp` | Open the MCP server panel; `/mcp list`, `add PATH`, `remove NAME` and `reconnect [NAME]` are the text forms |
| `/prompts` | Browse [MCP prompts](mcp.md#prompts-and-resources) and insert `/mcp__SERVER__PROMPT` for editing |
| `/name [TEXT]` | Show or change the session's label on screen, until you quit |
| `/color [COLOUR]` or `/colour` | Preview or change the accent colour |
| `/theme [NAME]` | Preview or apply `dark`, `light`, `mono` or one of your own themes |
| `/update` | Check for and install an update; when a restart is pending, restart and resume this session. In a source checkout, fast-forward the clean branch |
| `/doctor` | A readable report of the model and key, limits, MCP servers, permissions, checkpoints, sandbox and platform tools |
| `/status [NAMESPACE COMMAND [ARGUMENTS]]` | Inspect extensions, browse their available actions or run a named action |
| `/help [TOPIC]` | Search commands, skills, key bindings and links |
| `/quit` or `/exit` | Leave |
| `/reflect` | Choose an assessment or feedback opportunities before sending the session for model review (experimental) |
| `/reflect opportunities` | The same review, as records written to the feedback ledger |
| `/feedback [TEXT]` | Review and save a local correction tied to a session event |
| `/feedback bug [TEXT]` | Prepare a sanitized report of the latest turn's internal errors for review |
| `/feedback bug submit` | Explicitly submit the reviewed draft to the repository; edits require a new preview |

With the Elixir extension (`--elixir`, or in an Elixir project) there are
three more: `/elixir` toggles the Elixir-only tool profile, `/attach [NODE]`
lists local named BEAM nodes or attaches evaluation to one, and `/detach`
returns evaluation to the session's own node. When peers are configured,
`/a2a` lists them and `/a2a ask PEER MESSAGE` starts a request through
the [peer tool](a2a.md).

**Checkpoint review.** Use `/rewind` and the arrow keys to choose a
count or `/rewind N` to start with that many turns selected. Press Enter
to see the preview. `/undo` and `/redo` go straight to a local preview.
Read through the paths, conflicts and exclusions, then press **y** on the
last page to apply the reviewed change. **Esc** cancels. Explicit
`/undo --force`, `/redo --force` and `/rewind N --force` skip this preview
and can overwrite changes made since the checkpoint.

**What `/undo` covers.** It puts back what `write`, `edit` and `apply_patch`
changed (a file over 10 MB is named instead) and, when the working directory
is a git repository, what commands and the post-edit check changed in
tracked files and in untracked files up to 1 MB. It names what it could not
put back: commands run outside a git repository, ignored files such as
`.env` that a command changed, tracked files stored through a filter driver
(Git LFS, git-crypt) that a command changed, MCP tool calls, commits and
branch switches. Files a command changes outside the repository it ran in
(your home directory, say) are neither put back nor named. A file changed
since the agent changed it is left alone and named. Where what commands
change cannot be recorded, the notice box says so at startup:
`/undo covers file-tool edits only here: not a git repository, so what
commands change is not recorded` (or `git was not found`, `the git
repository ignores this directory`, `the git repository's work tree is set
to another directory`). `/doctor` says the same in its checkpoints row.
[Taking changes back](everyday.md#taking-changes-back) has the full list.

**Busy turns.** Commands that change the model, provider, effort, tools,
session or MCP servers wait until the turn is idle. `/cancel` and `/unsteer`
work mid-turn, and so do `/name`, `/color` and `/theme`, which only change
what the screen draws.

**Approvals.** When a call is parked for approval (by the permissions
extension, a command hook that answers `ask`, or an embedding host), the
screen shows the call under an ` approve? ` input box. `y`, `yes` or `allow`
runs it; `n`, `no` or `deny`, with anything after the word as the reason,
refuses it, and the reason is what the model reads. When the permissions
extension parked it, the card also shows the mode, why it asked and numbered
"always allow" suggestions (a rule such as `Bash(npm test:*)`, or a mode):
`a` takes the first and `aN` the Nth, then runs the call. `/approve` and
`/deny` answer the oldest call by default. Add a space to select a call by
ID. A partial ID fills first. `/approve all` and `/deny all [REASON]` open a
review of the pending calls. Read the list, then press **y** or click the
confirmation on the last page. If the list changes, reopen the command.
The call's deadline pauses while the screen waits. An `ask_user` question
opens a panel with suggestions, an Other answer and a review step.

`ask_user` blocks by default. The agent may opt an optional question into
`mode: "deferred"` and continue independent work while the panel remains
answerable. A pending receipt completes the tool call; the later answer is
identified and delivered once at the next request boundary. Required decisions
keep blocking, and an unanswered question grants no approval. Only one batch
can await an answer. If independent work finishes first, the panel stays open
and lmx continues the task when you submit the batch, within the original turn
budget. Embedded hosts can opt into that behavior with `Session.answer/4`.
Timeouts and cancellation never start a request. Pending attention survives
resume until its original deadline, while forks inherit neither pending
questions nor undelivered answers.

**`/resume`** skips sessions that were opened and left without a prompt. A
session already open in another `lmx` cannot be resumed; the message names
that process and the lock file to delete if it is gone.

Completion menus cycle soft row colours, with the selected choice in the bold
accent colour. Light themes use darker tints and mono remains uncoloured.
After two completed exchanges, an interactive session makes one short,
tool-free request on its current connection/model to save a session gist for
`/resume`. This request counts against the session's request and cost limits;
its output stays out of the conversation. The first prompt remains the
fallback when offline, interrupted or out of budget. Listing sessions never
makes model requests. Disable automatic gists with
`"disabled_extensions": ["session_summary"]` in your config.

**`!COMMAND`** runs through the session's environment, so the credential
scrub, path confinement and any sandbox apply as they do to the agent's own
`bash`. Its output is bounded, shown, and carried once into your next
message, marked as something you ran.

**`/browser`** opens the [browser settings](browser.md#configure-the-browser-in-the-terminal)
in a standard session, even with the browser disabled. Press Enter on
**Browser** to toggle it. Use **a** to apply to the current session or
**s** to apply and save as the default. Saving requires a config file.

**`/tools`** opens above the composer and uses the full pane when space is
tight. Filter by tool or MCP server name and select with Up/Down. Press
Right or click the description for its full text, source and status.
Left returns to the filtered list. In the list, press Space or Enter or
click the toggle to activate or deactivate a tool. Active, inactive and
host-unavailable tools have distinct labels and colors. Esc closes the
tray and Ctrl-R refreshes the catalog. If the selected tool disappears,
choose another before switching it.

Inspection works while busy. Changes require an idle session and retain
the host's authorization limits. Navigation and toggle receipts stay out
of chat. Tool changes are recorded and restored on resume, and the model
receives the updated catalog on its next request.
Explicit `/tools list`, `/tools enable NAME...` and `/tools disable NAME...`
remain compatible, without a submenu to navigate.

**`/name`, `/color` and `/theme`** last until you quit and are not stored
with the session. `/name TEXT` relabels the session in the header and
the tab title; `--resume` and `lmx log` still take the id or the derived
name, and `/name default` gives the derived name back. `/color COLOUR`
recolours the rails, the input cursor and the highlighted completion.
Use the arrow keys in `/color` or `/theme` for a live preview, **Enter** to
apply it or **Esc** to cancel. `#rrggbb` works and `/color default` restores
the usual accent. Choose `dark`, `light` for a pale background, or `mono`
for bold, dim and italic text without colour. `"theme"` in
`~/.lmx/config.json` chooses the palette the terminal UI starts in; with none,
`lmx` starts in `light` when the terminal reports a light background
([Themes](terminal-ui.md#light-and-dark-backgrounds)).

There is no `/refresh` in the list: typing `@` re-reads the files this
conversation attached and re-attaches any that changed, at most once every
ten seconds. Typed, `/refresh` still works. Every slash command is a
`Lemieux.Conversation.Command` module, and a host adds its own as [Adding a
slash command](terminal-ui.md#adding-a-slash-command) shows.

## Attaching files

Typing `@` followed by a path attaches that file to the prompt, so the model
has it before its first token rather than after a `read` tool call:

```
> explain @lib/lemieux/turn.ex and how it differs from @lib/lemieux/session.ex
```

In the terminal UI, `@` opens a file picker over the session's working
directory. Typing after it searches the whole repository fuzzily, skipping
what `.gitignore` ignores and ranking file-name matches first; an empty query
or a trailing `/` lists a directory instead. Tab completes, and completing a
directory descends into it. Connected MCP servers' resources appear too, as
`@server:uri`. Ctrl-V attaches an image from the clipboard the same way: it
is saved under `.lmx/pastes/` (which ignores itself for git) and inserted as
an `@path`. `@` also expands in `lmx run` and in any embedded host, because
the session does the expansion.

| Form | Attaches |
| --- | --- |
| `@lib/turn.ex` | One file, numbered the way the `read` tool numbers it |
| `@lib/` | One directory listing, one level deep |
| `@lib/**/*.ex` | Every file the glob matches, up to 25 of them |
| `@"src/my file.ex"` | A path with spaces in it |
| `@shot.png` | An image, as image bytes |
| `@paper.pdf` | A document, where the provider accepts one |
| `\@lib/turn.ex` | Nothing: the backslash suppresses the reference |

Two rules keep the feature quiet:

- **A bare word is only a reference if it names a file.** `@spec` and
  `@moduledoc` in a pasted snippet resolve to nothing and say nothing. A path
  that committed to being one (it has a separator, an extension or quotes)
  is reported when the file is missing.
- **A bare word never expands to a directory.** Ask for one with `@test/` or
  `@./test`.

Attachments are bounded: 60 KB per file, 200 KB per prompt, and five images
or documents of up to 3.5 MB each. Anything past a limit is reported rather
than dropped in silence.

A file attached to a prompt is sent again with every request for the rest of
the conversation, so only the newest three prompts that carried attachments
keep them; older ones carry a note naming the file, and the model reads it
again with `read` if it still needs it. `/context` draws what is filling the
window; see [Terminal UI](terminal-ui.md#context-draws-the-window).

### Provider account usage

`/usage` fetches account reports without calling a model, including while the
agent is working. `/context` shows this session's context and token accounting;
run spending caps are local policy. Neither is a provider account balance.
Reports show their scope, units, reporting window and fetch time. Missing
amounts and reset times stay `unknown`. A failed refresh affects that account
only; prior successful data may remain visible with a `STALE` label. Results
are cached for up to one minute; `/usage refresh` fetches again. There is no
background polling.

Submit `/usage` to open **Accounts**. The panel shows progress, individual
errors, cached data age and any quota percentages the provider supplies.
**Text** holds the copyable report. **Esc** closes the viewer while a
request can still finish and update the cache. A late reply won't reopen
the panel. Use `/usage refresh` to retry without interrupting the active turn.

- OpenRouter reports spend for the configured API key's daily, weekly and
  monthly windows, plus its reported remaining key allowance. Other keys in
  the account are outside that scope.
- OpenAI and Anthropic organization cost reports require an already-authorized
  admin reporting key. Point `providers.openai.usage_api_key_env` or
  `providers.anthropic.usage_api_key_env` at its environment variable; the
  defaults are `OPENAI_ADMIN_KEY` and `ANTHROPIC_ADMIN_KEY`. A private
  `usage_api_key` value is also supported. OpenAI's optional `usage_project_id`
  narrows the report to one project. Reports cover month to date in UTC;
  Anthropic's endpoint excludes Priority Tier costs. Missing authorization or
  incomplete reports are explained rather than replaced with session estimates.
- Codex subscription quotas use the installed Codex app-server's read-only
  account methods. The helper uses an isolated temporary home and only the
  existing access token from the configured Codex sign-in. It never starts a
  model turn, opens a browser, consumes a quota reset, takes refresh ownership
  or rewrites the original sign-in. Every reported quota window is shown with
  its actual duration and reset time. An unavailable or older incompatible
  app-server leaves the quota unknown.
- Other providers, registered routes and custom inference endpoints are
  listed as unsupported until they have an account-reporting capability.
  Credentials are never sent to an inferred reporting URL or an unconfigured
  provider. Embedded hosts can supply an `account_usage:` reporting callback
  to their dispatcher/TUI, keeping reporting policy outside the library loop.

The reporting contracts are documented by
[OpenRouter](https://openrouter.ai/docs/api/api-reference/api-keys/get-current-api-key),
[OpenAI organization costs](https://developers.openai.com/api/reference/resources/admin/subresources/organization/subresources/usage/methods/costs),
[Anthropic](https://platform.claude.com/docs/en/manage-claude/usage-cost-api), and
[Codex account RPC](https://learn.chatgpt.com/docs/app-server).

## One-shot command

```sh
lmx run "PROMPT" [OPTIONS]
```

`lmx run` answers one prompt and exits. It is the form for scripts and CI.

**Standard output holds only the answer.** In the default text format, the
model's final answer is written to standard output once the prompt finishes;
the narration a model writes between tool calls stays in the transcript.
Everything else goes to standard error, one line each, starting `lmx:`:

```text
lmx: session 01K2QF8YV3RB4TJ6WQ0N7XZDP5 · wayne-gretzky · anthropic:claude-sonnet-5 (200k-token window)
lmx: read lib/lemieux/turn.ex
lmx: usage: 18234 tokens in (12000 cached) · 512 out · $0.0123
```

- At the start: the session id, its name and the model, with the model's
  context window when it is known. When nothing knows the window, a second
  line says so, that compaction assumes 128,000 tokens meanwhile, and what to
  do about it: for an Ollama model, set `OLLAMA_CONTEXT_LENGTH` for the
  server; for any other, pass `--context-window N`.
- While it works: one line per tool call (the tool and its first argument),
  per automatic retry, and while it waits for MCP servers. At the first
  command whose changes `/undo` cannot record (outside a git repository,
  say), a line after the command's own says that `/undo` covers file-tool
  edits only there.
- On the context window and compaction: `lmx: compacted the conversation:
  about A → B tokens`, `lmx: compaction failed, so nothing was cut: …`,
  `lmx: the request did not fit the context window; compacting once and
  sending it again`, a warning when the window is too small to work in, and
  `lmx: summarising made no room: …` when a summary left the next request
  over the size the session compacts at.
- After the answer: the tokens in (and how many were cached), the tokens
  out, and the cost, or `cost unknown`.
- On failure: one sentence saying what went wrong. When the run stops before
  a session exists, configuration warnings come first, because they are
  often the reason: `lmx: ollama:llama3.2, the model you last chose, is not
  available (Ollama did not answer); …`. An answer cut off at the model's
  output limit stays on standard output, and the sentence says `the answer
  did not complete: it was cut off at the model's output limit; lmx run
  --resume ID continue picks up where it stopped`.

Log lines reach neither stream unless `LMX_LOG_LEVEL` is set; see [Logs,
crash dumps and signals](#logs-crash-dumps-and-signals).

```sh
lmx run "List the public modules" > modules.txt
```

On a terminal, the answer and every standard-error line are cleaned of escape
sequences and control characters (newlines and tabs stay), because an answer
can repeat whatever a file or a web page talked the model into. Redirected to
a file or a pipe, the answer is written exactly.

**The prompt** is the arguments, joined. A `-` among them stands for standard
input; with no prompt arguments at all, piped input is the prompt. A terminal
is never read: `lmx run` with nothing to read says `run needs a prompt`.

```sh
git diff | lmx run "Review this change:" -
lmx run < task.md
```

There is no `ask_user` tool in this mode, because nobody is guaranteed to be
there to answer, and a call that would wait for approval (from `--permission-mode`
or a hook that answers `ask`) is refused. Use the terminal UI or an embedded
host for work that needs you.

**Workspace.** A new session loads the repository's workspace by default, as
the terminal UI does: instructions (`AGENTS.md`, `CLAUDE.md` and their
imports), memory, skills and selected plugins. `--bare` leaves it out, and so
do `--system` (a caller who wrote the whole system prompt meant all of it),
`--build-ext` and `--extension-profile`; a run that leaves out plugins you
saved names them. With `--config none` and no `LMX_HOME`, personal
instruction files are not read and plugins get a temporary data directory
for the run. Remote marketplace checkouts still use the platform's user cache,
and the transcript is still written ([Running with no
configuration](configuration.md#running-with-no-configuration)).

**Model and credentials.** Without `--model`, `lmx run` starts on the model
the terminal UI would ([Which model lmx starts on](#which-model-lmx-starts-on)).
Two mistakes stop it before any session or transcript exists:

- A model specification that does not parse, or names a provider `lmx` does
  not know, exits 2: `gpt-4o is not a model specification: write
  PROVIDER:MODEL, for example anthropic:claude-sonnet-5 (lmx help models)`.
- A missing key exits 3 and names what to set: `no API key for openai: set
  OPENAI_API_KEY, or choose another model with --model PROVIDER:MODEL (lmx
  help models)`. When nothing named a model and no key or local model was
  found, it says `no model credentials found: set a provider's API key, such
  as ANTHROPIC_API_KEY or OPENAI_API_KEY …`.

From a source checkout, these sentences say `mix lmx help models`.

**Continuing.** `lmx run -c "…"` resumes the newest session that ran in this
directory, or starts a new one and says so on standard error.
`lmx run --resume SESSION "…"` resumes a named one; using both, or naming
no stored session, is a usage error. A resumed session takes its configuration from its transcript; if
that recorded a workspace layer, today's workspace replaces it, as in the
terminal UI.

If the last provider request failed, `lmx run --resume SESSION --retry`
uses the saved conversation without adding another prompt. Pass the session
id or name explicitly. See [Session time limit](#session-time-limit) for
what happens to a timed session during recovery.

### Output formats

`--output-format text` is the default: the answer on standard output,
everything else on standard error.

`--output-format json` writes one object when the prompt ends, whether it
succeeded or not:

```json
{"type": "result", "session_id": "01K…", "model": "anthropic:claude-sonnet-5",
 "text": "the answer", "stop_reason": "stop",
 "usage": {"input_tokens": 1200, "output_tokens": 80, "…": 0},
 "error": null, "exit_status": 0}
```

On failure, `error` is `{"category": "auth", "message": "…"}`, with the
category `usage`, `auth`, `limit`, `cancelled`, `provider` or `other`, and
`text` holds whatever answer was produced, possibly a partial one. A failure
before any session exists, such as a missing prompt, a model specification
that does not parse or a missing key, writes the same object with
`session_id` null. A command line `lmx` cannot parse (an unknown flag, a
flag value it does not accept, or a config file or limit it cannot read) is
refused before it knows the output format, so no object is written: the
sentence goes to standard error only.

`--output-format stream-json` writes one JSON object per line as the work
happens, and ends with the same `result` object:

Once a session starts, its `session` record comes first; startup `notice`
events follow it. A refusal before a session exists has no `session` record.

| `type` | Fields |
| --- | --- |
| `session` | `session_id`, `name`, `model`, `context_window` (tokens, or null when unknown) |
| `notice` | `text`: a configuration warning, a startup notice, or a notice about the context window (unknown, too small, or a summary that made no room) |
| `text` | `text` (a streamed fragment of any request, narration included) |
| `tool_call` | `id`, `name`, `arguments` |
| `tool_result` | `id`, `name`, `error` (boolean), `output` (first 2,000 characters), `output_bytes` |
| `retry` | `attempt`, `max`, `delay_ms`, `after_output`, `message` |
| `waiting_for_mcp` | `servers`, `timeout_ms` |
| `error` | `category`, `message` |
| `result` | as in `json` |

Both JSON formats write UTF-8 in every locale and preserve the model's text.
DEL and C1 control characters are escaped as `\u00XX`. In `stream-json`, standard error carries
nothing for the run itself, though a failure before a session exists still
writes its sentence there.

### Exit status

| Status | Meaning |
| --- | --- |
| 0 | the answer was produced |
| 1 | anything else: an unexpected error, a session open in another `lmx`, an answer cut short (`length`) |
| 2 | usage: a flag, an argument, a missing prompt, a model specification, a `--resume` that names no stored session, or the configuration was wrong |
| 3 | credentials: no API key, or the provider refused the one given |
| 4 | a limit on time, requests, spend, turns or lack of progress stopped the work |
| 5 | the work was cancelled |
| 6 | the provider failed or refused, after the session's own retries |

The installed `lmx` exits 130 when Ctrl-C stopped it, 129 when its terminal
closed and 143 for SIGTERM; see [Signals](#signals-and-closed-terminals).

## Which model lmx starts on

An explicit model, Ixway route or single provider default takes precedence.
Otherwise `lmx` checks your last choice, configured provider keys, then
[Ollama](providers.md#use-a-local-model) and MTPLX. If none works, the
terminal UI opens the provider panel and `lmx run` exits 3.

`--config none` without `LMX_HOME` skips automatic selection. `lmx explain`
shows the model and what chose it (`model_source`).
See [startup selection](configuration.md#which-model-lmx-starts-on) for details.

## Working directory and continuing

- `-C DIR` / `--cwd DIR` runs any command as if `lmx` had been started in
  `DIR`: its tools, the repository's instructions and `.mcp.json`, and
  `--continue`. Other paths on the command line are still read from where you
  ran `lmx`.
- `-c` / `--continue` (terminal UI and `lmx run`) resumes the newest session
  that ran in this directory. `/resume` opens a searchable picker ordered by
  last activity. Tab and Shift+Tab switch between **This folder** and **All
  sessions**. Use the arrow keys and Enter to resume, or Esc to dismiss.
- A flag that belongs to another command is named as such (`--model does not
  apply to lmx log`), and a missing or mistyped value says so.
- A prompt goes to `lmx run`, to the terminal UI with `--prompt`, or into
  the terminal UI once it is open. `lmx "fix the bug"` (one quoted argument
  where a command goes) exits 1 with `lmx: "fix the bug" is not a command`
  and the commands that would have worked: `to ask once and exit: lmx run
  'fix the bug'; to open the terminal UI with it: lmx --prompt 'fix the
  bug'`. Flags you typed and `-C DIR` are repeated, quoted for the shell; a
  line longer than 60 characters is shown as `lmx run [options] PROMPT`. A single unknown word, or several unquoted
  ones, gets `unrecognised arguments` and the usage: `lmx resume 01ABC`
  most likely meant `--resume`.
- The terminal UI takes no command words on its command line, and a prompt
  only through `--prompt`: `lmx tui fix the tests` names
  `lmx --prompt 'fix the tests'` and the `lmx run` line.

## Common options

Options work with the terminal UI and `lmx run` unless a row says otherwise.
`lmx help options` prints the flags `lmx --help` leaves out; the MCP OAuth
flags are in `lmx help mcp` and the builder flags in `lmx help learning`.

| Option | Meaning |
| --- | --- |
| `-m, --model PROVIDER:MODEL` | Select the model; without one, see [Which model lmx starts on](#which-model-lmx-starts-on) |
| `-C, --cwd DIR` | Run as if started in `DIR` |
| `-c, --continue` | Resume the newest session that ran in this directory |
| `--resume SESSION` | Continue a stored session, by id or name |
| `--retry` | With `lmx run --resume SESSION`, repeat the last failed provider request without a prompt |
| `--prompt TEXT` | In the [terminal UI](#terminal-ui), send `TEXT` as the first message or prefill the goal with `--team` or `--swarm` |
| `--permission-mode MODE` | Ask before tools change things: `ask`, `accept_edits`, `auto`, `full_auto` or `read_only`. Default `auto`: workspace edits run automatically; commands do so only in an available sandbox (`lmx help permissions`) |
| `--sandbox` | Run commands in macOS Seatbelt or Linux bubblewrap (`lmx help sandbox`) |
| `--config PATH` | The personal JSON configuration; default `~/.lmx/config.json`. `none` reads no config file and, unless `LMX_HOME` is set, keeps no state (no history, checkpoints, log or remembered model); transcripts, MCP tokens and crash dumps still go under `~/.lmx` unless their own options move them ([Running with no configuration](configuration.md#running-with-no-configuration)) |
| `--max-turns N`, `--max-requests N`, `--max-cost-usd N` | [Session limits](#session-limits) |
| `--time-limit DURATION` | Set a [session time limit](#session-time-limit), for example `15m` |
| `--router direct\|ixway\|NAME` | Select direct, Ixway, [Codex Pooler](providers.md#use-codex-pooler), or a [model route an extension registers](extensions.md#adding-a-model-route) |
| `--ixway URL` | Use the [Ixway inference pipeline](ixway.md) with an instance origin |
| `--base-url URL` | Use a provider-compatible API gateway (not an HTTP proxy) |
| `--system TEXT` | Replace the base system prompt; the terminal UI still adds its workspace layer, `lmx run` runs bare |
| `--mcp-config PATH` | Attach the MCP servers in this file instead of the repository's `.mcp.json` |
| `--project-mcp` | Trust the repository's `.mcp.json` for this run, without asking |
| `--no-project-mcp` | Never start the repository's `.mcp.json`, even if it was trusted |
| `--hooks PATH` | Load command hooks: `lmx`'s version-1 hooks file, or a Claude Code settings file's `"hooks"`; unsupported fields are listed in [Hooks](hooks.md#claude-code-settings-files) |
| `--extension NAME` | Load your own extension from `~/.lmx/extensions/NAME`; repeatable. `"extensions": ["NAME"]` is the persistent form ([Extensions](extensions.md#installing-an-extension-into-lmx)) |
| `--extension-dir PATH` | Load the extension in `PATH`; repeatable. The only way a directory inside a checkout is loaded |
| `--no-user-extensions` | Leave out configured and command-line extensions of your own |
| `--context-window N` | How many tokens the model's window holds, for planning compaction; needed only for a model nothing knows about. For Ollama, the server's own window (`OLLAMA_CONTEXT_LENGTH`) decides what the model sees, and a smaller served window wins |
| `--browser blood\|chromium\|none` | Use [Blood](browser.md) by default, choose Chromium or disable browsing |
| `--browser-install` / `--no-browser-install` | Automatically install the pinned Blood release on first authorized use (default on) |
| `--browser-origin URL` | Restrict the public web default to an exact allowlist. Repeat for each HTTP(S) or matching WS(S) origin |
| `--browser-input` / `--no-browser-input` | Offer click, fill, select and scroll to the agent. Defaults on without an allowlist. Approval rules still apply |
| `--browser-render` / `--no-browser-render` | Allow separately authorized rendering of a public `web_fetch` shell. Defaults on without an allowlist |
| `--browser-executable PATH` | Use a trusted absolute path for the selected engine |
| `--web-search brave\|none` | Choose the web-search backend, or turn search off. With neither flag, setting nor variable, search is on whenever a Brave key is set |
| `--web-fetch` / `--no-web-fetch` | Turn page reading on or off; on by default whenever web search is on. Loopback, private and link-local addresses are refused |
| `--sessions-dir PATH` | Where transcripts are written |
| `--elixir` | Use the Elixir evaluator as the built-in tool; the terminal UI keeps `ask_user` |
| `--team`, `--swarm` | Open [team setup](teams.md#start-a-team) in the terminal. `lmx run` starts directly without interactive plan review. A swarm lets peers claim open work |
| `--team-model SPEC` | Set a [member preference](teams.md#models-and-limits) without starting a team. Use `provider:model`, `lead` or `auto`. The lead uses `--model` |
| `--no-team` | Withhold Teams, including writers, and keep the scout available |
| `--no-delegate` | Withhold Teams and the read-only [repository scout](#delegated-repository-investigation) |
| `--no-mouse` | Give the mouse back to the terminal (terminal UI only) |
| `--output-format text\|json\|stream-json` | `lmx run` only; see [Output formats](#output-formats) |
| `--bare` | `lmx run` only: leave the workspace out |
| `-h, --help` / `-v, --version` | Help, or the version |

Workspace options add to the discovered workspace for one session:

| Option | Meaning |
| --- | --- |
| `--skill-dir PATH` | Add an Agent Skills root; repeatable |
| `--plugin-dir PATH` | Add an already-installed local plugin; repeatable |
| `--marketplace SOURCE` | Read a marketplace catalog: a local directory, GitHub `OWNER/REPO`, a Git URL or a direct `marketplace.json` URL; repeatable |
| `--plugin NAME@MARKETPLACE` | Fetch and enable a plugin from a marketplace you named; `MARKETPLACE` is the catalog's `name` field; repeatable |

`lmx plugin install` saves a plugin for every session instead; see
[Plugins](configuration.md#claude-compatible-plugins-and-marketplaces).

MCP OAuth options (`lmx help mcp`):

| Option | Meaning |
| --- | --- |
| `--credentials PATH` | Where MCP OAuth tokens are kept; default `~/.lmx/mcp-credentials.json` |
| `--oauth-callback-port N` | The loopback port the browser returns to; default 8642 |
| `--oauth-client-id ISSUER=ID` | A client id you registered by hand; repeatable |

The experimental builder and profile flags (`--build-ext`, `--quota`,
`--extension-profile`) are in `lmx help learning`. They select a fixed
session profile, so they refuse flags that would rewrite it: `--system`,
`--elixir`, `--delegate`, `--mcp-config`, `--resume`, the web flags and the
skill and plugin flags; `--extension-profile` also refuses `--model`.

## Session limits

Use `--max-total-requests N` and `--max-total-cost-usd DOLLARS` for one
allowance covering the root session, children, retries, summaries, progress
judges, the bundled compaction scorer and paid tools. The matching config
keys and environment variables are `max_total_requests` /
`LMX_MAX_TOTAL_REQUESTS` and `max_total_cost_usd` / `LMX_MAX_TOTAL_COST_USD`.
Flags take precedence over environment and personal configuration.

Reservations are atomic across participants. Paid tools reserve their declared
maximum before execution; actual usage releases unused money. Missing prices
or usage never count as zero. Estimates are admission bounds, not limits the
provider enforces on an invoice. Direct and delegated usage remain separate
in reporting; `Session.budget/1` adds inclusive `job` accounting.

For a prompt with child receipts, `lmx run` adds `delegated_usage` and
`total_usage` to the JSON and stream-JSON result. `usage` remains direct.
Text mode writes the three figures to standard error. The combined cost
includes priced lead tools. Even if the lead stops early, `lmx` waits
for the team's final receipts. Unknown costs and missing token counts
remain unknown in the combined figures.

Resume retains recorded job accounting under current host limits. A fork
uses its own ledger when requested, including the source's settled spending
through the fork point and later requests in the new session. An interrupted
reservation, or legacy delegated history without complete accounting, remains
unknown and refuses further work under the relevant ceiling. A host can explicitly
supply its own `:job_budget`; a library session can mount one with
`job_limits: [max_requests: 50, max_cost_usd: 2.50]`. Auxiliary provider work must
use `Lemieux.JobBudget.run/4`; arbitrary trusted extension code cannot be bounded
by a ledger it does not consult. The bundled compaction scorer requires a
`reservation_per_call_usd` to run within a dollar-limited job.

The existing direct-session limits below keep their meaning:

```sh
lmx --max-turns 20 --max-requests 50 --max-cost-usd 2.50
```

Flags beat `LMX_MAX_TURNS`, `LMX_MAX_REQUESTS` and `LMX_MAX_COST_USD`, which
beat `max_turns`, `max_requests` and `max_cost_usd` in the config file. Counts
must be positive integers; the dollar ceiling may be zero. An invalid value
stops before a session starts, with a sentence that names the flag and the
variable; an empty or blank variable counts as unset, so the config file's
value applies.
`lmx explain` shows the limits in effect under `settings`.

- `max_turns` (default 400) bounds one prompt's model requests, including its
  in-turn provider retries and any progress review. A suspected cycle
  can trigger one tool-free review per prompt with the selected model.
  It requires a price estimate of at most $0.10, allows 512 output tokens
  and times out after ten seconds. Clear progress allows up to three more
  requests within the existing limits while the repetition continues. A
  turn that reaches the ceiling reports the used and allowed request counts.
  A late result whose continuation shares a spent allowance stays in the
  session for your next prompt. For a larger task, reopen with
  `lmx --resume SESSION --max-turns N` and ask to continue.
- `max_requests` counts the session's own provider requests, retries and
  compaction included. The repository scout's requests have their own caps
  ([below](#delegated-repository-investigation)). Use `--max-total-requests`
  to share the limit with scouts and Teams or `--no-delegate` to disable both.
  The model is told what is left at 50%, 75% and 90%
  ([Tell the model what is left](workflows.md#tell-the-model-what-is-left));
  `"disabled_extensions": ["budget"]` stops that.
- `max_cost_usd` stops before a request whose estimated cost could pass the
  ceiling. Missing pricing, an unknown estimate or unknown earlier spend also
  stops it, rather than counting as zero, and the stop names the model whose
  price is missing. A model whose catalog tariff cannot be resolved for the
  request is estimated, and its usage priced, at the model's list rates; the
  usage says so (`pricing.status` is `list_rates`). This is an estimate the
  runtime enforces, not a limit the provider enforces on your bill; use a
  request limit when a route cannot price requests.

On resume, requests and spend already made still count. Limits you omit
keep their recorded values. New limits replace recorded ones except for
the cutoff and request caps of a [timed session](#session-time-limit).
For example, `lmx --resume SESSION --max-total-requests 50` keeps any
recorded total dollar ceiling when no current setting supplies one.
An embedding host sets its own limits through its session options.

### Session time limit

There is no session time limit by default. To set one, pass a positive
whole number followed by `ms`, `s`, `m` or `h`.

```sh
lmx --time-limit 2h
lmx run --time-limit 15m --max-requests 40 "Review the pending changes"
```

The clock starts during session setup. It runs across prompts, tool calls,
approval waits and retries. Time offline counts. `/doctor` shows the UTC
cutoff. In `lmx run`, the session banner shows it on standard error and the
JSON result includes `time_limit_at`. The first `stream-json` session event
includes the same timestamp.

With the default budget extension, the model sees the cutoff and can call
`curr_time` to read UTC. The session can finish early. The limit leaves
reasoning effort unchanged. Disabling the budget extension removes these
prompts and the clock tool while keeping the time limit in force.

After a recorded provider failure, retry from the saved conversation.

```sh
lmx run --resume SESSION --retry
```

In the terminal UI, open `lmx --resume SESSION` and type `/retry`. The
retry includes completed tool results without executing those calls again.
The failed attempt counts toward the request allowance. Resuming a timed
session can shorten its remaining time or lower `--max-requests` and
`--max-total-requests`. A longer duration or higher request cap cannot
extend the original allowance.

At the cutoff, Lemieux cancels active work, drops queued input and keeps
the transcript available for inspection. `lmx run` exits 4 with the stop
reason `deadline_exceeded`. Start a new session for more time. A retry
requires a provider failure and cannot reopen an expired session.

## Environment variables

| Variable | Meaning |
| --- | --- |
| `LMX_MODEL` | Model for new sessions (`PROVIDER:MODEL`) |
| `LMX_CONFIG` | Personal config file, or `none`: no config file, and no state unless `LMX_HOME` is set; transcripts are still written ([Running with no configuration](configuration.md#running-with-no-configuration)) |
| `LMX_HOME` | The state directory: the model you last chose and recently used models, input history, checkpoints, MCP trust and permission decisions, and logs. Default: the config file's directory, `~/.lmx`. Crash dumps go to `crash/` under `LMX_HOME`, else to `~/.lmx/crash` whatever the config file. Transcripts, MCP tokens and your own extensions stay under `~/.lmx` unless their own variables below move them |
| `LMX_SESSIONS_DIR` | Transcript directory; default `~/.lmx/sessions` |
| `LMX_EXTENSIONS_DIR` | Personal scripts, compiled bundles and the managed `.hex` cache. Defaults to `~/.lmx/extensions` |
| `LMX_MAX_TURNS`, `LMX_MAX_REQUESTS`, `LMX_MAX_COST_USD` | [Session limits](#session-limits) |
| `LMX_PROJECT_MCP` | `1` trusts the repository's `.mcp.json` for the run; `0` never starts it |
| `LMX_DELEGATE` | `0` withholds Teams and the repository scout |
| `LMX_WEB_SEARCH` | `brave` selects web search; `none` turns it off |
| `LMX_WEB_FETCH` | `1`, `true` or `yes` turns page reading on; `0`, `false`, `no` or empty turns it off |
| `BRAVE_SEARCH_API_KEY` | Brave Search key; wins over a saved one, and an empty value ignores the saved one |
| `LMX_ROUTER` | Primary inference route: `direct`, `ixway` or a registered route's name |
| `LMX_BASE_URL` | Provider-compatible API base URL |
| `LMX_IXWAY_URL` | Ixway instance origin; needs a gateway key from the environment or the config |
| `IXWAY_API_KEY` | Ixway gateway key, used only on Ixway routes |
| `OLLAMA_API_KEY` | Ollama Cloud key; also turns on the terminal UI's Cloud catalog |
| `JEV_API_KEY` | TypeSafe's Jev key. Bundled compaction can select TypeSafe automatically. Set [`systemone_provider`](configuration.md#system-one-providers) to `"typesafe"` to share it with inference. |
| `LMX_CREDENTIALS` | MCP OAuth token file; default `~/.lmx/mcp-credentials.json` |
| `LMX_OAUTH_CALLBACK_PORT` | MCP OAuth callback port; default 8642 |
| `LMX_CHECK_UPDATES` | `0` turns the installed `lmx`'s automatic update checks off (at start, after `/new` and `/resume`, and hourly); `/update` still checks |
| `LMX_AUTO_UPDATE` | `0` stops the installed `lmx` installing updates on its own: it still says one is available, and `/update` installs it, after the same signature check |
| `LMX_LOG_LEVEL` | `debug`, `info`, `warning`, `error` (also `emergency`, `alert`, `critical`, `notice`, `none`): the log level, and log lines are then also printed on standard error, except over the terminal UI's screen ([Logs](#logs-crash-dumps-and-signals)) |
| `NO_COLOR` | Any non-empty value starts the terminal UI in the `mono` theme, unless a theme was chosen; a startup notice and `/theme` say it is in effect, since it is often inherited from a launcher or an agent's shell |
| `COLORTERM` | `truecolor` or `24bit` makes the terminal UI draw 24-bit colour instead of the 256-colour palette (not inside GNU screen) |
| `VISUAL`, `EDITOR` | The editor Ctrl-G opens |
| `OMARCHY_PATH` | Where Omarchy is installed; its `default/agents/skills` are read as [Omarchy's skills](configuration.md#agent-skills-and-legacy-commands) |
| `ERL_CRASH_DUMP` | Where a crash dump goes; `lmx` sets `~/.lmx/crash/erl_crash.dump` (`crash/` under `LMX_HOME`) unless you set it ([Crash dumps](#crash-dumps)) |

**Empty values.** An empty or blank `LMX_MODEL`, `LMX_WEB_SEARCH`,
`LMX_ROUTER`, `LMX_BASE_URL`, `LMX_IXWAY_URL`, `LMX_CONFIG`, `LMX_HOME`,
`LMX_SESSIONS_DIR`, `LMX_EXTENSIONS_DIR`, `LMX_CREDENTIALS`,
`LMX_OAUTH_CALLBACK_PORT`, `LMX_LOG_LEVEL`, `LMX_CHECK_UPDATES`,
`LMX_AUTO_UPDATE` or limit variable counts as unset: a blank limit falls
through to the config file, and a blank
`LMX_EXTENSIONS_DIR` means `~/.lmx/extensions`. The switches
`LMX_WEB_FETCH`, `LMX_PROJECT_MCP` and `LMX_DELEGATE` read an empty value as
off.

**Provider keys** are read by `req_llm` from the usual variables:
`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GOOGLE_API_KEY`, `XAI_API_KEY`,
`OPENROUTER_API_KEY`, `DEEPSEEK_API_KEY` and `ZAI_API_KEY` for the providers
`lmx help models` lists; see each provider's `req_llm` documentation for
others. A key in the environment wins over one saved in `~/.lmx/config.json`,
and an empty one counts as no key and switches the saved one off. Commands,
hooks and MCP servers do not see variables whose names contain `KEY`,
`TOKEN`, `SECRET`, `PASSWORD` or `PASSWD` unless `"credential_allowlist"`
names them ([Credential scrubbing](configuration.md#credential-scrubbing)).

**What commands inherit.** Commands the agent runs, command hooks and MCP
stdio servers get the environment you started `lmx` in, less those
credential-shaped variables. Under the installed `lmx` that is your own
environment, `PATH` included, so your `erl`, `elixir` and `mix` are the ones
that run, and none of the variables the release sets for its own runtime.
The editor Ctrl-G opens gets your environment as it is. [What commands
inherit](configuration.md#what-commands-inherit) has the details.

**`.env` files.** The installed `lmx` never reads a `.env` file, whatever
directory it starts in: a cloned repository's `.env` could otherwise run
commands and redirect your keys before any trust question. Keep keys in your
shell's environment or in `~/.lmx/config.json`. A source run from the
repository root (`mise exec -- mix lmx …`, `mix lmx.tui`) loads the
checkout's own `.env`, and a variable already set in your shell wins over it;
a source run from `dist/lmx` reads no `.env`, as the installed `lmx` does not.
The checkout's `.env.example` is all comments, so copying it sets nothing:
uncomment only the lines you fill in, because an empty key switches off a
saved one.

Flags beat environment variables, which beat the config file, for a new
session. A resumed session keeps more of its recorded configuration; see
[Resume precedence](configuration.md#resume-precedence).

## Logs, crash dumps and signals

### Logs

By default, `lmx` writes log lines only to a file in the state directory,
never to the terminal or into `lmx run`'s output:

```text
~/.lmx/logs/lmx.log        (rotated at 1 MB, three old files kept)
```

The state directory is `LMX_HOME` when set, else the config file's directory
(`--config PATH` or `LMX_CONFIG`), else `~/.lmx`. With `--config none` and no
`LMX_HOME` there is no log file. The `logs` directory is private (`0700`), and
so is a state directory `lmx` has to create. `lmx explain` reports the file
as `diagnostics.log_file`.

The default level is `error`, because `lmx` already says what went wrong as
a sentence. `LMX_LOG_LEVEL=debug` (or `info`, `warning`) raises the level of
the file and also prints the lines on standard error:

```sh
LMX_LOG_LEVEL=debug lmx run "reproduce the failure" 2> debug.log
```

The terminal UI keeps the lines off its screen: while it is open and
standard error is the terminal, they go to the log file only, and standard
error gets them again once the screen closes. To watch them while it runs,
read the log file, or redirect standard error when you start it, as in
`LMX_LOG_LEVEL=debug lmx 2> lmx-debug.log`. On Windows (experimental),
standard error gets no lines while the screen is open, redirected or not.

At `warning` and below, a failed request's log report can include the
provider's response headers, cookies among them. Check a log before you share
it.

### Crash dumps

If the runtime itself crashes, it writes `erl_crash.dump` to the private
directory `~/.lmx/crash/` (`crash/` under `LMX_HOME` when that is set) rather
than into your project. That holds for the installed `lmx` and for every
`mix lmx` command from a source checkout, `--config none` included. A dump
holds whatever the runtime held, provider keys and transcript text included:
never attach one to a public issue. Set `ERL_CRASH_DUMP` to choose another
place.

Under the installed `lmx`, commands the agent runs do not inherit the
`ERL_CRASH_DUMP` that `lmx` chose for itself, so an Erlang or Elixir program
of yours that crashes writes its dump where it would without `lmx`. If you
set `ERL_CRASH_DUMP` yourself before starting `lmx`, both `lmx` and your
commands use your value. From a source checkout, commands inherit the
variable, so such a dump lands in `~/.lmx/crash` too (under `--sandbox`,
which hides `~/.lmx`, it is not written).

### Signals and closed terminals

The installed `lmx` handles Ctrl-C, a closed terminal and SIGTERM (`kill PID`)
the same way: it cancels the running turn, records the cancellation in the
transcript, stops the command the agent was running (its whole process
group), and exits. A turn in flight gets up to three seconds to record its
cancellation. The exit status says which it was: 130 for Ctrl-C, 129 for a
closed terminal, 143 for SIGTERM. If the `lmx` launcher itself is killed
outright (`kill -9`, `timeout -s KILL`), its runtime notices within about a
second and stops the same way: the terminal UI leaves its screen, and
`lmx: the launcher is gone; stopping` is written on standard error. If the
runtime is the one killed, the launcher puts the terminal back. `nohup lmx …`
keeps working.

From a source checkout, Mix owns the signals: Ctrl-C in `mix lmx run` opens
the BEAM's BREAK menu, and closing the terminal ends the VM at once. SIGTERM
to the VM running the terminal UI (`kill PID` on `mix lmx`) leaves the
screen and restores the terminal, stops the session so its `sessionEnd`
hooks run, prints the resume hint when there is something to resume, and
exits 0.

In the terminal UI, Ctrl-C is a key rather than a signal: it cancels the turn,
and pressed twice while idle, it quits. A killed `lmx` cannot always put the
terminal back; [Troubleshooting](troubleshooting.md#the-terminal-is-garbled-after-lmx-was-killed)
says how to recover.

## Transcripts, resume, and fork

Every session is stored as a transcript: an append-only file of everything
that happened, in `~/.lmx/sessions` (or `--sessions-dir`). Resuming, forking
and `lmx log` all read it. Transcript commands make no model call and work
offline.

### SESSION is an id or a name

Every session has two names: the id it is stored under (a ULID such as
`01K2QF8YV3RB4TJ6WQ0N7XZDP5`), and a name derived from it: a hockey player's,
such as `wayne-gretzky` or `marie-philip-poulin`. Anywhere a command takes
`SESSION`, either works. The names come from public NHL and PWHL roster
listings, plus five earlier CWHL players documented by the Hockey Hall of
Fame. Lemieux is not affiliated with or endorsed by the NHL, the PWHL or the
Hockey Hall of Fame. Names that read as crude are withheld and never
generated.

The name is computed from the id, not stored, so every machine gives a
session the same name. `lmx run` prints both; the terminal UI shows the name,
because that is the one worth writing down. If two stored sessions share a
name, `lmx` says so and lists their ids rather than guessing. Older forms of
names (earlier first-name/surname pairs, the original three-surname form such
as `gretzky-fleury-orr`, and names that are now withheld) are still accepted,
so a name you wrote down still opens its session.

A delegated child's session is an ordinary session in the same store.
`/resume` does not offer them, but resuming one by id works, which is how you
read what a scout actually did, and `lmx log` shows them all.

### Read a conversation

```sh
lmx log SESSION
lmx log SESSION --jsonl
```

`lmx log` abbreviates large tool results and omits thinking blocks so you can
follow the conversation. On a terminal it strips escape sequences. If a
tool call lacks an argument map, the log shows the tool name and continues.
Each `— MODEL, tools: … —` header names the tools offered in the next
request. `--jsonl` prints every entry exactly, as JSON lines.

### Continue a session

```sh
lmx --resume SESSION
lmx run --resume SESSION "Continue with the next failing test"
lmx run -c "Now fix the next one"
```

If an explicit session ID or name is missing or ambiguous, `lmx --resume`
reports the problem on standard error and exits with status 2 before opening
the terminal UI.

A resumed session is given the conversation itself: the model sees every
earlier prompt, answer and tool result, rebuilt from the transcript, and the
terminal UI redraws it and refills its input history. The transcript restores
the model, system prompt, tools, disabled tools, reasoning settings and MCP
servers; flags you pass override them. The workspace layer of the system
prompt is refreshed from today's files when the transcript recorded one.
Hooks, credentials and routing always come from the current host.

A transcript written by a build this one cannot read is refused with a
sentence saying so, and left exactly as it was; see [Transcript
compatibility](transcript-compatibility.md).

### Start over without leaving

`/new` starts a separate session with the startup configuration: a new id and
name, an empty transcript and usage at zero. The previous transcript stays
stored for `/resume`, `lmx log` and `lmx fork`. If the new session cannot
start, the current one stays open. `/new` waits for a running turn to finish.

### Inspect a canonical request

Each model request is recorded with its own request id. Find them in the raw
JSONL and print one:

```sh
lmx log SESSION --jsonl \
  | jq -r 'select(.type == "request") | .payload.id'

lmx request SESSION REQUEST_ID
```

This prints a provider-neutral snapshot. The full record includes the resolved
system text, model, conversation entry IDs, tool descriptions and schemas,
safe parameters, output schema and runtime versions. Use `lmx log SESSION --jsonl`
to match `payload.entry_ids` to stored entry IDs. A host may retain hashes
for selected entries or choose a reduced evidence level that omits prompt
text and tool schemas. Credential-shaped parameters are redacted.

A hook can change a message for one request without changing the stored
entry. A digest can verify a known message, but cannot recover the edited
text. The provider also encodes messages for its own protocol after the
snapshot is recorded.

### Fork a session

With no cut, fork copies the whole transcript and prints the new id:

```sh
NEW_SESSION=$(lmx fork SESSION)
lmx --resume "$NEW_SESSION"
```

Cut after a completed assistant turn:

```sh
lmx fork SESSION --at-turn 2
```

`--at ENTRY_ID` and `--at-seq N` cut at an exact entry or sequence number.
A cut inside an unfinished turn is refused; `--unsafe` permits it for
recovery work, but the result may not be a conversation a provider accepts.

## Plugins, extensions and MCP servers

| Command | What it does |
| --- | --- |
| `lmx plugin install PATH\|GIT-URL` | Saves a plugin in `"plugin_dirs"`, so every session selects it; a Git URL is cloned into `~/.lmx/plugins/NAME` first |
| `lmx plugin list` / `remove NAME\|PATH` | Lists or forgets saved plugins; cloned files stay |
| `lmx extension new NAME [--dir D]` | Writes a one-file script extension under `~/.lmx/extensions/NAME` |
| `lmx extension list` | Says, for each installed extension, whether this `lmx` would load it |
| `lmx browser status\|install blood\|doctor\|verify FILE` | [Verify an application](browser.md) without model calls |
| `lmx mcp add --local\|--global [NAME]` | Add an HTTP or stdio server with explicit scope; [MCP setup](mcp.md#add-a-server-to-lmx) covers descriptors, secrets and interactive OAuth |
| `lmx mcp list` | Your servers, and whether the repository's `.mcp.json` is trusted |
| `lmx mcp trust [--yes]` / `untrust` | Shows what the repository's servers would run; records trust only with `--yes` |
| `lmx mcp import claude\|codex` | Copies servers into `"mcp_servers"`: from Claude Code, the user-scope servers in `~/.claude.json`; from Codex, `~/.codex/config.toml`. Servers you already have keep what you wrote |

Selecting a plugin is the decision to trust it: its hooks run and its MCP
servers start in every session. `lmx mcp import claude` leaves out Claude
Code's local-scope servers (the default scope of `claude mcp add`, kept per
project and often with that project's credentials) and names them, because
imported servers start in every session everywhere; add one to the
repository's `.mcp.json` or pass `--mcp-config` to use it there. A plugin or
marketplace that cannot be loaded is a notice, and the session starts
without it. [Configuration](configuration.md#claude-compatible-plugins-and-marketplaces)
covers marketplaces, caching and what is supported.

## Delegated repository investigation

```sh
lmx                      # ordinary session with the scout
lmx --team               # open team setup
lmx --swarm              # open setup with peer claims selected
lmx --no-team            # hide team setup and keep the scout
lmx --no-delegate        # turn both off
```

New sessions include the read-only `subagents` tool. To save prompt
space, the default catalog normally shows it to the model after three
requests. Explicit `--delegate` exposes it immediately. A direct mention of
subagents in your prompt can also bring it forward. Use `--no-delegate`,
`LMX_DELEGATE=0` or `"delegate": false` to withhold it. `/subagents off` and
`/subagents on` switch it in a session that has the tool. `/delegate` is an
alias. On resume, pass `--delegate` to supply the tool again.

A call starts one to three scouts and waits for their ordered results
before the parent model continues. You can still inspect, steer or cancel
them. The terminal groups activity and reported token counts under
`Subagents:`. Ctrl-O opens the full tool response. Task details show the
model choice, budget and evidence status.

A standard scout can use `read`, `grep`, `glob` and sandboxed read-only
`bash`. Its investigation allows up to 400 turns and one hour with progress
checks every two minutes. Scouts cannot write or delegate. Discovered
workspace agents have their own prompts and the same read-only restrictions.

For a second opinion, ask for an independent review of one specific
failure mode. For a larger investigation involving a few simple facts,
`"scout_light_model"` lets the parent assign single-file lookups to a
smaller model. Reviews and broader work use the current parent model unless
`"scout_model"` or a workspace role specifies a different one. A question
you can answer with one read usually needs no scout. Check the prepared
models and disclosure timing in `lmx explain` under
`diagnostics.repository_scout`.

Priced scouts have a $3 cap each, $9 across the session, and 8,192 output
tokens per response. An unpriced investigation has up to 480 requests.
The session's scout tree has 2,880 requests in total. Use
`--max-total-requests` or `--max-total-cost-usd` to bound the entire job.
See [model selection and limits](subagents.md#choosing-a-model-for-each-assignment)
for the shorter lookup and review limits and a worked example.

## Elixir-only mode

```sh
lmx run --elixir "find every GenServer here"
```

`--elixir` is a tool profile: it replaces `read`, `write`, `edit` and `bash`
with an Elixir evaluation tool. The terminal UI keeps `ask_user` beside it,
and `/elixir` toggles the same pair; MCP tools you configured still compose
with it.

Evaluation runs on a separate BEAM node with the same user, files and
network. That protects the session's own processes, but it is not an
operating-system sandbox. `/attach NODE` gives up even that separation, so
the evaluator can inspect a running application. The installed release
contains real code directories, so the separate node works from the binary
as well as from a source checkout.

## Harness-learning and feedback commands

**Experimental.** These harness learning and evaluation commands are outside
the stable public API. The [learning guides](harness-learning.md) explain
when to use them. Run `lmx help learning` to list them.

### Anchored feedback

When a failure recurs, inspect the local transcript for the entry ID and
record what failed. Both commands work without a model request. Keep the
JSON lines private because they can include tool inputs and outputs.

```sh
lmx log SESSION --jsonl
lmx feedback SESSION --entry ID --text "The parser dropped empty fields again."
```

Feedback is written to a ledger of its own, never to the transcript: a
`feedback/` directory beside the sessions directory (`~/.lmx/feedback` by
default; `--feedback-dir` chooses another). `--entry ID` anchors it to an
exact transcript entry, otherwise to the latest; without `--text` it reads one
line from standard input. Scopes are `task`, `project`, `tenant` and
`global`. Recording feedback changes nothing by itself: it does not ask the
agent to change, add a case to a corpus or activate anything.

`lmx feedback --mine SESSION [--model SPEC]` explicitly asks the model to
review bounded evidence from one selected session. That tool-less request
can include multiple entries and records each opportunity as model-generated.
It rejects `--entry`, `--text`, `--scope` and `--standing-rule` before inference.
Ordinary scoped recall needs no mining pass. A reasoning model can spend its
whole output budget thinking. `--max-tokens N` raises the budget,
`--reasoning-effort LEVEL` sets the effort and `--timeout-ms N` sets the
positive wall-time limit. An interrupted or blank response fails without
recording feedback. A completed answer in prose can yield zero items.

A reviewed record becomes a case draft:

```sh
lmx feedback draft-case FEEDBACK_ID --source DIR --output DIR \
  --prompt P --verifier CMD [--class mechanical|environmental] \
  [--include PATH ... --replay-image LOCAL_IMAGE]
```

This freezes a fixture and a verifier beside the record as an unapproved
draft. Secret-shaped files (`.env`, keys, credential files) are not copied
into the fixture; the draft lists them for review.
Use repeated `--include` with `--replay-image` to freeze exact paths and
an already installed container image for [bounded review](reflection.md#review-a-bounded-case).

### Corpus promotion

For an observed failure, freeze the original inputs. Check that the same
verifier fails there, passes on the repair and fails on a deliberate regression.
Inspect the causes of both failures. If the case merits keeping, repeat the
same controls at promotion. See the [worked example](reflection.md#review-a-bounded-case).

```sh
lmx corpus review DRAFT_DIR --reference REPAIRED_DIR --allow SOURCE_PATH \
  [--regression REGRESSED_DIR] [--failure-exit-status N]
lmx corpus promote DRAFT_DIR MANIFEST --cluster ID [--tag T]... \
  [--allow PATH]... [--expect pass] [--repos-dir D] [--allow-secret-files] \
  [--reference REPAIRED_DIR [--regression REGRESSED_DIR]] [--failure-exit-status N]
lmx corpus cohort REGISTRATION DECISIONS --feedback-dir DIR [--manifest PATH] \
  [--registration-sha256 HEX]
```

`review` runs the same public verifier on separate scratch copies of the
frozen draft and a repaired reference. Supply exact implementation paths with
repeated `--allow`; wildcards are refused for this review. Every other captured
file must match in contents and permissions, including public tests. The
copies omit root `.git`, `.elixir_ls`, `_build` and `deps`. New drafts bind
permissions when frozen. Older drafts bind contents at freeze time and the
review compares their current permissions. Exit 1 on the untouched copy and
exit 0 on the reference, without
timeouts or verifier writes, produce a passing review. The command prints a
sealed JSON report and exits nonzero when discrimination is not demonstrated.
It changes neither the draft nor the corpus and makes no model request.
Other verifier protocols can explicitly choose `--failure-exit-status N`, such
as 2 for ExUnit. This choice is bound to the receipt; it requires reviewing the
verifier's exit-code meaning. Pytest collection errors (2) fail the default gate.

Pass `--reference` to `promote` to rerun these controls before copying anything
and retain their report in task metadata. Review the checks against the actual
requirement and keep their inputs public; a control receipt supplies no activation
authority or independent efficacy evidence. Command graders run owner-supplied
code with the host's authority. Container-backed commands can provide isolation;
Git metadata, editor state, build output and installed dependencies remain
outside the benchmark snapshot's identity.

Promotion adds a reviewed draft to a corpus manifest. It first proves the
grader fails on the untouched fixture, and refuses a case whose grader passes
there unless `--expect pass` says that is intended (read-only and refusal
cases). A fixture holding a secret-shaped file is refused, naming the files,
unless `--allow-secret-files` says you put them there on purpose. Nothing here
runs a model. Promotion without a reference retains its existing untouched check
and explicitly records verification as `unassessed`. A bounded selection or
`--regression` requires the reference. The regression must change a repaired
implementation path and reproduce the expected failure. `cohort` checks
the [first 20 reviews](reflection.md#review-consecutive-feedback) and reports
aggregate counts without running a verifier. To check the original registration
on later runs, pass its separately saved SHA-256 once as 64 lowercase hex
digits. The check covers the exact bytes used to read the start time.
Read the report's `status` to distinguish an open review, a pass and a miss.
A valid report can describe a missed target and still exit successfully.

### Harness-learning inspection

`lmx learning [inspect|undo|off|on|forget]` manages ordinary-use scoped experience without
creating a provider. `off` persists for this workspace in the current personal
state directory; personal `"learning": false` and project opt-outs still win
over `on`. In a live terminal session use `/status learning inspect`,
`/status learning undo`, `/status learning off` or `/status learning forget`.
Inspection distinguishes a selection from delivery to the final model
request. The terminal shows the added bytes and number of supported changes.
Zero changes can mean the model received an observation such as the result
of a previous verification command. The JSON report includes the request
ID and delivery outcome. Neither view repeats the recalled text.
`forget` prunes captures and recalled guidance; it preserves opt-out, lesson
tombstones, exposure receipts, transcripts and refinement/accounting archives.
It refuses active writers. Inspection reports the audit history count and limit
with an archival hint when full; forgetting does not reset that quota. See
[ordinary-use controls](harness-learning.md#ordinary-use-experience-and-controls)
for accounting, evidence and the boundary between unconfirmed context and
independently qualified promotion.

Verify versioned, digest-bearing contracts without starting a session:

```sh
lmx harness verify snapshot snapshot.json
lmx harness verify run run-evidence.json
lmx harness verify bundle experience-bundle.json
lmx harness verify discovery-plan plan.json
lmx harness verify candidate candidate.json
lmx harness verify evaluation evaluation.json
lmx harness verify frontier frontier.json
lmx harness verify state state.json
lmx harness verify exposure exposure.json
lmx harness verify experiment-plan experiment-plan.json
```

Materialize an authorized experience bundle from local artifact bytes:

```sh
lmx harness materialize bundle.json ARTIFACT_DIR DESTINATION
```

Artifact files are named by reference id or SHA-256. The command checks
scope, paths, sizes and digests, writes history read-only and leaves only the
`proposal/` subtree writable. It never downloads artifacts or activates a
candidate.

Export a confirmed discovery candidate as a learned harness overlay:

```sh
lmx harness export CAMPAIGN_DIR CANDIDATE_ID \
  [--to PATH] [--unconfirmed] [--force]
```

The default destination is `.lmx/harness.json` in the current repository,
which the next session there reads. A repository's overlay may only add
system-prompt text; learned tool descriptions apply only from your own
`~/.lmx/harness.json`, so use `--to ~/.lmx/harness.json` when you want them
([Learned harness overlay](configuration.md#learned-harness-overlay)); an
export that writes tool descriptions where they will not apply says so. An
unconfirmed candidate is refused without `--unconfirmed`, and an existing file
without `--force`. Activation is your review of the file; remove or revert it
to roll back. See [Using self-improvement
regularly](harness-learning.md#using-self-improvement-regularly).

### Reflect on a session

In an idle terminal UI, open `/reflect` and choose **Assessment**. On
confirmation, the model reviews the current transcript (errors,
tool outcomes, your decisions, interruptions, compaction and token use) and
answers with recommendations and proposed checks. It changes no files and
nothing about the running harness. It uses the current model and the normal
limits. It works offline from Ixway (a model connection is still needed for
the written assessment). A cancellation alone is not scored as a failure. See
[Session reflection](reflection.md).

`/reflect opportunities` asks for records instead of prose: each opportunity
the model names is written to the feedback ledger, as `lmx feedback --mine`
would, without a second paid review. The result lists the saved feedback
IDs. If the response was prose or contained no qualifying suggestions,
the screen confirms that no feedback was recorded.

### Capture feedback without leaving the session

Start `/feedback` or include the note on the command line, for example
`/feedback It should have run the formatter before finishing`. The
wizard shows excerpts of the events you can cite. Choose the event, kind
of correction, scope and duration. Press **Enter** to accept a highlighted
default. You can also type a number or a word. **Shift-Enter** adds a
line to a note.

In **Review**, move to a field to edit it, or page through the note and
choose **Save**. **Esc** or `/cancel` discards it. Only saving writes to
the local `lmx feedback` ledger. The screen shows the saved ID. Your note
and answers stay outside the conversation. Wait for an idle turn to start
feedback.

#### Sanitized bug reports

Unexpected failures inside Lemieux show a muted reporting hint immediately
after the error, and a red error count when the turn ends, including after
successful recovery. Command exit codes, project test failures, provider
errors, budget refusals and cancellations do not by themselves count as bugs.

`/feedback bug [TEXT]` prepares the latest errored turn as a private Markdown
draft under `~/.lmx/bug-reports` (beside a relocated sessions directory).
`/feedback bug turn SEQ [TEXT]` selects an older error-summary entry by its
transcript sequence. The report uses the same anchored feedback ledger, with
type `bug`. It includes the version and bounded internal stack locations;
the full diagnostic remains in the local transcript. No conversation, tool
input/output or exception message is attached by default.

Read **Overview** and **Draft** in the local viewer. Copy the draft or
edit the exported file to add reproduction steps and remove anything
private. Close the viewer before submitting. `/feedback bug submit` uses
an already-authenticated GitHub CLI to submit to `houllette/lemieux`. If the file changed, the command
sanitizes it and shows another preview; submit again after reviewing it.
Preparation never publishes or calls a model. Without GitHub authentication,
the file remains available to copy into an issue yourself. Failed submission
preserves the draft; check the repository before retrying an ambiguous result.

## Reusable headless agents

`lmx run --agent DIR --output-format json -` reads a task from standard input,
runs the model, prompt and tools declared in `DIR/profile.json`, and validates
the answer against `DIR/result.schema.json`. The same input can be passed as a
prompt argument. File and resource references in agent input stay literal,
even after prompt hooks rewrite the text. Use `stream-json` to follow progress
and read the terminal result. The CLI loads only the definition's JSON data.
Personal extensions, repository instructions, MCP servers and the scout stay
outside this tool catalog. The host supplies credentials, permissions, hooks
and budget ceilings. Conflicting flags such as `--output-schema`, `--model`
and `--delegate` fail with exit status 2 before the run starts.

`lmx explain --agent DIR` inspects the directory offline. It reports the model,
whether a one-shot result contract exists, tool names and each channel's
adapter, start and continuation events. The standalone CLI reports custom
tools as unbound. A host can pass its actual bindings to
`Lemieux.Agent.Definition.describe/2` for the same report. This inspection
does not initialize extensions, read tool implementations or start a session.
This form accepts `--config` and the same [explicit read-only memory
inputs](agent-memory.md#named-agents) as `run --agent`. The `agent_memory`
field reports the requested grant. It defaults to off even if personal
configuration enables project memory.

To create a directory for your own task, follow [Define a reusable agent](reusable-agents.md).

## Validated final JSON

`lmx run --output-schema schema.json --output-format json PROMPT` lets the
agent use tools and then validates its exact final answer against a local
JSON object schema. `structured_result` in the terminal result contains
`status: validated`, the parsed `value` and `schema_sha256`, or `status:
invalid` with a reason. The same report is checkpointed in the transcript.
Provider completion, schema validity and workspace verification are separate
fields; a cancelled, limited or failed turn cannot become validated success.

Invalid final JSON or a schema mismatch changes an otherwise successful run
to exit status 1. Malformed schemas fail with status 2 before inference.
Schemas and final JSON are limited to 48,000 bytes. Nested local references and
constraints use ReqLLM's schema validator; external references and unknown
dialects are refused. Markdown fences are not silently stripped. There is no
automatic paid repair. Pass the contract again when resuming; current host
configuration decides the result contract for each invocation.

This is portable final-answer validation after tools, without depending on a
vendor's object-only response mode. Intermediate streaming text is provisional:
consumers of `stream-json` must wait for the terminal `result` and its schema
status. Existing runs without a schema retain their output and exit semantics.
