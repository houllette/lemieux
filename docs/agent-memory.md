# Agent-selected memory

An `lmx` agent can decide during its ordinary tool loop that a fact is worth
keeping. New standard interactive sessions use **session memory**. The
agent may save short quotes in the existing transcript and retrieve them
after compaction. This creates no project index, starts no embedding server
and makes no automatic embedding calls. The tool schema, instructions and
any extra tool turns do count toward ordinary model usage.

Use `lmx --agent-memory off` for one session, or set `"agent_memory": "off"`
in personal config. Headless `lmx run` and `lmx explain` default to `off`.
Custom system prompts, the extension builder and replacement tool catalogs
do not acquire the interactive default. Resuming an older session that
lacked the extension preserves that choice unless you opt in. A reduced
catalog remains restricted.

Try these commands from the same workspace.

```sh
lmx
lmx run --agent-memory project "Remember for future exports in this project under export.format: Use quartz for press exports."
lmx agent-memory list
lmx run --agent-memory project --recall-key export.format "Prepare the press export using the approved format."
```

The model chooses whether to call the tool, the key, the exact passage, and
the lifetime. A model may skip a save or choose a different key. The list
command shows what it actually saved. To enable it for later runs, add
`"agent_memory": "session"` or `"agent_memory": "project"` to your version 1
personal config. `--agent-memory off` disables it for an invocation.
`lmx explain --agent-memory project` shows the extension and its tool without
starting a model. [Configuration](configuration.md)

| Mode | What the loop can save | Where it can be used |
| --- | --- | --- |
| `off` | The agent memory tool is absent. | The usual transcript, resume and curated memory files still work. |
| `session` | A user decision or constraint, or an exact observation from a successful `read` call. | This transcript, including after compaction and resume. A fork has its own memory. |
| `project` | Session records, plus durable user decisions and preferences useful in later work. | Project records are shared by runs with project memory enabled in the same local workspace and personal state directory. |

Choose `session` for a long investigation whose constraints will still matter
after compaction. Choose `project` when independent runs need to share an
agreement, especially when the next job can name the key. For a one-shot
headless task with all its inputs in the prompt, the default `off` avoids the tool
schema, instructions and any extra model turns.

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

- **After compaction**, the extension can supply up to two current session
  decisions whose sources have fallen out of view. Records carry their
  original session, entry and revision. Read observations are available by
  explicit lookup. `/clear` ends automatic continuity for the cleared
  sources. Saved session records can still be explicitly recalled or forgotten.
- **In a fresh project session**, the model can search excerpts by topic,
  list keys and recall the ones it judges relevant. Listing keys keeps the saved passages out of
  unrelated requests.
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
10,000 ms (default 150, or 10,000 with `--memory-embedder`). The byte count includes citations and JSON escaping.
Capture and lookup need no extra inference service. A tool call and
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

For a new task, explicitly enable passive project retrieval with
`--memory-auto`. It looks for one unambiguous decision using the current
user's words. Exact recall flags and missing session decisions take
priority. It skips transformed prompts, tool results and wholly external
inputs. A single matching word is insufficient unless the whole query is
a key. Close scores, unavailable sources and late results withhold
evidence. Use `--require-recall-key` when proceeding without the record
would be wrong.

```sh
lmx --agent-memory project --memory-auto
lmx --agent-memory project --memory-embedder nomic-embed-text:v1.5
```

The second command permits agent searches to send the query and **all
readable candidates** to an OpenAI-compatible embeddings endpoint at
`127.0.0.1:11434`. Install the model separately, for example with
`ollama pull nomic-embed-text:v1.5`. Trust the server and its logging
and forwarding policy before enabling it. No automatic download, cloud
fallback or persistent vector cache is involved. Combine the two flags
only if you also want new task text used as a query. The host's ordinary
model receives recalled evidence. Tool results remain in the transcript.

An embedded host can supply `embedder: Lemieux.Embeddings.local("all-minilm:22m")`
or `Lemieux.Embeddings.new/2` with its own named callback. Pass
`timeout_ms: 10_000` for cold local starts. The host owns encoder cost,
authorization and model identity. The callback receives `:query` and
`:document` batches separately. The local adapter uses Nomic's search
prefixes for `nomic-embed-text:v1.5`. Change the encoder ID if model
weights or preprocessing change. The default minimum cosine for a
semantic-only tool result is 0.30. Passive matching uses 0.75 and a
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
/agent-memory status session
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

These commands run without inference. Use the entry ID printed by `list` or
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

The TUI's `/memory TEXT` and `/memory --project TEXT` save lines you want
included as instructions at session startup. Agent-selected memory has its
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

One local macOS arm64 run gave these results. Automatic success counts the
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

### Measuring retrieval across sessions

The [episode comparison](https://github.com/houllette/lemieux/blob/main/examples/agents/standing/MEASUREMENTS.md)
uses separate histories with corrections, reconnects, delayed capture
and withdrawal. In a held-out batch, local episodes supplied the right
source on 8/12 answerable turns with one irrelevant insertion on the eight
negatives. Scripted ranking gave no gain. Extracting keywords added one
explicit top-three match, with no automatic gain. Both experiments remain
offline examples. Neither runs in the agent.

```sh
mix run examples/agents/standing/search_report.exs --episodes --compare --output /tmp/comparison.json
```

## Alternative storage

For a durable grant replace `:directory` with `backend: {module, state}`.
The [Relations adapter and migration example](https://github.com/houllette/lemieux_relations_memory)
implement `Lemieux.Memory.Backend`. The existing directory and session
formats are unchanged. No migration runs automatically.
