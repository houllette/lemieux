# Agent-selected memory

New standard interactive sessions remember **this conversation** by
default. The model can use `agent_memory` to save an exact user decision
or a file observation in the transcript. A long task can recover a
matching decision after compaction. Open `/agent-memory` for inspection
choices, `/agent-memory list session` for saved keys and `/agent-memory why`
for the latest automatic recall. It shows
the reason, source and added bytes, or explains why nothing was added.

No project index, encoder, database or extra background process is needed.
Tool definitions, evidence and extra tool turns use the ordinary model
budget. Use `lmx --agent-memory off` for a single session.

## Remember work across sessions

1. In the workspace, run `lmx agent-memory enable` or type
   `/agent-memory enable` in an ordinary interactive session.
   Enabling lets **new interactive sessions** send matching history and
   existing project keys to the configured model. If you have also
   [configured a local encoder](#configure-local-project-search), it can
   receive those decisions and deliberate search queries. Capture starts
   with future inputs. It leaves earlier transcripts alone.
2. Start a **new** session in the same workspace. Send one line such as
   `Project decision: Use quartz for press exports.` You can also use
   `Project constraint:` or `Remember for this project:`. Look for a saved
   source ID after the turn finishes. Avoid credentials and sensitive text.
3. In another new session ask “Which format for press exports?” Check
   `/agent-memory why` for the actual citation. If the wording is too
   different, try `/agent-memory search project press exports`.
4. Use `lmx agent-memory status` to check enrollment and capacity. Run
   `lmx agent-memory disable` to withdraw access from enrolled sessions,
   including open readers and writers. Local management commands can still
   inspect and forget saved records. Re-enabling makes remaining records
   available to new sessions. It does not restore a revoked session's grant.

```sh
lmx agent-memory list
lmx agent-memory show @ID
lmx agent-memory alias @ID ENTRY_ID "publication format"
lmx agent-memory search "publication format"
lmx agent-memory unalias @ID ENTRY_ID
lmx agent-memory set @ID "Use amber for press exports." --if-entry ENTRY_ID
lmx agent-memory forget @ID NEW_ENTRY_ID
```

Substitute the actual `@ID` and current entry ID from `list` or `show`.
The stable ID names the captured record. A correction changes the entry ID
and retires the old evidence and its alias. A stale entry ID cannot replace
or remove a newer decision. A fresh message creates a separate source.
Use `set --if-entry` with up to 512 UTF-8 bytes to correct the existing
one. Only named keys support `--ttl`. You can forget a test result. To
establish a new outcome, run the check again.

The terminal checks authored text against the dispatched request and saves
only explicit decisions of up to 512 bytes after a successful ordinary
turn. It skips common secret patterns, transformed input, and planning and
review phases. These filters cannot recognize every secret. It can also
retain a successful test total and the Git base revision when a supported
test command has both a successful typed exit and a recognized result
line. Search by runner name with `lmx agent-memory search "mix test"`,
`pytest` or `"cargo test"`. For example, `mix test` can supply
`3 tests, 0 failures`. The record includes the runner, time and Git base
revision. The project copy omits command arguments and the rest of the
log. This is historical evidence from a working tree. Recheck the current
checkout before claiming it passes. The transcript has its own retention
policy.

## Choose a different lifetime

| Selection | What the loop can save | Where it can be used |
| --- | --- | --- |
| Standard TUI | Session decisions and read observations. | This transcript, including after resume. A fork has its own memory. |
| Enrolled workspace | Session records plus explicit project decisions and supported check totals saved by the terminal. The model has read-only access to project keys and history. | New standard interactive sessions with the same workspace and personal state directory. |
| `--agent-memory session` | Session records only, even in an enrolled workspace. | This transcript. |
| `--agent-memory project` | Session records plus durable keys that the agent may write, subject to permissions. | Explicit project runs and enrolled readers in this workspace. Use `--memory-auto` to match keys in explicit project mode. |
| `--agent-memory off` | No memory tool or automatic recall. | The usual transcript, resume and curated instruction files still work. |

An explicit mode or the personal `agent_memory` setting overrides enrollment.
Choose `"off"`, `"session"` or `"project"` in [configuration](configuration.md).
To enable enrollment, leave `agent_memory` and `system` unset and keep
`agent_memory` and `project_memory` out of `disabled_extensions`. You can
always use `lmx agent-memory disable` with the same state directory.
`--memory-access read-only` prevents edits and capture. Disabling enrollment
leaves independently granted project keys available under explicit project
mode. Use `off` to omit memory entirely.

Headless `lmx run` and `lmx explain` default to `off`. Custom system prompts,
the extension builder and replacement catalogs do not acquire the
interactive default. Earlier sessions keep their previous access on
resume. An older session cannot acquire enrollment just by reopening it.
The separate `/memory` command still manages [startup instructions](#existing-memory-files-and-embedding-hosts).

For example, “Use cart 17 for today's run” belongs to the session. “All press
exports for this repository use quartz” can justify a project record.
The tool tells the model to skip transient chatter, guesses and credentials.
The host checks each quote against the latest dispatched request. A record
can cite the current user message or one of its eight most recent successful
reads. Earlier conversation turns can be cited when the user restates a decision.
A successful file read can supply a **session observation**. It describes
what was read at the time. A later agent should check the file before acting
on an assumption that it still has those contents.

The TUI distinguishes your submitted text from attached shell output, skill
expansions and MCP templates. Headless runs treat piped text as context.
Those passages, injected follow-ups, steers, asides and memory results cannot
supply a new user decision. A host composing its own prompt can pass
`:authored_ranges` to `Lemieux.Session.prompt/3` or `await/3`. Each pair is
`[offset, length]` in UTF-8 bytes. Pass `[]` for entirely external context.
The host remains responsible for the origin of the text it submits.
Literal input defaults to no authored spans. The separate `lmx run --agent`
path uses the definition's declared tools. It ignores the personal memory
default. You can explicitly supply a required set of read-only inputs to a
definition without adding a tool. See [Named agents](#named-agents).

Embedding hosts can also approve committed sources without a tool call.
The [session continuity decision](session-continuity.md) explains authority,
recovery and withdrawal across compaction. For attributed evidence in a
fresh session, an embedding host can opt into
[episode capture and retrieval](session-continuity.md#using-episodes).
This leaves the CLI modes above unchanged. The [host migration guide](memory-adoption.md)
shows how to preserve existing grants, decisions and withdrawal history.

## Getting a memory back

- **After compaction**, interactive recall checks whether one saved
  decision matches the task. “Continue” can restore the only active
  decision. Ambiguity leads to abstention. Records carry their
  original session, entry and revision. Read observations are available by
  explicit lookup. `/clear` ends automatic continuity for the cleared
  sources. Saved session records can still be explicitly recalled or forgotten.
- **In an enrolled session**, one planner checks missing session
  decisions, then project keys, then approved history. Only one batch can
  enter the request. A visible original needs no second copy. Summaries
  that depend on managed sources cannot silently add a second quote.
  Corrections and withdrawals also affect the earlier answers that relied
  on those sources. Earlier dispatches cannot be recalled from a provider.
  In explicit project mode the model can list, search and recall keys.
- **For a known job**, give the invocation `--recall-key KEY`. Repeat the
  flag when the workflow needs several decisions. The complete requested
  set must resolve in the project grant and fit the input budget. Explicit
  project keys take priority over automatic session continuity. A scheduler
  can start a new `lmx run` this way for each event.

For unattended work that requires a decision, set it directly and require
the key. The model can inspect existing records but cannot edit memory on
this run.

```sh
lmx agent-memory set export.format "Use quartz for press exports."
lmx run --agent-memory project --memory-access read-only \
  --require-recall-key export.format --output-format json "Prepare the press export."
```

`--recall-key` is best effort. A miss leaves the task free to proceed.
`--require-recall-key` stops before the affected model request if the batch
is incomplete, late, unauthorized, over budget or altered by a later hook.
Repeat either flag up to eight times with distinct keys. Choose one behavior
per run. Required evidence is checked again for retries and subsequent tool
waves, including after a tool error. Already dispatched work is retained.
Keys identify requested evidence. They do not restrict access to other
records. A host needing per-key access control can use `Lemieux.Memory`.

The TUI retains the flags in its session picker and `/new`. Terminal program
restore omits best-effort keys for privacy and disables automatic relaunch
when keys are required. Supply keys again when starting a new invocation.

The default added-input budget is 2,048 bytes for automatic session recall
and 16,384 for explicit keys. `--memory-max-bytes` accepts 1 through 65,536.
`--memory-timeout-ms` sets the selection and lookup deadline from 1 through
10,000 ms. The default is 150 ms, 500 ms for enrolled automatic recall,
2,000 ms for configured interactive project searches and 10,000 ms with
`--memory-embedder`. The byte count includes citations and JSON escaping.
Capture and word lookup need no extra inference service. A tool call and
subsequent turn consume the run's ordinary request budget.

The `json` and `stream-json` final result includes `memory` when enabled.
`requested` names the pinned keys. `recalled`, `recorded` and `forgotten`
report successful operations. `outcome` describes the latest preparation,
and `receipts` reports each request ID, result and verified delivery.
`added_bytes` totals dispatched evidence over the run. The summary omits
excerpts. Ordinary tool events and the assistant's answer may contain them.
Delivery means the final request had the cited content. The model can
still misinterpret or ignore it.

## Search by topic

Use exact keys when you know them. When you remember the subject, try
`/agent-memory search session release format`, or search the project
from a terminal. Both operator interfaces use local word matching and
return up to eight cited excerpts. They work without an embedding model.

```sh
lmx agent-memory search "press exports" --json
lmx agent-memory review
```

The model's `agent_memory` tool accepts `action=search`, `lifetime` and
`query`. It returns up to three records. A host can also call
`Lemieux.Memory.search(grant, "press exports", limit: 3)`. Search checks
list and per-key read permission before ranking, then re-reads selected
revisions. A correction during ranking withholds the stale result.
Search results are historical evidence and cannot support a new record.

The local matcher recognizes paths, qualified function names, arities and
common spelling changes such as `LedgerWriter` and `ledger_writer`. A
reviewed alias can help find the current quote under a previous name.
Aliases never supply evidence. Automatic matching skips many requests for
measurements, exceptions, live status or a different scope. It can still
miss a paraphrase or retrieve a related fact that fails to answer the
question. Use the original source to check.

Enrolled projects check words automatically. When the same topic matches
a project key and captured history, the terminal withholds both. A tie
within either store also blocks automatic selection. Check
`/agent-memory why`, compare the sources with `/agent-memory search project QUERY`
and correct or forget the outdated record. Naming the exact key still
selects that key. A project decision already visible in this conversation
can block a competing key without being quoted again.

For a run with explicit
`--agent-memory project`, enable passive key retrieval with
`--memory-auto`. It looks for one unambiguous decision using the current
user's words. Exact recall flags and missing session decisions take
priority. It skips transformed prompts, tool results and wholly external
inputs. A single matching word is insufficient unless the whole query is
a key. Close scores, unavailable sources and late results withhold
evidence. Use `--require-recall-key` when proceeding without the record
would be wrong.

```sh
lmx --agent-memory project --memory-auto
```

### Configure local project search

To find project decisions by paraphrase, install and start a trusted
Ollama server on this machine. Install the embedding model separately
and check that `ollama list` includes it. Review the server's logging,
retention and forwarding settings first. A service on loopback can still
keep or forward everything it receives.

Add this field to your personal `~/.lmx/config.json`, keeping your other
settings. This example uses Nomic v1.5 and enables automatic query
encoding in enrolled workspaces. Add `"mode": "search"` inside
`memory_search` to encode only deliberate lookups and index entries.

```json
{
  "memory_search": {
    "provider": "ollama",
    "model": "nomic-embed-text:v1.5"
  }
}
```

Enroll each workspace where you want this behavior. Leave `agent_memory`
unset. Setting it to `"project"` changes the lifetime and can grant the
model write access to durable keys. The search setting grants no write
access and cannot enroll a workspace.

```sh
lmx agent-memory enable
lmx agent-memory status
lmx agent-memory search "What color should we use for printing?"
lmx agent-memory search "quartz" --no-memory-search
```

Open a new standard interactive session in that workspace. Try
`/agent-memory search project printing color` and check
`/agent-memory status project`. [Check the index](#check-and-repair-the-index)
if the two searches give the same results. Status reads local model metadata
for an enrolled, configured workspace. It never runs inference.

- With a provider and model, `mode` defaults to `"auto"`. Both
  `"auto"` and `"search"` add vector matches to deliberate project
  searches. Only `"auto"` can send [eligible interactive questions](#automatic-project-recall)
  to the local encoder without a search command. A semantic suggestion
  stays local.
- With no setting or `"memory_search": {"mode": "off"}`, search uses
  words. Pass `--no-memory-search` to skip indexing and encoder calls
  for one invocation. `--memory-embedder MODEL` overrides the setting for
  [one run](#one-run-with-an-encoder). The two flags conflict.
- Personal search settings apply to enrolled interactive sessions and
  the operator's project search command. A session created before
  enrollment keeps its original access. Explicit lifetimes, headless runs,
  named agents, replacement tool catalogs, disabled memory extensions,
  custom system prompts and `--config none` do not acquire this default.
  A read-only session still has read access. Project keys remain read-only
  to the model under enrollment.

**What reaches the encoder.** The CLI checks model metadata at
`http://127.0.0.1:11434/api/tags` and uses the local `/v1/embeddings`
endpoint through ReqLLM. There is no configurable URL, automatic model
download, chat credential lookup or hosted fallback. Configured indexing
can send **all current readable project decisions**, including those saved
before you chose the encoder. This can happen as soon as a session starts,
even if you never search. Each document contains a durable key and its
quote, or just the user or operator quote from a captured decision. Session
memory, conversation logs, test outcomes, generated hints and aliases stay
out of these batches. A filter skips common secret patterns in decisions
and queries. It cannot identify every secret.

In `auto`, an eligible part of your prompt can also reach the encoder.
Both configured modes accept searches from you and authorized model calls
to `agent_memory` or `episode_search`. The model can put conversation
details into a query. Tool results remain in the transcript. For model
queries, the CLI checks that the memory tools survived the final
request. A search checks the
caller's permissions, source filters and current revisions.
The history tool returns references. Reading a quotation still requires
`episode_fetch`. A vector can rank a source but cannot authorize it.

**Cold starts and fallback.** A terminal builds the index in the background,
updates it after commits and checks for changes from other terminals.
Closing the session stops its worker. A standalone `agent-memory search`
can spend up to ten seconds catching up. During an incomplete build, timeout,
model change or service failure, the CLI tries a fresh word search and
reports a reason. With `--json` the result stays an array and the notice
goes to standard error. Tools can return `word_fallback`. If access has
been withdrawn, the caller can lose the result entirely. See the
[full-journal measurements](#measuring-project-search) for examples.

### Check and repair the index

Run `lmx agent-memory status --json` in the workspace. The top-level
`enabled` flag reports enrollment. In `memory_search`, `mode` names the
selected policy and `effective` tells you whether a project lookup can
use the current index right now. A configured `auto` policy can deliver
supported quotes while a semantic suggestion stays local. Compare the
model name and `model_digest` to identify changed weights. The text view
shortens the digest. Neither view prints stored text or vectors.

| Index state | What to do |
| --- | --- |
| `disabled` | Check enrollment and your personal settings. Start a new session after enabling access. |
| `empty` | No eligible decisions remain. Test outcomes and sensitive records do not count. |
| `missing` or `indexing` | Let the background worker finish, run an explicit CLI search or start a rebuild. |
| `ready` | Try a project search. Permissions, the query and available time still govern each lookup. |
| `stale` or `invalid` | Check `fallback` for changed sources, changed model weights or damaged data. Rebuild if needed. |
| `unavailable` | Check local project access, the Ollama service and the installed model name. Retry status. |

`indexed` counts reusable rows in the last published index. `pending` is
the number of eligible decisions without a reusable row. These counts
exclude work still in memory. A stale generation can have zero pending
after a withdrawal and still need publication. Unknown counts are null.
A deliberate one-run encoder reports `unindexed` in the terminal.

```sh
lmx agent-memory reindex
lmx agent-memory status
```

Reindex sends every eligible decision to the configured local encoder
again. It leaves decisions, reviewed aliases and withdrawal records alone.
Stop a CLI rebuild with Ctrl-C. In the terminal app, run
`/agent-memory reindex` and stop it with `/agent-memory reindex cancel`
in the same session. Arrow keys select a completion, Tab fills it and
Enter runs it. Cancel affects only the manual rebuild. Normal background
maintenance continues. A second terminal can inspect progress. Readers
can use a previous complete index while it still matches the current
sources. Failed or interrupted work cannot publish a partial replacement.
If records or access change mid-build, check status before retrying.

**Roll back.** Choose `"mode": "search"` to keep hybrid search and stop
sending automatic prompts to the encoder. Choose
`"memory_search": {"mode": "off"}` for words alone. Restart the terminal
after changing settings. These choices keep saved data, including the
index. Run `lmx agent-memory disable` to revoke enrollment in one workspace,
invalidate open readers and remove its index. Check for a cleanup warning
and retry disable if needed. Saved decisions, aliases, withdrawal records
and existing transcripts persist. The operator can still inspect, correct
and forget sources locally. A request already sent cannot be recalled.

Treat vectors as sensitive. The private file
`agent-memory/<scope>/.memory-vectors` is under `LMX_HOME` or the config
directory. Use the scope printed by `lmx agent-memory status --json`.
Only document vectors and digests persist in this file. A correction,
withdrawal or expiry invalidates old results immediately. Unused bytes can
remain until a successful rebuild or removal. To clear derived data without
changing enrollment, stop configured sessions and delete only that file and
its `.memory-vectors.pending` staging file if present. The next configured
session or project search rebuilds from the original stores. This preserves
withdrawals and reviewed aliases.

### How project search ranks results

With a ready index, `lmx agent-memory search` and
`/agent-memory search project` rank saved keys and captured decisions
together. A direct key lookup skips the encoder. A reviewed alias can find
a renamed decision, and the result quotes the current source. If two
records point to the same span of the same revision, you see it once.
Independent decisions can disagree. Search keeps them available to inspect.

For example, a search for `decode/2` can find `Packet.decode/2`. A close
vector for `decode/3` cannot replace it. The same rule applies to paths,
numbers and job identifiers. If you want a broader search, leave out the
qualifier. During word fallback you can also see partial matches.

The CLI checks access and filters before ranking. It embeds the question
once, ranks word and vector matches separately across both stores, then
combines those ranks. A word list matching only a small part of a question
has less influence. The CLI verifies each selected revision again before
showing a quote. The two model tools retain their own narrower scopes.
Typed graph lookups use their own route checks.

The [ranking comparison](#comparing-search-results) measures which source
comes first and which sources appear in the first three. A high rank alone
never authorizes a new automatic quotation.

### Automatic project recall

In an enrolled interactive session, `auto` first checks the current
conversation and any missing session decision. It can restore one
decision after a real compaction cut. An explicit continuation can
restore a single saved checkpoint. A project match cannot override those
checks or a required key.

On a session miss, the planner looks for a literal project key or one
supported decision across project keys and history. It checks the
requested detail as well as the topic. A rule to compress release
archives cannot answer how to encrypt them. A key such as `bank.currency`
can locate a rule about transfers. To answer which bank to use, the quote
itself must support that detail. A reviewed alias can help identify a
decision. Only the original source text can reach the model.

Even without a configured encoder, the planner checks the approved
excerpt for the requested detail. For example, “Run `bin/export` to
publish labels” says nothing about its arguments, whether it accepts
`--dry-run` or what it prints. Similarly, a directory of image files
cannot establish their format or dimensions. The checks recognize
common English requests and can miss a valid answer. A literal key or
[deliberate search](#configure-local-project-search) can still find the
decision. Conflicting or ambiguous sources block automatic insertion.
Historical test results remain available through deliberate search.

When there is no supported match, the planner can try the local encoder
with one authored text span of up to 1,024 bytes. It skips transformed
prompts, tool results, common secret patterns, project changes and
requests for current status. It checks the final tool permissions and
the current records. The built-in encoder gets at most 100 ms inside
the default 500 ms recall deadline. It never waits for a rebuild. A cold,
offline or slow encoder leaves supported word matches available. A
successful lookup can still be a miss. A timeout means the lookup
ran out of time. Neither adds a quote.

A host that supplies its own `:memory_encoder` factory can also set
`:memory_probe_timeout_ms` to an integer from 1 to 5,000. Other values
use the 100 ms default. In every case the lookup can spend at most half
of the time left for recall. Changing the timeout for deliberate searches
does not extend this budget.

Use `/agent-memory why` to check what reached the model. It compares the
receipt with the final recorded request, including a retry. A confirmed
quote shows the source reference and added bytes. Evidence already in view
adds no bytes. A deadline, competing matches or a declined lookup can also
leave the request unchanged.

A local suggestion adds **zero evidence bytes**. Its receipt can record a
fingerprint of the proposed source, the outcome and elapsed time. It omits
the query, quote and vector. Run `/agent-memory suggestion` to see the
current original entry. The command checks access and matches the exact
revision again without calling either model. If the source changed or
expired, run `/agent-memory search project QUERY` for a fresh search.
Inspection never approves an alias. You can [give a captured decision an
alias](#inspect-correct-and-forget) to make it easier to find next time.

### One run with an encoder

```sh
lmx agent-memory search "publication format" --memory-embedder nomic-embed-text:v1.5
lmx --memory-embedder nomic-embed-text:v1.5
```

The first command selects an encoder for that lookup. The second allows
slash commands and model searches to use it during this interactive run.
Trust the local service and installed model first. This explicit flag sends
queries and readable candidates to `127.0.0.1:11434`, including session
records where permitted. It bypasses the persistent index. History search
can send up to 128 recent authorized candidates within the filters and byte
allowance. All readable keys in the selected scope may be sent. A changed
source can invalidate the result. On an explicitly configured headless
project run, combining `--memory-auto` and `--memory-embedder` also
authorizes automatic key matching with the encoder.

An embedded host can supply `embedder: Lemieux.Embeddings.local("all-minilm:22m")`
or `Lemieux.Embeddings.new/2` with its own named callback. Pass
`timeout_ms: 10_000` for cold local starts. The host owns encoder cost,
authorization and model identity. The callback receives `:query` and
`:document` batches separately. The local adapter uses Nomic's search
prefixes for `nomic-embed-text:v1.5`. Change the encoder ID if model
weights or preprocessing change. The default minimum cosine for a
semantic-only tool result is 0.30. Standalone AgentMemory automatic
vector matching uses 0.75 and a
0.10 lead over the runner-up. Treat these cutoffs as heuristics.

Use [document retrieval](extensions.md#search-an-authorized-document-collection)
for handbooks, procedures and other published sources with their own
access and withdrawal policies.

## Named agents

Use all three flags together to give a definition specific project decisions.
Inspect the grant first, then supply the same flags when running the job.

```sh
lmx explain --agent ./reviewer --agent-memory project --memory-access read-only \
  --require-recall-key build.target
lmx run --agent ./reviewer --agent-memory project --memory-access read-only \
  --require-recall-key build.target --output-format json -
```

The offline explanation reports the requested keys and `"tool": false`.
It checks the declaration without reading records or proving future access.
Without explicit memory flags it reports `"mode": "off"`. A personal
default cannot fill in missing flags. Best-effort lookup, session memory
and write access are unavailable on this path. A disabled extension,
a denied read or missing evidence blocks the job. The definition retains
its declared tools and their ordinary permissions. Those tools may have
independent filesystem access. Use host isolation for sensitive state.

In an embedding host, use `context_only: true` with required read-only
keys on `Lemieux.Extensions.AgentMemory` to omit the memory tool. For
several identity scopes, see the [offline wake example](https://github.com/houllette/lemieux/tree/main/examples/agents/standing).
Its scheduler supplies current authority and pins job inputs across
delivery attempts without copying conversation history.

## Inspect, correct and forget

The TUI offers these commands while the extension is mounted:

```text
/agent-memory why
/agent-memory suggestion
/agent-memory reindex
/agent-memory reindex cancel
/agent-memory status session
/agent-memory status project
/agent-memory alias project @ID ENTRY_ID old name
/agent-memory unalias project @ID ENTRY_ID
/agent-memory replace project @ID ENTRY_ID Use amber for press exports.
/agent-memory forget project @ID NEW_ENTRY_ID
/agent-memory set session cart Use cart 17 today.
/agent-memory replace session cart ENTRY_ID Use cart 18 today.
/agent-memory list session
/agent-memory list project
/agent-memory search project export
/agent-memory review project
/agent-memory show project export.format
/agent-memory forget project export.format ENTRY_ID
/agent-memory prune project
```

You can also manage the current workspace's durable records from a script
or terminal, including when agent recording is switched off:

```sh
lmx agent-memory list --json
lmx agent-memory status
lmx agent-memory show export.format
lmx agent-memory set export.format "Use amber." --if-entry ENTRY_ID --ttl 86400
lmx agent-memory forget export.format ENTRY_ID
lmx agent-memory prune
```

These management commands run locally. A configured encoder can run
inference for search and indexing. Use the entry ID printed by `list` or
`show` so a correction made by a concurrent run is protected. A model can
also correct a record by citing a new user decision and naming the previous
entry ID. Forgetting removes the saved excerpt from future memory lookup.
The original conversation, earlier answers, and a fork's copied conversation
history retain their own lifetimes.

Operator commands accept `--json`. `show`, `search` and `review` return
excerpts. Review lists up to 32 potential duplicate or conflicting
versioned pairs for inspection. Neither the command nor its slash form
changes a record. Check any jobs that depend on a key before forgetting it.
`set` creates a distinct operator source and accepts up to 512 UTF-8
bytes. `--if-entry` protects a replacement. `--ttl` is optional and sets
a lifetime in seconds, up to 315,360,000. An expired decision stops being
returned immediately. Its slot remains occupied until cleanup.

A transcript has up to 32 keys and a project up to 128, including withdrawn
keys. The transcript document size can impose a lower limit. Each key holds
up to 64 revisions. `status` reports active, expired and withdrawn counts,
retired revisions and remaining key capacity. `prune` reclaims expired and
withdrawn keys and clears retired revision fingerprints. It also rejects new
writes from **all sources dated at or before cleanup**, including delayed
deliveries. Finish pending captures first. Use a fresh source for subsequent
corrections. Active decisions remain readable. This relies on the local
clock and original, immutable timestamps.

Captured project history has a separate limit of 512 revisions, including
retired ones. `status` reports active records, used slots and space left.
`prune` also reclaims retired prefixes of each writer's history. An earlier
active entry can hold back cleanup for later entries in the same session.
If capture fails, check capacity and storage before relying on a save.

Project records live under the personal state directory, in
`agent-memory/<workspace-hash>/`. The root of the current Git worktree
defines a workspace, falling back to the working directory outside Git.
Each worktree therefore gets its own project scope. `-C DIR` chooses the
workspace for both runs and management commands. Session-only records live
with their transcript. Project mode needs a personal state directory on a
POSIX filesystem. On macOS and Linux, including WSL2 with the state directory
in its Linux filesystem, both lifetimes are available. On native Windows,
use `--agent-memory session`. The project backend requires owner-only POSIX
permissions and atomic file replacement.
Memory calls follow the normal tool policy. The default `auto` mode allows
the bounded edits you enabled, `ask` can request approval for writes, and
`read_only` allows inspection. Explicit permission rules still apply.

## Existing memory files and embedding hosts

Type `/memory` in the terminal UI to compare the personal and project
instruction files. Choosing a destination fills an editable command. Send
`/memory TEXT` or `/memory --project TEXT` to append a dated line. The
current session gets a note on the next turn and later sessions read the
file at startup. With personal discovery disabled, only the explicit
project form can write. Agent-selected memory has its
own storage and lifetime controls. Enable both when you want both behaviors.

An Elixir host can mount `Lemieux.Extensions.AgentMemory` with
`mode: :session`, or `mode: :project, directory: private_workspace_directory`.
For a named agent, bind a host-verified identity to a private directory.

```elixir
{:ok, grant} = Lemieux.Memory.new(
  directory: private_base,
  scope: {:agent, agent_id},
  ttl_seconds: 86_400,
  authorize: fn action, key, source -> policy.(action, key, source) end
)

{:ok, harness} = Lemieux.Harness.assemble(Lemieux.Harness.new(), [
  {Lemieux.Extensions.AgentMemory, mode: :project, memory: grant,
    recall_keys: ["export.format"], required: true, access: :read_only}
])
```

The callback returns `:allow` or `:deny`. Choose `{:agent, id}`,
`{:principal, id}`, `{:project, id}` or `{:session, pid}`. Include tenant and
workspace in each durable identity that needs those boundaries. The bundled
tool calls its durable lifetime `project` even when backed by a named grant.
Session records stay in the running transcript. Use `Memory.record/3` for
an approved committed source, `list/1` and `recall/2` to read, `forget/3`
to withdraw, and `status/1` and `prune/1` for scope-wide maintenance.
`Lemieux.Memory.receipt(session, request_id)` verifies a particular request.
Each additional policy needs a distinct receipt namespace.

A host that supplies its own capture or read policy can instead mount
`Lemieux.Extensions.SourceMemory`. The [offline example](https://github.com/houllette/lemieux/blob/main/examples/source_memory.exs)
demonstrates a registered event retrieving a cited setting from an earlier
session with a scripted provider.

The design borrows the distinction between thread state and cross-thread
namespaces from LangGraph. Letta also lets agents decide which durable facts
to save and gives the operator a way to inspect them. In Lemieux, a bounded
tool call inside the current loop makes that decision observable under the
host's existing permissions and request budget. [LangGraph memory overview](https://docs.langchain.com/oss/python/concepts/memory) · [Letta memory](https://docs.letta.com/configuration/memory)

## Review long-lived decisions

A host worker can call `Lemieux.Memory.Review.propose/2` for a durable
agent, project or principal grant. Review is opt-in and never calls a model.
The worker can keep proposals in a private review queue and present the
original excerpts, source IDs, digests, keys and expiry times side by side.

```elixir
{:ok, proposals} = Lemieux.Memory.Review.propose(grant,
  stale_after_seconds: 2_592_000, limit: 16, timeout_ms: 500,
  max_tokens: 0, max_cost_usd: 0
)
```

Equal text suggests a duplicate. Different values under keys like
`release.v1` and `release.v2` suggest a conflict. Age alone suggests
review. An operator decides whether the newer record really supersedes
the older one and checks for consumers of the old key. Declining needs
no write. After approval, retrieve the original proposal from trusted
storage and call `Lemieux.Memory.Review.approve(current_grant, proposal)`.
That call rechecks read and withdrawal authority and compares both rows
inside the write transaction. A stale review must be refreshed. A repeated
withdrawal of the same source succeeds while its tombstone remains current.
The pass creates no new evidence and never changes scope.

In the six-session offline comparison, each session introduced a different
versioned release key. A reader that picked the first matching key got one
answer right and five stale. Reviewing and approving five withdrawals
gave six current answers. The six record files occupied 2,910 bytes without
review and 1,836 with review, including five tombstones. Pruning left
one 486-byte record plus the separate cutoff. This is a deliberately
order-sensitive reader and simulated operator, with no measured human
labor. When the producer controls the key, replacing a single known key
directly is simpler.

## Promote an approved episode

Use `Lemieux.Memory.Promotion` when a reviewer wants a named, durable
decision backed by one [episode](session-continuity.md#using-episodes).
Only a verbatim, authored user span qualifies. A tool observation,
operator record, recalled message or generated summary has no authority
to establish a new user decision. Keep longer procedures as episode pins.

Bind a durable grant such as the one above to a separate, private journal
on a local Unix filesystem. Enroll a scope once with `initialize: true`.
On every subsequent open omit that option. The host callbacks must be
local, bounded and independent of the session waiting for a request.

```elixir
alias Lemieux.Memory.Promotion

options = [
  directory: private_links_root,
  reader: fn -> Host.current_history(caller) end,
  source: &Host.committed_entry/2,
  consent: fn scope, key, pin -> Host.permit_promotion(caller, scope, key, pin) end
]

{:ok, managed} = Promotion.open(grant, options)
{:ok, review} = Promotion.propose(managed, "export.format", pin)

if Host.reviewer_approved?(review) do
  Promotion.approve(managed, review)
end
```

Pass the complete pin from `Lemieux.Memory.Episodes.search/3`. The reader
returns `{:ok, current_grant}` or `:deny`. Check the pin's collection
(scope and epoch), target scope, key and ongoing consent before returning
`:allow`. The source callback takes the origin session and entry IDs and
returns `{:ok, entry}` from the committed transcript or `:error`.
The proposal shows the exact range, text, source and episode revisions,
destination, earlier value and earliest applicable expiry. A withdrawn
predecessor exposes only its identifiers. Keep the original proposal in
trusted host storage. Discarding it makes no decision change.

Approval checks the source again and uses `Lemieux.Memory.record/3`
with the reviewed predecessor. A competing correction requires a fresh
review. A retry of a completed approval returns its row. Older, unlinked
records stay independent, even with identical text. To replace one,
approve a different committed source explicitly. Use
`Lemieux.Memory.Review` for proposed withdrawals.

Use **only the managed grant** for that scope, including workers,
retention and search. It refuses direct recording. For compaction and
retries, pass `agent_memory: [mode: :project, memory: managed,
recall_keys: ["export.format"], access: :read_only]` to
`Lemieux.Extensions.Continuity`. A changed source withholds its dependent
answers and summaries. Previous dispatches and backups remain under
host retention.

The journal records pins and digests without quotes. A scope lock
serializes writers. A crash after staging can leave an uncertain commit.
Reopen the same journal and run `Promotion.reconcile(managed)` before
resuming writes. The affected key stays out of lists and searches and
exact recall returns `{:error, :reconciliation_required}`. Recovery
checks the durable head and never replays the write. Investigate a
conflicting third head, a lost file or corruption with reads disabled.
Keep the two stores together in backup and recovery. Reinitializing,
using the raw grant or running writers on machines without the same
local lock bypasses these guarantees.

### Capacity decision

The [offline boundary tests](https://github.com/houllette/lemieux/blob/main/test/lemieux/memory/promotion_test.exs)
filled a session checkpoint and a host `transact/3` document. They admitted
32 session keys, 128 durable keys, 512 UTF-8 bytes per excerpt and 64
revisions of one key. Each next admission failed. Retiring a full key
freed space only after pruning, which also rejects sources at or before
the cutoff. The 64th revision could still be forgotten. These are
boundary observations, with no estimate of real workload demand. Keep
the v1 format and limits. Measure per-scope refusals and pruning frequency
before considering a larger backend.

## Choosing a retrieval policy

Start with exact inputs for jobs. For an experiment with free-form
questions, the [retrieval policy](https://github.com/houllette/lemieux/blob/main/examples/agents/standing/retrieval.exs)
mounts on `SourceMemory`. The grant filters candidate access before
ranking. A host embedding callback receives the question and readable
documents in one batch. Only send those bytes to an approved model.
Derived vectors exist for that request alone. The grant binds the model
identifier and scope. The selector returns `{:ok, keys, revisions}` and
current lookup must still match the selected digests. On retry the policy
rechecks the previous selection without embedding again. Ties, interrupted
batches and unavailable encoders withhold evidence.

Run both comparisons offline from the checkout.

```sh
MEMORY_REPORT=1 mix test test/lemieux/memory --seed 101
```

One macOS arm64 observation used 18 independent scripted conversations
per method. Three questions named a key, three used words from the decision,
six paraphrased it and six were unrelated or ambiguous. The corpus included
a correction, a denied key and the same key in a different project. A
correct answer required the expected value in the provider request or
abstention on a control. Latency and added prompt bytes are totals.

| Method | Correct | False injections | Preparation | Added bytes | Embedding batches |
| --- | ---: | ---: | ---: | ---: | ---: |
| Literal key | 9/18 | 0 | 4.35 ms | 1,147 | 0 |
| Word overlap | 9/18 | 3 | 31.65 ms | 3,439 | 0 |
| Three-axis concept encoder | 15/18 | 3 | 26.12 ms | 5,735 | 18 |

Each arm made 18 scripted answer requests, zero hosted calls and cost
$0. The hand-written encoder has a small fixed vocabulary. The questions
are separate from the stored sources but share the fixture's subject
matter. This check measures selection and delivery, without establishing
real model accuracy, service latency or pricing. Three false injections
on six controls are enough to keep automatic semantic recall out of the
default CLI and TUI. A host with a narrow vocabulary can evaluate its own
encoder and abstention threshold on independent tasks first.

### Measuring the shipped search

The [search report](https://github.com/houllette/lemieux/blob/main/examples/agents/standing/search_report.exs)
uses the shipped extension and verifies dispatch receipts. It reuses the
18 questions above, adds 22 coding questions and checks 22 separate
operations questions held out of threshold selection. The 62 questions
include 36 answerable cases and 26 where the extension should abstain.
Run it without arguments for the offline comparison. The last two commands
require the named model already installed on a trusted local server.

```sh
mix run examples/agents/standing/search_report.exs
mix run examples/agents/standing/search_report.exs --local all-minilm:22m
mix run examples/agents/standing/search_report.exs --local nomic-embed-text:v1.5
```

An earlier macOS arm64 run, before the code-aware matcher, gave these results. Automatic success counts the
right evidence or a correct abstention. Explicit search counts answerable
questions with the expected record in the first three results. The exact
baseline recognizes a single literal dotted key in the prompt.

| Method | Automatic success | Wrong insertions | Explicit hits | Added automatic bytes |
| --- | ---: | ---: | ---: | ---: |
| Literal baseline | 29/62 | 0 | — | 1,147 |
| Local words | 42/62 | 0 | 22/36 | 6,337 |
| Words + MiniLM | 42/62 | 0 | 28/36 | 6,337 |
| Words + Nomic | 44/62 | 0 | 35/36 | 7,163 |

The largest gain here was finding a shortlist for an explicit question.
Automatic retrieval still missed half the answerable cases with Nomic.
Median preparation across the three groups ranged from 1–2 ms for words,
13–43 ms with MiniLM and 24–48 ms with Nomic. First-group p95 included
about two seconds of cold startup for each encoder. The corpus is small,
the provider is scripted, and the first two groups informed the thresholds.
Measure on independent tasks before granting automatic recall.

### Measuring project search

The timing sample below used the earlier search order, which alternated
between saved keys and history. See the [ranking comparison](#comparing-search-results)
for current results.

The [project search script](https://github.com/houllette/lemieux/blob/main/scripts/measure_project_search.exs)
creates a temporary CLI journal with 512 synthetic decisions and 128
durable keys. It deletes the directory on exit. The first command runs
offline with a three-dimensional scripted encoder. The second uses a
trusted local Ollama server and a separately installed model.

```sh
MIX_ENV=test ERL_FLAGS='+S 4:4' mix run scripts/measure_project_search.exs
MIX_ENV=test ERL_FLAGS='+S 4:4' mix run scripts/measure_project_search.exs --local nomic-embed-text:v1.5
```

This sample used an Apple M4 Pro, macOS 27.3, Elixir 1.20.5, OTP 29,
four schedulers and Ollama 0.40.25 on an isolated loopback port
(`--port 49736`). Nomic produced 768 dimensions with model digest
`0a109f422b47e3a30ba2b10eca18548e944e8a23073ee3f3e947efcf3c45e59f`.
After one warmup, each method ran the same query, “printing color”,
20 times. The target was the oldest decision, “Use quartz for press
exports.” Word search missed. Request-local encoding saw only the most
recent 128 eligible history records. The index placed the target first
with the fixture and second with Nomic in the sample output. All 20
indexed lookups in each run put it in the top three. These timings
describe one case and cannot establish general relevance.

| Method | Select p50 / p95, ms | Verify p50 / p95, ms | Total p50 / p95, ms | Peak increase, MiB |
| --- | ---: | ---: | ---: | ---: |
| Words, offline run | 66 / 72 | 0 / 0 | 66 / 72 | 10.5 |
| Request-local fixture | 822 / 881 | 0 / 0 | 822 / 881 | 6.5 |
| Indexed fixture | 125 / 142 | 54 / 65 | 175 / 208 | 10.5 |
| Words, Nomic run | 66 / 72 | 0 / 0 | 66 / 72 | 3.7 |
| Request-local Nomic | 2,274 / 3,841 | 36 / 45 | 2,307 / 4,219 | 10.6 |
| Indexed Nomic | 223 / 283 | 54 / 101 | 282 / 378 | 12.0 |

Selection includes journal reads, ranking and any encoder calls. Verification
reopens the selected sources and checks revisions. Zero indicates an empty
shortlist. Percentiles use nearest rank separately for each phase and the
total. The clock excludes session and VM startup. Peak increase samples
BEAM process and binary memory every 10 ms above each starting level. It
varies with garbage collection, can miss peaks and excludes Ollama.

Per warm lookup, words needed no encoder calls. Request-local search
encoded the question twice and sent 256 documents in two batches. Indexed
search encoded just the question and checked the model digest four times.
Neither baseline persists vectors. The script reports call counts as
`[queries, document batches, documents, digest checks]`.

| Index operation | Fixture ms / peak MiB | Nomic ms / peak MiB | Documents / batches | Digest checks |
| --- | ---: | ---: | ---: | ---: |
| Empty index, warm model | 472 / 4.5 | 5922 / 24.7 | 640 / 40 | 42 |
| Reopen from disk | 100 / 7.8 | 143 / 11.5 | 0 / 0 | 1 |
| Change one key | 106 / 8.1 | 202 / 20.5 | 1 / 1 | 3 |
| Withdraw oldest decision | 121 / 5.2 | 156 / 13.4 | 0 / 0 | 2 |

Each operation ran once. The full files occupied 48,842 and 2,007,242
bytes respectively. Incremental time starts at reconciliation after the
commit. Allow another 50 ms to coalesce local notifications, or a
three-second poll for other terminals when idle. Errors can extend that
delay. Between withdrawal and reconciliation the script verified the
fresh word fallback. After reconciliation the withdrawn source remained
absent. The offline tests also interrupt a build and a journal read,
reopen from another VM, rotate access and substitute a different digest
under one tag.

In that sample with Nomic, “sheet dimensions” missed the intended
paper key in the first eight results on both vector paths. “Which sheet
dimensions should we use?” found it first. Even an exact word hit for
“quartz” came second after a key in combined results. These timings and
misses support deliberate lookup only. No additional automatic quotations
were enabled.

### Comparing search results

The [ranking evaluation](https://github.com/houllette/lemieux/blob/main/test/fixtures/memory_ranking/README.md)
uses four synthetic coding projects. Each has 16 or 17 answerable questions,
one pair of competing decisions and four unsupported questions. Billing
and release informed the ranking policy. We fixed the policy before
running cartography and warehouse. Each cell gives **first place / top
three** for the expected current source. A hit requires the original
entry and revision. An alias is never the quoted answer.

| Method | Billing (16) | Release (17) | Cartography (17) | Warehouse (16) |
| --- | ---: | ---: | ---: | ---: |
| Words | 9 / 13 | 7 / 14 | 9 / 14 | 9 / 14 |
| Words with reviewed aliases | 11 / 15 | 9 / 16 | 9 / 14 | 10 / 15 |
| Nomic vectors | 15 / 16 | 14 / 15 | 17 / 17 | 15 / 15 |
| Nomic interleaved | 7 / 16 | 7 / 17 | 9 / 16 | 7 / 15 |
| Nomic combined | 16 / 16 | 17 / 17 | 17 / 17 | 16 / 16 |
| MiniLM vectors | 16 / 16 | 12 / 15 | 14 / 16 | 14 / 15 |
| MiniLM interleaved | 10 / 16 | 8 / 17 | 10 / 16 | 8 / 15 |
| MiniLM combined | 16 / 16 | 16 / 17 | 17 / 17 | 15 / 16 |

On the two held-out projects, the combined ranking put all 18 history
targets first with either model. Of 15 saved decisions, Nomic put 15 first
and MiniLM put 14 first. MiniLM ranked the replacement policy above the
destination for damaged returns. Both models flagged that question as
competing evidence, even though it had an answer. Both flagged the two
deliberate conflicts and kept both sources. The combined search returned
no duplicate spans.

A deliberate lookup still returned candidates on **six of eight**
unsupported held-out questions with Nomic and **three of eight** with
MiniLM. These small, hand-authored histories measure search. They cannot
establish safe automatic delivery or answer quality.

With the index ready, combined search took 85 / 91 ms and 82 / 88 ms
at p50 / p95 on cartography and warehouse with Nomic, and 84 / 91 ms
and 77 / 80 ms with MiniLM. Those are total explicit lookup times across
22 and 21 distinct questions. Exact keys made no encoder call. Other
indexed queries made one embedding call each. The
[recorded results](https://github.com/houllette/lemieux/blob/main/test/fixtures/memory_ranking/results.jsonl)
include storage, call counts, model digests, misses, conflict flags and
separate offline controls.

On the full 640-record journal, one separate Nomic timing run under
load took 635 / 707 ms at p50 / p95 with the index ready. To compare
orderings under the same conditions, we alternated the previous search
implementation and the new one against the same warm snapshot and local
model, reversing the order each round. Across 20 repetitions each of
“printing color”, the previous path took 277 / 284 ms and placed the
saved paper rule first every time. The combined path took 286 / 294 ms
and placed the intended historical decision first every time. This is
still one question. In the separate probes “sheet dimensions” still
missed the paper key in the first eight. The full question “Which sheet
dimensions should we use?” found it first.

### Measuring automatic project recall

We [compared actual scripted provider requests](https://github.com/houllette/lemieux/blob/main/test/fixtures/memory_recall/README.md)
on the 43 billing and release questions used for development. The
previous word policy supplied 21 correct quotes and one wrong quote.
It answered a question about storage location with a retention period.
The configured `auto` policy kept 21 correct quotes, supplied no wrong
quotes and missed 12 answerable questions. Both policies withheld
evidence on all ten unsupported or conflicting questions.

Nomic suggested eight correct sources and five wrong ones on the
remaining eligible turns. MiniLM suggested seven correct sources and
four wrong ones. None of those suggestions added evidence. On a full
640-record journal with a scripted encoder, all 20 optional probes
reached the time limit. Supported word matches and literal keys still
reached the provider every time. These development results illustrate
why we measure completed lookups and actual provider requests separately.
See the [later comparison](#qualifying-automatic-quotes) for full-journal
results after the lookup changes.

### Qualifying automatic quotes

The [first qualification report](https://github.com/houllette/lemieux/blob/main/test/fixtures/memory_qualification/README.md)
compared both encoders on eight projects. For 128 answerable
questions, reviewed aliases put the right source in the top three 116
times. Nomic did so 128 times and MiniLM 127. All preserved exact keys.

With either model, configured `auto` delivered 60 correct quotes, missed
68 answers and added no wrong evidence. Words with reviewed aliases
delivered 90 correct quotes and four wrong ones. Even the stricter
proposed rule for adding semantic matches would have quoted an
unsupported decision on 22 of 328 questions with Nomic and 20 with
MiniLM. Neither met the rollout criteria.

A [second trial](https://github.com/houllette/lemieux/blob/main/test/fixtures/memory_recheck/README.md)
required support for the requested detail in every candidate quote.
On eight fresh projects, both models ranked the right source in the
first three for 143/144 answerable questions. The trial delivered 97
correct quotes with Nomic and 96 with MiniLM. Neither inserted evidence
on the 320 unsupported questions or eight conflicts. Both fell short of
the required 111 correct quotes. **Suggestions remain local.**

We fixed the four earlier word errors and the additional errors from
the second trial. On a replay of the 144 new answerable questions the
shipping matcher supplied 88 correct quotes using words alone and 103
with reviewed aliases. Configured `auto` applied its stricter support
check and supplied 54 with either encoder. None of these replay arms
supplied wrong evidence. The fixes used these examples, so a new project
may behave differently. Use [`/agent-memory suggestion`](#automatic-project-recall)
to inspect a match or [search explicitly](#configure-local-project-search)
for a decision that did not appear automatically.

A [separate reader experiment](https://github.com/houllette/lemieux/blob/main/docs/qualification/2026-12-29-memory/reader.md)
reused the second trial's published questions. With the expected excerpt,
a stronger reader improved exact answers from 96 to 112 of 144. Asked to
judge withheld excerpts individually, it also accepted conflicting decisions.
Checking the other decisions in the same project caught those errors in a
follow-up, at the cost of showing the reader the whole project. This was a
diagnostic on known examples. Automatic recall sends no such request.

On a warm 640-record journal, all 80 optional lookups completed on macOS
and in a four-CPU Linux VM. A separate [timing report](https://github.com/houllette/lemieux/blob/main/test/fixtures/memory_recheck/timing.md)
includes the missed cold deadline and failed builds on Docker Desktop.
If indexing fails under load, check the CPU resources visible to the
local server and [check the index](#check-and-repair-the-index).

### Measuring retrieval across sessions

The [episode comparison](https://github.com/houllette/lemieux/blob/main/examples/agents/standing/MEASUREMENTS.md)
uses separate histories with corrections, reconnects, delayed capture
and withdrawal. With the current matcher, local episodes supplied the
right source on 8/12 answerable validation turns and withheld all eight
negatives. In the same fixture an installed on-device sentence encoder
improved explicit top-three hits from 7/11 to 9/11. On a separate coding
history, two reviewed aliases lifted automatic hits from 8/12 to 10/12.
The four original paraphrase misses remain. These small scripted tests
measure delivery and search, without establishing answer quality.

```sh
mix run examples/agents/standing/search_report.exs --episodes --compare --output /tmp/comparison.json
```

## Connect an application

For the same session behavior in an embedding host, put the tool inside
`Continuity`. Supervise the history store once per approved scope in the
application. The scope must come from authenticated identity and workspace.
The directory must be private. Resolve the current consent epoch and
allowed operations on every read. The following sketch uses application
callbacks for those decisions.

```elixir
alias Lemieux.Extensions.Continuity
alias Lemieux.Memory.Episodes

# In the host supervision tree, for one project
children = [
  {Lemieux.Supervisor, name: MyApp.AgentRuntime},
  {Episodes.Local, name: MyApp.History, scope: project, path: private_directory}
]

reader = fn session_id ->
  with {:ok, ^project, epoch} <- MyApp.Consent.project(session_id) do
    Episodes.new(
      backend: {Episodes.Local, MyApp.History},
      scope: project,
      epoch: epoch,
      authorize: fn op, ref -> MyApp.Consent.read(session_id, project, epoch, op, ref) end,
      ready: fn -> MyApp.Capture.caught_up?(project, epoch) end
    )
  end
end

policy = [
  authorize: &MyApp.Consent.session/1,
  agent_memory: [mode: :session],
  focus: :local,
  episodes: [reader: reader, mode: :both]
]

{:ok, equipped} = Lemieux.Harness.assemble(harness, [{Continuity, policy}])
```

`MyApp.Consent.session/1` returns `{:ok, session_scope, epoch, revision_or_nil}`
or `:deny`. Keep these callbacks local. They cannot call the waiting
session. Allow only approved `:search`, `:fetch`, `:references` and per-source
`:read` operations. Use a separate writer grant to publish committed spans
with `Episodes.put/3`. Recover the journal and reconcile all writer
positions against the authoritative log before returning `true` from
`:ready`. A synchronous host can omit `:ready`. Revoke reads while applying
corrections or `Episodes.forget/2`. Rotate the epoch on permission changes.
See [the capture and recovery contract](session-continuity.md#using-episodes).

To enable semantic search, add an approved `:embedder` within `:episodes`
and grant `:embed` only when that encoder may see the query and excerpts.
Choose a `:timeout_ms` on the outer policy and nested tool for the local
service. A denial leaves word matching available. A backend without the
optional `candidates/3` callback also uses words. The grant still controls
the final fetch. Search and fetch tools remain subject to tool policy.

## Alternative storage

For a durable grant replace `:directory` with `backend: {module, state}`.
The [Relations adapter and migration example](https://github.com/houllette/lemieux_relations_memory)
implement `Lemieux.Memory.Backend`. The existing directory and session
formats are unchanged. No migration runs automatically.

### Migrate a Relations installation

Use the [adapter's migration guide](https://github.com/houllette/lemieux_relations_memory/blob/2acd27f42419a762a6bf13636d5aceb350a0fd73/README.md).
Version 0.2 removes the old `{RelationsMemory, ...}` mount. Remove that
mount from every reader and writer and drain earlier tasks before
switching. Lemieux rejects loading the old injector alongside `Continuity`
or `AgentMemory` in either order. Retire the old capture, passage, receipt
and vector paths under your retention policy. No automatic import or
deletion takes place. Recheck consent and authoritative source revisions
before admitting evidence to a new index. Existing transactional keyed
storage and the explicit migration helpers remain available.

A host with approved relationships can use a separate graph partition
to resolve current names, follow rename history and traverse dependencies
or reverse impact. Give each partition one audience authorized to search
the entire graph. Rebuild it under a new generation after a change. Block
reads until it matches the current epoch and committed writer positions.
Use `RelationsMemory.project/4` to create `index`, then attach its lookup
to the reader from the host recipe.

```elixir
links = fn grant, query -> RelationsMemory.candidates(index, grant, query) end
episodes = [reader: reader, mode: :both, relationships: links]
policy = Keyword.put(policy, :episodes, episodes)
{:ok, harness} = Lemieux.Harness.assemble(harness, [{Continuity, policy}])
```

The `episode_search` tool can now request `relation` and `subject`. For
automatic lookup, a trusted host can replace `focus: :local` with a
selector returning `{:episodes, %{relation: :impact, subject: "Runner",
hops: 2}}` for a corresponding authenticated task. Keep ordinary prompts
on the word path. Explicit searches for similar wording use the optional
encoder. A relationship query cannot mix in text or time filters.

The graph supplies only key and revision pairs. Lemieux rechecks the
route and original sources for automatic delivery, applies one shared
allowance, and verifies one `continuity.recall` receipt. A changed route
withholds the whole batch. During rollback, turn off the relationship
callback and preserve withdrawal history. Leave the old injector disabled.
The [relationship comparison](https://github.com/houllette/lemieux/blob/main/examples/agents/standing/MEASUREMENTS.md#relationship-questions)
includes a map-based control for hosts with a handful of links.
