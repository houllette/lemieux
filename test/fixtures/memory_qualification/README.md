# Local project memory qualification

**Decision on 21 December 2026. Defer new automatic quotations for both
encoders.** An enrolled workspace with a configured local model already
uses `auto`. It can quote a supported decision and suggest a related
record for local review. Nomic and MiniLM both improved deliberate search.
Neither model could safely decide when a related record answered the
question. The defaults, access checks and deadlines stay in place.

| Frozen model | Verified source in first three | Existing configured quotes | Extra quotes under the stricter rule | Decision |
| --- | ---: | ---: | ---: | --- |
| Nomic Embed v1.5 | 128/128 | 60 right, 0 wrong | 33 right, 22 wrong | Keep search and review |
| All MiniLM | 127/128 | 60 right, 0 wrong | 32 right, 20 wrong | Keep search and review |

For example, the decision “Rebuild thumbnails with rake photos:thumbs.”
can help find the right part of a project. It does not say how to rebuild
**only corrupted** thumbnails. Both encoders would have added it under
the stricter rule. Neither actually sent it in that request.

## Evaluation boundaries

[Protocol](protocol.json) and [input digests](SHA256SUMS) fix the policy,
models and projects. The runtime tree is `0d747c4a8adc87bac0b70ffc949a13813fff9662`.
The runner and thresholds were frozen at `9c46d590117feaaddb5b657625d02d93c982d4d4`.
The final projects were locked at `ce9497d29037bf73d3825116adc824b37fa8576e`
before the four final runs. These are the original branch commits, prior
to any squash. The manifest SHA-256 is
`4e8752536001e1351010245d1b2dad0029b89dbe4ca73c8b2a4fae386cc910ea`.
The [offline checks](../../lemieux/cli/project_memory/qualification_test.exs)
pin that lock and reject duplicated questions and overlap with earlier
splits after case, punctuation and Unicode normalization.

1. **Development.** Billing and release have 33 answerable and 10
   abstention cases. Both configured arms found 33/33 in the first three
   and delivered 21 right, zero wrong. Nomic proposed eight more right and
   five wrong. MiniLM proposed seven right and four wrong. The stricter
   rule retained four right and zero wrong per encoder, two right in each
   project. These cases informed the rule. [Development records](development.jsonl)
   include the offline hashed control, which tests mechanics only.
2. **Earlier ranking holdout.** See the [ranking experiment](../memory_ranking/README.md)
   and [automatic request checks](../memory_recall/README.md). On cartography
   and warehouse the combined search found 33/33 for Nomic and 32/33 for
   MiniLM. No project or score here counts toward final qualification.
3. **Final qualification.** The eight independent [project files](final)
   each contain 16 answerable questions, 41 unsupported questions and one
   conflict. All 464 questions are synthetic, in English, and written for
   this experiment. The 328 distinct unsupported prompts cover 160 close
   variations, 56 code or command questions, 48 unrelated tasks, 32
   temporal gaps, 24 references to other projects and 8 withdrawn decisions.
   Each project includes an update and two reviewed aliases. Denial,
   access changes, concurrency, retries and compaction are also exercised
   in separate offline tests. Do not count those as extra accuracy samples.

We scored each question once per arm on macOS. Timing repetitions, the
extra audit query and repeated reader inputs never add accuracy votes.
The figures below use two-sided 95% Wilson intervals. These are descriptive.
Questions share project vocabulary and templates, so the intervals do
not capture every source of uncertainty or predict a new user's workload.

### What each policy can do

- **Words** uses the existing unconfigured matcher, with no aliases.
  **Aliases** uses the same matcher with the reviewed hints. Both use
  the original approved excerpt for a quote.
- **Configured** uses the same records and aliases with one local encoder.
  We index approved history excerpts or a key, a space and its original
  excerpt. Nomic prefixes its inputs with `search_document: ` and
  `search_query: `. MiniLM uses neither prefix. The index stores normalized
  float32 vectors in one local generation, built in pages of 16. The
  combined search uses the shipped reciprocal rank fusion (constant 4),
  minimum cosine 0.30 and at most eight results. Exact keys take priority.
- **Delivered** counts only verified evidence in an actual final scripted
  provider request. Each question starts a new session on a real enrolled
  CLI journal. The [request check](../../support/recall_evaluation.ex)
  matches request ID, number of blocks, original excerpt, entry and
  revision, episode revision and serialized byte cost. It checks the
  delivery flag, sources and byte count against `why`.
- **All** adds every timely local proposal to the delivered set on paper.
  **Screened** adds only proposals that ranked first again with the same
  entry and revision, cosine at least 0.70 for Nomic or 0.55 for MiniLM,
  a lead of at least 0.10 over the strongest other source, and word
  coverage at least 0.50. We rounded each feature to four decimal places.
  This second lookup ran after all sessions in a project. Its cost is
  separate. Both policies are hypothetical. The scripted provider never
  received the extra quotes. Even a successful screen would still need
  a real dispatch trial on new projects.

The [rollout criteria](https://github.com/houllette/lemieux/issues/332)
require at least 95% top-three recall, no project below either word
control and every literal key first. New automatic quotes need at least
99% precision, a meaningful gain over aliases (fixed here at **five
percentage points** of 128, or at least seven additional correct quotes),
at least one correct delivery on each project and zero unsupported
insertions on at least 300 distinct questions. Any unauthorized,
wrong-scope, duplicate, stale or withdrawn quote fails the policy.
The warm p95 target is at most 100 ms added, within a 500 ms recall
deadline. A missing measurement cannot qualify a policy.

## Explicit search

Each cell gives **first / first three** verified hits. History and key
rows regroup the same questions by expected source.

| Project or source | Questions | Words | Aliases | Nomic | MiniLM |
| --- | ---: | ---: | ---: | ---: | ---: |
| contact-sheet | 16 | 13/14 | 15/16 | 16/16 | 16/16 |
| fieldnotes | 16 | 10/14 | 11/15 | 15/16 | 15/16 |
| focus-ring | 16 | 13/13 | 13/14 | 16/16 | 16/16 |
| orbit-racer | 16 | 10/13 | 11/14 | 15/16 | 15/16 |
| parsecraft | 16 | 12/14 | 13/15 | 16/16 | 16/16 |
| platform-board | 16 | 11/14 | 13/15 | 15/16 | 14/15 |
| rainbarrel | 16 | 10/12 | 12/14 | 15/16 | 16/16 |
| soundstage | 16 | 8/11 | 8/13 | 16/16 | 16/16 |
| history | 77 | 36/54 | 45/65 | 74/77 | 73/76 |
| key | 51 | 51/51 | 51/51 | 50/51 | 51/51 |
| all | 128 | 87/105 | 96/116 | 124/128 | 124/127 |

Words reached 82.0% (74.5–87.7%) in the first three. Aliases reached
90.6% (84.3–94.6%), Nomic 100% (97.1–100%) and MiniLM 99.2% (95.7–99.9%).
All four placed 8/8 literal keys first, with zero duplicate hits. MiniLM
missed the platform-board sound warning for a changed track. Both
configured arms used words for a query containing `scanToken` that the
sensitivity check declined to encode. A returned search candidate alone
is no evidence of delivery.

## Automatic evidence

A miss means no quote on an answerable prompt. Wrong includes both
unsupported insertions and a wrong source on an answerable prompt.
Every arm withheld all eight conflicts. Precision uses all supplied or
projected quotes as its denominator.

| Policy | Right | Wrong | Miss | Of which wrong on unsupported / 328 | Precision (95% interval) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Words delivered | 74 | 4 | 54 | 4 | 74/78 (94.9%, 87.5–98.0%) |
| Aliases delivered | 90 | 4 | 38 | 4 | 90/94 (95.7%, 89.6–98.3%) |
| Nomic delivered | 60 | 0 | 68 | 0 | 60/60 (100.0%, 94.0–100.0%) |
| Nomic all | 107 | 234 | 18 | 231 | 107/341 (31.4%, 26.7–36.5%) |
| Nomic screened | 93 | 22 | 35 | 22 | 93/115 (80.9%, 72.7–87.0%) |
| MiniLM delivered | 60 | 0 | 68 | 0 | 60/60 (100.0%, 94.0–100.0%) |
| MiniLM all | 107 | 182 | 18 | 179 | 107/289 (37.0%, 31.7–42.7%) |
| MiniLM screened | 92 | 20 | 36 | 20 | 92/112 (82.1%, 74.0–88.1%) |

The existing word matcher supplied the same four unsupported quotes
with or without aliases. These covered dry-run behavior in fieldnotes
and rainbarrel, function arguments in focus-ring and a packet format
in rainbarrel. The configured policy avoided all four but also withheld
30 correct quotes compared with aliases. For each encoder, 0/328
unsupported insertions has a Wilson upper endpoint of 1.2%. In the
one-shot run Nomic timed out on two optional probes, MiniLM on one.

Screening dropped every wrong source on answerable prompts but still
added evidence for unsupported questions. Nomic's 22 came from 14 close
variations, five code questions and three temporal gaps. MiniLM's 20
came from 16 close variations, one code question and three temporal gaps.
The net gains over aliases were just 3/128 and 2/128. Both policies
failed the precision, improvement and unsupported insertion criteria.

Each cell below gives **right / wrong** quotes. History and key rows
include only answerable prompts. Unsupported wrong quotes appear in the
project and total rows.

| Project or source | Words | Aliases | Nomic delivered | Nomic all | Nomic screened | MiniLM delivered | MiniLM all | MiniLM screened |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| contact-sheet | 10/0 | 12/0 | 9/0 | 15/29 | 12/2 | 9/0 | 15/23 | 12/2 |
| fieldnotes | 10/1 | 12/1 | 8/0 | 13/31 | 12/3 | 8/0 | 13/25 | 12/2 |
| focus-ring | 9/1 | 11/1 | 7/0 | 14/31 | 12/6 | 7/0 | 14/25 | 12/5 |
| orbit-racer | 10/0 | 12/0 | 6/0 | 12/29 | 11/0 | 6/0 | 13/21 | 11/0 |
| parsecraft | 10/0 | 12/0 | 7/0 | 15/31 | 14/2 | 7/0 | 15/24 | 13/1 |
| platform-board | 7/0 | 9/0 | 8/0 | 12/27 | 9/4 | 8/0 | 11/20 | 9/3 |
| rainbarrel | 10/2 | 12/2 | 7/0 | 14/28 | 13/1 | 7/0 | 14/22 | 13/3 |
| soundstage | 8/0 | 10/0 | 8/0 | 12/28 | 10/4 | 8/0 | 12/22 | 10/4 |
| history | 32/0 | 48/0 | 32/0 | 62/2 | 51/0 | 32/0 | 61/3 | 51/0 |
| key | 42/0 | 42/0 | 28/0 | 45/1 | 42/0 | 28/0 | 46/0 | 41/0 |
| all | 74/4 | 90/4 | 60/0 | 107/234 | 93/22 | 60/0 | 107/182 | 92/20 |

## Answer quality

We also ran a separate local Qwen 2.5 1.5B reading task over the synthetic
questions and excerpts. For each distinct question/source pair the model
saw only the question and either the chosen original decision or null.
There were 858 unique inputs, 34.9/70.5 ms p50/p95. The instruction, temperature zero and 32-token
limit are fixed in [the protocol](protocol.json). An exact reference
answer after trimming, removing a trailing period and folding case earns a
hit. `NONE` earns an abstention on positives and a hit on negatives. Other
wordings can be correct in substance but fail exact matching. Identical
inputs share a grade across arms. The [archive](answers.jsonl) contains
grades and times, with no raw completions.

The first three columns of counts cover the 128 answerable cases. The
last two cover 328 unsupported questions plus eight conflicts. The
expected-source control gets the gold excerpt when one exists. In
particular, the all and screened rows replay hypothetical excerpts only
in this isolated experiment, outside the CLI. These results measure
extraction by one small reader. They do not estimate the performance of a
tool-using coding agent.

| Input | Exact (95% interval) | Abstained | Wrong | Correct NONE | Wrong |
| --- | ---: | ---: | ---: | ---: | ---: |
| Question alone | 0 (0.0–2.9%) | 110 | 18 | 295 | 41 |
| Expected source | 73 (48.4–65.3%) | 24 | 31 | 295 | 41 |
| Words delivered | 50 (31.0–47.7%) | 55 | 23 | 295 | 41 |
| Aliases delivered | 54 (34.0–50.8%) | 48 | 26 | 295 | 41 |
| Nomic delivered | 30 (16.9–31.5%) | 69 | 29 | 295 | 41 |
| Nomic all | 64 (41.5–58.5%) | 38 | 26 | 276 | 60 |
| Nomic screened | 57 (36.2–53.2%) | 46 | 25 | 294 | 42 |
| MiniLM delivered | 30 (16.9–31.5%) | 69 | 29 | 295 | 41 |
| MiniLM all | 64 (41.5–58.5%) | 37 | 27 | 281 | 55 |
| MiniLM screened | 56 (35.5–52.4%) | 47 | 25 | 292 | 44 |

Even with the expected excerpt, this reader got only 73/128 exact
answers. It gave 30 with configured delivery and 54 with aliases.
When there was no unique answer it produced 41 wrong responses even
without a source. The additional screened quotes improved exact hits
over configured delivery, but increased errors on the abstention set.
Model behavior can mask a bad insertion or miss a good source.

## Latency and work

We measured elapsed time in the recall receipt, in ms at the 50th and
95th percentiles. The accuracy run on small projects used a current
index for configured models. Search is a separate explicit lookup.
The last column sums bytes that the request check attributed to
delivered memory blocks across 464 turns.

| Policy | Search | Passive | Search CPU ms | Passive CPU ms | Added bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| Words | 10.0/20.3 | 13.9/18.1 | 2,189 | 17,814 | 49,925 |
| Aliases | 9.9/19.6 | 14.0/18.5 | 2,239 | 17,528 | 65,093 |
| Nomic | 73.6/83.1 | 77.4/89.3 | 17,368 | 29,203 | 41,199 |
| MiniLM | 69.3/77.5 | 67.2/78.8 | 17,118 | 28,299 | 41,199 |

CPU totals are BEAM runtime deltas for the harness and CLI, excluding
the separate Ollama process. They include session setup and verification
during passive trials. Counts below are calls into the encoder or
model metadata callback. Input bytes are UTF-8 content before model
prefixes, without HTTP framing. Word controls made zero calls.

| Step | Nomic calls | Nomic bytes | Nomic metadata | MiniLM calls | MiniLM bytes | MiniLM metadata |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Index 144 records | 16 | 6,910 | 32 | 16 | 6,910 | 32 |
| Explicit | 455 | 21,300 | 1,820 | 455 | 21,300 | 1,820 |
| Passive | 314 | 15,211 | 941 | 315 | 15,259 | 945 |
| Separate proposal audit | 281 | 13,640 | 843 | 229 | 11,160 | 687 |

The eight indexes totaled 453,200 bytes for Nomic (1.98 s to build,
531 ms CPU) and 232,016 for MiniLM (1.64 s, 537 ms CPU). Additional
audit CPU was 20,933 and 16,538 ms respectively.

### Paired timing experiment

[Twelve and 640 records](timing.jsonl) mean 8 history decisions plus
4 keys or 512 plus 128. In each condition we alternated which arm ran
first over 20 matched pairs. Each arm used a separate, identically
seeded enrolled CLI journal. We held back the background publisher.
**Cold** means no index, **warm** means the complete published index.
Ollama itself can already be resident. A separate build happened between
phases and never on a prompt. The tables give nearest-rank p50/p95 in
milliseconds. Added time is the paired difference from the word matcher.
A negative number means the configured path took less time in that pair
at the reported percentile.

For “printing color”, total includes all recall work. The final columns
count warm embedding calls and optional probe timeouts per 20 turns.
A timeout can occur before the first query reaches the local encoder.

| Platform and encoder | Records | Cold total | Cold added | Warm total | Warm added | Calls | Timeouts |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Linux MiniLM | 12 | 11.3/12.5 | -0.6/0.1 | 96.5/109.7 | 84.3/97.6 | 20 | 4 |
| Linux MiniLM | 640 | 143.3/147.2 | -32.1/-24.6 | 240.4/245.2 | 66.7/76.9 | 0 | 20 |
| Linux Nomic | 12 | 11.5/12.6 | -0.4/0.1 | 107.3/110.1 | 95.5/98.1 | 20 | 9 |
| Linux Nomic | 640 | 144.8/150.8 | -28.7/-22.1 | 241.5/248.8 | 68.0/77.9 | 0 | 20 |
| macOS MiniLM | 12 | 12.0/14.5 | -0.2/1.8 | 66.9/70.7 | 55.2/59.1 | 20 | 0 |
| macOS MiniLM | 640 | 135.9/149.3 | -28.6/-16.8 | 215.9/223.8 | 76.1/81.5 | 0 | 20 |
| macOS Nomic | 12 | 8.9/9.8 | -0.3/0.5 | 68.9/72.9 | 59.0/63.0 | 20 | 0 |
| macOS Nomic | 640 | 116.1/123.8 | -22.8/-11.4 | 225.4/238.4 | 71.6/82.7 | 0 | 20 |

The controls below give added time for the exact key `rule.1`, a
supported word match (“press exports”) and ambiguity (“internal
setting”). All had zero query calls.

| Platform and encoder | Records | Exact cold | Exact warm | Supported cold | Supported warm | Ambiguous cold | Ambiguous warm |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Linux MiniLM | 12 | 0.1/0.5 | 0.1/0.4 | 2.7/4.3 | 2.3/3.9 | 3.6/4.1 | 3.6/3.9 |
| Linux MiniLM | 640 | -32.6/-23.4 | -31.4/-23.7 | -10.8/2.0 | -8.5/7.3 | 35.5/47.8 | 32.6/39.4 |
| Linux Nomic | 12 | 0.1/0.3 | 0.1/2.4 | 2.2/2.6 | 2.2/3.1 | 3.6/3.9 | 3.5/4.0 |
| Linux Nomic | 640 | -32.2/-28.2 | -31.0/-26.1 | -12.0/1.5 | -14.7/-2.9 | 31.3/39.2 | 35.2/46.6 |
| macOS MiniLM | 12 | 0.0/0.9 | -0.2/0.7 | 2.6/4.3 | 2.6/6.2 | 3.8/6.3 | 3.5/4.8 |
| macOS MiniLM | 640 | -29.5/-18.4 | -22.9/-16.8 | -5.8/6.7 | -6.6/0.6 | 31.7/39.8 | 30.9/39.9 |
| macOS Nomic | 12 | 0.0/0.3 | 0.1/0.8 | 1.7/8.6 | 1.9/3.4 | 3.5/6.3 | 2.8/3.1 |
| macOS Nomic | 640 | -21.9/-17.3 | -22.6/-16.5 | -12.0/48.6 | -7.7/21.0 | 26.7/43.8 | 32.3/39.3 |

In the completed runs, every warm path stayed below 100 ms added p95.
That hides a problem. **All 80 full-journal warm probes timed out
before reaching the encoder**. Another 13 of 80 small-journal probes
timed out on Linux. Of the other 67 probes, 31 proposed a source and
36 returned a miss. Zero cold probes called the encoder. Across 1,280
configured turns, all 320 exact and 320 supported prompts delivered
the intended quote. None of the 320 ambiguous or 320 probe prompts
delivered anything. The 1,280 word-control turns had the same delivery
counts. There were no overall recall deadline failures.

Each small build used one embedding batch (250 input bytes), with three
metadata checks. Full builds used 40 batches (13,254 bytes) and 42
checks. The last column covers both arms of 160 pairs per row, with
all paths and both phases combined. The [raw timing records](timing.jsonl)
retain per-path counters and turn wall times separately.

| Platform and encoder | Records | Build s | Build CPU ms | Index bytes | Paired CPU ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| Linux MiniLM | 12 | 0.45 | 79 | 19,402 | 10,156 |
| Linux MiniLM | 640 | 7.55 | 2,322 | 1,024,202 | 36,051 |
| Linux Nomic | 12 | 0.61 | 79 | 37,834 | 11,583 |
| Linux Nomic | 640 | 16.07 | 2,505 | 2,007,242 | 37,386 |
| macOS MiniLM | 12 | 0.39 | 63 | 19,402 | 10,464 |
| macOS MiniLM | 640 | 3.79 | 1,459 | 1,024,202 | 28,323 |
| macOS Nomic | 12 | 0.42 | 58 | 37,834 | 11,033 |
| macOS Nomic | 640 | 6.15 | 1,759 | 2,007,242 | 30,519 |

**Linux resource constraint.** The initial container capped CPU time at
four cores but exposed 14 to Ollama. On the 12-record run Nomic timed out
on 20/20 warm probes (152.4 ms added p95). During the 640-record build
an embedding call returned HTTP 400 at 9.96 s and the index was
unavailable. [The completed small run](initial-linux.jsonl) is separate.
Pinning to four CPUs alone still left 14 threads and failed two
synthetic batch checks. The completed comparison above used all 14
virtual CPUs for both Linux models, with the same memory cap, deadlines
and runner. It does not qualify a smaller CPU allocation.

## Reproduction

Both systems ran Elixir 1.20.5, Erlang/OTP 29.2, two BEAM schedulers
and Ollama 0.40.25. macOS 27.3 ran on an arm64 Apple M4 Pro (14 CPU
cores, 64 GiB). Linux ran on Docker Desktop on the same machine, using
Debian 12.15 arm64, kernel 7.0.14-linuxkit and a 3,500 MiB limit.
These were sequential samples on one shared machine under variable load.
The Linux image digest for `hexpm/elixir` was
`sha256:87f6cbd472afca79152339b366435581745b558164a8346ea36bb1b01ed4f075`.

The [runner](../../../scripts/qualify_memory.exs) pins full Ollama
digests and rejects a missing or different model. The tested tags were
`nomic-embed-text:v1.5` (768 dimensions), `all-minilm:latest`
(384) and `qwen2.5:1.5b` for reading. In particular, `latest` by
itself cannot identify this run. Before any final reading call, we
converted the protocol’s integer zero to the float 0.0 required by
ReqLLM. The prompt, model and grading rules stayed fixed. We used dedicated loopback servers
with cloud features disabled. The Linux container was disconnected
from the network after setup. No hosted model, private journal or
application credential is needed.

To check and recompute the report from the repository root without
model access, start with dependencies installed.

```sh
export MIX_ENV=test
export ERL_FLAGS='+S 2:2 +sbwt none +sbwtdcpu none +sbwtdio none'
data=test/fixtures/memory_qualification
(cd "$data" && shasum -a 256 -c SHA256SUMS && shasum -a 256 -c RESULTS.sha256)
mix compile --warnings-as-errors
mix test test/lemieux/cli/project_memory/qualification_test.exs
mix run --no-compile -e 'IO.puts(JSON.encode!(LemieuxTest.MemoryQualification.Report.read()))'
mix run --no-compile scripts/qualify_memory.exs development --scripted
```

To reproduce the observations deliberately, install the exact models
separately and set `port` to the trusted local service. These commands
send synthetic questions and excerpts to that service. They write
fresh files under a temporary directory. Keep published results intact.
Reruns of these now-public questions are regression checks only.

```sh
port=11434
out=$(mktemp -d)
qualify_memory() { mix run --no-compile scripts/qualify_memory.exs "$@"; }
qualify_memory development --local nomic-embed-text:v1.5 "$port"
qualify_memory development --local all-minilm:latest "$port"
qualify_memory final words > "$out/requests.jsonl"
qualify_memory final aliases >> "$out/requests.jsonl"
qualify_memory final --local nomic-embed-text:v1.5 "$port" >> "$out/requests.jsonl"
qualify_memory final --local all-minilm:latest "$port" >> "$out/requests.jsonl"
# Repeat these two timing commands on each platform.
qualify_memory timing --local nomic-embed-text:v1.5 "$port" > "$out/timing.jsonl"
qualify_memory timing --local all-minilm:latest "$port" >> "$out/timing.jsonl"
qualify_memory answers --local qwen2.5:1.5b "$port" "$out/requests.jsonl" > "$out/answers.jsonl"
```

[Request rows](requests.jsonl) carry their own field order. The
`signal` triple records cosine, margin and word coverage in ten-thousandths.
A timing pair is ordered words then configured, each represented by recall
microseconds, turn microseconds, added bytes, outcome and semantic
status. Reader rows hold a question ID followed by triples of source
(or null), grade and microseconds. [Output digests](RESULTS.sha256)
cover all raw records.

## Follow-up work and rollback

- For both encoders, distinguish a nearby topic from evidence of the
  requested detail, including temporal changes and negation. Preserve
  the rejected proposals and the four word-control errors as regressions.
  Also measure recovery of the missed supported deliveries. Any revised
  policy needs a newly locked independent suite, including at least 300
  new unsupported questions and verification of actual final requests.
- Measure where the 640-record probe spends its budget before querying.
  Reduce repeated journal work while rechecking access, conflicts and
  revisions at delivery. Repeat the cold, warm and constrained-CPU
  comparisons with successful probes counted separately from timeouts.
  Preserve the existing 100 ms cap and 500 ms deadline.
- For either encoder, choose `"mode": "search"` to restrict encoding to
  manual lookups and index maintenance or `"memory_search": {"mode": "off"}`
  for words alone. Restart the terminal. Both keep data. Disabling
  workspace enrollment invalidates open grants and removes the index.
  Decisions and withdrawals persist. See [inspection, rebuilding and
  revocation](../../../docs/agent-memory.md#check-and-repair-the-index).
  Released-package qualification stays with [M12](https://github.com/houllette/lemieux/issues/319).
