# Decision record for session continuity

Accepted for [tiered memory, milestones one and two](https://github.com/houllette/lemieux/issues/307).
An embedding host can retain a constraint it has approved and later furnish
the original citation. It must also be able to withdraw that evidence from a
summary. Both operations must work offline.

## Where the evidence belongs

| Lifetime | Contract | Boundary |
| --- | --- | --- |
| Working input | `Session`, `Request`, `Session.Document` and `Compaction` | Keep the live task, current instructions and recent messages. A cut changes the projection. It preserves the transcript. |
| Session | `Lemieux.Extensions.Continuity` over `SourceMemory.Capture`, `SourceMemory.Index` and session `Memory` checkpoints | Keep approved spans and dependencies of derived summaries. Restore exact citations after a real cut. |
| Earlier sessions | `Lemieux.Memory.Episodes` and `Lemieux.Memory.Episodes.Backend` | Search an authorized collection by time, task or words. Expand exact attributed spans on demand. |
| Durable decisions | `Memory`, `AgentMemory` and `Memory.Review` | Keep existing host grants, explicit writes, review and withdrawal. The host decides whether to promote anything. |

A logical conversation can span several sessions, transports and tasks. A
session owns a single commit order. A reconnect can resume that order after
the host authenticates the caller again. A fork owns its suffix and needs its
own grant. Neither the copied prefix nor a connection ID grants access. A task
is a bounded set of references supplied by live host state. Two projects can
both have a job 17. A bare job number cannot decide which project to read.

## Host contract

The host derives an opaque session scope from the tenant, principal, project,
conversation and origin. Grant access to a whole disclosure unit, using
different scopes for material with different readers. Bind the current
permission epoch and workspace revision before selecting anything. Rotate
the epoch on access changes. Never accept a scope from model arguments.

For passive capture and recall, mount `Continuity` after choosing the
compaction strategy. The host owns the supervisor and both callbacks that
decide what to keep and what to disclose.

```elixir
children = [
  {Lemieux.Extensions.SourceMemory.Index, name: MyIndex, path: private_path},
  {Lemieux.Extensions.SourceMemory.Capture,
   name: MyCapture, index: MyIndex, store: store, approve: &Host.approve/2,
   tools: ["read"]}
]

{:ok, supervisor} = Supervisor.start_link(children, strategy: :rest_for_one)

{:ok, harness} =
  Lemieux.Harness.assemble(base, [
    {Lemieux.Extensions.Continuity,
     capture: MyCapture, authorize: &Host.authorize/1, focus: &Host.focus/2,
     max_bytes: 2048, max_tokens: 1024, timeout_ms: 150}
  ])
```

Pass `harness: harness, subscriber: Process.whereis(MyCapture)` when starting
or resuming the session. Use a private POSIX directory for `private_path`.
Omit `:path` for an in-memory index. Restart the subscriber with the index
so a replacement projection cannot inherit an old readiness cursor.
After a restart, subscribe the new pid to each authorized live writer
**before** recovery. On resume, recover the existing prefix before the first
request. The host can do the same for a suspected delivery gap.

```elixir
alias Lemieux.Extensions.SourceMemory.Capture

worker = Process.whereis(MyCapture)
:ok = Lemieux.Session.subscribe(session, worker)
{:ok, _through} = Capture.recover(worker, session_id)
true = Capture.ready?(worker, %{session_id => committed_seq})
```

Live capture consumes the session's persisted `{:entry, entry}` notifications.
The cursor acknowledges a contiguous prefix including skips. A gap, policy
error, capacity error or interrupted write keeps affected reads pending.
Use `Capture.ready?/2` or `Capture.lookup/5` with the writer's committed
sequence, never the worker's own cursor. A cursor can be behind a correction
the writer already committed. Reads check the cursors before and after the
index operation. A change to a participating writer withholds the result.
Continuity passes this position automatically.
On detach call `Lemieux.Session.unsubscribe(session, worker)` and then
`Capture.release(worker, session_id)`. The host stops the supervisor when it
no longer needs the projection.

## Approval and disclosure

- Approval receives the origin and committed entry. Return `:skip`,
  `{:error, reason}` or `{:keep, scope, attributes}`. Keep approval stable on
  replay. Record consent changes and disabled intervals in host policy so a
  rebuild cannot admit previously skipped text. Corrections name the displaced
  entry IDs. Withdrawal leaves a tombstone. A volatile projection needs an
  independent durable withdrawal ledger before it can be rebuilt.
  For example, keep only the authorized occurrence with
  `{:keep, scope, %{key: "job.17.format", excerpt: "For job 17 use amber", range: [0, 20]}}`.
  Offsets and lengths count bytes. A correction adds `supersedes: [prior_entry_id]`.
  Use `Lemieux.Extensions.SourceMemory.Index.forget(MyIndex, scope, entry_id)`
  even when admissions are disabled. Separately withdraw a decision that
  was also recorded through `Memory`.
- External streams use the same immutable entries. The host reconciles fragments
  and supplies a canonical ID, commit sequence, occurrence time and verified
  attribution. Arrival order and timestamps cannot resolve corrections. Only
  original authored UTF-8 byte ranges support decisions. Attachments, synthetic
  prompts, interim speech, unplayed output, assistant messages and summaries
  confer no user authority. A successful allowlisted tool can support an
  observation tied to a workspace revision. Read current job status from the
  host. Historical observations cannot authorize actions. Set
  `external: true` on the subscriber for a host-reconciled stream. Supply
  `"canonical" => true`, `"attribution" => "user"` or `"tool"` and an explicit
  list of `"authored_ranges"` for user entries in their metadata. Use
  `tools: []` for decisions alone. Omitting `:tools` preserves the existing
  host allowlist in `:approve`.
- `authorize.(session_id)` returns `{:ok, scope, epoch, workspace_revision}`
  (revision may be `nil`), `:deny` or an error. Use a bounded local view.
  Compaction runs in the session process. Calling the session from a validity
  check would deadlock. The host controls capture independently through
  approval, recall through focus or explicit keys, compaction through the
  strategy and session options, and retention and promotion outside this
  extension.
- `focus.(authored_query, context)` returns `{:ok, keys}`,
  `{:ok, keys, revisions}` or `:skip`. Return only active references that
  apply to this input. Skip ambiguity, conflicting instructions and unrelated
  questions. A host can mount only the summary policy by omitting focus and
  explicit keys. Supplying `recall_keys` selects an exclusive batch of up to
  eight exact keys. `required: true` blocks the affected dispatch on any miss.
  Optionally pin `recall_revisions` in the same order. The context contains
  `:session_id`, `:scope`, `:epoch` and `:workspace_revision`. A selector
  receives only a single authored query up to 1,024 bytes. Never infer focus
  from a bare task number. Recheck the host's authenticated active reference.
  Selection and fetch must agree on the same grant.

Pass `agent_memory: [mode: :session]` inside the extension to offer the
existing model-selected tool. Separate mounts are rejected in either order.
Session keys resolve against the captured index when configured, otherwise
against session memory. An explicit project batch inside `:agent_memory`
is exclusive with top-level keys and takes priority over focus. A combined
mount keeps the stricter budgets and the tool's access checks.

The standard TUI supplies `focus: :local` with a nested memory tool.
That policy can restore one matching decision after a cut or the only
active decision on explicit continuation. With no matching checkpoint it
can try authorized project keys when `automatic_recall: true`, then approved
history. A visible checkpoint, ambiguous session match or task switch
ends automatic selection. Local focus reads session keys directly and
cannot be combined with a passive `:capture` index. For a project
tool already offered by the host, the validity worker can recheck up to
eight recent tool citations with exact reads under the existing durable
grant. These checks share the projection deadline. Keep the grant callbacks
local and independent of the session. Document passages carry their own
locators and remain under the knowledge source's disclosure policy.

## Dispatch and revocation

Use `Retrieval` for ordinary input and revision pins. Follow the
`Knowledge.Source` pattern of authorizing before selection and checking
again on fetch. Use `SourceMemory.prepare/3` for the single selected batch,
rendering, audit and retries. Required keys have priority. Preserve current
instructions, avoid duplicating visible sources, then consider missing active
decisions since the last clear or fork. An absent entry alone cannot distinguish
redaction from a cut. Ask `Session.summarized_entry_ids/2` for positive evidence.
Model-selected learning retains its separate dispatched-source audit. A combined
mount has one planner and one input allowance.

The default added-input allowance is 2,048 encoded bytes for focus and 16,384
for an explicit batch. Set `:max_bytes` up to 65,536. `:max_tokens` counts one
token per added byte conservatively. For a cost ceiling, supply both
`:max_cost_usd` and the host's `:input_usd_per_million` tokens. The tightest
limit wins. The 150 ms default deadline starts before projection and includes
the preceding preparation hooks, authorization, selection and lookup.
The session's ordinary admission checks still apply
to the final request. Optional failures add zero bytes. Receipt persistence
failure denies dispatch. Check the preparation receipt against the final
request's audited digests with `Memory.receipt/3` or
`SourceMemory.delivered?/2`. A proposal can be removed by another hook.
An automatic cut can also interrupt a prepared request. The discarded
proposal stays undelivered. The next preparation checks the grant and
source pins again. For a provider retry it also checks the evidence
against the actual failed dispatch.
Use `Memory.receipt(session, request_id, "continuity.recall")` to read
delivery, identifiers, revisions, reason, latency and size without excerpts.
Other mounts keep their own receipt namespaces.

Revocation applies at the next request's validity check, including a retry.
An already dispatched provider request cannot be recalled. Wrap the existing
compaction strategy to check the visible tail and the previous summary for
ordinary requests **and** the summarizer. Keep a bounded manifest with each
managed cut, including inherited dependencies, policy, generator, request
and source revisions. The manifest holds at most 128 distinct dependencies
and 65,536 encoded bytes. Withhold an unverifiable summary in full. Revalidate
saved inputs after backoff and check again before accepting a late result.
Leave original transcripts, prior requests, answers, logs and backups under
their own retention controls.

With focus or explicit keys, the ordinary prompt omits summaries that
depend on managed evidence. A summary can paraphrase a constraint or repeat
it verbatim. Including it before selection would bypass abstention and the
allowance. The next authorized summarizer can still use a valid summary.
Independent summaries and summary-only configurations keep the strategy's
ordinary framing. A withdrawn message is replaced as a whole while retaining
its entry ID and any tool-call pairing. This can withhold other information in
the same message. Split material with different disclosure rules at capture.
The first dispatch keeps the current user's instructions even if a retained
copy has already expired. Answers inherit the sources and grants of the
summary, tool result or delivered quote they received. The request snapshot
records whether a strategy supplied a summary, even if the host reformats
it or keeps only digests. An answer can repeat an earlier answer after
compaction removes the first one. Follow those links back to the last
clear or fork. A verified redaction breaks that dependency for answers
generated after withdrawal.

## Alternatives and compatibility

A preparation hook alone misses the summarizer. Invalidating every summary
after every edit destroys unrelated work. Matching words in generated prose
misses paraphrases. Track the inputs to derivation instead. Keep any new
compaction callback optional and independent of memory policy. Existing
strategies need no changes. The optional `snapshot/3` and `prepare_summary/2`
callbacks bind a view and validate an in-flight cut. On first opt-in, recover
the source index before serving requests. Old summaries lack verifiable
provenance and are withheld. Existing version 1 index documents remain
readable without rewriting them. A host that
removes the extension returns to the original projection semantics, including
historical summaries. Clear the context or start a fresh session before a
rollback if that history cannot be disclosed.

Keep headless defaults, existing `index:` and `approve:` callers and the version 1
`Memory.Backend.transact/3` document unchanged. Its transaction serializes a
bounded scope document, with 32 session or 128 durable keys, 512 bytes per
quote and 64 revisions per key. A growing collection of episodes would
exhaust those slots and make every search rewrite a decision document.
The episode backend accepts idempotent changes, returns bounded authorized
references on search and fetches exact pinned spans as one batch.
Keep the current source index limits of eight claims per
entry, 4,096 bytes per excerpt and 4,096 records by default including
withdrawals. No worker, inference, encoder or database starts on installation.

## Offline control

At `84725c8`, the scripted withdrawal case in
`test/lemieux/extensions/continuity/characterization_test.exs` reproduced
the gap. Store “For job 17 use amber”, compact it out of the tail with that
quote in the summary, forget the key, stop, resume, ask an unrelated question
and compact again. Exact lookup missed and no evidence block was added.
Both the first resumed request's system text and the next summarizer's system
text still contained the quote. The positive control retained a valid summary.
The characterization preserves the append-only and lookup guarantees.
Managed sessions must additionally exclude the stale summary from both inputs.
The fixture uses `Lemieux.Providers.Scripted` throughout. It measures what
reached the provider, without making claims about how a model would answer.

## Decision for earlier sessions

A host can already register an exact selector, remember the original
writer's position and wire that selection into another session. Discovery
must work when the reader has only an authenticated task or question.
Keep the proof of a real cut for the current session. An absent message
could have been redacted. Searching for it again in a larger collection
would undo that decision.

Use a separate host-bound `Lemieux.Memory.Episodes` grant. A grant binds
one collection, permission epoch, source policy and read limits. Group
ordered, approved spans at a committed boundary. Keep occurrence time for
questions about history and use writer positions for recovery. Corrections
explicitly name the revisions they replace. A later withdrawal must leave
that relationship intact even if the correction arrived first.

Use the same backend contract for a bounded in-memory collection and a
private local journal. Persist changes before acknowledging delivery.
Only the disposable word index can be rebuilt from the collection. A
missing or unreadable journal cannot be repaired by starting with an empty
index. Storage, supervision, grouping, source consent and the independent
record of committed writer positions belong to the host.

Bind authority before ranking. Return bounded references and recheck the
exact source revisions on fetch. Charge the rendered evidence to the
existing allowance and verify the final request. A summary may help find
an episode. Only a verified original span can supply a quote. Propagate
the same references through answers, tool results and later summaries.
Invalidating by quoted text would also erase a second project's independent
decision with the same words.

## Using episodes

[Run the offline host](memory-adoption.md#run-the-offline-example) to see
an approved quote reach another session, then follow its correction,
withdrawal and recovery after restart.

For a signed-in user working on an export, give the project a dedicated
scope. The reader can find the latest approved profile without knowing the
writer session ID. The host still knows which writers can change it.
Use separate grants for writing and reading. For example, a host with a
named local collection can configure capture as follows.

```elixir
alias Lemieux.Extensions.{Continuity, SourceMemory}
alias Lemieux.Memory.Episodes

base = [backend: {Episodes.Local, MyHistory}, scope: project_scope, epoch: epoch]
{:ok, writer} = Episodes.new(base ++ [authorize: &Host.write_policy/2, tools: ["verify"]])

children = [
  {Episodes.Local, name: MyHistory, path: private_path, scope: project_scope},
  {SourceMemory.Capture,
   name: MySubscriber, store: store, episodes: writer, approve: &Host.approve_episode/2}
]

{:ok, supervisor} = Supervisor.start_link(children, strategy: :rest_for_one)
```

The approval function sees each committed boundary. Return `:skip` for
unapproved data, `{:error, reason}` to leave delivery pending, or keep an
exact span. A host can also close a task by grouping earlier entries at
the current boundary.

```elixir
{:keep, %{id: "export-profile", task: "job-17"},
 %{kind: :decision, excerpt: "For job 17 use quartz"}}

{:episode, %{id: "run-42", task: "job-17", tags: ["export"], outcome: "check-7"},
 [
   {failure_id, %{kind: :observation, excerpt: "missing column", workspace_revision: "v1"}},
   {fix_id, %{kind: :outcome, excerpt: "replay passed", workspace_revision: "v2"}}
 ]}
```

The host verifies the outcome and approves every span. Each source
belongs to one revision in this collection. Group multiple occurrences
in the same entry together. A batch has one to eight ordered spans,
each at most 4,096 UTF-8 bytes. Use `:range` for repeated text and
`:locator` for an additional reference such as a recording offset.
For external sources, set `external: true` on the writer and use the
canonical entry metadata described above. Assistant dialogue requires
one text block and, on external streams, verified assistant attribution
and `"played" => true`. Only user-authored spans can support decisions.

### Reading in a fresh session

Authenticate the reader and return a grant specific to the current
tenant, principal and project. Keep the same backend handle throughout
one lookup. Rotate the epoch when changing the grant or replacing the
collection. Check it in both the reader and its authorization callback.
Only `:allow` permits an action. The callback
receives `:search`, `:fetch` or `:references` with nil for scope access,
and `:read` with a reference for individual sources. Writer actions
are `:put`, `:summary`, `:forget` and `:prune`.

```elixir
reader = fn session_id ->
  with {:ok, opts} <- Host.history_grant(session_id) do
    ready = fn -> SourceMemory.Capture.ready?(MySubscriber, Host.committed_positions()) end
    Episodes.new(Keyword.put(opts, :ready, ready))
  end
end

focus = fn text, context ->
  case Host.active_question(text, context) do
    {:profile, task} -> {:episodes, %{task: task, kind: :decision}}
    {:export, task, first, last} ->
      {:episodes, %{task: task, tags: ["export"], from: first, to: last}}
    {:session, key} -> {:ok, [key]}
    _ -> :skip
  end
end

policy = [
  authorize: &Host.session_grant/1,
  focus: focus,
  episodes: [reader: reader, mode: :both],
  max_bytes: 4096
]

{:ok, harness} = Lemieux.Harness.assemble(harness, [{Continuity, policy}])
```

Time bounds are inclusive Unix seconds on the original occurrences.
Use the host's time zone to resolve “Tuesday”. Live status, approvals
and current instructions take priority. A host can register specific
notification IDs with `episodes: [reader: reader, trigger: &Host.trigger/2]`.
The callback gets the ID and the bound focus context. It can return an
episode query or skip. Notification text, tool results, attachment text
and transformed prompts cannot initiate a word search.

With no focus callback, automatic recall matches the original authored
words. It requires at least two terms, two thirds coverage and a margin
of 0.1 over the next episode. Equal matches abstain. Task or ID filters
can select a unique episode directly. Explicit search orders matches
by coverage, then recency, retaining source order on ties. Search hints
from `Episodes.summarize/3` require permission for every contributing
source. The hint has its own revision and generator. Its words never
supply the quote. If a hint copies the start of one passage, it adds
no terms to the episode. For example, a preview of “Yorkshire” cut at
“York” cannot make another passage match “York”.
Local word search includes code paths, module names
and arities. The automatic path abstains on mismatched identifiers,
numbers and common status, exception and measurement questions.

For explicit lookups an approved `:embedder` and a separate `:embed` grant
can suggest matches with different wording. A host can supply
`:relationships` for structured queries about names and dependencies.
The [host recipe](agent-memory.md#connect-an-application) shows both
options and the [Relations migration](agent-memory.md#migrate-a-relations-installation).
Both use the same evidence checks.

- `:automatic` exposes neither tool. Use `:tool` for explicit reads only
  or `:both` for both paths. Normal tool policy governs search and fetch
  even for automatic recall. `episode_search` returns references.
  `episode_fetch` takes a key, revision and optional radius of zero to
  three. A denied neighbor withholds the whole expansion. The grant
  caps reads at eight references and 65,536 encoded bytes, and can lower
  either limit. The shared request allowance includes framing.
- A host can supply `episodes: [reader: reader, pins: pins]` from
  `Episodes.search/3` with top-level `required: true`. An explicit batch
  is exclusive. No fallback can repair an incomplete batch. Check
  `Memory.receipt(session, request_id, "continuity.recall")` after dispatch.
  A retry must match the last confirmed delivery and the original filters.
- The transcript retains explicit tool output. The structured result
  contains only references, marked as derived. The projection checks up
  to 128 distinct prior references, withholding unverified dependents.
  A fork excludes its ancestor sessions from discovery. Same-session
  recovery still requires a verified cut.

For an enduring decision, a host can [review one user-authored
span](agent-memory.md#promote-an-approved-episode) and link it to a
durable key. Keep procedures and longer evidence in the episode store.

### Recovery and retention

Subscribe before recovering each participating writer with
`SourceMemory.Capture.recover/2`. Compare positions with the host's
independent record of committed events. If projecting to both stores, run
one subscriber per target and require **both** to be current for reads.
Keep the same barrier closed during a withdrawal until both targets
acknowledge it. Recover again after restart. Replay uses the original
approval decisions, including their disabled intervals and group boundaries.

Use the digest returned by `Episodes.put/3` or the reference's
`"episode_revision"` in a correction's `supersedes: [digest]` under the
same logical ID. If delivery order can differ from commit order, record
the approved batch's digest with `Episodes.revision/3` at commit time.
Competing revisions stay hidden until explicitly
resolved. `Episodes.forget/2` withdraws a whole revision. Withdrawing or
expiring its replacement never reactivates an older decision. Expiry
withholds reads immediately. To reclaim capacity, use `Episodes.prune/2`
with inclusive committed positions. This also withholds the retired
prefix from the managed session. A group spanning the cutoff loses all
its quotes together. An unseen, partially pruned group requires host
reconciliation. Cutoffs cover up to 4,096 origins.

Omit `:path` for volatile storage. Keep an independent withdrawal ledger
before rebuilding a volatile collection. On Unix, the local journal locks
one private directory per scope. It syncs immutable approved batches and
atomically replaces a checksummed manifest before acknowledgement.
The manifest is capped at 16 MiB and each batch at 512 KiB. Reopening
verifies all committed batches, removes abandoned writes and rebuilds
disposable word and metadata indexes. Corrupt or missing committed data
stops recovery. Treat a missing directory as data loss if the host
previously used that path. Never silently redirect to a new empty path.
The guarantee covers process interruption on a local filesystem. Power
loss, disk tampering, backup restoration and secure erasure need host
controls. Original transcripts, dispatched requests, logs and backups
have independent retention policies.
