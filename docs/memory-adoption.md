# Add memory to an embedding host

A user selects amber for job 17, then corrects the choice to quartz.
Another project also has a job 17. The host knows which project is open,
which submissions were approved and when the correction committed.
Lemieux can then supply the original quote in a later session and withhold
it once the user withdraws it.

## Run the offline example

From a checkout on macOS or Linux, use the pinned toolchain. Initial setup
needs network access for tools and dependencies. The example itself uses
`Lemieux.Providers.Scripted` and needs no API key, encoder or model service.

```sh
mise install
mise exec -- mix deps.get
mise exec -- mix run examples/episodic_memory.exs
```

The [example host](https://github.com/houllette/lemieux/blob/main/examples/episodic_memory.exs)
owns its supervision tree, a JSONL transcript store and an episode journal.
It stops the sessions, subscribers, providers and stores and removes the
temporary directory. Each run starts fresh.

1. Session A submits an approved field. Its subscriber receives committed
   entries. No memory tool is available. The host checks readiness against
   the last committed position in A's transcript.
2. Session B asks to finish the export. The host supplies the active task.
   The script checks the dispatched quote, its entry ID, byte range, source
   revision and delivery receipt. The scripted reply repeats the decision.
3. A correction commits before the host approves its predecessor. Optional
   recall adds zero bytes during that gap. After restart and recovery, the
   host expands the new reference with `Episodes.fetch/3`. B resumes with
   quartz. Its earlier answer containing amber is withheld.
4. An unrelated question, the other project and a session with memory off
   receive no evidence. The host compacts B with quartz in its summary.
   After withdrawal and another restart, neither revision reaches B or
   the next summarizer. Requiring the withdrawn reference blocks dispatch.

The last step intentionally logs `required memory unavailable (stale)`.
Success ends with `Withdrawal survived restart. Required lookup stopped
before dispatch.` The script checks that the provider received no request
for that lookup. Run `scripts/check_package.sh` to exercise the same script
from a local consumer of the unpacked Hex build. The
[1.7.0 qualification](https://github.com/houllette/lemieux/blob/main/docs/qualification/2026-12-29-memory/README.md)
repeats the example and the compatibility tests in a clean consumer
that resolves the published package from Hex.

## Choose what to enable

An existing host can upgrade without mounting anything new. Keep the same
transcript store, identity mapping, authorization callbacks and tool catalog.
Choose the smallest policy that satisfies the task.

| Need | Host configuration |
| --- | --- |
| No memory | Omit memory extensions and subscribers. Transcripts, ordinary resume and any host-supplied instructions retain their own lifetimes. |
| Model-selected saves | Mount `Lemieux.Extensions.AgentMemory` with `mode: :session` for a transcript checkpoint or `mode: :project` with a private directory or existing `memory:` grant. |
| Fixed, read-only job inputs | On project memory set `access: :read_only`, `required: true`, `recall_keys: [...]` and `context_only: true`. This adds no tool or command. |
| A known event and exact key | Keep the [registered selector](https://github.com/houllette/lemieux/blob/main/examples/source_memory.exs) with `Lemieux.Extensions.SourceMemory`. |
| Managed summaries and session recall | Mount `Lemieux.Extensions.Continuity` with `authorize:`. Add [passive capture](session-continuity.md#host-contract) and `focus:` or exact keys for approved sources lost to a cut. |
| Earlier sessions | Add [episodes](session-continuity.md#using-episodes) with a current reader grant. Choose `:automatic` for no new tools, `:tool` for explicit search and fetch, or `:both`. A host can also expand pins directly. |
| An enduring decision | [Review and promote](agent-memory.md#promote-an-approved-episode) one user-authored span explicitly. Enroll a private link journal once and route every reader, writer and retention job for that scope through the managed grant. |

To retain the model-selected tool with continuity, move its existing
options under `agent_memory:` on the single `Continuity` mount. Separate
mounts conflict. A focus callback can skip unrelated or ambiguous input.
Omitting focus with automatic episodes enables word matching. Exact
batches take priority. Require a complete set when a missing source
would make the work unsafe.

[CLI defaults](agent-memory.md) stay unchanged. New standard interactive
sessions use session memory. Headless runs default to off. Keep explicit
opt-outs, restricted catalogs and [named-agent grants](agent-memory.md#named-agents)
when resuming. A new personal default grants no additional tools to a
saved reduced catalog. A required permission that cannot be honored
should stop the job.

## Enroll a scope and recover history

1. Authenticate the caller. Bind tenant, principal, project and permission
   epoch before search or expansion. Keep separate write and read grants.
   Check per-source access and rotate the epoch when permissions change.
   Obtain current job status and action approval from the host.
2. **Start at opt-in.** Record each writer's committed position at
   enrollment and the intervals when capture is disabled. Persist the
   host decision by origin, stable entry ID and revision. A replay can
   visit the whole transcript. Return `:skip` for older or excluded entries
   unless a separate, explicit backfill approved that occurrence. Keep
   processing withdrawals while admission is disabled.
3. Start the collection before the subscriber. Subscribe to each live
   writer before calling `Capture.recover/2`. For a resumed writer,
   recover its prefix before the first new request. Check
   `Capture.ready?/2` against **all** committed writer positions, including
   skipped events. The example reads a tiny, linked transcript. A production
   host should keep a bounded, independent position ledger. Older unlinked
   transcripts use physical positions starting at zero.
4. Withhold reads while any projection is incomplete. A pending correction
   needs an error from the approval callback. Skipping it would acknowledge
   the event and leave the previous decision available. On restart,
   reattach subscribers and recover the same origins. For two projections
   require both to catch up and both to acknowledge withdrawal.
5. Backfill only with verified original authorship, byte ranges, ordering
   and the complete correction and withdrawal history. Restore tombstones,
   inclusive cutoffs and supersession edges before opening reads. Use
   `Episodes.revision/3` to identify an approved predecessor even if the
   correction arrives first. If a group crosses a prune cutoff or a gap
   cannot be reconciled, leave it unavailable. Never reconstruct consent
   from the latest transcript text or a generated summary.

Existing v1 scoped documents remain readable in place. Keep the same
`c:Lemieux.Memory.Backend.transact/3` implementation and opaque scopes.
Reading does not convert records to episodes or infer promotion links.
A missing or corrupt store must stay unavailable. An empty replacement
could lose the only evidence of a withdrawal.

## Bound and verify disclosure

- A continuity lookup defaults to 150 ms and 2,048 added bytes, or 16,384
  bytes for explicit inputs. The maximum is 65,536 bytes. `max_tokens:`
  budgets one token per added byte. For a cost ceiling set both
  `max_cost_usd:` and `input_usd_per_million:`. The tightest limit applies.
- An episode holds up to eight ordered spans of at most 4,096 bytes each.
  A read returns up to eight references or expansions within 65,536 encoded
  bytes. Local collections default to 4,096 revisions including withdrawals.
  Decisions keep their separate [v1 limits](agent-memory.md#capacity-decision).
- Optional misses, denial, timeouts and stale references add zero bytes.
  Required inputs must all survive preparation and fit the budget. A
  failed required lookup stops the affected request with `:hook_failed`.
  A retry can only reuse evidence confirmed on the previous dispatch and
  still authorized. It cannot substitute a newer answer.
- Check `Lemieux.Memory.receipt(session, request_id, "continuity.recall")`.
  Inspect `delivered`, source identifiers, outcome, `added_bytes` and
  `latency_us`. A later hook can remove a proposed quote. Count delivered
  bytes separately from estimates. Use [session usage](embedding.md#watching-one)
  for reported tokens and charges. Keep unknown costs visible. Avoid logging
  excerpts, prompts or sensitive identifiers.

The [offline comparison](https://github.com/houllette/lemieux/blob/main/examples/agents/standing/MEASUREMENTS.md)
and [recorded results](https://github.com/houllette/lemieux/blob/main/examples/agents/standing/episode-results.json)
found 8/12 automatic hits for local episodes. The matcher withheld evidence
on all eight negative controls. Experimental ranking and extraction each
added one irrelevant quotation without improving automatic recall.
Both remain outside the default path. An
[optional AgentMemory encoder](agent-memory.md#search-by-topic) can see
queries and authorized records. Obtain separate consent and budget for
calls, time and unknown charges. Version caches by scope, epoch, source and
encoder. Recheck authority before publishing or using results.

## Retention and rollback

Configure a [custom compaction strategy](compaction.md#choosing-a-cut)
before mounting continuity. Keep its projection around both ordinary
requests and summarization. Old summaries without verifiable provenance
are withheld. A managed summary can also disappear in full when one
source expires. A custom path that injects its own cached summary bypasses
those checks. Test both dispatches before resuming a sensitive session.

Set `expires_at` in Unix seconds for an episode. A durable decision's
`ttl_seconds` runs from the original source timestamp. Promotion takes the
earlier applicable expiry. Expiration stops recall. Pruning reclaims space
and preserves cutoffs.
[Local journals](session-continuity.md#recovery-and-retention) require
private Unix storage. They support process recovery. Plan separately for
power loss, backup consistency and erasure. Volatile collections need an
independent withdrawal ledger. Forgetting changes future recall. Original
transcripts, earlier provider requests, logs and backups require separate
retention and deletion policies.

To roll back, pause writers and dispatch. Reconcile pending promotions
and preserve the latest stores, links, approvals, corrections, tombstones
and cutoffs together. Keep partially indexed scopes closed. An older
reader unaware of promotion links must lose access to those scopes.
Never restore a pre-withdrawal snapshot to regain compatibility.

Before removing continuity, start a fresh session or call
`Lemieux.Session.clear/1` on the idle session while the policy still applies.
Simply removing the extension can expose a historical summary on resume.
A clear keeps the transcript and memory checkpoints. Check the target
reader's [schema support](transcript-compatibility.md#compatibility-rules)
and verify the next ordinary request and the next summarizer with
scripted input. If the reader cannot enforce the current restrictions,
leave it disconnected from the affected history.
