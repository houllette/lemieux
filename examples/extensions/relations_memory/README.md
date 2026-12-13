# Passive project memory with Relations

An Elixir host can mount `RelationsMemory` to carry a source-backed decision
into a fresh Lemieux session. A request about an old term can retrieve the
correction and its current citation. The agent needs only its task. The host
chooses the project, the graph and which evidence may leave the transcript.

## Run the experiment

From the Lemieux checkout, run `scripts/check_example.sh relations_memory`.
The example uses an embedded Relate database and a scripted provider on macOS
or glibc Linux (arm64 or x86-64). The initial build downloads dependencies and
the checksum-pinned native library. The experiment runs locally with tools
disabled for the recall task. Print its comparison with:

```sh
cd examples/extensions/relations_memory
mix deps.get
RELATIONS_MEMORY_REPORT=1 mix test --seed 101
```

The fixture stores an original queue setting, a later correction and an
unrelated garden observation in separate sessions. Two fresh sessions receive
the same backoff task, scripted response function and request limits. The
provider's output depends on the text it actually received. A third session
gets an unrelated task with recall enabled. The tests resolve the correction's
citation to the exact entry and verify the digest.

In one macOS arm64 run, the enabled task returned `profile=quartz`, added
385 canonical input bytes and took 4,742 µs end to end, including 1,341 µs
of capture, lookup and private evidence storage. The disabled task returned `profile=unset` in 2,945 µs.
The unrelated control received zero additional input. Neither enabled request
selected the obsolete setting. The byte count is also Lemieux's conservative
token estimate. Timing varies by machine and these scripted results measure
request preparation and fixture behavior. Provider-billed tokens and live-model
efficacy require a separate experiment.

## Mount it in a host

This project pins the Relations revision that implements source-backed
decisions. It is a separate Mix application. In a host that selects it, start
a store manager in your supervision tree and install the lexical search schema
when provisioning each project graph:

```elixir
children = [
  {Relations.Stores, name: MyApp.Graphs, root: graph_dir, max_open: 4,
   relatex_options: [statement_timeout: 500, max_in_flight: 8]},
  {Lemieux.Supervisor, name: MyApp.Agents}
]

# After the supervisor starts, provision the host-authorized project.
{:ok, graph} = Relations.Stores.open(MyApp.Graphs, project_id)
:ok = Relations.Recall.install(graph)
```

On each request, the host's authorization callback must authorize reading
this session's transcript, writing its approved entries to the project and
reading **all** retained decisions in the returned graph. Use a distinct store
for each authorization boundary. Return a project ID and a policy revision
that changes whenever access, redaction or retention changes. Both are public
identifiers that can be recorded in the transcript. For example:

```elixir
authorize = fn context ->
  with {:ok, project_id, policy_revision} <- MyApp.Access.recall_scope(context.session_id),
       {:ok, graph} <- Relations.Stores.open(MyApp.Graphs, project_id) do
    {:ok, project_id, policy_revision, graph}
  end
end

store = Lemieux.Store.JSONL.new(sessions_dir)
receipts = Lemieux.Store.JSONL.new(private_receipt_dir)
{:ok, harness} =
  Lemieux.Harness.assemble(Lemieux.Harness.new(), [
    {RelationsMemory, store: store, receipts: receipts, authorize: authorize, capture: &MyApp.Capture.approve/2,
     timeout_ms: 1000, token_budget: 1024}
  ])

{:ok, session} =
  Lemieux.start_session(supervisor: MyApp.Agents, store: store, harness: harness,
    model: model, provider: provider)
```

The application supplies `MyApp.Access` and `MyApp.Capture`. The capture
callback receives the originating session ID and a committed user or
tool-result entry. Return `:skip` for ineligible material (including outputs
of any host-supplied recall tools). To keep an approved passage, return
`{:keep, redacted_text, nil}`. To make a passage support a searchable
decision, return `{:keep, redacted_text, %{id: revision_id, subject: subject}}`.
A correction adds `supersedes: old_revision_id`. IDs and redaction must be
stable on redelivery. The callback can limit tool names, source age and fields.
Only its returned text and the stable evidence metadata enter the graph. The
example uses deterministic local rules for capture and lexical retrieval.
The host can run its own extraction separately and record decisions through
the same Relations recipes. Personal and project memory files continue to be
managed by the workspace extension.

Each prepare hook catches up its own transcript from its last acknowledged
sequence. It checkpoints each eligible entry independently so a timeout midway
through a backlog preserves earlier progress. An interrupted session can also be caught up by a host-owned
subscriber or recovery job. After authorizing the source and graph, call
`RelationsMemory.Capture.catch_up(store, session_id, graph, cursor, policy)`
with `-1` initially, and persist the returned cursor after success. If the
worker dies after the graph commit but before acknowledgement, replay writes
the same immutable evidence. A fork processes entries after its fork marker.
The original transcript is caught up under its own grant. Original session
IDs, entry IDs, content revision hashes and available fork lineage remain
resolvable. Supply a separate host-private store for receipt bytes. Each host owns retention
and deletion for its graphs, transcripts, private evidence and subscriber checkpoints. When expiring source data, expire its graph and
receipt copies as well and change the policy revision before admitting
another request.

## Add vector recall

Start with a **fresh** project graph. Existing passages are immutable.
Replay approved source entries into the new graph under a new policy epoch.
Keep the old graph until the new one has passed a retrieval comparison.

```elixir
encoder = Lemieux.Embeddings.local("all-minilm:22m")
:ok = RelationsMemory.install(graph, encoder, 384)

query = fn
  %{type: :user, payload: %{"text" => "Configure the retry policy"}} ->
    "delays between delivery attempts"
  _ -> nil
end

{:ok, harness} = Lemieux.Harness.assemble(Lemieux.Harness.new(), [
  {RelationsMemory, store: store, receipts: receipts, authorize: authorize,
   capture: &MyApp.Capture.approve/2, query: query, embedder: encoder,
   min_vector_score: 0.8, timeout_ms: 10_000}
])
```

Install the model on a trusted loopback server separately. Vector mode
requires a query callback even when the host already redacts capture.
Authorize both the returned phrases and approved capture text for the
encoder. Return `nil` when the request is ambiguous or contains material
the encoder may not see. A host can also use `Lemieux.Embeddings.new/2`
with a callback and a revision-specific identifier.

The example encodes approved passages before opening the graph transaction.
A failed document batch leaves that entry unacknowledged. The graph binds
the encoder ID, and a different or missing encoder cannot append to it.
Provision a new graph when changing weights, preprocessing or dimensions.
The lexical index receives `Lemieux.Memory.search_terms/1` terms so a word
like “the” alone cannot trigger recall. A phrase with no terms is skipped.
The encoder receives the approved phrase with its original wording.

Calibrate `min_vector_score` against the graph's native score for each
model. In a local three-passage check a question about a failed callback
retrieved a corrected webhook policy at 0.60 with MiniLM and 0.78 with
Nomic. The default 0.80 abstained with both models. Neither tuned setting
added evidence on a cooking question. This small check illustrates the
tradeoff. Validate on separate prompts before lowering the cutoff.

Relations fuses lexical and vector rankings, then follows supersession
links to the current decision. A retry checks the model and grant before
reusing the preceding evidence. Receipts record the encoder identifier
and the number of encoder calls. With the lexical setup that count is zero.

## Selection and receipts

By default the newest eligible user task or tool observation supplies a lexical
query (up to 512 characters). A host can pass `query: fn entry -> ... end` to
extract a search phrase or return `nil` to skip lookup. The search considers
up to five current decisions and bounded excerpts, excludes the triggering
entry and fits whole citations within the configured byte-based token budget.
It adds the selected material as a labeled, request-local user message before
the conversation. The system prompt and stored user messages retain their
original text. Request snapshots, derived excerpts and receipt documents
never enter the capture callback.

A `relations.memory` extension document in the conversation records the
trigger, outcome, scope and policy revision, lookup latency, conservative
input cost and an opaque reference to the private evidence. The separate
receipt store holds selected decision IDs, source revisions and the exact
rendered text. It also holds the evidence for digest-only sessions. Inspect
these two pieces from trusted host code:

```elixir
{:ok, %{value: prepared}} = Lemieux.Session.document(session, "relations.memory")
{:ok, evidence} = RelationsMemory.Receipts.read(receipts, prepared)
```

Each dispatch snapshot hashes the final role and payload of the marked
request-local entry after all request transforms. Pair the preceding receipt
with the request snapshot and call
`RelationsMemory.Receipts.delivered?(prepared, snapshot.payload)` to establish
that those exact bytes reached the provider. A later hook can drop, rewrite
or deny a proposed selection. A receipt alone establishes preparation.
The request ID must match even when a retry sends identical bytes. Older
receipts without request IDs can still be inspected but no longer verify
delivery or permit automatic reuse.
Retries reauthorize, match the prior dispatch to its prepared receipt, and
reload the original bytes under the same grant and current budget. Past
excerpts reside outside the conversation transcript, so compaction, a resumed
session and a custom provider cannot redispatch them through old receipts.
Cancellation stops the pending worker. Capacity, timeout and an unavailable
graph leave an outcome and an ordinary request with no recalled context.

The pinned Relations revision supplies single-store lexical/hybrid search,
source revisions, corrections and bounded workspace owners. Cross-store
catalog routing over closed stores is pending upstream. This example opens
only the project supplied by the host. [Relations recipes and ownership](https://github.com/houllette/relations/tree/2a54f6518c8512ed82484d557ebd806abca99358)

## Cold lookup with a host directory

For a small fixed deployment the host can route without a graph catalog.
`RelationsMemory.Route.open/4` takes a manager, a list of
`{project, store_id, required_terms}` tuples, the verified project and
grant epoch, and `context.recall_trigger`. Use globally unique, public
store IDs. Filter the directory by the verified project before matching
terms. Open only a single unambiguous match. Use a capture callback that
always returns `:skip` on this read path. Keep capture on a fixed,
separately authorized store. Change the epoch whenever the directory or
grant changes. The host coordinates safe closes.

The cold test first closes three provisioned graphs, including an archive
and another project's matching graph. The fresh backoff task starts with
only the project and the host directory. With `max_open: 1` it selected
`current`, supplied the corrected quartz citation and added 385 bytes.
One macOS arm64 run spent 8,740 µs routing and opening, 14,172 µs in total
preparation and 48,451 µs end to end. An ambiguous or unrelated task
selected nothing. A busy slot returned `capacity`. The route uses
preassigned terms. Discovering or ranking unknown closed graphs still
requires an upstream catalog.

## Keyed memory for an embedding application

This separate Mix project supports the pinned Relations commit
`2a54f6518c8512ed82484d557ebd806abca99358` and Relatex 0.3.0 with this
Lemieux checkout on the platforms above. Other combinations are untested.
Use a dedicated `Relations.Stores` manager in your host supervision tree.

```elixir
{:ok, owner} = Relations.Stores.start_link(
  name: MyApp.MemoryGraphs, root: private_graph_root, max_open: 4,
  relatex_options: [statement_timeout: 500, max_in_flight: 8]
)

{:ok, target} = Lemieux.Memory.new(
  scope: {:agent, verified_identity},
  backend: {RelationsMemory.Backend, MyApp.MemoryGraphs},
  authorize: policy
)
```

Use the grant with `Lemieux.Memory` or pass it as `:memory` to
`Lemieux.Extensions.AgentMemory`. The scope hash selects one graph.
A private `LemieuxMemory` node holds a versioned, checksummed document
with the same key, revision and cleanup limits as the local project
backend. One owner serializes reads and edits through Relatex transactions.
This design rewrites the bounded document on change. It keeps withdrawable
text out of immutable Relations passages and their search index. The host
owns protection, backups, physical data retention and availability.
Capacity returns `{:error, :busy}`, connection failure returns
`{:error, :unavailable}` and an absent key returns `{:error, :not_found}`.
Required recall blocks dispatch on any of these outcomes. There is no
automatic fallback to another graph or directory.

### Migrate a transcript-backed decision

Pause writers, drain delayed deliveries and start with an empty graph.
Select the same scope and TTL policy on both grants. The host verifies
the original session identity, consent and the exact allowed redacted span.

```elixir
{:ok, [row]} = Lemieux.Memory.recall(local_grant, ["press"])
{:ok, ^row} = RelationsMemory.Migration.copy(transcript_store, target, row)
{:ok, [^row]} = Lemieux.Memory.recall(target, ["press"])
```

The copy rereads the source and checks the revision and expiry. Advance
a durable host cursor only after the graph commits. The test kills a
worker before acknowledgement, reopens the graph and retries the same
row. A withdrawn source cannot be redelivered to restore the decision.
The active-row migration omits historical tombstones and the local prune
cutoff. Retire the old queue at cutover. To preserve that history or
operator-only records, replay the host's original ordered write and
withdrawal log instead. Verify every required batch before switching readers.
Stop the example manager with `Supervisor.stop(owner)`.

### Comparison

The report command above also runs the same contract on both grants.
In one macOS arm64 run, both returned quartz, withheld it after revocation
on retry and completed all 20 warm reads. The local record occupied 462
bytes and the closed graph files occupied 2,872 bytes. First reads took
870 µs locally and 8,694 µs reopening the graph. Warm means were 608 µs
and 191 µs respectively. These are single-record observations under test
load, with logical file sizes and no throughput or uptime claim. Prefer the
local backend for a standalone CLI. The graph adapter is useful when the
host already operates a Relations store manager.
