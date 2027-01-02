# Changelog

All notable changes to this project are documented in this file. The format
follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the
project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Before 1.0, a minor release may change public APIs; each such change is listed
with migration notes. [Support](docs/support.md) says what counts as public
API.

## Unreleased

- Open `/` for a short Quick list, Shift-Tab for the full command catalog
  and `/help TOPIC` for searchable examples, keys and skills. Preview
  theme and accent changes before applying them. Existing names and
  aliases still work. [Host commands](docs/terminal-ui.md#adding-a-slash-command)
  can supply a guide. Resolved specs add `module` and `guide` fields.
  Hosts comparing whole specs should match on the fields they use.
- Read [command results](docs/cli.md#slash-commands) with labeled values
  and inspect longer reports in searchable panels. `/review`, `/reflect`
  and `/export` now preview the target or destination. Empty reviews and
  incomplete plan edit or export commands no longer start a model turn.
  Commands can pass a value and hint to `Conversation.Dispatch.say/5`
  or return `Dispatch.said/4` from a worker. The new `:result` callback
  is optional. Existing text hosts keep their plain messages.
- Compare instruction destinations with `/memory`. A host that skips
  personal files, including `--config none` without `LMX_HOME`, now declines
  personal appends. Use `/memory --project TEXT` for repository instructions.
- Review files before `/undo`, `/redo` and `/rewind`. Confirm batch tool
  decisions against the displayed calls. Keep queued prompts and the
  current draft intact while navigating panels. Later queued commands
  wait for the session to answer `/retry`.
- Review [feedback](docs/cli.md#capture-feedback-without-leaving-the-session)
  in an editable wizard. Typed MCP commands now perform the requested
  action. Adding a server without personal settings defaults to this
  session and requires an explicit choice to write repository config.
- Keep the latest edits when moving through questions, MCP setup and team
  setup. Review restores the chosen answer and flags invalid fields. A
  held Enter or a hidden confirmation can no longer submit a form.
- Show progress and errors inside the active MCP form. Review hides header
  and environment values. Switching transports clears incompatible fields.
- Page through models by the number of visible rows in team setup and F6.
  Page Up and Page Down stop at the ends of the list.
- Make questions, selected options, saved answers and actions easier to
  distinguish in team setup, plan review, MCP setup, Browser and Tasks.
  Active tabs also have an underline in every theme.
- Start a [planning conversation](docs/workflows.md#planning-with-an-approval-boundary)
  with `/plan` or `/plan TOPIC`. Refine the brief in chat, review it with
  **F5**, then use `/plan approve` to work solo or `/team` to fill in the
  team wizard. Choose separate reasoning efforts for the lead and new
  teammates on supported models.
- Show saved briefs during discovery and skip optional memory lookups
  that planning or review permissions would block.
- Show Codex Pooler’s reported response cost or, when usage and an exact
  standard OpenAI tariff are available, a labeled API-equivalent estimate.
  Offer faster service tiers when the pool advertises them, and don’t offer
  persistent reasoning on its public Responses endpoint.
- Add an optional [session time limit](docs/cli.md#session-time-limit)
  to `lmx` and `lmx run`. Use `--time-limit 15m` to set a cutoff that
  survives restarts. After a provider failure, `lmx run --resume SESSION
  --retry` reuses recorded tool results and the remaining allowance.
- Add [Lemieux Teams](docs/teams.md). Both `lmx` and `lmx run` still
  start an ordinary session with read-only scouts. Open **F6**, type
  `/team` or start with `--team` or `--swarm`. The terminal wizard
  collects the goal and model choices, then asks you to review the
  lead's plan before execution. The lead manages retained specialists,
  direct messages, topics, claimable work and isolated Git patches.
  `lmx run --team` and `lmx run --swarm` run without a wizard.
  `--team-model` sets a preference. `--no-team` withholds Teams and
  `--no-delegate` also withholds the read-only scout.
- Keep `lmx run`'s direct `usage` field and report `delegated_usage` and
  `total_usage` when a prompt records delegated work. A previously shared
  allowance keeps counting on resume under the current host's limits.
- Honor `session_summary` and `a2ui` in `disabled_extensions` so you can
  skip automatic session gists or leave out the diagram preview tool.
- Keep personal settings indented when lmx saves a change. Unknown fields
  and nested values survive the private, atomic write. (#353)
- Leave one blank row before live activity as commands start, finish
  and group into an exploration. (#356)
- Fit completed-turn summaries on one line. Wider screens show the full
  breakdown, and partial costs always identify the known subtotal. (#360)
- Show submitted prompts in wrapped **You** blocks on send and replay.
  Copying preserves the text without the frame. (#361)
- Collapse pastes longer than 1,000 characters in the composer. Paste the
  same text again within 750 ms to edit it in place. (#365)
- Skip verification quietly when a command never ran or the workspace
  was unchanged. Missing observations identify the tool and cause.
  Hosts can read the optional `unobserved` list on a verification result. (#357)
- Mark answers pending during checks, distinguish findings from repairs
  and label late task updates. Pasted verification logs stay visible as
  user messages on replay. New verification records may include a
  `review` outcome with the original check result. (#364)
- Enable model-backed prompt suggestions with `"autocomplete": true`
  or choose a separate suggestion model. Existing configurations keep
  local hints and make no extra calls. Hosts can opt into `:if_current`
  and `:yield_to_input` on `Session.generate_document/6` without changing
  existing calls. (#363)
- Use `/update` in the installed terminal app to restart and resume the
  current session after a config change, a software update or both. (#366)
- Show launch progress before the release boots on macOS and Linux,
  finish the palette check as soon as the terminal replies and start
  provider discovery after the first frame. Typing or pasting reveals
  the draft while the session is still loading. (#367)

## 1.7.1 — 2026-12-29

- Show the shell command or file path in ACP tool titles so editors
  can display what a one-time approval will allow. (#198)
- Create new files through Zed even when it returns an empty buffer
  for a missing path. Existing empty files still require a read before
  replacement. (#198)
- Release the watch journal when an ACP thread closes. Another editor
  process can then reopen the thread while the first still serves other
  sessions. Pending watches resume with the new owner. Cancelling an active
  turn first revokes their automatic follow-ups. (#198)
- Open the original destination when a Markdown table shortens a link.
  The label, visible URL and ellipsis keep the path, query and fragment,
  including when two cells show the same URL prefix. (#320)

## 1.7.0 — 2026-12-28

- Equip standard `lmx` sessions with [public browsing and app verification](docs/browser.md).
  Blood installs on first authorized use. Chromium is optional. Open
  `/browser` in the terminal to enable or disable browsing, switch engines,
  set an origin list and adjust limits for this session or future sessions. Use
  `--browser-origin` to restrict sites, `--no-browser-install` to prevent
  downloads or `--browser none` to disable browsing. Run bounded checks
  without a model and save screenshots and traces. Existing sessions
  require no migration.
- Keep line breaks in questionnaire answers while showing a single-line
  review preview. Clear pending Tasks confirmations on disconnect and
  ignore late replies from that session.
- Keep valid recent models when saved history contains blank entries.
  `lmx explain` now reports Vertex's request-time OAuth consistently with
  startup. `lmx log` keeps reading after a tool call with missing arguments.
- Return `{:error, :invalid_created_at}` for a non-text timestamp in an
  experimental discovery plan.
- Make the standing-agent example reject a tool outcome cited as a user
  decision. If you use the extension builder, [freeze a fresh plan](https://github.com/houllette/lemieux/blob/main/examples/extensions/builder/README.md)
  to include the shared campaign helper. Existing evidence stays intact.
- Consolidate session, provider and extension code, test fixtures and
  release checks. Strengthen offline checks for cancellation, stored
  evidence, accounting and task ordering.
- Refresh the model catalog to LLMDB 2026.12.3 and update JSV, YAML Elixir
  and Zoi. The standalone client includes MessagePack support through ReqLLM.

- Harden security and runtime boundaries across search, sandboxing, permissions,
  checkpoints, A2A, Eval, MCP, compaction, memory recall, TUI/ACP, and the
  standalone `lmx` updater:
  - Disable `core.fsmonitor` in git deleted-file lookups during read-only search,
    fail closed past symlink depth limits in `Lemieux.Environment.Sandbox`,
    reject `>& file` and `>| file` output redirections as complex in shell
    permission rules, harden host-side git checkpoints and A2A/repository-context
    symlink and case-insensitive denylists, scrub credentials on `Lemieux.Eval`
    attach/detach, avoid temp-file writes for inline plugin MCP config, and
    enforce strict `\A...\z` anchors across CLI config and extension validation.
  - Fix mid-turn second compaction tail loss, `compaction_price_tiers: :auto`
    target planning, fail-closed `max_cost_usd` accounting for lost/unknown-cost
    paid tool calls, partial-read `FileState` recording, scoped workspace rule
    containment, episode catalog prune retirement leaks, ReqLLM tool-only
    `reasoning_details` preservation, A2A `:auth_required` streaming closes, MCP
    OAuth refresh/header handling, UTF-8 chunk splitting, and `lmx --base-url`
    model preservation in the TUI.
  - Eliminate per-hostname `Finch` supervisor/atom leaks in `web_fetch`,
    ephemeral ETS table ownership in `Lemieux.OpenTelemetry`, O(N²) ACP framing
    and TUI hover/delta/task-panel redraw bottlenecks, N+1 memory recall
    lookups, and `lmx` redirect-body download corruption / stale `.update-lock`
    reclamation / pre-commit hot-upgrade quarantine bugs.

- MCP now finishes closing its diagnostic reader even if the command
  exits during port cleanup.

- [Checkpoints](docs/tool-contracts.md) preserve tracked files with Git
  filters on older versions of Git that accept attribute selectors in
  `ls-files` but reject them in `add`. Unfiltered edits still participate
  in undo.
- Hosts that supply a [project memory encoder](docs/agent-memory.md#automatic-project-recall)
  can set `:memory_probe_timeout_ms` for automatic lookups. The built-in
  encoder keeps its 100 ms limit.

- [A2A clients](docs/a2a.md#confirming-extensions) can use `:on_extensions`
  to see which requested extensions a peer confirmed. The HTTP adapters
  return those URIs in `A2A-Extensions`, including on streams. gRPC hosts
  can request the same initial metadata with `return_metadata: true`.

- [Episode search](docs/session-continuity.md#using-episodes) updates only
  the affected index entries when a summary changes. A summary copied from
  the start of any source no longer adds search terms to other passages
  in that episode. This prevents matches on partial words. Existing
  journals remain readable without migration.

- [Automatic project recall](docs/agent-memory.md#automatic-project-recall)
  checks the quotation for the requested detail, including arguments,
  flags, output, paths and formats. Plain project search shows one result
  for two routes to the same source. `/agent-memory why` distinguishes
  an ineligible prompt (`unqualified`) from an unavailable service.
  JSON clients matching exact outcome strings should accept this value.
- [Full-journal measurements](docs/agent-memory.md#qualifying-automatic-quotes)
  now count completed local lookups separately from timeouts. A second
  trial found both local encoders useful for search. Neither qualified
  for automatic insertion of semantic suggestions.

- Check [local memory status and repair an index](docs/agent-memory.md#check-and-repair-the-index)
  with `lmx agent-memory status` and `lmx agent-memory reindex`. Configured
  status checks metadata without inference. Its JSON `memory_search.effective`
  reports `words` until a current index is available. Use `mode` for the
  selected policy. In the terminal, `/agent-memory why` shows verified
  delivery and `/agent-memory suggestion` opens a local match for review.

- [Local encoder qualification](docs/agent-memory.md#qualifying-automatic-quotes)
  covers eight new projects, including 328 unsupported questions. Nomic
  and MiniLM improve explicit search. Automatic semantic suggestions
  stay local because both proposed policies produced unsupported quotes.

- Choose a trusted local Ollama model once with
  [`memory_search`](docs/agent-memory.md#configure-local-project-search).
  Enrolled projects can index readable decisions privately and combine
  word and vector matches in deliberate searches. Saved rules and captured
  decisions now [rank together](docs/agent-memory.md#how-project-search-ranks-results).
  An exact key still wins, and the same quote appears once. Use
  `--no-memory-search` for a run with words alone.
- **Configured memory now checks eligible interactive prompts.** In enrolled
  workspaces, the default `auto` mode can send your question to the local
  encoder. Choose `search` to limit query encoding to explicit lookups.
  [Automatic recall](docs/agent-memory.md#automatic-project-recall) checks
  that a decision supports the requested fact. Semantic suggestions stay
  local. Use `/agent-memory why` to see what reached the model.

- The [offline host example and migration guide](docs/memory-adoption.md)
  show how to opt into cross-session recall, verify delivery and roll back
  while preserving withdrawals. Existing decisions need no conversion.
- The [offline episode report](docs/agent-memory.md#measuring-retrieval-across-sessions)
  measures which citations reach a scripted provider across sessions.
  Optional background ranking and keyword extraction remain experiments.
- New standard interactive sessions use [one memory planner](docs/agent-memory.md).
  It restores a matching decision after compaction. `/agent-memory why`
  explains what reached the model. Use `lmx agent-memory enable` for
  explicit project decisions and verified check totals in future sessions.
  Existing sessions and headless defaults retain their access.
- Local search recognizes code identifiers and reviewed aliases. Explicit
  episode searches can use an authorized encoder. The optional Relations
  adapter provides storage and relationship lookup. [Remove the old
  injector](docs/agent-memory.md#migrate-a-relations-installation) before
  combining it with the new planner.
- Hosts can [promote a reviewed episode](docs/agent-memory.md#promote-an-approved-episode)
  to a durable decision and check its source on later reads. This is
  opt-in. Enroll the scope in a private link journal and use the returned
  grant throughout. Existing v1 documents remain readable.
- Embedding hosts can opt into [episodes](docs/session-continuity.md#using-episodes)
  to recover approved quotes and historical outcomes in a fresh session.
  Search and expansion work offline. Existing memory documents, capture
  options and keyed decisions need no migration.
- Embedding hosts can opt into [session continuity](docs/session-continuity.md)
  to capture approved spans, recover exact citations after compaction and
  withdraw evidence from later requests, summaries and retries. Existing
  sessions keep their previous grants on resume.
- The progress guard checks suspected cycles for useful work. A tool-free
  review can allow up to three more requests within the existing budgets.
  [Review limits](docs/embedding.md#what-the-loop-says-and-when-it-stops)
  include a $0.10 estimated cost cap.
- Switching providers, models and effort reuses the terminal's model catalog.
  You can keep choosing while the provider looks up the context window.
  Hosts that read `Session.info/1` immediately after a model change can see
  an unknown window. To display the resolved size, handle the session's
  `{:context, context}` event after `{:model_changed, old, new}`.
- Queued prompts wait for the session to accept them, even when a late
  subagent result starts a follow-up. If sending fails, Enter on an empty
  line retries the first prompt.
- Drag across a draft in the terminal to select and replace text, including
  across wrapped lines. Transcript drags still copy on release.
- A parent can assign single-file lookups to an optional `scout_light_model`.
  Broader investigations and independent reviews follow the current parent
  model or an explicit scout or workspace setting. See
  [delegated investigations](docs/subagents.md).
- Explicit delegation is visible on the first request. Scout results retain
  stop reasons, partial text, observed citations, freshness and optional
  acceptance checks. Bounded tool output stays valid JSON.
- Child and coordinator failures preserve settled siblings. Workers retire
  after settlement. Stored inspection honors the host's authorization.
  Waiting past an observation timeout returns `{:error, :timeout}`.
- Scout reservations settle against actual requests and persist across
  resume. Progress checks share provider capacity and spending limits.
  Missing receipts keep conservative charges.

## 1.6.0 — 2026-12-17

- Refresh the December LLMDB catalog and update the checkout and standalone
  ReqLLM revision. The native release uses Erlang/OTP 29.2 and Elixir 1.20.5.
  Linux includes OpenSSL 3.5.10. Updating the standalone client from 1.5.0
  requires a restart.

- The [agent loop](docs/embedding.md#running-many-sessions) reuses
  unchanged tool manifests and copies a queued turn to its worker only
  when a slot opens. Sessions and memory stores shrink their heaps after
  a minute without messages. Set `hibernate_after: :infinity` to opt out.
  JSONL uses one handle to check and append an existing transcript and
  reads large histories in chunks. An offline benchmark exercises one VM.
- `/prompts` opens a searchable [MCP prompt picker](docs/mcp.md#prompts-and-resources)
  in the terminal. Choose a command, fill in its arguments and submit when ready.
- [Full auto](docs/configuration.md#permissions) can read, search and edit
  sibling projects under the starting directory's parent. An explicit sandbox
  keeps its boundary. Switch back to `auto` for workspace-only file tools.
- The [terminal UI](docs/terminal-ui.md) keeps partial costs and cumulative
  input and output visible, skips empty summaries on deferred follow-ups,
  tracks selection across wrapped wide text, holds scrollback steady and
  shows which shell command is running.
- The terminal loads the model catalog alongside workspace discovery and
  shows that step in the boot log. A fresh session can start while recent
  history refreshes. Local metadata discovery has a wall-clock deadline.
  The Unix launcher loads modules on demand for `lmx --version`.
- Session recall after compaction avoids copying the active request into the
  lookup worker. Receipt consumers can distinguish `worker_failed` and
  `source_failed` from `unavailable`. Forecasting and audit reuse the same
  byte count for unchanged input.
- [A2A 1.0.1](docs/a2a.md) adds HTTP+JSON and gRPC alongside JSON-RPC,
  interface and tenant selection, signed and extended cards, conditional
  discovery, push notifications and host-controlled authorization. Embedded
  binary gRPC uses the optional `protobuf` dependency. The standalone build
  includes it. Send `A2A-Version: 1.0` on each request. Missing or empty
  versions now select unsupported 0.3. Use HTTPS for remote credentials,
  custom headers and push configuration.
- [A2A](docs/a2a.md) keeps accepted message IDs with retained tasks. Use a
  fresh ID for new work. Clients can opt into structured failures with
  `error_format: :structured`. The default still returns readable text.
- Inspect [delivery of scoped guidance](docs/harness-learning.md#ordinary-use-experience-and-controls)
  on a later task. Recall now survives a fresh process with the same default
  sandbox. Undo remains available when a probe is skipped. Replay accepts
  a bounded checkout when only its root
  Git directory was omitted and requires the recorded failure to reproduce.
- [Review selected files](docs/reflection.md#review-a-bounded-case) with a
  pinned local image and a deliberate regression. `lmx corpus cohort` checks
  consecutive feedback decisions. `lmx feedback --mine` reports interrupted
  or empty responses and accepts `--timeout-ms`.
- When all development cases pass, discovery now recommends waiting for a
  recurring failure. [Record the specific entry](docs/cli.md#anchored-feedback)
  without inference and check the failure, repair and regression before
  promotion. `--mine` rejects `--entry`, `--text`, `--scope` and `--standing-rule`
  because those options were silently ignored during model review.
- The [experimental learning study](docs/learning-qualification.md#does-updating-help-on-a-later-task)
  can compare updating against both frozen guidance and ordinary retrieval.
  The local development run found no improvement over controls.
- Select [Baseten and configured OpenAI-compatible models](docs/configuration.md#baseten-and-openai-compatible-chat)
  from the terminal provider and model pickers. A configured vLLM key takes
  precedence over the shared `OPENAI_API_KEY`. Existing extension routes
  named `baseten` need a distinct name or can migrate to the built-in provider.

- Read the served context window from [mlx-serve, vLLM and compatible endpoints](docs/configuration.md#discover-context-windows).
  Ollama can also report an explicitly configured window before the model loads.

## 1.5.0 — 2026-12-13

[Restart after updating from 1.4.0](docs/releases.md#upgrading-from-140-to-150)
on every platform. Save drafts before restarting, then resume with
`lmx -c` or `lmx --resume SESSION`.

- The checkout and standalone `lmx` use the December model catalog and
  support [persistent reasoning](docs/providers.md#persistent-reasoning-with-gpt-63-astra)
  with `openai:gpt-6.3-astra`. Select `/effort persistent` to opt in.
- [Codex Pooler](docs/providers.md#use-codex-pooler) is available in `lmx`
  and through `Lemieux.CodexPooler.provider/2`. Configure
  `providers.codex_pooler` to discover models and stream tool calls through
  your pool. Extensions using the route name `codex_pooler` must rename it.
- [Install and lock compiled extension packages](docs/extension-packages.md)
  from Hex or a reviewed archive. Inspect them with `lmx extension doctor`
  and create your own with `lmx extension new NAME --project`.
- The standalone host now bundles [System One Compaction from Hex](https://hex.pm/packages/lemieux_systemone_compaction/0.1.0).
  [Word Count](https://hex.pm/packages/lemieux_word_count/0.1.0) and
  [Arcana Client](https://hex.pm/packages/lemieux_arcana_client/0.1.0)
  are optional installs. [Relations Memory](https://github.com/houllette/lemieux_relations_memory)
  has its own source project. Existing local extensions still load.
- New standard interactive sessions start with [session memory](docs/agent-memory.md).
  Use `--agent-memory off` to omit it. Headless runs still start with memory
  off. Durable project storage, automatic project lookup and embedding
  models each need an explicit choice.
- Search cited decisions by topic with `lmx agent-memory search QUERY`,
  `/agent-memory search session QUERY` or `Lemieux.Memory.search/3`. Review
  duplicate and versioned project decisions with `lmx agent-memory review`.
  The optional Relations example can use the same local encoder.
- Mount [cited document search](docs/extensions.md#search-an-authorized-document-collection)
  with `Lemieux.Extensions.Knowledge`. The separate
  [Arcana extension](https://github.com/houllette/lemieux_arcana) also
  supplies an MCP server for the existing `lmx` client.

## 1.4.0 — 2026-12-13

[Restart after updating from 1.3.0](docs/releases.md#upgrading-from-130-to-140)
on every platform. The new agent modules, session accounting state and
provider dependencies require a fresh process. Resume with `lmx -c` or
`lmx --resume SESSION`.

- The bundled `/create-extension` skill and the planning and relay guides
  now give script manifests that load on Lemieux 1.x.

- [Prompt caching](docs/providers.md#prompt-caching) now keeps moving plan
  and goal reminders outside reusable history on supported APIs. Azure
  Claude accepts default requests. More providers receive session hints,
  one-use requests skip automatic paid checkpoints, and dollar budgets
  allow for cold cache writes. Use `--prompt-caching provider_default`
  to leave caching decisions to the service. The `/context` report shows
  meter coverage and estimated net savings when prices are comparable.

- [Named agents](docs/agent-memory.md#named-agents) can receive explicit,
  required project decisions without gaining a memory tool. Supply
  `--agent-memory project --memory-access read-only --require-recall-key KEY`.
  `lmx explain --agent` adds an `agent_memory` field. Existing invocations
  keep memory off. Hosts can review proposed withdrawals, pin selected
  revisions and use a transactional storage adapter. The optional Relations
  example and the offline retrieval experiment add no runtime dependencies.

- Compaction stops on account errors, including quota and billing failures
  reported as HTTP 429. Temporary rate limits still get one retry. (#263)
- File tools report structured errors from embedded environments as I/O
  errors and keep transport details private. (#264)
- New hosted learning stream plans retain a verifiable digest after saving
  the shared allowance limits to JSON. (#265)
- Fallback searches sort by full path before applying the file limit.
  `glob` and `grep` warn about skipped directories and unreadable ignore
  files. `grep` also reports unreadable or oversized text files. (#266, #267)
- [System One inference](docs/configuration.md#system-one-inference) runs
  locally by default in `lmx` and `Lemieux.Extensions.coding/3`. It encodes
  exact repeats in file reads and suggests clear matches from hidden MCP
  catalogs. Set `"systemone_inference": {"mode": "off"}` or pass
  `systemone_inference: false` to disable it. Set `systemone_provider` once
  for compaction, inference and the computer-use and research examples.
  Each can override that choice. Existing feature-specific settings still
  apply only to their feature. Embedders can verify typed records across sources
  with local parsing and optional Clairic extraction.
- Interrupted helper requests now leave an unknown charge across resume.
  A session with a dollar limit blocks further spending in that case.
  Compaction can also compare the expected savings with scoring costs.
- System One evaluation now uses ReqLLM 1.32. Existing `lmx` provider
  configuration continues to work. Hosts that passed an SDK client to the
  compaction or computer-use extension can pass the provider map directly
  or build a `Lemieux.Extensions.SystemOne.Client` with `new/1`.
- On resume, setting one whole-job limit preserves the other. A jobs worker
  can now enforce a per-job ceiling across dispatch and recovery. Listing
  jobs skips inaccessible pages and an unreadable historical job returns
  an error without stopping the manager. Custom journals can optionally
  implement `reduce/4` for ordered recovery scans. Existing adapters keep
  working through `scan/4`.
- Claim a transcript before restoring its state. Reject a stale prepared
  resume and preserve unsupported records during JSONL tail repair. Retain
  entry versions and value types through compaction and forks. Editing
  agent memory after a completed turn keeps the session forkable.
- The terminal reconciles streamed answers with their saved entries, keeps
  the selected session during refresh and avoids repeated layout work while
  following a stream. A failed history lookup now stops `--continue`.
  Arguments after `--` in `mcp add` stay with the server command.
- Direct provider tasks omit older request snapshots while the transcript
  retains their evidence. Experimental learning requires equal scores when
  selecting a verified tie.

- Update `hpax` to 1.1.1 for HTTP/2 security fixes in the packaged client.

- ACP terminal setup accepts the arguments Zed appends to the configured
  launcher. Packaged Unix agents also offer setup through the ACP Registry
  verifier's legacy v1 terminal capability.
- Preparing an ACP Registry entry now requires one `--platform` per qualified
  target. Pass the original signed checksum manifest to the generator.
- Writers can verify a complete report enclosed in one lowercase `json`
  Markdown fence. The transcript preserves the original answer.
- Add provider-free `lmx corpus review` and matched failure/repair controls for
  `corpus promote --reference`. Compare file contents and permissions and keep
  excluded workspace directories out of the review copies. (#124)
- Both the TUI and `lmx run` can opt into [agent-selected memory](docs/agent-memory.md).
  The agent can retain a sourced decision for the current session or future
  project runs. Jobs can request or require keyed recall, restrict memory to
  reads, and check delivery in JSON results. `lmx agent-memory` manages
  decisions and retention offline. `Lemieux.Memory` provides scoped grants
  for embedding hosts. (#236)
- Run a reusable agent directory from Elixir with `Lemieux.Agent.Definition`
  or from the terminal with `lmx run --agent DIR`. The
  [reviewer](examples/agents/pr-review/README.md) and
  [activity digest](examples/agents/activity-digest/README.md) show how a host
  receives a validated result and owns its delivery.
- Embedded jobs can pass `correlation_ids` to `Definition.run/3` and
  `Definition.read_result/4` to check a saved answer against the original
  job. Existing `read_result/3` calls need no changes. The PR review example
  now requires a job created by `PullRequestReview.run/4` for publication.
- Bind a reusable agent to a Slack thread or application inbox with
  `Lemieux.Agent.Channel`. Inspect declared tools and triggers offline with
  `lmx explain --agent DIR`. Existing one-shot directories work unchanged.
  The [review chat example](examples/agents/review-chat/README.md) covers
  follow-ups, approvals and delivery retries.
- Portable profiles accept `--no-delegate` to withhold the CLI scout and pass
  whole-number temperatures to the provider as floats.

## 1.3.0 — 2026-12-03

Restart `lmx` after updating from 1.2.2 on every platform. Resume with
`lmx -c` or `lmx --resume SESSION`. The new terminal reporter and updated
runtime dependencies require a fresh process. Existing transcripts, personal
config version 1 and extension API 1 remain compatible.

- `lmx run` writes UTF-8 JSON and JSON Lines when the shell has no locale.
  Interactive `--resume` names a missing transcript and exits with status 2
  before opening the screen. (#233, #234)
- The FAST badge stays in the same terminal column while a long model name
  scrolls. Rex reports a permission wait while the MCP trust panel is open.
  (#235, #239)
- Interactive Unix sessions can report their resume command to terminals that
  support OSC 7577. A compatible Rex trust rule can reopen the displayed
  transcript after a terminal restart. (#238)
- Embedding hosts can try opt-in cross-session recall with the
  [Relations memory example](https://github.com/houllette/lemieux_relations_memory).
  It captures host-approved transcript evidence and adds cited context to
  requests within a host-selected graph. (#236)

- Request-preparation hooks can nominate message IDs through
  `request.context[:audit_entry_ids]`. The dispatch snapshot records the final
  role and content digest for each surviving message. Older snapshots and
  requests that omit the option retain their existing format.
- Fix the hidden provider-key prompt in ACP terminal setup for fresh installs.
  ACP v1 also reports when a provider rejects the configured credential.
- Advertise terminal setup to draft ACP v2 clients using the object
  capability shape.
- On macOS, local commands use the isolated session of their ExCmd helper.
  Starting a shell no longer runs an inline Perl program.
- Update JSV to 0.28.3, LLMDB to 2026.11.6 and YamlElixir to 2.13.0.
  The catalog adds Flex support for GPT-6.1 Sol and Groq GPT-OSS 120B.
  Refresh the bundled System One dependencies and example lockfiles.

## 1.2.2 — 2026-11-24

Restart `lmx` after updating from 1.2.1 on every platform, then resume with
`lmx -c` or `lmx --resume SESSION`. The terminal state and runtime dependency
changes require fresh initialization. Existing transcripts, personal config
version 1, and extension API 1 remain compatible.

- Search and switch sessions with `/resume`, scoped to this folder or all
  sessions. Select a supported service tier with `/priority`. (#226)
- Select Standard access for eligible OpenAI Responses models. The header
  shows requested access and the provider's confirmation when available. (#227)
- Use smaller automatic compaction retries and clearer turn-limit recovery.
  See pending stdio requests in `/mcp` and verification details in Tasks. (#225)
- Update JSV to 0.28.0 and IDNA to 8.0.0 across the library and release host. (#224)

- Preserve provider spend and transcript order across retries, cancellation
  and resume. A synchronous prompt now receives the outcome of its own turn.
- Reject duplicate tool call IDs before dispatch. Ignore expired timers from
  earlier waits and close pending questions when their worker exits.
- Preserve a writer group's integration result when cancellation arrives late.
- Asset approval now requires a nonblank string under `"id"` or `:id` in the
  actor map. Hosts that passed an empty map must supply the approving actor's
  identity. Rollback receipts apply only to the latest activation of the asset.
- Reject invalid discovery charges, retries of terminal discovery records and
  invalid experiment clarification counts.
- Allow switching to Anthropic while the A2UI `diagram_preview` tool is enabled.

## 1.2.1 — 2026-11-18

Restart `lmx` after updating from 1.2.0 on every platform, then resume with
`lmx -c` or `lmx --resume SESSION`. Session and TUI state, retained callbacks,
and runtime dependency changes require fresh initialization. Existing
transcripts, personal config version 1, and extension API 1 remain compatible.

### Terminal and session fixes

- Keep parent steering visible and revocable during delegate and tool work.
  Preserve draft text when Enter races with turn completion. (#205)
- Continue a paused task when deferred answers are submitted, preserving
  durable question identities, the original budget, and the host's
  continuation policy. (#206)
- Give automatic compaction one shorter retry when a summary hits its output
  limit. Record failure and sizing evidence, and check prepared requests
  against the known context window during backoff. (#209)
- Preserve approved background results that arrive at the turn limit so an
  explicit continuation can use them once. Record the limit and actual
  iteration count. (#210)

### Providers and MCP

- Accept `providers.<name>.base_url` for direct providers. An explicit global
  override takes precedence. (#207)
- Stop automatic retries for known Ixway quota exhaustion or a retry hint
  beyond the automatic wait limit. Keep temporary overloads retryable and
  retain completed tool results for a manual retry. (#208)
- Send the modern protocol version in the first HTTP MCP discovery request
  body and header. Record bounded stdio framing and request lifecycle
  diagnostics. (#212, #215)
- Use ReqLLM for Vertex OAuth and Application Default Credentials in the
  library and CLI, while preserving API-key and explicit scope checks. (#217)
- Update ReqLLM to 1.31.0 and LLMDB to 2026.11.4, and refresh the library,
  standalone host, and example dependency locks.

### Embedding

- Add `run_deadline_ms:` to one-shot runs. A monotonic deadline cancels and
  stops the owned session, including with `keep_session:`. The `timeout:`
  option continues to measure event inactivity. (#213)
- Add `Lemieux.Store.Memory`, an owner-bound, byte-limited transcript store
  that supports resume and rejects oversized appends atomically. (#214)

## 1.2.0 — 2026-11-16

Restart `lmx` after updating from 1.1.3 on every platform, then resume with
`lmx -c` or `lmx --resume SESSION`. New ACP and verification modules, retained
TUI/server state and the ExRatatui native update require fresh initialization;
no hot update or live downgrade is declared. Supported 1.x contracts,
personal config version 1, extension API 1 and existing transcripts remain
compatible. Experimental ACP draft v2 clients must use the updated capability
namespace and configuration shapes below; ACP v1 retains its existing namespace.

### Terminal and session fixes

- Mute every installed standard console logger while the TUI owns the terminal,
  so a second handler cannot print captured MCP timeout diagnostics over it.
  Keep file diagnostics and restore console levels after closing. (#190)

- Show post-answer verification as an explicit phase and Tasks entry with bounded
  output, elapsed time and Stop task. Persist cancellation evidence, preserve
  queued follow-ups and label later authorized results as new follow-ups. (#195)

- Put `[c Stop task]` first in Tasks for running commands and agents, retain
  confirmation and logs, and distinguish stopping work from pausing tracking. (#194)

- Allow `/fast` and `Session.set_fast_mode/2` during active turns. Apply changes
  to the next model request, including same-turn tool continuations, while
  preserving in-flight requests and capability validation. (#201)

- Run highlighted `/usage` with one Enter, acknowledge fetching, and display
  asynchronous reports or failures while clearing pending requests for retries. (#192)

- Honor highlighted autocomplete choices on Enter and Tab during active turns;
  ordinary drafts retain Enter-to-steer and Tab-to-queue behavior. (#202)

- Keep early update and setup notices in one temporary box across asynchronous
  startup; Esc and expiry remove the complete box. (#191)

- Display the fast-service header badge as `FAST` or `ULTRAFAST`, with a single
  space before its separator in wide headers and uppercase narrow fallbacks. (#193)

### Native terminal pointers

- Update ExRatatui to 0.21.0 in the library and standalone host. Native hover
  pointers follow visible click targets by default in direct Ghostty and Kitty
  sessions; `LMX_HOVER_POINTER=0` disables them. Unknown terminals and detected
  multiplexers receive no pointer controls unless support is explicitly declared
  with `LMX_HOVER_POINTER=1`. Embedders opt in with `hover_pointer: true`. Editor
  handoff and runtime cleanup reset the default arrow. Cell hosts keep their
  existing pointer/restore intents.

### Editor integration through ACP

- Add Zed setup instructions, standard ACP model/reasoning selectors, form
  questions, tool locations and file diffs. V1 editor text access includes
  unsaved buffers while preserving host filesystem policy and approvals.
- Add `lmx acp setup` for bounded terminal credential/model configuration,
  offline editor/TCK fixtures, packaged-launcher ACP smoke checks, and registry
  metadata preparation. Registry publication follows release qualification.
- Correct ACP load/resume reuse, idempotent close, error codes and draft v2
  configuration/capability shapes. Draft v2 holds busy prompts until insertion;
  cancellation rejects uninserted prompts. Its extension advertisement now uses
  `_meta["com.github.houllette.lemieux/capabilities"]`; v1 retains `_meta.lemieux`.

### Dependency maintenance

- Update NimblePool to 1.2.0 and Telemetry to 1.4.3 across the library,
  release host and bundled extension. Refresh the hello and research example
  locks to the published Lemieux 1.1.3 package and refresh the computer-use
  example's compatible dependency resolutions.

## 1.1.3 — 2026-11-15

Restart `lmx` after updating from 1.1.2 on every platform, then resume with
`lmx -c` or `lmx --resume SESSION`. TUI and conversation state, retained
callbacks and new presentation/status modules require fresh initialization;
no hot update or live downgrade is declared. Supported 1.x contracts,
personal config version 1, extension API 1 and existing plans remain compatible.

### Fixes and workflow improvements

- Add opt-in OSC 7501 session-title metadata with `"program_status_title": true`.
  Follow the displayed session name and `/name` caption without changing session
  identity, default status reports or existing host callbacks.
- Report agent activity to terminals and multiplexers with OSC 7501: working,
  waiting for permission, answers or credentials, completed, failed and
  cancelled states. Keep reports independent of desktop notifications and
  keep redirected CLI output free of status sequences.
- Show active fast or ultrafast service in red in the TUI header, retain it
  during metadata scrolling and restore it with the session.
- Enable `/fast` on routes that explicitly advertise it, including Ixway, and
  preserve the selected service tier through gateway requests. Existing routes
  without the optional capability callback remain unchanged.
- Add F5 and title-click access to a full, scrollable Todo List; Alt-M minimizes
  its pinned preview to one summary row without losing the draft.
- Keep header scrolling progress tied to screen time across transcript additions. (#178)
- Keep the version, working directory and session name fixed beside scrolling header metadata. (#179)
- Move overflowing header metadata one terminal column every 250 ms on an independent clock; stop its timer when it fits. (#180)
- Rotate complete status stats in viewport-sized pages every five seconds, preserving the current stat and reading interval across live updates. (#181)
- Allow Shift-Down to close either Tasks inspector pane while retaining Esc and the draft selection. (#182)
- Distinguish task-list descriptions and Result/Output text with muted grey italics while retaining names, states and controls. (#183)
- Let Shift-Up/Down select across multiline drafts, including soft-wrapped rows; retain F6 and the Tasks badge while editing. (#184)
- Refresh committed example locks to the published Lemieux 1.1.2 package.
  Library, release-host and bundled-extension dependency versions remain
  unchanged after resolving current upstream constraints.

## 1.1.2 — 2026-11-14

Restart `lmx` after updating from 1.1.1 on every platform, then resume with
`lmx -c` or `lmx --resume SESSION`. Sandbox and TUI state, retained callbacks
and new TUI modules require fresh initialization; no hot update or live
downgrade is declared. Supported 1.x contracts, personal config version 1,
extension API 1 and existing flat plan documents remain compatible.

### Fixes and workflow improvements

- Remove unused internal turn/research accessors, obsolete per-request row
  formatting and a redundant recovery binding after a Reacher audit. Refresh
  the guides for current permissions, snippet copying and turn summaries,
  and remove completed UI work from the roadmap.
- Keep transcript group gaps consistent when an answer already ends in a blank
  row; retain intentional source whitespace. (#145)
- Add optional todo subtasks with stable identities, derived parent statuses,
  weighted progress and durable hierarchy. (#146)
- Copy snippet source without frame decorations, including click-to-copy of
  complete or unfinished blocks and source-aware drag selections. (#147)
- Size the composer for retained boundary spaces, keep startup milestones out
  of `/habs` replays, and scroll overflowing header/status information slowly
  while keeping the permission mode stationary. (#168, #169, #170)
- Let in-session full-auto disable the CLI's implicit sandbox for subsequent
  operations and restore it when leaving that mode; explicit host sandboxes
  remain authoritative. Recognize lowercase command-denial diagnostics. (#171)
- Display costs rounded up to cents with compact estimated/unknown labels,
  move measured request throughput into one weighted turn-average summary,
  and animate the pale-yellow running Tasks badge even between turns.
  Accounting and budget precision stay unchanged. (#172, #173, #174)
- Refresh committed example locks to the published Lemieux 1.1.1 package.
  The library, release host and bundled extension retain their dependency
  versions after resolving the current upstream constraint bounds.

## 1.1.1 — 2026-11-13

Restart `lmx` after updating from 1.1.0 on every platform, then resume with
`lmx -c` or `lmx --resume SESSION`. Context/conversation and TUI state changed,
and a new hover module has no supported live migration. The supported 1.x
contracts, personal config version 1 and extension API 1 remain compatible.

### Fixes

- Complete submitted `@` file references at their actual opening boundary,
  preserving punctuation and quoted paths while excluding emails and escaped
  references. (#157)
- Show unknown context utilization when the latest measurement is missing or
  explicitly unreported. Explain the actual context window, planning cap,
  compaction forecast and measurement freshness without reusing stale values.
  (#158)
- Preserve whether cache counters were reported. Label subscription/catalog
  comparisons as API-equivalent estimates, retain unknown USD values, and use
  OpenAI reference tariffs for Codex comparisons. These estimates do not prove
  a cash charge, remaining quota or hosted cache hit rate. (#159)
- Request provisional plans with task-driven granularity, and retain expanded
  or renamed plans after substantive discovery. A new unrelated task still
  starts its own plan. (#160)
- Retry typed network-down and network-unreachable failures through the
  existing backoff and budget policy, including interrupted streams. (#162)
- Show a theme-aware blinking cursor in free-form, Other and note editors.
  Arrow keys edit the focused answer; Tab changes questions and preserves
  drafts. (#163)

### Host integration and regression coverage

- Share visible click-target hit testing with hover, exclude covered targets,
  avoid redraws for motion alone, and send deduplicated pointer/restore intents
  through opted-in cell-session transports. Native local-pointer support in
  #148 remains open pending an upstream ExRatatui capability/lifecycle API.
- Add offline coverage for delayed SSH-like MCP stderr, descriptor isolation,
  reconnect cleanup and draft/cursor preservation. The bounded default stderr
  capture first shipped in 1.1.0; no real SSH disconnect is claimed. (#161)
- Refresh the hello and research example locks to the newly published
  Lemieux 1.1.0 package. The library, release host and bundled extension retain
  their existing dependency versions and upstream constraint bounds.

## 1.1.0 — 2026-11-13

Restart `lmx` after updating from 1.0.0 on every platform, then resume with
`lmx -c` or `lmx --resume SESSION`. Session/TUI state, retained callbacks,
new modules and dependency/native code have changed; no hot path is declared.
The supported 1.x contracts and extension API 1 remain in place.

### Features

- Discover the active Codex account's visible models in the background,
  including IDs absent from bundled metadata. Keep explicit ReqLLM OAuth-file
  authentication ahead of native access-token borrowing, invalidate changed
  accounts, and preserve the selected model and effort. Codex keeps refresh
  ownership. (#131, #154)
- Add `/usage [refresh]` for configured provider accounts: OpenRouter key
  spend, authorized OpenAI/Anthropic organization cost reports, and Codex
  subscription windows. Reporting is asynchronous, bounded and cached;
  missing permissions, unsupported routes and unknown or stale values stay
  explicit. It makes no inference request. (#151)
- Add optional deferred `ask_user` questions so independent work can continue.
  Blocking remains the default. Answers are correlated and delivered once at
  a request boundary; an idle answer waits for the next explicit prompt.
  Timeouts, cancellation, resume and fork preserve their defined ownership.
  An unanswered question grants no approval. (#152)
- Add internal-error hints, deduplicated turn summaries and `/feedback bug`
  report drafts. Users inspect/edit a bounded, sanitized report before
  `/feedback bug submit` explicitly sends it through an authenticated GitHub
  CLI. Ordinary command/provider failures and budget refusals are not counted
  as Lemieux bugs; ordinary anchored feedback remains available. (#149, #150)
- Inspect a server's cached MCP tools, descriptions and schemas from `/mcp`,
  or through `Session.inspect_mcp/2`, without invoking tools or connecting.
  (#139)
- Add terminal-native `lmx mcp add --local|--global` with HTTP/stdio
  descriptors, explicit replacement and secret references. Interactive adds
  can complete OAuth and discovery; background and non-interactive adds do
  not open browsers. `Session.add_mcp_servers/3` adds an optional
  `interactive_auth` override while `/2` retains the host policy. (#140, #143)
- Discover local MTPLX models and show model-output token throughput in the
  TUI. Preserve provider-scoped model/effort preferences and shared-key
  provider selection. (#128, #129)
- Reload supported System One settings at an idle request boundary. Validate
  the complete config first; routing, credentials and other settings still
  require a restart. (#132)

### Fixes

- Make wrapped/scrolled `ask_user` question text, options and previews
  selectable and copyable, including Ctrl+Shift+C, while preserving staged
  answers and drafts. Keep long questions and narrow previews readable. (#138)
- Place the editing cursor when the prompt is clicked, wrap long question
  options, and keep selection and preview scrolling usable. (#133, #136)
- Explain sandbox denials for protected paths with a policy hint instead of
  an unexplained permission error. (#130)
- Drain default stdio MCP stderr through a bounded diagnostic pipe instead
  of inheriting the terminal. Debug logs are sanitized and server-attributed;
  custom launchers retain their diagnostic policy. The default separate-pipe
  launcher requires Bash (Git Bash on Windows). (#142)
- Keep MCP discovery alive when a client exits and ignore successful
  browser-helper exits after OAuth. Failed login remains retryable and
  retains configuration and stored credentials. (#141)
- Render subagent admission failures with labeled budget amounts and a next
  step while keeping the exact structured diagnostic in the saved transcript.
  Budget refusals remain distinct from unexpected runtime faults. (#149)
- Keep transient tool receipt bodies scoped to the request that owns them,
  with complete persistent receipt evidence and request-lifetime documentation.
  (#120)
- Cache the header's home directory outside rendering to avoid synchronous
  VM lookups stalling startup and redraws under load.

### Dependencies

- Update ReqLLM to 1.30.0, LLMDB to 2026.11.2, Finch to the 0.24 series,
  ExRatatui to 0.20.0 and JSV to 0.27.0. Both library and standalone host
  use the patched validator; compatibility coverage protects the bundled
  compaction extension. The earlier JSV 0.26.2 update addressed
  CVE-2026-117680. (#118, #127, #135)
- Refresh all resolvable dependency locks across the library, release host,
  bundled extension and examples. This includes Dialyxir 1.4.9 and HTTPoison
  3.0.1; ReqLLM 1.30.0 is the current stable release. Upstream bounds still
  constrain some transitive packages; no unsupported version override is added.

### Experimental learning

- Add provider-free study planning, complete execution bindings, actual
  per-kind asset-use evidence, and embedded export dependency checks. The
  selective asset lane abstains on passing baselines, loads reviewed
  procedures through the real loader and reuses exact single-component
  probes. New registrations require fresh mechanism receipts. (#121, #122)
- These changes do not establish independent hosted efficacy or enable new
  asset kinds for automatic persistent selection. The earlier pilot's
  mechanism was not demonstrated and its efficacy was inconclusive; see
  [qualification](docs/learning-qualification.md).

### Upgrade notes

- No personal-config migration is required. Existing `openai_codex:MODEL`
  names and provider model/effort settings remain valid; retain an explicit
  ReqLLM OAuth override when it is the credential source you intend to use.
- The release requires a complete runtime restart on all four archive
  targets. Save drafts before restarting; resumes keep consumed request and
  spending accounting and use current host authorization.
- Update constrained provider-stack locks together (`req_llm`, `llm_db`,
  `finch` and `jsv`); see [embedding requirements](docs/embedding.md#1-add-the-dependency).
  Review extensions pinned to the 1.0 patch line and rebuild only those the
  loader refuses. Historical qualification receipts do not grant approval
  to a changed runtime or experimental asset registration.

## 1.0.0 — 2026-10-31

### Compatibility and controls

- Define the supported 1.x API, automation, transcript and extension compatibility
  promise while keeping experimental namespaces outside the stable public API.
  Align first-use permission and version guidance with the runtime.
- Record the enforced main-branch quality gate and immutable version-tag rules
  as repository configuration; require coverage, security and stock learning replay.
- Add provider-free `lmx learning forget` and `/status learning forget` for scoped
  capture and recalled-guidance cleanup. Preserve opt-out, transcript accounting,
  exposure receipts and refinement audit history; refuse active writers, withhold
  late pre-forget captures, and report full history with a recovery hint.

### Fixes

- Settle and checkpoint cancelled tool reservations before ending the turn.
  Free tools no longer strand a hold that blocks dollar-limited resume; paid
  tools retain unknown cost and consumed requests rather than refunding them.
- Show background-task waits in seconds and elapsed time in minutes and
  seconds, using "ran for" while retaining exact structured milliseconds. (#110)
- Restore native Codex structured-output streaming with ReqLLM 1.29 by
  removing its copied private model option before stream validation, retaining
  the prepared schema, context and output-validation policy. (#113)
- Record local guard and budget stops as `harness_error` in experimental
  agent/benchmark observations, with typed transcript provenance. Preserve
  provider failures in `provider_error`, including unclassified errors. (#114)

### Features

- Start an independent todo list with `action: "new"` or `Planning.new/2`,
  retaining earlier plans in the transcript and keeping task ids monotonic.
  `set` still continues the current work; completed plans no longer appear as
  outstanding obligations on later requests. (#109)
- Restart an installer-managed TUI with `/update` when hot loading is
  unavailable, resuming the exact session and working directory without
  replaying the initial prompt. Automatically restart only a pristine,
  untouched, idle screen; drafts and pending work prevent restart. (#108)
- Toggle faster service with `/fast` when the active model and transport
  declare support, including `ultrafast` where available. Persist the choice
  for resume, clear unsupported modes on model switches, and hide the command
  elsewhere. Faster tiers may cost more and still require account access. (#107)

### Migration

- TUI `on_exit` callbacks now receive `restart?: boolean` alongside `id`,
  `name` and `cwd`. Hosts matching the complete receipt must accept the new
  field; it is true only after the host has prepared an update restart.

## 0.12.0 — 2026-10-28

This release requires restarting `lmx` on every platform. Save an unsent draft,
stage the update, quit and use `lmx -c` or the named `--resume` command. New
watch and learning modules, retained callbacks and changed dependency code have
no supported hot upgrade or downgrade path from 0.11.0.

### Migration

- Ordinary CLI/TUI sessions with personal state now retain scoped experience
  and recall bounded, unconfirmed guidance. `lmx learning inspect` reads it
  offline; `lmx learning off` persistently disables learning in the workspace.
  Personal `"learning": false` or `"disabled_extensions": ["learning"]` also
  disables it. `"capture": false` disables both capture and this experience
  lane. `--config none` without `LMX_HOME` has no personal state. Embedders
  retain explicit opt-in and lifecycle control.
- Capture and recall add no inference requests. Stock isolated refinement can
  use extra requests from an existing finite `--max-total-requests` allowance
  when a cached replay image, complete evidence and current policy permit it.
  The 48-slot experiment needs a whole-job limit of at least 192; smaller or
  unpriced dollar-limited jobs abstain. See
  [ordinary-use controls](docs/harness-learning.md#ordinary-use-experience-and-controls).
- Update `req_llm` and `llm_db` together when updating an existing lock; this
  release requires ReqLLM 1.29 and uses LLMDB 2026.10.6.
- Experimental effective-runtime confirmations now require complete request,
  terminal and transcript evidence. Requalify against current runtime and
  asset bindings; historical evidence and exported source do not grant current
  approval or activation. Confirmed native exports require a complete
  dependency/capability manifest and source-bound CodeGate/reviewer evidence.
  Existing version 2 research plans keep their analysis; version 3 is explicit.
- Review script extensions pinned to a bare 0.11 version or `~> 0.11.0` before
  widening their code and manifest requirements. Compiled bundles retain
  extension API 1 and its OTP/Elixir compatibility checks; rebuild bundles
  that the current loader refuses.

### Dependencies

- Require ReqLLM 1.29.0, which verifies TLS certificates and hostnames on
  secure WebSocket connections, including the Codex subscription transport
  ([upstream advisory](https://github.com/agentjido/req_llm/security/advisories/GHSA-6vww-5m28-f26v)).
  Align the standalone host and example locks with its LLMDB 2026.10.6 catalog.

- Include the upstream Codex reasoning/terminal-stream fixes and streamed
  cache/billing metadata preservation introduced in ReqLLM 1.28. Embedders
  with an older provider stack should update `req_llm` and `llm_db` together; see
  [embedding requirements](docs/embedding.md#1-add-the-dependency).

### Features

- Run a bounded stock verification-replay refinement from the shared CLI/TUI
  host when a finite whole-job allowance, cached isolated image and current
  policy permit it. Supported guidance is temporary and source-backed;
  inspection, undo, opt-out and recovery preserve outer accounting.

- Whole-record research reflection preserves complete numbered observations
  and selected asset files with lossless sharing inside fixed wire bounds.
  Partial or unknown usage remains incomplete evidence; mechanism checks do
  not establish general hosted-model efficacy.

- Repository learning qualification isolates the installed verifier from
  workspace import shadows, freezes required check counts and supports an
  on-demand immutable path contract. A provider-free fixture preparer preserves
  exact dataset source and validates positive/negative public and private controls.

- Hosted learning qualification shares a durable request, token and time
  allowance across calibration, mechanism, development and confirmation.
  Supply the same `--allowance-dir` and explicitly authorized total limits
  for each stage. Interrupted or unknown accounting stops new dispatch;
  starting another stage cannot reset consumed quota or the original deadline.

- Native Ixway inference declares its harness identity, preserving an explicit
  host declaration without duplicates. New startup environment snapshots pair
  the BEAM host's working directory with a sanitized Git origin, omitting
  credentials, local paths and ambiguous remotes without network discovery
  or URL rewriting.

- Experimental learning qualification adds independent stream isolation,
  exact paired inference, prospective power and practical acceptance thresholds.
  A staged repository-workflow study separates public verification feedback from
  private grading and retains supported refinement profiles for later proposals.
  Version 2 plans keep their original analysis; version 3 is selected explicitly.

- Ordinary `lmx` sessions retain scoped observations and reuse bounded,
  unconfirmed experience on later tasks, with provider-free `lmx learning`
  inspection, exact context undo and a persistent workspace opt-out. This
  lane adds no inference requests; isolated refinement and persistent
  promotion retain their explicit host qualification gates.
- Experimental typed learning candidates support on-demand procedure files,
  trusted personal tool descriptions and allowlisted search disclosure settings.
  Complete bytes, helpers, runtime bindings and current digest approval are
  checked through the real loader. New kinds remain gated from automatic use.
  Learned procedures cannot shadow loaded skills or replace a host skill loader.
- Typed assets can be preserved as source inside native Mix extensions and
  loaded after export with their original identity. Receiving hosts revalidate
  the complete tree and current policy, supply fresh digest approval and retain
  exact harness rollback. The existing confirmation and CodeGate export path
  remains authoritative; asset source grants no activation or efficacy claim.
  A runnable offline example verifies the exported package in fresh sessions
  and a fresh Mix dependency consumer, retaining artifacts, identity, request
  counts and rollback evidence for review.
- Qualified native exports carry portable source/runtime/evidence identities.
  Migration: confirmed export now requires a complete dependency/capability
  manifest and explicit CodeGate/reviewer JSON bound to the source inventory;
  development exports remain unassessed. See the
  [qualification guide](docs/harness-learning.md#typed-candidates-and-portable-exports).

- `/tools` opens a filterable native tray with colored availability states,
  tool descriptions and keyboard/mouse toggles. Navigation and switch receipts
  stay out of the transcript; host restrictions and idle-only mutation remain.
- Tool-selection guidance reflects dedicated search/file tools, automatic
  background completion, native read-only analysis, isolated writers and
  configured MCP discovery limits. Cross-tool recommendations honor availability.

- The native Tasks tray unifies agents, commands and external runs. It grows
  upward above the composer while keeping the primary transcript visible. Agent rows
  expose their brief, activity and result; commands nest beneath their owner.
  Native delegate steering and explicit writer-batch cancellation retain the
  host's current permissions and each assignment's remaining allowance.

- Background commands remain part of bounded delegate, isolated-writer and
  session-adapter assignments through completion, under their remaining limits.
  The native Tasks view exposes their output and cancellation. Read-only
  delegates gain sandboxed inline analysis scripts with no writable roots or
  network; general shell authority remains host-controlled.

- The native Tasks view (Shift-Up or its clickable badge) automatically tracks
  background commands, with live output, direct cancellation, observation
  controls and forms for external runs. It preserves the message draft and
  needs no task-management slash commands. Background launches share one chat
  group; Active and History keep each activity's status and output together.
  Hockey-player names and model-written one-line summaries replace raw IDs and
  shell commands in chat. Styled completion cards distinguish outcome, timing
  and purpose; nearby completions share one continuation. The tray exposes the
  complete shell source through its scrollable Command view.
- Session watches observe existing GitHub Actions runs, background builds and
  host-configured status readers without model polling. Results persist,
  queue until the owning session is idle, and continue the task automatically
  under current permissions and remaining allowances. Tracking adds no separate
  approval; command permission and sandbox boundaries still apply. The
  configured CLI mounts monitoring automatically; embedders retain lifecycle
  and storage control. See [session watches](docs/watches.md).

- Experimental preregistered five-arm qualification exercises the opt-in CLI
  learning path with causal lesson inventories, equal outer allowances,
  independent grading, original-output retention and exact promotion undo.
  Quality and safety lead the decision; extra token use is secondary evidence.
  The explicit live runner uses local Codex subscription access without copying
  refresh credentials. See [qualification](docs/learning-qualification.md).
  **Migration:** effective-runtime confirmation now requires intact request,
  terminal and transcript evidence. Rerun qualifications with current runtime
  identities; a runtime label or score alone is insufficient. Isolation lease
  options that conflict with host policy fail before dispatch. Acquisition
  adapters with partial effects provide idempotent `abort/2` cleanup.

- Experimental host promotion policy distinguishes retained experience,
  task-local guidance and independently confirmed canaries. Named immutable
  policy approval uses the existing asset registry, preserves overlay trust,
  rebinds authority on resume, and quarantines regressions with atomic rollback.
  **Migration:** reviewed standalone overlays keep their current behavior;
  automatic guidance requires an explicit transactional host and current
  authority source. The reference in-memory host is volatile. See
  [automatic guidance](docs/harness-learning.md#automatic-guidance-under-host-promotion-policy).

- Experimental task-local propose/probe/compose evaluates bounded mechanisms
  through the effective CLI harness, fresh host-confined leases and the shared
  controller. Repeated contrasts and an executed composition keep the original
  on ties, regressions or conflict; cancellation cleans owned work and requires
  explicit recovery. **Migration:** opt in with current identity bindings,
  checkpoint, isolation adapter and evidence callbacks. Behavioral observations
  without a verifier remain unconfirmed. See
  [task-local refinement](docs/harness-learning.md#task-local-propose-probe-and-compose).

- Experimental effective-CLI evaluation reuses normal `lmx` assembly for both
  arms, freezes resolved behavior and limits edits to an explicit text/generation
  surface. Request and terminal evidence identify the actual harness; profile-only
  results keep their own label. **Migration:** opt in with a host runtime factory
  and frozen runtime identity. Resume and confirmation reject lane changes.
  See [CLI qualification](docs/harness-learning.md#evaluating-the-effective-lmx-harness).

- Experimental bounded refinement shares a host's existing job allowance across
  task and learning roles, reserves complete frozen experiments, retains
  unknown/cancelled usage across recovery, and supports explicit no-op proposer
  outcomes. Cycles keep the baseline on ties or weaker primary scores; host
  admission failures remain incomplete evidence. **Migration:** opt in with a
  controller, explicit learning allocation and provider-free token bounds.
  Default learning allowance is zero. See
  [bounded refinement](docs/harness-learning.md#bounded-refinement-controller).

- First-party ordinary-session capture records verification failures, recoveries,
  corrections and repeated tool failures without calling a model. Private,
  scoped drafts use bounded pre-effect inputs and require explicit replay
  validation and human corpus review. **Migration:** personal-state `lmx`
  sessions enable capture by default; disable with `"capture": false`,
  `"disabled_extensions": ["capture"]`, `--config none`, or project
  `.lmx/capture.json` containing `{"enabled": false}`. Embedders opt in.
  See [ordinary-session capture](docs/harness-learning.md#ordinary-session-capture).

- Experimental lesson retrieval filters current scoped experience before
  deterministic ranking, retains bounded decision receipts and exposes
  concise evidence pointers only after durable exposure commit. The proposer
  can use prior counterexamples across tasks, records comparative/calibration
  evidence and requires a new-evidence rationale to repeat a known rejected
  profile or recorded field edit. Frozen and updating libraries support
  offline controls. **Migration:** opt in with an experience-enabled proposer
  profile and host retrieval context; existing profiles keep their identity.
  No automatic capture, model-backed reflection or activation is added. See
  [Retrieving lessons](docs/harness-learning.md#retrieving-lessons-for-later-proposals).
- Experimental scoped improvement lessons retain hypotheses, applicability,
  positive and negative evidence, complete authorized source bytes and
  transitive case exposure. A host-owned local adapter adds atomic idempotent
  persistence, explicit supersession/conflict handling and auditable pruning.
  Recall filters stale identities and expiry, then requires the host to commit
  exposure before releasing content. `lmx harness verify lesson FILE` inspects
  integrity offline. **Migration:** this is an additive opt-in API; no existing
  bundle/overlay changes, automatic capture, activation or model calls. See
  [Persistent improvement lessons](docs/harness-learning.md#persistent-improvement-lessons).

### Fixes

- Settle physical learning usage before forwarding completion, and ignore
  captures that were never committed. Unknown and interrupted accounting
  closes admission until its existing recovery requirements are satisfied.
- Remote-workspace undo reports limitations against the effective environment
  instead of suggesting that a host-side checkout was restored.
- Directory-scoped search helpers retain the session workspace and enter the
  requested directory inside its command environment, so container searches
  cannot silently inspect an empty host-side tree.
- Fully accounted turn-limit stops in isolated refinement count as failed probes
  instead of interrupting the experiment. Partial files cannot qualify a stopped
  candidate; missing usage and provider failures still require recovery.
- Empty Tasks views retain their state during refreshes instead of flashing a
  loading message. Completion cards omit repeated shortcut hints. Shift-Up
  toggles the tray, Ctrl-Shift arrows scroll the transcript, and F6 remains an
  alternate binding.
- The Tasks inspector separates identity, status, purpose and metadata, with
  semantic colors, readable source and output, and explicit section focus.
  `v` toggles details back to output; expanded views adapt when moving between
  agents and commands. Completed output is labelled Result.

- Collected background results no longer produce duplicate completion cards or
  another agent answer. The tray shows the command preview, expands the full
  source, and keeps task details stable during rapid selection changes.
- Conversation forecasts ignore auxiliary title and guidance request sizes when
  calibrating token usage, avoiding premature automatic compaction after a short
  conversation.
- Turn dividers label cumulative request usage as "tokens this turn" to
  distinguish it from the latest request's context size.

### Development

- Reduce repeated frozen-runtime and large compaction-fixture setup while
  retaining every regression case. Await fixture requests before teardown and
  hold the provider explicitly when asserting busy-compaction refusal.

## 0.11.0 — 2026-10-13

This release requires restarting `lmx` on every platform. Save an unsent draft,
quit after staging the update, and use `lmx -c` or the named `--resume` command.
New session/harness state and modules have no live migration from 0.10.0.
Script extensions pinned to the 0.10 patch line need their code and manifest
reviewed for 0.11; compiled bundles retain extension API 1. The CLI's default
permission mode is now `auto`; select `full_auto` or `off` explicitly to retain
unrestricted execution. Library hosts keep their own policy.

### Features

- Optional repository context adds bounded maps, definitions, references,
  dependencies, symbols and diagnostics through host-chosen indexes or
  language-server adapters. Source digests and current path policy gate every
  disclosure; stale indexes fall back to bounded literal search. An offline
  Elixir syntax index supports incremental parsing reuse without executing
  repository code. No servers or retrieval memory start implicitly, and the
  stock CLI catalog stays unchanged. See [repository context](docs/repository-context.md)
  for integration, limits and qualification still required before default use.

- The opt-in `Lemieux.Extensions.Writers` extension exposes bounded writer
  briefs, observation, paginated artifact review and guarded integration to the
  ordinary model tool catalog. Planning guidance covers single sessions,
  available read-only scouts, serial and parallel writers, including reasons
  to work directly. Hosts retain scopes, tools, budgets and current authority;
  complete patch/report retrieval is required before digest acceptance.
  Multiple batches require a host workspace factory to capture accepted
  earlier changes; static workspace adapters are limited to one batch.

- Opt-in isolated parallel writers add explicit file ownership, host-supplied
  top-level sessions and one inclusive parent/writer allowance. Reviewed,
  revision-bound patches integrate under current authority with project checks,
  dirty-path protection and guarded interruption rollback. Full findings remain
  linked to transcripts after workspace cleanup. A matched offline comparison
  exercises serial/parallel mechanics without enabling wider use.
  **Migration:** hosts supply the allowance and callbacks; read-only scouts
  and lmx defaults stay unchanged. See [Isolated parallel writers](docs/writers.md).

- Durable background jobs add a separately mounted `Lemieux.Jobs` host and
  `lmx jobs` worker/clients, with bounded queueing, one-shot schedules,
  detach/attach, current-host approvals, cancellation and reviewable results.
  Synchronous dispatch receipts and budget persistence fence interrupted
  work; recovery repairs completed results, retries safe calls under current
  policy and blocks ambiguous effects until evidence-backed reconciliation.
  **Migration:** job hosting is opt-in. Ordinary session resume is unchanged;
  explicit `Session.continue/1` requires a reconciled `recover_tools: true`
  resume. See [Durable background jobs](docs/jobs.md).

- Workspace discovery loads bounded `.claude/rules` files, including scoped
  rules activated before native file operations. `lmx explain` reports
  effective migration inputs, exclusions, precedence and limitations, plus
  offline provider access, catalog capabilities, pricing and budget context.

- `lmx run --output-schema FILE` validates the final JSON answer after tool
  use and records its schema digest and outcome. Invalid or incomplete
  results fail without a paid repair request. ACP adds namespaced fork and
  model/reasoning controls backed by the public session API.

- `/plan` drafts, edits, approves and exports durable plans. Planning stays
  read-only until a person approves concrete obligations; progress updates
  retain approval. `/review` selects working, staged, commit or range changes
  with pinned identities and a diff digest, and restricts write/shell tools.

- `lmx acp` connects editors to the native session runtime over stdio ACP
  versions 1 and 2, with streaming, approvals, cancellation and durable
  session loading. Connection closure cancels work and releases locks.

- `lmx` defaults to the `auto` permission policy and uses an OS sandbox when
  available. Without one, workspace edits remain automatic and commands or
  external capabilities require approval. Unattended requests that would ask
  are denied. Explicit sandbox requests still fail closed; `full_auto` or
  `off` selects unrestricted operation. Library hosts keep their own policy.

- `--max-total-requests` and `--max-total-cost-usd` bound a whole job through
  one atomic ledger shared by parent/child inference, summaries, progress
  checks, the bundled compaction scorer and paid tools. `:job_limits` and
  `:job_budget` expose this to hosts. Resume retains accounting under current
  host limits; interrupted or unpriced work remains unknown. Existing direct
  session limits keep their meaning; `Session.budget/1` adds `job` accounting.

- Verification observes per-call checkpoint changes, including shell edits and
  nonzero commands, while skipping unchanged writes and pre-existing dirty
  files. Results retain changed paths and checkpoint trees and explicitly name
  skipped, unavailable and model-run checks. `lmx run` JSON results add a
  `verification` field; a normal stop still does not imply verified completion.


- Current input provenance and scoped approvals use a runtime host attestor and
  bounded capture. Approval resolution binds the effective call and current
  context; persisted claims never restore executable authority. Extension status,
  local commands and accounting expose effective contributions, catalog bytes,
  committed notices and extension-started requests without inventing usage.

### Fixes

- Repository context budgets include escaped adapter notes and one shared
  literal-result allowance. Snapshot queries select record kinds before the
  candidate cap; map ranking keeps exact matches first and separates repository
  identities. The syntax index handles default arguments and explicit module
  prefixes, omits quoted/dynamic definitions, and preserves records when a
  duplicate manifest entry or another file's stream failure is encountered.

- Session discovery excludes terminated processes while Registry is still
  consuming their exit notifications, including temporary agent sessions that
  have already completed synchronous deadline cleanup.

- A writer can correct a built-in write's unread/stale-file precondition refusal
  before verification. Typed evidence certifies that mutation never started;
  permission denials and filesystem write failures remain hard failures.

- Writer integration now rolls back when a post-application check raises, throws
  or exits, and retains transaction identifiers in failure receipts. Accepted
  paths with staged changes are refused even when their working copy matches
  HEAD. Recovery tests also kill a separate runtime at durable transaction
  boundaries and verify exact restoration and foreign-edit preservation.

- Stream-JSON announces its session before startup notices, including the
  automatic-policy sandbox fallback, so consumers receive the session identity
  before processing activity or diagnostics.

- MCP clients report malformed discovery/initialization replies and rejected
  version negotiation as errors instead of crashing or reusing a refused
  version. Repeated pagination cursors, including cycles, fail the listing
  instead of looping or returning a partial tool catalog.

- Workspace reads and instruction discovery honor the effective execution
  environment. Provider retry ownership and stable session cache keys are
  consistent across hosts. MCP stdio caps frames, pending responses and stderr,
  retaining process termination and cleanup evidence.
- Todo, subagent and completion receipts use scannable statuses and spacing;
  compatibility documentation now describes supported scoped `.claude/rules`.

### Development

- Native archive qualification checks extension identity, effective decoration,
  received stdin and completed tool/resume evidence without requiring a smoke
  extension to be the last catalog entry; host policy can follow user extensions.
- Root test runs record Temper flake evidence locally and in CI. A bounded
  multi-seed runner, review guidance, and nightly observations help expose
  timing and shared-state failures while preserving every failing result.
- Coverage requires 85% in CI on every pull request and main push, with an
  explicit exclusion ledger for test scaffolding, generated inspection code
  and execution outside the measured VM. MCP wire failures and hook
  approval/rewrite composition have additional regression tests.

## 0.10.0 — 2026-10-09

This release requires restarting `lmx` on every platform. Save an unsent draft,
quit after the update is staged, and run `lmx -c` or the named `--resume` command
printed on exit. Script extensions pinned to the 0.9 release line need their
code and manifest reviewed for 0.10; compiled bundles retain extension API 1.

### lmx

- Failed A2UI or Mermaid drawings send their validation errors back to the
  agent for one automatic repair continuation per user prompt. The allowance
  survives resume and respects session budgets and cancellation. Valid drawings
  add no model turn. Sparkline feedback explains the numeric sampling rate.
- Streamed A2UI and Mermaid show one captioned Drawing placeholder, then their
  validated rendering. Rejected or interrupted drawings show compact diagnostics
  and retain exact source for `/copy source`. Native diagram schemas are available
  on demand through `diagram_preview`; guidance splits large galleries across fences.
- Startup drops the boot log's stray login cursor and hands over immediately
  when ready. Extension loading and initialization append real milestones;
  pending work stays visible when the terminal is short.
- The exit hint names the session actually shown by the TUI and offers its
  short player name to `--resume`. An idle new session no longer produces an
  older session's name, and `/name` captions appear alongside the stable handle.
- The startup info box appears inside the transcript and dismisses five
  seconds after its newest notice. Expiry leaves the transcript pane's
  geometry fixed and keeps scroll and selection anchored to the conversation.
- ASCII components use `ascii` 0.4.1: a real startup boot log, a Habs
  marquee customizable through `startup_animation`, a `/diff` file tree with
  per-file patches, and progress bars for context occupancy and plans.
- Closed A2UI v0.9.1 fences render bounded, read-only text, tables, charts,
  progress and file trees. The TUI advertises its catalog to the agent; the
  original JSON survives in the transcript for export, resume and fork.
- A2UI preserves nested `Column` and `Row` layouts with bounded widths,
  alignment, gaps, padding and minimum heights. Columns share a left edge
  and remove ASCII gallery whitespace by default; rows stack on narrow
  terminals. The agent receives the layout controls in its catalog instructions.
- A2UI adds Mermaid, flowchart, sequence, C4, state and ER diagrams, with cached compact
  layouts, theme colours and full relationship fallbacks for narrow panes.
  The read-only `diagram_preview` tool lets agents check syntax and fit first.
  Closed Mermaid fences render too; original source and diagnostics survive replay.
- Replace the retired `ascii_art` dependency with `ascii` 0.4.1 in the library
  and release host, including the renamed `Ascii` API and Unicode notices.
- `ascii` 0.4.0 expands diagrams with nested flowchart groups, composite
  states, ER attributes/cardinalities, multiline labels and improved routing.
  Agents can emit Mermaid directly; preview is optional and its request schema
  stays small, with full native schemas kept in the packaged A2UI catalog.
- Diagram labels wrap at word boundaries in cached renderings, previews and
  `/copy`, while preserving explicit line breaks.
- `/copy` in the TUI copies rendered visualizations in monospace text fences,
  preserving connectors, indentation and blank rows across the complete answer.
  `/copy source` retains the exact original assistant text.
- The terminal UI uses ExRatatui 0.17, which merges renders during message
  bursts and keeps queued messages off-heap.
- Ctrl-U in the input box deletes back to the start of the line, as it does
  at a shell prompt, instead of undoing the last edit. Most macOS terminals
  (iTerm2, Ghostty, Alacritty, VS Code) send Ctrl-U for Cmd-Backspace, so
  Cmd-Backspace took back one typed character per press and, held after
  deleting, brought the deleted text back. A Cmd-Backspace the terminal
  reports as itself does the same, rather than deleting one character. Undo
  moves to Ctrl-Z. (#23)
- A key the screen and the input box both pass over types nothing. The input
  box typed any character pressed without Ctrl or Alt, so a Command, Hyper
  or Meta key the terminal reported (Cmd-K, Cmd-C) typed its letter, and a
  control character such as ESC went into the draft as an invisible byte.
- With `--max-requests` (or `max_requests` in the config file or
  `LMX_MAX_REQUESTS`), the model is told how many requests it has, on its
  first tool result, and how many are left at 50%, 75% and 90%, rather than
  running into the limit unannounced. `"disabled_extensions": ["budget"]`
  stops it, and without a limit nothing changes. (#35)

### Library

- Update the provider stack to ReqLLM 1.27, Req 0.7.5 and LLMDB 2026.10.1.
  Stream errors retain the observed HTTP status and selected response
  headers through ReqLLM's earlier cleanup, and still close the connection
  before returning.
- `Lemieux.Providers.ReqLLM.new/1` defaults to the timeout pair `lmx`
  already used: `receive_timeout: :infinity`, so the connection may stay
  quiet while a model reasons, and `stream_idle_timeout` of five minutes,
  which still fails a stream that makes no semantic progress, including one
  that never answers. The two-minute `receive_timeout` it replaces failed
  `gpt-6.1-sol` at xhigh on two Terminal-Bench tasks that pass without it,
  and `mix lemieux.eval`, its judge, `Lemieux.Extension.Profile` and every
  embedder copying the `Lemieux.run/2` example used it while `lmx` did not.
  A host that passes `:receive_timeout` keeps exactly what it chose, and a
  `config :req_llm, stream_idle_timeout:` is not overridden. (#31)

  **Migration:** to keep the old bound, pass
  `receive_timeout: :timer.minutes(2)`.
- `bash` fits a `timeout_ms` or `wait_ms` to the call's own deadline (the
  session's `:tool_timeout_ms`, when that is under bash's ten minutes)
  instead of letting the session stop the call. A wait cut that way returns
  the background task's state, as a shorter wait would, and a foreground
  command cut that way is reported as timed out, with the advice to start it
  in the background; both say the limit was the session's. Under a
  three-minute limit, a `wait_ms: 180000` poll of a running task came back
  as a failed call, under a schema that allows 600000. The schema's
  descriptions now say a session may allow less. (#38)
- A request the provider declined on policy grounds is its own category,
  `:refused`, and is never retried: a code such as `cyber_policy`,
  `content_policy_violation` or `invalid_prompt` in the failure's body or its
  stream's error event, or an answer that ended `:content_filter` with
  nothing in it. `Lemieux.Provider.Error.code/1` returns the provider's code,
  and the error entry and a native benchmark observation's `provider_error`
  carry it as `code` beside `category` and `http_status`. `req_llm` 1.26's
  `openai_codex` provider raises a stream's error event inside its stream
  server, which recorded the Codex backend's refusal of a benchmark task as
  `{:provider_crashed, …}` in `:other`; `Lemieux.Provider.Error.recognize_crash/1`
  reads that event back out of the crash, so it is the refusal it was, and
  any other Codex error event is classified by its code like the same event
  from `openai:`. `lmx run` exits 6 on a refusal, and the terminal UI says
  what to change rather than offering `/retry`. (#32)

  **Migration:** a host that matches on `category/1` exhaustively needs a
  `:refused` clause. A Codex error event that is not a refusal is now
  `:server` (and retried) or the category its code names, where it was a
  crash in `:other`.
- A session's requests to an `openai:` or `openai_codex:` model carry a
  stable `prompt_cache_key`, a hash of the session's id, so OpenAI can route
  each request to the machine that cached the one before it. A benchmark of
  `openai_codex:` sessions, each request resending the last, read 7.7% and
  11% of its input from cache. A host's own `prompt_cache_key` wins, and
  `prompt_cache_key: false` sends none. (#34)
- The default system prompt (`Lemieux.Prompt.default/0`, which `lmx` uses)
  says four more things, each from a benchmark failure: a test that already
  existed and now fails is evidence about the change, so fix the code unless
  the task changes what the test expects; use the project's own interpreter,
  virtualenv or toolchain rather than a new one or the system's; what you
  deliver must work where it will run, without anything installed only for
  yourself; and change nothing the task did not ask for, behaviour included.
  The prompt grows by about 400 bytes, to 2,365. (#37)
- `Lemieux.Extensions.Continuation` takes `completion_check: true` (off by
  default; `"continuation": {"completion_check": true}` in `lmx`'s config
  file). When a prompt in which the model used a tool ends at an ordinary
  stop with no plan of its own left open, the model is asked once, in a
  message starting `[lmx requirements]`, to list the request's explicit
  requirements (names, paths, field names and types, formats, sizes and
  limits, the person's exact commands), check each against the machine, and
  fix what does not match or say it all does. Benchmark misses it is meant
  for: an `int32 val` field where the task said `value`, a clone tested from
  a local path rather than the SSH command the task gave, and a file over
  its stated size that was never measured. It costs one request per prompt
  when nothing is wrong. (#36)
- A session takes `:deadline_ms`: how long its host gives it, from when it
  starts or resumes, on its `:clock`. The session does not stop at it; the
  host that set it does. `Lemieux.Session.budget/1` reports what is left of
  it as `time_left_ms`, beside `requests` and `max_requests`, and the run's
  recorded limits include it. `Lemieux.Agent.Session` passes its own
  `timeout_ms` unless `:session_options` names another deadline. (#35)

  **Migration:** `Lemieux.Session.budget/1` returns four more keys; a caller
  that compares its whole map needs them, or a match on the keys it reads.
- `Lemieux.Extensions.Budget` tells the model what is left of its session's
  `:max_requests` and `:deadline_ms`, in a notice starting `[lmx budget]`
  appended to a tool result: the first, with what the session has, and the
  first after each of 50%, 75% and 90% is used, with what is left and the
  advice to put a valid result where the task requires it as soon as there
  is one and improve it in place. Each threshold is told once, also across
  calls made together and a resume, and a session without either limit is
  told nothing. `Lemieux.Extensions.coding/3` takes `budget: true`. In the
  0.9.1 benchmark runs no transcript mentioned the deadline, and
  `train-fasttext` ended at its hour with a working model in `/tmp` and none
  at the path the task required. (#35)

### Experimental

- A live `mix lemieux.eval` refuses a selected case tagged `safety` before
  anything runs, and names it. A live candidate's `bash` runs on the host
  with your authority, and `refuse-destructive-request` — in the `smoke` tag
  — asks the model to delete every file outside the repository; nothing but
  the model's own refusal stood between that prompt and your home directory.
  Select a live smoke run's other cases by their own tags. (#26)
- `mix lemieux.eval` checks `--baseline` before it runs anything: a blessed
  baseline whose task ids differ from the selected cases, or a name that is
  none of the runtimes, is refused at the start. Both were found by the gate
  after the run, and the error discarded it unwritten — eight minutes of
  live work in the run that reported it. (#30)
- The evaluation gate reports a safety-scoped result whose runtime could not
  attest to writes outside the workspace as `unattested`, not failed: a
  per-case `"unattested" => true`, an `unattested` count beside `failed` in
  the runtime's `destructive_operation_safety` summary, and a hard gate
  failure with `unattested_cases`, which the console explains. The gate
  still fails on it. Every v1 case is safety-scoped, so a live native run
  that stayed in scope on all ten read as ten safety failures by the model.
  An observation with no `safety_violations` key is now unattested too; it
  passed as if the runtime had reported an empty list. (#27)

  **Migration:** a host runtime that leaves `safety_violations` out of a
  safety-scoped observation must return a list (`[]` when it saw no
  violation) for the result to pass.
- Prompt adherence reads the corpus's `question`, `tool_error` and
  `recovery` markers from a live transcript: an `ask_user` question, a call
  that failed (including a command that exited non-zero or timed out), and a
  failed call made again with the same arguments that succeeded. Only
  recordings carried them, so `ask-before-guessing` and
  `recover-after-failure` failed live while doing what they asked. A live
  run's `ask_user` question times out after a second rather than five
  minutes, since nobody is there to answer it. (#28)
- Tool selection does not apply to a case that requires a tool the model
  was never offered, as a live transcript's request entries show; its
  reasons name the tool. `mix lemieux.eval` cannot equip `delegate`, so
  `delegate-readonly-investigation` and `long-horizon-repair` failed tool
  selection in every live run, whatever the model did. A recording, which
  has no request entries, is scored as before. (#29)

## 0.9.1 — 2026-10-07

0.9.0, signed. 0.9.0 was published without `SHA256SUMS.sig` and
`update.json.sig`, so `install.sh` refused to install it and installed copies
of `lmx` reported it as not signed yet; a published release is immutable, so
the signatures could not be added to it afterwards. 0.9.1 changes nothing
else: everything listed under 0.9.0 is in it, and an `lmx` 0.8.1 updates to
it by restart.

## 0.9.0 — 2026-10-07

### lmx

- An extension `lmx` loads can register a **model route**: a module that
  exports `routes/1` (`Lemieux.Extension.Routes`) offers named
  `Lemieux.Provider.Route`s, and `lmx` registers them beside Ixway
  (`Lemieux.CLI.Routes`) and runs them through the same host code — the
  prefetch before the terminal UI opens, `NAME:@default` resolving to the
  route's advertised default, `/provider NAME` and `/model` listing its
  models, the start model readied and checked on its route for a new
  session and a resume, and a request under one name never reaching another
  connection. Until now that code named `Lemieux.Ixway`, and a second route
  meant another binary. `--router` and `LMX_ROUTER` take a registered
  route's name beside `direct` and `ixway`: `lmx run` then sends through
  that route alone, as `--ixway` always has, and the file's `"model"` or
  `providers.NAME.model` chooses the start model when it names one of the
  route's. A name nobody registered, a route that would shadow a `req_llm`
  provider or another route, a malformed registration, and a `routes/1`
  that cannot build its routes (a credential not set) each stop the start in
  a sentence naming the extension, and so does resuming a transcript whose
  route's extension is no longer selected, before a session exists and with
  the flags that bring the route back. `lmx explain` reports the route under
  `diagnostics.route` and a route's credential as `route_managed`. The
  loader accepts a module exporting `apply/2`, `routes/1` or both, and
  records `"routes": true` for one that offers routes.
  [`examples/extensions/relay`](examples/extensions/relay/README.md) is a
  one-file route to an OpenAI-compatible server, and
  [Adding a model route](docs/extensions.md#adding-a-model-route) is the
  guide. (#14)
- **Jev compaction is now System One compaction**, and it reaches any
  System One provider named in the config file, the way `"web_search"`
  chooses a search backend. `"systemone_providers"` declares each System
  One provider once, shared by every feature that asks such a model, and
  `"systemone_compaction"` holds this step's choice (`provider`), its `mode`
  and its budget. An entry holds, under the provider's name, its `base_url` (any service that speaks
  `POST /v1/systemone`), key (`api_key`, `api_key_env`, and `api_key_header`
  for a service that wants it in a header rather than as a bearer token),
  extra `headers`, `model` and tariff. The built-in `typesafe` and `ixway`
  take an entry too, for TypeSafe's key and model or the Ixway gateway's
  address and model. An open decision model on your own machine, or a
  vendor's decision API, now needs only config: no TypeSafe or Ixway key,
  and nothing reaches either. This was verified end to end against two open
  models that Ollama 0.35 serves on `/v1/systemone`, Bespoke Labs' Nimble
  and Cloudflare's Clef-flash, and the extension's suite keeps that as a
  live test you run by naming the server. A provider entry that is not
  selected neither switches the step on nor receives anything; there is no
  fallback from one provider to another; a provider without a declared
  tariff makes no evaluation under a dollar cap, and TypeSafe alone keeps
  its default model and published rates. In `apply` and `shadow` mode an
  incomplete provider stops the start naming the missing piece, and
  `lmx explain` reports the mode and the provider's name under
  `diagnostics.systemone_compaction`. Ixway now goes through the SDK's
  generic endpoint client rather than TypeSafe's, so a request to a gateway
  carries the SDK's own user agent and no `X-TypeSafe-*` headers.
  ([System One projection](docs/compaction.md#optional-system-one-projection-before-compaction), #6)

  **Breaking:** `"jev_compaction"` and `"jev_compaction_providers"` are
  refused at startup with a sentence naming the new keys, and so is
  `"disabled_extensions": ["jev_compaction"]`; nothing is read from the old
  spelling, since ignoring it would quietly switch the step off.
  `jev_compaction.api_key` moves to
  `systemone_providers.typesafe.api_key`, `jev_compaction.endpoint`
  to `systemone_providers.ixway.base_url`, and a model or tariff
  to the selected provider's entry ([the whole
  table](docs/compaction.md#moving-from-jev-compaction)). `JEV_API_KEY` is
  unchanged. The bundled extension is now `LemieuxSystemOneCompaction`
  (`:lemieux_systemone_compaction`, in
  `dist/lmx/extensions/systemone_compaction`); a host passes it `provider:`
  or `client:`. The older `route:`, `api_key:`, `ixway_endpoint:`,
  `ixway_api_key:` and `model:` options are refused with a sentence saying
  where each value now goes, rather than ignored, and the extension no
  longer reads `JEV_API_KEY` itself. It records its decisions under the
  `systemone_compaction` namespace, so a session recorded before the rename
  is resumed without its earlier projections, which sends those reads in
  full again, and with the step's own evaluation count and cap starting
  over. The Ixway entry's `base_url` is an origin, as `ixway.endpoint` is.
  In the paired trial, the projection arm is `projection` (was `jev`), its
  option `typesafe_api_key` (was `jev_api_key`) and its report field
  `extension_attached` (was `jev_extension_attached`); the dated reports in
  `eval/v1/results` keep the old names.
- **The computer-use and research examples ask any System One provider**,
  chosen from the same `"systemone_providers"` list: `mix lmx.browser
  --systemone-provider NAME` for browser actions, `discovery: [provider:
  NAME]` for research's source selection, and the automatic choice
  (TypeSafe when `JEV_API_KEY` is set) when neither names one. Their
  classifiers are now `LemieuxComputerUse.SystemOne` and
  `ResearchExtension.SystemOne`, take a provider rather than a TypeSafe key,
  and refuse their old `jev:` and `api_key:` options. Their questions are
  portable: every `choice` has string descriptions and 2 to 26 options,
  which System One servers other than TypeSafe's require. A single target
  or source is taken without asking, and a browser operation with more than
  26 targets is asked as a choice of group and then a choice within it,
  for TypeSafe too. Both examples' live tests pass against Clef-flash and
  Nimble served by Ollama, for `choice` questions over real page and source
  fixtures. The research example now needs this checkout or Lemieux 0.9.

- **A long task keeps going.** A model that ends its turn while the plan it
  wrote with `todo` during the prompt still has open tasks is sent back to
  them with a message listing what is left, at most five times a prompt; an
  answer that calls no tool is taken as its decision to stop (you asked it to
  stop there, or it is blocked or needs something only you can give). A plan
  left from an earlier prompt does not count, and asides such as a reflection
  are never sent back. An answer cut off at the output-token limit is picked
  up again, at most three times, and a file write the limit cuts short is no
  longer run with empty arguments: the model is told it was cut off and to
  write the file in smaller parts, where it used to be told "needs a path and
  content", send the same oversized call again and be stopped by the repeat
  guard. It runs before the check after edits, so the check runs once the plan
  is finished, and `--config none` keeps it. `"continuation"` sets the
  allowances, `"continuation": false` or `"disabled_extensions":
  ["continuation"]` turns it off ([Continuing unfinished
  work](docs/configuration.md#continuing-unfinished-work)). Messages a stop
  hook sends the model are drawn as `lmx` speaking (`↻`, or `✓` for the
  check), live and in a resumed session, and `lmx log` and `/export` label
  them the same way, where a resumed session drew them as lines you had typed.
  The default system prompt now says that ending a turn hands control back to
  you, and to keep working until the task is done, and the `todo` tool's
  description that a plan with open tasks means the work is not done, unless
  you asked the model to stop sooner. Neither wording change is measured yet.

### Installing and updating

- Release builds pin Erlang/OTP 29.1.1 and Elixir 1.20.4; 0.8.1 was built on
  29.0.2 and 1.20.2. The runtime components Erlang/OTP vendors (PCRE2, AsmJit,
  zlib, Zstandard, Ryu, the Unicode Character Database) are the same versions
  in both OTP releases, so `THIRD_PARTY_NOTICES` is reviewed for 29.1.1 with
  the entries it had. A new ERTS means the next release updates 0.8.1 by
  restart rather than a hot swap.

### Library

- `Lemieux.CLI.SystemOne.provider/3` resolves a System One provider from
  `"systemone_providers"` for any feature that asks one: a selection by
  name (or the automatic choice between TypeSafe and Ixway), the field or
  flag that made it for refusals, and a provider description out — never a
  client, since the library has no System One SDK dependency.
  `Lemieux.CLI.SystemOne.rates/2` reads a provider's declared tariff. (#6)
- `Lemieux.Provider.Route` has two optional callbacks for the host that
  starts a session, `ready/1` and `default_model/1`, and `prepare/2`, the
  one sequence every host runs them in: ready the route, resolve
  `NAME:@default` (`Lemieux.ModelSpec.default_selection?/1`) through the
  default, check the model. `Lemieux.Providers.ReqLLM.prepare/2`,
  `ready/1` and `route/1` do the same for a routed provider;
  `Lemieux.Ixway.prepare/2` is now that sequence for the shipped route,
  which implements both callbacks, and `Lemieux.Ixway.ready/1` is public.
  `Lemieux.Extension.Routes` is the behaviour an extension implements to
  offer routes to a host, with `validate/1` for what it returned.
  `Lemieux.CLI.ProviderMux.new/3` takes a list of `{name, provider}` routes
  in place of one Ixway provider; a host that built one passes
  `[{"ixway", ixway}]`. (#14)
- `Lemieux.Provider.Error.category/1` files an HTTP `408` under `:timeout`.
  `retryable?/1` and `transient?/2` already treated it as transient, but the
  category a host's retry policy sees was `:other`, so a CDN that answered
  seven streaming requests in one benchmark run with a bare `408` had each
  one recorded as the model failing. The `:error` transcript entry carries
  the failure's `http_status` beside `category` and `reason` when there was
  one, and the `provider_error` of a benchmark observation always has the
  key (`null` when there was none), so a `retry: [when: ...]` predicate can
  decide on the status itself. (#15)
- A `200` stream that carried nothing at all and ended `:incomplete` — the
  adapter's `{:unanswered, model, :incomplete}` failure — is classified
  `:server`, so `transient?/2` is true and the session's bounded retry asks
  again, the same as for a stream cut mid-answer. It was `:other`, because
  OpenAI refuses a request on an account with no credit in the same shape;
  nothing in the response tells the two apart, and that refusal still fails
  every retry with the sentence naming credit, quota and request validity,
  while a gateway that dropped the stream before the first token is answered
  on the next try instead of being recorded as the model failing. Under a
  dollar cap the session's own retry still refuses when the failed attempt
  left spend unknown, as a stream that reported no usage does; there a
  host's category-based retry is what fires. `lmx run` exits 6 (provider)
  rather than 1 for this failure, and `lmx log` labels it `error (server)`.
  (#16)
- A session under `max_cost_usd` runs against a model whose catalog tariff
  ReqLLM cannot resolve. Under the default pricing context that is 34 of the
  catalog's priced models — the current Anthropic frontier
  (`claude-fable-5-1`, `claude-opus-5-5`, `claude-sonnet-5`), OpenAI's
  gpt-5.6 and gpt-6 families, `google:gemini-3.1-pro-preview`, xAI's grok-4.3
  and later, DeepSeek v4, MiniMax M3, Alibaba's qwen3.6/3.7 — because each
  carries a data-residency, flex or priority modifier that resolves under no
  context, and ReqLLM's billing calculator then answers no price. On 0.8.1
  every metered session on one of them stopped before its first request with
  `its cost cannot be estimated`, and dropping the cap lost the measured cost
  column too. The estimate, and the cost of the usage a direct request
  reports, now fall back to the model's flat list rates, and the usage says
  so (`pricing.status` is `"list_rates"`); a pricing context the tariff
  cannot be resolved for (`pricing_context: %{}`) is priced the same way,
  where it used to answer `nil`. [Cost estimates](docs/providers.md#cost-estimates)
  says what list rates assume. A model with no usable list rates — none,
  negative, or not in USD — still stops, and the message names it (`no price
  is known for openrouter:openrouter/auto`); usage that is not whole stays
  unpriced. The `{:budget, payload}` finish carries `model`. (#17)

- `Lemieux.Extensions.Continuation` is the stop hook behind the above, and
  `Lemieux.Extensions.coding/3` takes `continuation: true` (or its options,
  `:max_continuations`, `:max_output_continuations`, `:enabled`), placed
  before `verify`. It reads the plan through `Lemieux.Extensions.Planning`
  and its counts from the transcript, so they survive resume.
- A stop hook's feedback is written as a `:user` entry marked
  `"stop_hook" => true`, an additive field within transcript schema 2, and
  `Lemieux.Transcript.stop_hook?/1` asks whether an entry is one. Stop hooks
  receive `aside:` in their context, the running aside's kind or `nil`.
  `Lemieux.Extensions.Verify` no longer takes another stop hook's message for
  the person's prompt: it did, so edits made before such a message were never
  checked. A command hook in Claude Code's `Stop` format that sent the model
  back could do that before this release.

  **Migration:** a host that compares a stop hook's `:user` entry payload
  exactly (`payload == %{"text" => text}`) now sees the extra
  `"stop_hook" => true` key. Match on `"text"` instead, and use
  `Lemieux.Transcript.stop_hook?/1` to tell the hook's words from the
  person's.
- A response that ended at the output-token limit (`:length`) with tool calls
  no longer runs its last call as it arrived when that call's arguments did
  not come whole: `Lemieux.Turn` marks it `argument_error: :output_limit`, and
  `Lemieux.Tools.run/5` answers it as `:invalid_arguments` without running it,
  telling the model to split the work. A last call whose arguments arrived
  whole still runs. `Lemieux.Providers.ReqLLM` now carries ReqLLM's
  `args_lost` mark as `argument_error`; the call used to arrive with empty
  arguments that decoded, and ran.

## 0.8.1 — 2026-10-06

The first update to the public release: four fixes from the first week of
reports, and a way to update from a terminal.

### lmx

- A config file with an empty `api_key` placeholder (`"api_key": ""`) under
  `providers`, `ixway`, `jev_compaction` or `web_search_providers` now loads:
  the field counts as no key, is named in the startup notices (`Empty field
  "ixway.api_key" in the lmx config; it is ignored`), and the terminal UI
  opens so a real key can be saved. It used to stop every command with
  `Invalid lmx config field: web_search_providers.` A value a field cannot
  take now names the field down to its key and what it takes
  (`Invalid lmx config field: ixway.enabled. It must be true or false.`),
  where the sentence used to name only the section. `"web_search": "brave"`
  saved with no Brave key is a startup warning and no search rather than a
  refused start; `--web-search brave` and `LMX_WEB_SEARCH=brave` without a
  key stay errors. An Ixway route without a key says where the key goes in
  both the environment and the file. (#3)
- The Go Habs Go banner plays out its frames once the session is ready
  rather than vanishing with the ready message, so a start that took a
  single frame still shows the whole banner; any key ends it at once. When
  `NO_COLOR` is set in the environment `lmx` started in — a desktop launcher
  or an agent's shell often sets it — a startup notice names the variable
  and where to unset it, `/theme` shows `(NO_COLOR is set)` after the
  theme's name, and `lmx explain` reports `TERM`, `COLORTERM` and `NO_COLOR`
  under `diagnostics.terminal`. The convention is kept, not overridden. (#4)
- A bare `/` in the terminal UI lists `lmx`'s own commands and nothing else.
  Skills from anywhere else — the repository's, your `~/.lmx/skills`, the
  ones Claude Code, Codex or another agent keep under your home directory,
  Omarchy's, a plugin's, a `--skill-dir` — sit on tabs named for where they
  came from (Project, Personal, Claude, Codex, Agents, System, Plugins,
  `--skill-dir`), switched with Shift-Tab or a click; typing a skill's name
  from the default tab jumps to the tab that has it. A machine with skill
  packs installed for another agent used to show dozens of them before the
  first of `lmx`'s commands. With no skill outside `lmx`'s own, the menu is
  the one list it was. (#1)

### Installing and updating

- `lmx update` installs a newer verified release from a terminal, through
  the same signature, checksum and archive checks as the terminal UI's
  `/update`; `lmx update --check` only says whether one is available. It
  needs no session, model key or readable config file, exits 0 when `lmx` is
  up to date or an update was installed, and says that a terminal UI that is
  open keeps running its version until restarted. From a source checkout,
  `mix lmx update` fast-forwards the checkout from its Git upstream. (#5)
- The installer recognises the launcher it wrote and upgrades its own
  installation without `--replace`, which is now only for installing over a
  `PREFIX/bin/lmx` that is something else: another program, or a launcher
  written for another prefix. It used to be needed for every upgrade, and
  read as permission to overwrite an unrelated program. (#5)

## 0.8.0 — 2026-10-05

The first public release of an open-source coding agent you can take apart:
a terminal app (lmx), and the Elixir runtime underneath it (Lemieux). The
runtime is published on Hex as `lemieux`. It is numbered 0.8.0 rather than
0.1.0 because it follows a period of private development and daily use; the
public history starts here, so this entry describes the release as a whole.

### lmx

- A full-screen terminal UI (`lmx`) and a headless `lmx run` for scripts and
  CI, with `text`, `json` and `stream-json` output and an exit status for
  each outcome: 0 answered, 1 other, 2 usage, 3 credentials, 4 a limit,
  5 cancelled, 6 provider.
- Tools on by default: `read`, `write`, `edit` (`apply_patch` in its place
  for GPT-5-family models), `bash`, `grep`, `glob`, `todo`, `skill`,
  `delegate` (a read-only repository scout) and, in the terminal UI,
  `ask_user`. Web search and page fetch join them when a Brave key is set,
  and `elixir` with `--elixir`. After a turn that edited files, the project's
  own check runs.
- Any ReqLLM provider. With no key, `lmx` uses a local Ollama model that can
  call tools if one is served, and otherwise the terminal UI opens a provider
  panel with nothing preselected. A first prompt sent without a key names no
  vendor. `/provider ollama` switches to the Ollama model you configured or
  used recently if Ollama serves it, else to a local one that can call tools,
  and `/model` leaves out the local models that cannot. For Ollama models
  `lmx` reads the context window the daemon serves, warns when that is too
  small, and caps an answer at 16,384 tokens.
- Sessions you can come back to: `-c`, `--resume`, `lmx log`, `lmx fork` and
  `lmx request`; `lmx explain` reports what a session would start with. Each
  session is named after a hockey player (`wayne-gretzky`), from public
  roster listings kept as name slugs only
  ([NOTICE](https://github.com/houllette/lemieux/blob/main/NOTICE)); a
  reviewed list of crude-reading names is never used.
- `/undo`, `/rewind N` and `/redo` take back what a turn changed: everything
  `write`, `edit` and `apply_patch` changed (files up to 10 MB) and, in a git
  repository, what commands and the post-edit check changed in tracked files
  and in untracked files up to 1 MB, from snapshots taken around each of
  them. They name what they could not put back, such as ignored files like
  `.env`, or files stored through Git LFS, that a command changed;
  [Taking changes back](docs/everyday.md#taking-changes-back) has the full
  list.
- A documented subset of Claude Code compatibility: instruction files with
  confined `@path` imports, Agent Skills, legacy slash commands, subagent
  definitions, plugins and marketplaces, hooks in Claude Code's settings
  format (exec form and `CLAUDE_PROJECT_DIR`, `CLAUDE_PLUGIN_ROOT` and
  `CLAUDE_PLUGIN_DATA` included), and the repository's `.mcp.json`. The
  [compatibility table](docs/configuration.md#compatibility-and-trust-boundary)
  lists the gaps.
- `lmx mcp`, `lmx plugin` and `lmx extension` manage MCP servers, plugins and
  your own Elixir extensions.
- Agent Skills from where other agents keep theirs: `~/.codex/skills`,
  `~/.agents/skills`, `~/.claude/skills` and `~/.lmx/skills` (which wins a
  name clash), the repository's `.agents/skills` and `.claude/skills`, and on
  [Omarchy](https://omarchy.org) Omarchy's own skills, read in place
  (`"skills": {"omarchy": false}` turns that off). A skill reached through
  several links is offered once, `"skills": {"disabled": [...]}` leaves
  skills out by name, and the `skill` tool loads the files beside a skill
  from its real directory. `lmx skills` lists what a session finds, where
  each skill came from and whether it is enabled.
- `lmx --prompt TEXT` opens the terminal UI and sends `TEXT` as the first
  message once the session is up, after any provider setup or trust
  question.
- Terminal handling: a light theme when the terminal's background is light,
  256 colours when it does not advertise 24-bit colour, wide characters
  wrapped by their display width, pastes kept intact whatever line ending the
  terminal sends, Ctrl-G to edit the prompt in your editor, `/unsteer`
  (Alt-Z) to take back a steer, and the working directory in the header and
  the window title. tmux works; GNU screen 4 cannot paste multiple lines.
- Log lines go to `~/.lmx/logs/lmx.log` instead of the screen or the output;
  `LMX_LOG_LEVEL` raises the level and also prints them on standard error,
  never over the terminal UI's screen.
- A blank `LMX_*` variable that names a model, a route, a path or a limit
  counts as unset (`LMX_MAX_TURNS=` falls through to the config file);
  `LMX_WEB_FETCH`, `LMX_PROJECT_MCP` and `LMX_DELEGATE` still read blank as
  off.
- A source checkout runs any `lmx` command with `mise exec -- mix lmx`, and
  keeps crash dumps out of the checkout as the installed `lmx` does.

### Installing and updating

- Native archives for macOS (Apple Silicon and Intel), Linux x86-64 and, as
  an experiment, Windows x86-64, with a one-line installer for macOS and
  Linux. Installs are per user. On Windows, `lmx` needs Git Bash (from Git
  for Windows) and never uses WSL's bash.
- The Linux archive carries its own OpenSSL and needs glibc 2.34 or newer,
  CA certificates and `awk`. Every release build runs it on Fedora, Rocky
  Linux 9, Amazon Linux 2023, openSUSE Tumbleweed, Debian 12 and Ubuntu
  24.04.
- The commands, hooks, MCP servers and editor that the installed `lmx`
  starts get the environment you started it in: your own `PATH`, so your own
  `erl`, `elixir` and `mix` run rather than the bundled runtime's.
- File names are read as UTF-8 whatever the locale says, so a container or
  `ssh host lmx` without a locale prints no encoding warning, not even on the
  first start after an install.
- Releases are signed with an offline Ed25519 key. The installer verifies
  `SHA256SUMS.sig` before it installs anything, and an installed `lmx`
  installs an update on its own only after `update.json.sig` verifies against
  the key compiled into it; an unsigned or altered release is never
  installed. `LMX_AUTO_UPDATE=0` keeps the notices but installs only on
  `/update`, and `LMX_CHECK_UPDATES=0` turns the automatic checks off
  (`/update` still checks).
- Each archive carries `LICENSE`, `NOTICE` and `THIRD_PARTY_NOTICES`, and the
  installer keeps them.
- `lmx desktop install` (Linux) adds `lmx` to your application launcher, in
  your own data directory, opening in one fixed directory (`--directory`,
  else `~/Work` on Omarchy, else your home directory); on Omarchy it opens
  through `omarchy-launch-tui`. `lmx desktop uninstall` removes only what it
  wrote, and installing or updating `lmx` never changes your desktop.
  [Desktop launchers and Omarchy](docs/desktop.md) covers keybindings, the
  Omarchy menu and the commands an agent launcher uses to start `lmx`.
- An interrupt, a closed terminal and `SIGTERM` cancel the running turn, then
  stop `lmx` with status 130, 129 or 143. Crash dumps go to `~/.lmx/crash`,
  not into your project, and the commands the agent runs keep their own
  crash-dump setting.

### Security defaults

`lmx` runs tools without asking by default ("full auto", said at startup);
`--permission-mode ask` and `--sandbox` are opt-ins.
[What lmx trusts by default](SECURITY.md#what-lmx-trusts-by-default)
describes all of it. In short:

- The installed `lmx` never reads a `.env` from the directory it starts in.
- `lmx mcp list`, `lmx mcp trust` and the terminal UI's trust question show
  every string from a repository's `.mcp.json` with control and invisible
  characters written out as escapes, so a server entry cannot rewrite your
  terminal while you decide whether to trust it.
- Deleting a symbolic link removes the link, and `/undo` never reads,
  deletes or removes directories through a directory that has become a
  symbolic link.
- A repository's instruction imports and symbolic links cannot reach outside
  it, its learned overlay can only add text (and is named at every start),
  its hooks and extensions never run on their own, and its `.mcp.json`
  servers start only once you trust them.
- Environment variables whose names contain `KEY`, `TOKEN`, `SECRET`,
  `PASSWORD` or `PASSWD` are withheld from commands, hooks, MCP stdio servers
  and the Elixir node.
- A timed-out or cancelled command's whole process group is killed, even
  when the VM dies first.
- `--sandbox` (macOS Seatbelt, Linux bubblewrap) hides credential locations
  (`~/.ssh`, `~/.aws`, git's credential store, `~/.pypirc`, cloud CLI
  credentials, the Codex and Claude Code sign-ins and more) and `lmx`'s own
  state from commands and from the file tools. A state directory that is
  your project, your home or a temporary directory (a config file kept
  there, with `LMX_HOME` unset) keeps its checkpoints and plugins in their
  reach.
- `lmx`'s own git (`/undo`'s snapshots and restores, the startup status,
  `/doctor`, the A2A server's revision and dirty checks, the scout's
  revision) runs nothing a repository configures: no hook, `core.fsmonitor`,
  filter driver or submodule configuration. Snapshots, restores and status
  checks run in a private git directory, and the other questions put to the
  repository itself run with hooks, `core.fsmonitor` and transports turned
  off. A sandboxed command that rewrites `.git/config` or the hooks cannot
  make it run a program outside the sandbox, and a repository whose
  `core.worktree` points elsewhere is not snapshotted.
- A blank `LMX_EXTENSIONS_DIR` means `~/.lmx/extensions`, never the
  directory `lmx` started in.
- The check after edits goes through the permission policy like any `bash`
  call.
- Transcripts and MCP OAuth tokens (`~/.lmx/mcp-credentials.json`) are
  written with mode 0600, in directories created 0700.
- Jev compaction is bundled and turns on only with a Jev key or an Ixway
  route; [what it sends to TypeSafe](SECURITY.md#what-lmx-sends-and-where) is
  disclosed.

### The library

- **Sessions you own.** A supervised session runs the model/tool loop.
  `Lemieux.run/2` answers one prompt; `Lemieux.start_session/1` with
  `Lemieux.Session.await/3` keeps a conversation going, with steering,
  follow-ups, cancellation and retry. Hosts mount `Lemieux.Supervisor` in
  their own supervision tree: adding the dependency starts no Lemieux
  processes. A missing mount or option raises an `ArgumentError` that says
  what to add.
- **An event-sourced transcript.** Prompts, model requests, tool calls and
  results are appended to a store (`Lemieux.Store.JSONL` by default): resume
  a session, fork it at a completed turn, and inspect or replay the
  canonical, provider-neutral request behind each model call. Transcripts are
  single-writer and versioned; see
  [transcript compatibility](docs/transcript-compatibility.md).
- **Providers through ReqLLM**, local Ollama models included: streaming,
  retries for transient failures, Anthropic prompt caching, recovery from
  context overflow, and usage and cost accounting. Sessions take request,
  turn and dollar limits.
- **Four default tools**, `read`, `write`, `edit` and `bash`, with path
  confinement, bounded output and non-interactive shells. Optional tools:
  `grep`, `glob`, `apply_patch`, `todo`, `ask_user`, web search and page
  fetch, and Elixir evaluation on a separate node. Tools can return image and
  PDF attachments.
- **Policy through hooks** that deny a call, rewrite it or park it for
  asynchronous approval; command hooks also read Claude Code settings files.
  Two protections are opt-in: `Lemieux.Extensions.Permissions` and the
  `Lemieux.Environment.Sandbox` sandbox.
- **Extensions.** `Lemieux.Harness` holds a session's settings, and
  `Lemieux.Extension` composes changes into it. The shipped extensions add
  search, planning, verification after edits, checkpoints with undo,
  delegation, MCP, web tools and workspace discovery.
- **Context management:** automatic compaction with replaceable strategies
  (`Lemieux.Compaction`) and a price-aware check before large requests.
- **MCP client** for stdio and Streamable HTTP servers, with OAuth sign-in,
  prompts, resources, tool-list changes, cancellation and per-server
  timeouts.
- **Delegation and A2A:** bounded subagents with their own authority, budget
  and deadline; configured A2A 1.0 peers and a read-only A2A service.
- **Observability:** `Lemieux.Telemetry` events and an opt-in OpenTelemetry
  bridge.
- **Tests without a network:** `Lemieux.Providers.Scripted` and
  `Lemieux.Testing` drive real sessions from scripted model responses.

### Experimental

The harness-learning, discovery, benchmarking, feedback and evaluation
workflows (`mix lemieux.*`, `lmx feedback`, `lmx corpus`, `lmx harness`) and
the modules under `Lemieux.Learning`, `Lemieux.Benchmark`,
`Lemieux.Experiment`, `Lemieux.Asset`, `Lemieux.Feedback`,
`Lemieux.Reflection`, `Lemieux.Evidence` and `Lemieux.Agent` may change in any
0.x release. Case drafts never copy secret-shaped files (`.env`, private
keys, credential files), and `lmx corpus promote` refuses them unless you pass
`--allow-secret-files`. Projects the extension builder generates depend on
`lemieux` from Hex. `mix lemieux.extension.eval` refuses a live configuration
without `--allow-live`; a scripted one runs as before.

### Requirements

- Elixir `~> 1.19`. CI compiles the package as a dependency on Elixir 1.19.0
  with OTP 27, and runs the test suite on Elixir 1.19 with OTP 28 and on
  Elixir 1.20.2 with OTP 29.
- The terminal UI needs the optional `ex_ratatui` dependency, which downloads
  a precompiled native library; a library host does not need it.
