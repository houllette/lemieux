# What reached the next session?

The [offline report](episode-results.json) measures the evidence a scripted
provider actually received. On the held-out questions, local episodes
supplied the right citation on 8 of 12 answerable turns. One of eight
questions that needed no evidence received an irrelevant quote. Neither
optional experiment improved automatic recall. Keep both disabled.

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
from `84725c8`.
The word matcher reproduced 16/36 automatic hits, 26/26 correct
abstentions, 22/36 explicit top-three hits and 6,337 added bytes.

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
| AgentMemory | 7 | 6 | 7 | 2 | 8 / 8 | 3,111 |
| Session continuity | 1 | — | 8 | 0 | 1 / 1 | 395 |
| Local episodes | 8 | 7 | 7 | 2 | 9 / 9 | 8,101 |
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

The four paraphrases account for all four automatic episode misses. The
irrelevant insertion answered a request for parcel label statistics with
a label preference. An ambiguous pair, denied and withdrawn entries,
unrelated work, another project, a task switch and a request for live
status make up the other negatives. A perfect abstention count alone
would also reward turning memory off.

[The audit](episode_audit.exs) checks the actual provider input, durable
request digest, system prompt, delivery receipt, cited source and observed
byte and token deltas. It fails on forbidden text, unverified pins, extra
copies, excessive input or an unexpected request count. A later hook strips
selected evidence in one control. Others revoke access between selection
and expansion, reduce the allowance to one byte and revoke during backoff.
The first summarizer must see the checklist source. After withdrawal the next
summarizer and ordinary requests must see neither that source nor a managed
summary derived from it. The scripted timeout in each batch is intentional.

Across all 72 batches, 432 scored automatic citations verified and none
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
| Off | 0 / 0 | 0 / 0 | 54 | 0 | 0 |
| AgentMemory | 20,243 / 24,912 | 20,524 / 22,877 | 485 | 57,787 | 0 |
| Session continuity | 121 / 201 | 127 / 179 | 67 | 58,305 | 0 |
| Local episodes | 280 / 443 | 237 / 441 | 73 | 91,953 | 0 |
| Scripted ranking | 6,134 / 6,588 | 6,265 / 6,775 | 230 | 91,953 | 621,984 |
| Scripted extraction | 5,279 / 5,731 | 5,253 / 5,560 | 208 | 91,953 | 74,280 |

- Capture measures delivery to the memory policy through acknowledgement.
  Lag starts at transcript commit and includes the delayed probe.
  The paired cold and warm rows share one capture sample. Episode capture
  p50/p95 was 1,669/2,063 and lag p95 was 2,066. Capture-off samples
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
  took 24,151 µs for 118 approved documents and 19 questions. Even with
  results ready it increased retrieval time and CPU use.
- **Defer extraction.** A separate script keeps at most four long terms
  already present in each source. Their prefixes can supplement exact
  matches. The script added one explicit match for the inventory schedule,
  with no automatic gain or reduction in false recalls. Cold preparation
  took 24,052 µs for 118 documents. A single shortlist gain does not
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
