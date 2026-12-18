# Decision record for session continuity

Accepted for [tiered memory, first milestone](https://github.com/houllette/lemieux/issues/307).
An embedding host can retain a constraint it has approved and later furnish
the original citation. It must also be able to withdraw that evidence from a
summary. Both operations must work offline.

## Where the evidence belongs

| Lifetime | Contract | Boundary |
| --- | --- | --- |
| Working input | `Session`, `Request`, `Session.Document` and `Compaction` | Keep the live task, current instructions and recent messages. A cut changes the projection. It preserves the transcript. |
| Session | `Lemieux.Extensions.Continuity` over `SourceMemory.Capture`, `SourceMemory.Index` and session `Memory` checkpoints | Keep approved spans and dependencies of derived summaries. Restore exact citations after a real cut. |
| Earlier sessions | Reserve `Lemieux.Memory.Episodes` and a separate episode backend for the next milestone | Search authorized references and expand verified spans on demand. No episodic store or ranking in this decision. |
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

The proposed mount for a passive session is

```elixir
children = [
  {Lemieux.Extensions.SourceMemory.Index, name: MyIndex, path: private_path},
  {Lemieux.Extensions.SourceMemory.Capture,
   name: MyCapture, index: MyIndex, store: store, approve: &Host.approve/2,
   tools: ["read"]}
]

{:ok, harness} =
  Lemieux.Harness.assemble(base, [
    {Lemieux.Extensions.Continuity,
     capture: MyCapture, authorize: &Host.authorize/1, focus: &Host.focus/2}
  ])
```

- Supervise the index and subscriber in the host. Pass the subscriber pid to
  the session. Live capture uses committed `{:entry, entry}` events. Subscribe
  before recovery. Reconcile lost delivery with `Capture.recover/2`, then
  check `Capture.ready?/2` against the writer's committed position. A cursor
  acknowledges a contiguous prefix, including explicit skips. On a gap,
  policy error, capacity error or interrupted write, affected reads wait for
  recovery or abstain. Unsubscribe and release the cursor on detach.
- Approval receives the origin and committed entry. Return `:skip`,
  `{:error, reason}` or `{:keep, scope, attributes}`. Keep approval stable on
  replay. Record consent changes and disabled intervals in host policy so a
  rebuild cannot admit previously skipped text. Corrections name the displaced
  entry IDs. Withdrawal leaves a tombstone. A volatile projection needs an
  independent durable withdrawal ledger before it can be rebuilt.
- External streams use the same immutable entries. The host reconciles fragments
  and supplies a canonical ID, commit sequence, occurrence time and verified
  attribution. Arrival order and timestamps cannot resolve corrections. Only
  original authored UTF-8 byte ranges support decisions. Attachments, synthetic
  prompts, interim speech, unplayed output, assistant messages and summaries
  confer no user authority. A successful allowlisted tool can support an
  observation tied to a workspace revision. Read current job status from the
  host. Historical observations cannot authorize actions.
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

Charge added encoded bytes, a conservative token bound and a host-priced cost
bound under one deadline. The session's ordinary admission checks still apply
to the final request. Optional failures add zero bytes. Receipt persistence
failure denies dispatch. Check the preparation receipt against the final
request's audited digests with `Memory.receipt/3` or
`SourceMemory.delivered?/2`. A proposal can be removed by another hook.
Record identifiers, revisions, outcome, latency and size without excerpts.

Revocation applies at the next request's validity check, including a retry.
An already dispatched provider request cannot be recalled. Wrap the existing
compaction strategy to check the visible tail and the previous summary for
ordinary requests **and** the summarizer. Keep a bounded manifest with each
managed cut, including inherited dependencies, policy, generator, request
and source revisions. Withhold an unverifiable summary in full. Revalidate
saved inputs after backoff and check again before accepting a late result.
Leave original transcripts, prior requests, answers, logs and backups under
their own retention controls.

## Alternatives and compatibility

A preparation hook alone misses the summarizer. Invalidating every summary
after every edit destroys unrelated work. Matching words in generated prose
misses paraphrases. Track the inputs to derivation instead. Keep any new
compaction callback optional and independent of memory policy. A host that
removes the extension returns to the original projection semantics, including
historical summaries. Clear the context or start a fresh session before a
rollback if that history cannot be disclosed.

Keep CLI defaults, existing `index:` and `approve:` callers and the version 1
`Memory.Backend.transact/3` document unchanged. Its transaction serializes a
bounded scope document, with 32 session or 128 durable keys, 512 bytes per
quote and 64 revisions per key. A growing collection of episodes would
exhaust those slots and make every search rewrite a decision document.
The future episode backend should instead append idempotently, return
bounded authorized references on search and fetch exact pinned spans or
return an error. Keep the current source index limits of eight claims per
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
