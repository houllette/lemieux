# Automatic recall on development questions

We ran the [billing and release projects](../memory_ranking/development)
through the enrolled CLI planner. Each project has one conflict and four
unsupported questions. There are 33 answerable questions across the two.
These examples informed the policy. They cannot qualify a model for
automatic semantic quotations. We reserved the other projects for their
original ranking comparison and used no final qualification cases here.

## What reached the provider

Each question started a fresh session. The provider was scripted. An
independent deliberate search ran first, outside the conversation.
The search-only setting kept the previous automatic word policy and
reviewed aliases. The configured default added the support checks and
evaluated semantic suggestions locally. Results below count each question
once. Both real encoders and the offline control produced the same
deliveries.

| Automatic policy | Correct | Wrong | Missed | Correct abstentions | Added bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| `search`, billing | 9 | 1 | 6 | 5 | 6,172 |
| `auto`, billing | 9 | 0 | 7 | 5 | 5,771 |
| `search`, release | 12 | 0 | 5 | 5 | 9,254 |
| `auto`, release | 12 | 0 | 5 | 5 | 9,247 |

The earlier policy supplied a retention period when asked where to keep
statements. The new policy withheld it. The intended storage rule was
still a miss. Of 21 correct deliveries, two came from literal keys, five
from reviewed aliases and 14 from words. All ten unsupported or competing
turns added zero bytes. The result measures the source supplied to a
provider. We did not ask a chat model to answer these questions.

## What stayed local

| Encoder | Explicit first / top three of 33 | Correct suggestions | Wrong suggestions | No suggestion after probe |
| --- | ---: | ---: | ---: | ---: |
| Nomic Embed v1.5 | 33 / 33 | 8 | 5 | 2 |
| MiniLM | 32 / 33 | 7 | 4 | 4 |
| Token hashes | 26 / 30 | 5 | 7 | 3 |

Each encoder had 15 eligible probes. The other 28 turns either delivered
supported evidence or stopped earlier. The first compatible result of
the [combined ranking](../memory_ranking/README.md#policy-fixed-on-development)
is a suggestion only when the ranker reports no conflict and the result
itself clears the vector floor. Five Nomic suggestions answered no
supported question. MiniLM suggested three records on unsupported
questions and the wrong record on one answerable question. With either
encoder, quoting every suggestion would have introduced errors.

The planner accepts a literal key or requires at least two matching
terms covering at least two thirds of the question. It checks qualified
identifiers and the requested detail, including location, time and
format. These are conservative English word rules. They can miss valid
paraphrases and cannot establish that an arbitrary sentence answers a
question. A reviewed alias can name a source or a requested attribute
when its original quote names the subject. A competing match can veto
insertion. The optional probe never resolves that veto.

## Timings

Times are nearest-rank p50 / p95 in milliseconds across the 43 distinct
questions. Explicit times cover the interactive search call with a ready
index. Automatic times come from the receipt, from the start of projection
through the selection and evidence checks. They exclude writing the
receipt, final dispatch and provider response. These figures include
turns that stopped before an encoder call.

| Encoder | Explicit under `auto` | Automatic under `search` | Automatic under `auto` |
| --- | ---: | ---: | ---: |
| Nomic Embed v1.5 | 74.4 / 93.3 | 15.9 / 20.8 | 20.7 / 90.2 |
| MiniLM | 66.0 / 84.3 | 13.2 / 26.7 | 21.6 / 95.3 |
| Token hashes | 25.7 / 30.0 | 14.0 / 17.3 | 18.0 / 33.4 |

The separate capacity check used the real enrolled journal with 512
historical records and 128 keys, a complete index and a scripted
three-dimensional encoder. For each prompt we alternated the modes
and reversed their order each round. The 20 repetitions per mode are
timing samples only.

| Full journal | `search` | `auto` | Delivered under `auto` |
| --- | ---: | ---: | ---: |
| Supported words | 194.4 / 224.5 | 172.3 / 213.0 | 20/20 |
| Literal key | 72.9 / 85.4 | 53.5 / 60.3 | 20/20 |
| Ambiguous | 96.8 / 105.4 | 134.6 / 142.8 | 0/20 |
| Semantic probe | 153.9 / 170.7 | 220.9 / 242.0 | 0/20 |

All 20 full-journal probes reached the 100 ms limit for optional work.
This limit sits inside the enrolled deadline of 500 ms. It includes
verification, ranking and encoding. More work is needed for useful
suggestions at capacity. This single-machine diagnostic cannot establish
a warm latency bound on other machines or under load.

## Reproducing the comparison

[results.jsonl](results.jsonl) starts with the measured revision and
environment. The twelve project records contain the corpus and encoder
digests, per-case results, totals and fallback counts. Eight capacity
summaries follow. A case identifies its project-local fixture by `id`.
`first` and `rank` describe deliberate lookup. `proposed_entry` is the
synthetic source identified by the local fingerprint. `receipt` retains
the entry and revision fields of verified delivery. The runner compares
the original quotation, entry, revision, episode revision when applicable,
and serialized byte count with the actual scripted provider request. An
absent quote must also have an empty evidence list and zero added bytes.
No prompt text, excerpt or vector is included in the report.

Run from the repository root with the pinned Elixir and OTP versions.
The first two commands work offline. The last two require a trusted
Ollama service with the named models already installed. Supply `--port`
when using another loopback port. Nomic uses its document and query
prefixes. MiniLM receives the unprefixed strings. Only synthetic records
and questions are sent. The runner uses disposable workspaces.

```sh
export MIX_ENV=test ERL_FLAGS='+S 2:2'
mix run scripts/measure_memory_recall.exs
mix run scripts/measure_memory_recall.exs --capacity
mix run scripts/measure_memory_recall.exs --local nomic-embed-text:v1.5
mix run scripts/measure_memory_recall.exs --local all-minilm:latest
```
