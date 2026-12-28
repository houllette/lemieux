# What reached the next session?

The [offline report](episode-results.json) measures the evidence a scripted
provider actually received. On the held-out questions, local episodes
supplied the right citation on 8 of 12 answerable turns and correctly
withheld evidence on all eight negative controls. The earlier word policy
had one false recall. The two scripted background experiments still make
that mistake. Keep both disabled.

[Approved aliases and an on-device encoder](#coding-tasks-and-explicit-search)
helped different queries. [Relationships](#relationship-questions) helped
follow changes across names. Simple in-memory maps matched the native
graph on this small fixture.

## Repeat the comparison

From the repository root with [the pinned tools](../../../.tool-versions)
and dependencies installed, run the commands below. No API key, model
download, local service or live evaluation is involved.

```sh
export MIX_ENV=test LMX_CONFIG=none ERL_FLAGS='+S 4:4'
mise exec -- mix run examples/agents/standing/search_report.exs
mise exec -- mix run examples/agents/standing/search_report.exs --episodes --output /tmp/episodes.json
mise exec -- mix run examples/agents/standing/search_report.exs --episodes --compare --compact --output /tmp/comparison.json
```

The first command runs the separate [decision-only control](search_report.exs)
introduced at `84725c8`. The current word matcher delivered 17/36 automatic
hits, 26/26 correct abstentions, 22/36 explicit top-three hits and 6,758
added bytes. A standing rule about production releases cannot answer when
the last release happened.

The second command runs four policies. Add `--compare` for two more.
Omit `--compact` to include per-question citations, selections and
shortlists. Every run has its own temporary stores. The checked-in compact
file records the six policies on macOS 27.3 arm64, OTP 29.2, Elixir 1.20.5
and four schedulers. Compare outcomes using the split, size, chronology
digest, phase and mode. Times, live checkpoint IDs and VM memory vary.

## What the experiment covers

[Seed 315](episode_corpus.exs) fixes a development history and a separate
validation history. Freeze the word thresholds before looking at validation.
A writer commits 12, 48 or 120 entries. Each history adds a second project
with an overlapping job number and a correction from a different session.
The larger sizes add distractors, without adding independent questions.
The digest covers keys, entry bytes, origins, event kinds, the schedule,
questions and labels. A live checklist scenario uses a separate real cut,
reconnect and withdrawal in every batch.

The host withholds a delayed correction until capture catches up, retires
a separate source, stops the reader and reopens its store. Cold means the
first batch after reopening and recovery. Warm repeats the same questions
against that reader. Neither phase flushes OS caches. Fresh question
sessions prevent a prior answer from solving the next question.

| Policy | Automatic hits / 12 | Explicit top 3 / 11 | Correct abstentions / 8 | Corrections / 2 | Selected / delivered | Added bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Off | 0 | — | 8 | 0 | 0 / 0 | 0 |
| AgentMemory | 7 | 6 | 8 | 2 | 7 / 7 | 2,727 |
| Session continuity | 1 | — | 8 | 0 | 1 / 1 | 395 |
| Local episodes | 8 | 7 | 8 | 2 | 8 / 8 | 7,150 |
| Scripted ranking | 8 | 7 | 7 | 2 | 9 / 9 | 8,101 |
| Scripted extraction | 8 | 8 | 7 | 2 | 9 / 9 | 8,101 |

These are validation results per batch. Counts stayed the same at all
three sizes and on both passes. Automatic hits require the exact original
entry, revision and quote on final dispatch. Eleven answerable questions
cross sessions. The twelfth resumes a compacted checklist. All enabled
policies can restore that checkpoint. Only AgentMemory and episode policies
search across sessions. AgentMemory has approved durable decisions.
The session policy has a session index and an authenticated local checkpoint.
Episode policies also have a dated tool outcome. The explicit metric covers
only the eleven cross-session positives for policies with that lookup.

The four paraphrases account for all four automatic episode misses. Both
background experiments answered a request for parcel label statistics
with a label preference. The default word matcher abstained. An ambiguous pair, denied and withdrawn entries,
unrelated work, another project, a task switch and a request for live
status make up the other negatives. A perfect abstention count alone
would also reward turning memory off.

[The audit](episode_audit.exs) checks the actual provider input, durable
request digest, system prompt, delivery receipt, cited source and observed
byte and token deltas. A decision citation must point to a user entry
recorded as a decision. A matching quote and digest from a tool outcome
cannot satisfy that check. It also fails on forbidden text, unverified
pins, extra copies, excessive input or an unexpected request count. A later hook strips
selected evidence in one control. Others revoke access between selection
and expansion, reduce the allowance to one byte and revoke during backoff.
The first summarizer must see the checklist source. After withdrawal the next
summarizer and ordinary requests must see neither that source nor a managed
summary derived from it. The scripted timeout in each batch is intentional.

Across all 72 batches, 408 scored automatic citations verified and none
were stale. Each batch made 35 scripted calls including controls and cuts.
The 36 pre-capture probes are counted separately. Neither scripted provider
replies nor any other step called a hosted model. This measures selection
and delivery. It gives no human answer-quality estimate, tokenization
measurement, production load profile or evidence about a real encoder.

## Timing and resource observations

All durations below are microseconds. These are the 120-entry validation
runs. CPU is VM runtime in milliseconds over the whole cold batch. Store
bytes exclude the transcript. Optional caches are in memory.

| Policy | Cold retrieval p50 / p95 | Warm retrieval p50 / p95 | Cold CPU ms | Store bytes | Cache bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| Off | 0 / 0 | 0 / 0 | 41 | 0 | 0 |
| AgentMemory | 13,054 / 15,471 | 12,901 / 13,755 | 606 | 57,787 | 0 |
| Session continuity | 76 / 103 | 68 / 80 | 50 | 58,292 | 0 |
| Local episodes | 197 / 369 | 139 / 296 | 49 | 91,927 | 0 |
| Scripted ranking | 5,229 / 5,441 | 5,207 / 5,323 | 187 | 91,927 | 621,984 |
| Scripted extraction | 4,280 / 4,445 | 4,411 / 4,547 | 161 | 91,927 | 74,280 |

- Capture measures delivery to the memory policy through acknowledgement.
  Lag starts at transcript commit and includes the delayed probe.
  The paired cold and warm rows share one capture sample. Episode capture
  p50/p95 was 632/762 and lag p95 was 762. Capture-off samples
  measure the no-op.
- Retrieval uses the preparation receipt plus any host selection and
  revalidation. A missing receipt contributes zero. Explicit timing
  includes expansion and the same optional selection. Turn timing covers
  the whole scripted turn including optional selection. Percentiles use
  nearest rank. Reopen and batch times are separate.
- The file includes VM memory before and after each batch, cumulative
  transcript bytes and ETS cache sizes. VM-wide observations include
  unrelated runtime activity and garbage collection. Input bytes are
  measured on neutral model requests. Admission tokens use the conservative
  one-token-per-added-byte estimate. Provider token counts are unknown.
  The offline price is zero. Reservations are upper bounds, never usage.

For the next comparable run, aim for at least 9/12 automatic hits, 8/11
explicit hits, 2/2 corrections and 8/8 correct abstentions. Require every
citation to verify, zero stale delivery and the same 2,048-byte cap.
Aim for local p95 under 5 ms for retrieval and 10 ms for capture lag at
these sizes. These are proposed review targets with headroom for the
observed spread. Ordinary tests enforce deterministic safety properties
and leave timing comparisons to repeated measurements.

## Background work decisions

Only `--compare` starts the [host queue](episode_queue.exs). Each policy
gets two workers, 158 waiting slots and up to 160 attempts. Each attempt
reserves 10 seconds including queue delay, 4,096 tokens and zero dollars.
The host's consent check covers the operation, scope and epoch before
disclosure. The [job](episode_work.exs) checks each pin again at dispatch,
publication and use. Keys include the binding, operation, version and
source revisions or query digest. Work never writes to a decision store.

The driver prepares an optimistic ready cache, including the pre-registered
questions for ranking. It drains the queue outside the request. Cold
batch times include that preparation. Warm runs recheck the inputs and
reuse completed work. The bounded selector gets 150 ms, never joins a
worker and falls back to the shipped word matcher on missing, stale,
invalid or late results. Retries can reuse only delivered pins.

- **Defer ranking.** The scripted `Lemieux.Embeddings` callback hashes
  four-character term prefixes into 256 dimensions. The ranker uses the
  better of word coverage and cosine similarity above the existing 0.30
  search floor. It gained no automatic or explicit hit. Cold preparation
  took 18,081 µs for 118 approved documents and 19 questions. Even with
  results ready it increased retrieval time and CPU use.
- **Defer extraction.** A separate script keeps at most four long terms
  already present in each source. Their prefixes can supplement exact
  matches. The script added one explicit match for the inventory schedule,
  with no automatic gain and one extra false recall. Cold preparation
  took 17,127 µs for 118 documents. A single shortlist gain does not
  justify this extra path on such a small validation set.

The queue reports safe reason counts, lag, completion time, reservations,
input bytes, metered usage and unknown amounts separately. A cancelled
queued job makes no call. Unpriced attempts retain their reservation.
A broken upper bound closes admission. Never assume cancelling a worker
cancels a provider's bill. No billing integration is exercised here.

### Trying an approved local ranker

Use a fresh private directory and run from an offline Mix script. The
callback receives normalized query terms and an optional vector. Each
candidate contains an authorized pin, normalized terms and a validated
vector or keyword list. It receives no labels. Return at most one
automatic pin and three distinct explicit pins drawn from those candidates.

```elixir
Code.require_file("examples/agents/standing/episode_report.exs")

Standing.EpisodeReport.run(private_directory,
  modes: [:episodes, :ranking],
  splits: [:development],
  ranker: fn query, candidates ->
    Host.rank_approved(query, candidates)
  end
)
```

Use `Standing.EpisodeCompare.rank/2` as a reference. Keep the callback local
and side-effect free. Freeze its policy before repeating with
`splits: [:validation]` in another fresh directory. A new provider or
corpus needs its own consent, exposure limits, budgets and evaluation.

## Coding tasks and explicit search

The [local report](local-recall-results.json) adds a separate coding history
to the existing validation questions. Repeat it in the same environment as
above. The first invocation runs the word and alias checks anywhere. The
second also uses Swift and an already installed macOS English sentence
embedding. It fails if that model is unavailable.

```sh
mise exec -- mix run examples/agents/standing/local_recall_report.exs
mise exec -- mix run examples/agents/standing/local_recall_report.exs --on-device --output /tmp/local-recall.json
```

Each row describes one 120-entry batch. Counts repeated on the warm pass.
All six policies verified every citation, selected both corrections, and
abstained on all eight automatic negatives. The coding controls include
changed arity, a different path, competing invoices and another job number.

| History and policy | Automatic hits / 12 | Explicit top 3 / 11 | Added bytes | Cold / warm explicit p95 (µs) |
| --- | ---: | ---: | ---: | ---: |
| Validation, words | 8 | 7 | 7,150 | 224 / 254 |
| Validation, words and vectors | 8 | 9 | 7,150 | 384,242 / 385,130 |
| Coding, words | 8 | 9 | 7,176 | 335 / 288 |
| Coding, two approved aliases | 10 | 9 | 9,099 | 245 / 247 |
| Coding, words and vectors | 8 | 10 | 7,176 | 401,214 / 394,114 |
| Coding, aliases and vectors | 10 | 10 | 9,099 | 400,265 / 391,089 |

The coding run supplies `Bookkeeper` and `OldGateway.parse/2` as reviewed
names on current sources. The matching evidence still quotes the original
decisions. Knowing those names requires human input. The original validation
set still falls short of the 9/12 automatic target. Automatic recall never
uses an encoder. A user can deliberately search for a paraphrase.

The [fixture](sentence_vectors.swift) ran the English model at revision 1
with 512 dimensions. The report counted 228 encoder calls across both
passes, one query and one document batch for every explicit search in the
three vector policies. The 38.94 seconds in those calls include starting
the fixture executable each time. The comparison uses the supervised
`Episodes.Local` reader. A terminal that opens and verifies a journal for
each operation will have different timings. No hosted service, production
model or human evaluation was involved.

## Relationship questions

Run `mise exec -- scripts/check_example.sh relations_memory` to fetch the
pinned adapter, check its tests against this checkout and repeat the
[comparison](relationship_report.exs). The [observations](relationship-results.json)
record each task, exact delivered sources, scripted answer, byte allowance,
outcome and elapsed time. The caller supplies a typed query and the same
approved links to each implementation. This does not test extracting a
graph or understanding free-form questions.

| Policy | Tasks correct / 13 | Stale citations | Added bytes | Retrieval p50 / p95 (µs) | Publish / replace (µs) | Size (bytes) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Alias, forward and reverse maps | 13 | 0 | 12,942 | 1,180 / 1,913 | 201 / 144 | 2,270 |
| Relations | 13 | 0 | 12,942 | 1,894 / 7,512 | 91,608 / 2,469 | 5,456 |

Seven tasks require a concrete answer derived from the quoted facts.
The others require abstention on two misses, three stale projections
and one budget refusal. Cases include two independent decisions, a
two-step rename, forward dependencies, reverse impact, a correction and
withdrawal. The full rename history needs 3,046 bytes. At the default
2,048-byte limit the request gets no fragments. The host explicitly
allows 4,096 bytes for this history and the three-source dependency task.

The flat size measures a serialized map in memory. The graph size measures
the files of a closed store. Graph publication includes opening native
storage and the first lookup reopens the store. A tiny acyclic example
cannot establish a performance crossover. Both approaches need a host to
approve edges, track changes and rebuild after corrections. Use the graph
where a host already maintains relationships and needs those traversals.
The terminal can handle ordinary questions without maintaining that index.
