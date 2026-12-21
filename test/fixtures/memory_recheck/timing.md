# Timing a local decision before dispatch

The [previous experiment](../memory_qualification/README.md#paired-timing-experiment)
lost all 80 warm probes on the full journal before query encoding.
On the two primary systems here, **80/80** full-journal probes reached a
decision. Nomic returned 40 local suggestions. MiniLM returned 40 misses.
Neither inserted evidence for that question. On a separate, supported
paraphrase both policies delivered the approved detail on **80/80** turns.
The largest warm p95 increase on those hosts was 81.2 ms.

**Nomic passed the timing gate. MiniLM failed it.** A cold word control lost
one supported quote in the MiniLM comparison. Both Docker stress tests failed
to build either full index. Do not infer that these configurations can keep
up with an interactive turn on a heavily loaded or oversubscribed system.
See the [accuracy and rollout decision](README.md) separately.

## Design

The [locked protocol](protocol.json) required, per primary system, model and
size, 20 pairs per path, 19 or more timely proposal decisions and 19 or more
actual paraphrase deliveries, no overall deadline loss on either side, all
exact and supported quotes intact, no cold or ambiguous injection and at
most 100 ms **added warm p95** per path. A completed miss counts toward
decision latency only. A skipped, timed-out or absent result counts toward
neither completion nor retrieval. A returned vector by itself earns no credit.

Each member of each [pair](timing.jsonl) runs an enrolled CLI session on
one of two identically seeded journals. The [runner](../../support/memory_qualification_timing.ex)
alternates which session goes first. The two sizes are 8 historical decisions
and 4 keys, or 512 and 128. A cold index has no published generation. A warm
index has a complete one. The model process may already be resident.
The runner holds back background publication so it can measure both states
and time reconciliation independently.

- `proposal` asks “printing color”. The word policy abstains.
- `exact` names `rule.1`. `supported` asks “press exports”.
- `ambiguous` asks “internal setting”. Several decisions compete.
- After the four paths run cold and warm, `detail` changes `rule.2` in
  both stores to “Run bin/audit to verify signed receipts.” It reconciles
  again and asks “Which command validates signed receipts?” A success
  requires that current quotation and revision in the scripted request.

The CLI keeps the 100 ms limit on optional work and the 500 ms deadline
for the whole recall operation. It starts the optional clock after the
word attempt. Reopening and checking a selected pin still costs time
inside the overall deadline. Paired differences include this work, the
different word paths and scheduler delays. An individual difference can
exceed 100 ms. Negative differences mean the configured arm finished
sooner. All percentiles are nearest rank, calculated on the recorded
values before rounding. The paired p95 is the 19th sorted difference,
so we also report the worst difference.

## Publications and cost

All runs used arm64, Elixir 1.20.5, OTP 29.2, two BEAM schedulers and
Ollama 0.40.25 on a single 14-core M4 Pro Mac with 64 GiB of RAM.

- **Mac** ran macOS 27.3. **VM** ran Debian 12.15, kernel 6.1.0-57-cloud-arm64
  in an Apple Virtualization guest with four visible CPUs and 4 GiB.
  The CPU runner reported four threads.
- **D14** and **D4** ran Debian 12.15 on Docker Desktop, kernel
  7.0.14-linuxkit, with 3,500 MiB, 14 visible CPUs and 14 Ollama threads.
  We changed the quota from 14 to four CPUs to repeat the original
  constraint. Both were designated stress tests before measurement.
  The Linux BEAM came from `hexpm/elixir` image
  `sha256:87f6cbd472afca79152339b366435581745b558164a8346ea36bb1b01ed4f075`.
  Both Linux environments ran the same CPU-only Ollama binary and model
  files on loopback. The container was disconnected after setup.

CPU is the BEAM runtime delta in ms, excluding the separate server.
Documents / calls counts successful encodings and attempted batches.
Refresh measures the one changed record. RSS is peak resident MiB for the
whole Mix process covering **both** sizes, from `/usr/bin/time -l` on
macOS or `-v` on Linux. Each pair of sizes shares that value.

| Run | Build | Seconds | CPU ms | Documents / calls | Index bytes | Refresh ms | Peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Mac Nomic 12 | OK | 0.39 | 55 | 12 / 1 | 37834 | 45.9 | 475 |
| Mac Nomic 640 | OK | 4.12 | 484 | 640 / 40 | 2007242 | 169.1 | 475 |
| Mac MiniLM 12 | OK | 0.38 | 56 | 12 / 1 | 19402 | 58.6 | 448 |
| Mac MiniLM 640 | OK | 1.78 | 350 | 640 / 40 | 1024202 | 146.8 | 448 |
| VM Nomic 12 | OK | 0.53 | 55 | 12 / 1 | 37834 | 41.5 | 511 |
| VM Nomic 640 | OK | 12.88 | 548 | 640 / 40 | 2007242 | 201.5 | 511 |
| VM MiniLM 12 | OK | 0.34 | 60 | 12 / 1 | 19402 | 30.0 | 502 |
| VM MiniLM 640 | OK | 1.78 | 406 | 640 / 40 | 1024202 | 145.9 | 502 |
| D14 Nomic 12 | OK | 0.88 | 57 | 12 / 1 | 37834 | 3332.4 | 404 |
| D14 Nomic 640 | unavailable | 10.17 | 103 | 0 / 1 | 0 | — | 404 |
| D14 MiniLM 12 | OK | 6.25 | 52 | 12 / 1 | 19402 | 32.5 | 411 |
| D14 MiniLM 640 | unavailable | 30.02 | 315 | 368 / 24 | 0 | — | 411 |
| D4 Nomic 12 | OK | 4.09 | 60 | 12 / 1 | 37834 | 510.5 | 418 |
| D4 Nomic 640 | unavailable | 36.09 | 180 | 112 / 8 | 0 | — | 418 |
| D4 MiniLM 12 | OK | 5.45 | 71 | 12 / 1 | 19402 | 52.9 | 471 |
| D4 MiniLM 640 | timeout | 60.00 | 293 | 320 / 21 | 0 | — | 471 |

For the three unavailable builds, the service logged HTTP 400 at about
10 seconds on the final batch. The D4 MiniLM build reached the 60-second
build deadline. None published partial vectors or supplied warm observations.
These runs were sequential under varying system load. A local offline
test overlapped part of the first D14 run. The two stress results and
the four-thread guest differ in more than CPU quota. They do not isolate
one cause or establish a cross-machine performance bound.

## Warm probes

Each row has 20 pairs. Baseline, configured and added are p50 / p95 of
recall elapsed ms. Encoded counts successful query embeddings. Outcomes
count actual decisions, including misses and timeouts. CPU covers both
sides, including session setup and dispatch verification.

| Run | Path | Baseline | Configured | Added | Max added | Encoded | Outcomes | CPU ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- | ---: |
| Mac Nomic 12 | proposal | 13.0 / 13.5 | 40.6 / 43.3 | 27.9 / 30.2 | 31.4 | 20 | 20 proposed | 1103 |
| Mac Nomic 12 | detail | 13.0 / 14.3 | 49.1 / 53.5 | 36.4 / 40.2 | 40.4 | 20 | 20 corroborated | 1884 |
| Mac Nomic 640 | proposal | 148.6 / 155.0 | 193.8 / 205.5 | 45.1 / 60.8 | 66.2 | 20 | 20 proposed | 5278 |
| Mac Nomic 640 | detail | 127.1 / 137.5 | 194.1 / 206.8 | 64.1 / 81.2 | 199.3 | 20 | 20 corroborated | 4890 |
| Mac MiniLM 12 | proposal | 9.7 / 10.6 | 27.5 / 29.5 | 17.8 / 19.2 | 20.1 | 20 | 20 miss | 878 |
| Mac MiniLM 12 | detail | 9.9 / 13.7 | 33.0 / 41.0 | 23.1 / 27.6 | 28.3 | 20 | 20 corroborated | 1608 |
| Mac MiniLM 640 | proposal | 120.5 / 130.8 | 156.1 / 165.9 | 33.0 / 46.9 | 49.5 | 20 | 20 miss | 4338 |
| Mac MiniLM 640 | detail | 133.4 / 142.9 | 187.2 / 196.5 | 55.4 / 71.6 | 72.1 | 20 | 20 corroborated | 4812 |
| VM Nomic 12 | proposal | 11.0 / 13.0 | 38.1 / 40.8 | 26.9 / 30.0 | 30.1 | 20 | 20 proposed | 964 |
| VM Nomic 12 | detail | 11.1 / 11.9 | 47.3 / 69.7 | 36.2 / 57.8 | 88.8 | 20 | 20 corroborated | 1625 |
| VM Nomic 640 | proposal | 160.0 / 173.2 | 195.7 / 205.6 | 33.7 / 44.0 | 61.1 | 20 | 20 proposed | 5734 |
| VM Nomic 640 | detail | 162.8 / 172.6 | 226.0 / 235.5 | 63.6 / 70.4 | 75.2 | 20 | 20 corroborated | 6096 |
| VM MiniLM 12 | proposal | 12.9 / 13.4 | 34.1 / 40.4 | 21.3 / 27.8 | 29.8 | 20 | 20 miss | 1116 |
| VM MiniLM 12 | detail | 12.7 / 13.4 | 40.6 / 45.0 | 27.8 / 32.2 | 33.7 | 20 | 20 corroborated | 1823 |
| VM MiniLM 640 | proposal | 136.8 / 146.4 | 163.3 / 178.1 | 26.4 / 41.8 | 45.4 | 20 | 20 miss | 5092 |
| VM MiniLM 640 | detail | 140.6 / 151.5 | 187.2 / 200.1 | 48.8 / 62.1 | 67.3 | 20 | 20 corroborated | 5373 |
| D14 Nomic 12 | proposal | 11.7 / 28.8 | 89.9 / 110.0 | 51.4 / 98.2 | 105.4 | 12 | 12 proposed, 8 timeout | 1079 |
| D14 Nomic 12 | detail | 11.5 / 32.4 | 109.1 / 139.1 | 94.8 / 110.8 | 164.5 | 8 | 7 corroborated, 13 timeout | 1868 |
| D14 MiniLM 12 | proposal | 11.6 / 20.0 | 44.3 / 111.2 | 32.7 / 97.2 | 99.5 | 16 | 16 miss, 4 timeout | 1001 |
| D14 MiniLM 12 | detail | 12.1 / 293.1 | 49.7 / 369.0 | 35.6 / 172.0 | 362.1 | 15 | 15 corroborated, 5 timeout | 1814 |
| D4 Nomic 12 | proposal | 11.5 / 18.5 | 109.1 / 167.8 | 97.6 / 157.4 | 278.6 | 5 | 4 proposed, 16 timeout | 1209 |
| D4 Nomic 12 | detail | 11.8 / 14.3 | 126.9 / 161.2 | 115.0 / 149.6 | 162.4 | 9 | 7 corroborated, 13 timeout | 1699 |
| D4 MiniLM 12 | proposal | 11.7 / 109.1 | 120.0 / 292.8 | 104.5 / 185.5 | 285.6 | 5 | 3 miss, 17 timeout | 1171 |
| D4 MiniLM 12 | detail | 11.9 / 90.5 | 106.5 / 176.2 | 44.6 / 166.8 | 172.9 | 11 | 11 corroborated, 9 timeout | 1817 |

## Cold and warm controls

The table gives **added** p50 / p95 in ms for every completed condition,
including the probes for comparison. Full raw pairs include total wall
time, each arm's recall time, evidence byte count, outcome, support and
probe result, in that order. A pair stores words first regardless of
execution order. Timings in JSON are microseconds.

| Run | Phase | Proposal | Detail | Exact | Supported | Ambiguous |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Mac Nomic 12 | cold | -0.6 / 1.2 | — | 0.2 / 1.1 | 2.6 / 3.2 | 3.7 / 4.8 |
| Mac Nomic 12 | warm | 27.9 / 30.2 | 36.4 / 40.2 | 0.0 / 0.8 | 2.7 / 4.6 | 4.0 / 4.8 |
| Mac Nomic 640 | cold | -31.3 / -21.1 | — | -31.5 / -26.0 | -23.1 / -6.2 | 32.6 / 104.4 |
| Mac Nomic 640 | warm | 45.1 / 60.8 | 64.1 / 81.2 | -27.1 / -23.1 | -18.6 / -5.8 | 30.8 / 34.5 |
| Mac MiniLM 12 | cold | -0.3 / 0.6 | — | 0.2 / 0.5 | 1.8 / 3.1 | 3.2 / 3.7 |
| Mac MiniLM 12 | warm | 17.8 / 19.2 | 23.1 / 27.6 | 0.2 / 1.8 | 2.0 / 2.9 | 3.0 / 3.8 |
| Mac MiniLM 640 | cold | -28.0 / -18.3 | — | -29.3 / -22.7 | -12.1 / 11.2 | 29.8 / 33.5 |
| Mac MiniLM 640 | warm | 33.0 / 46.9 | 55.4 / 71.6 | -20.7 / -18.5 | -17.3 / -7.2 | 31.7 / 41.9 |
| VM Nomic 12 | cold | -0.1 / 0.7 | — | -0.3 / 0.3 | 1.9 / 3.6 | 3.6 / 4.4 |
| VM Nomic 12 | warm | 26.9 / 30.0 | 36.2 / 57.8 | 0.0 / 1.3 | 1.8 / 2.6 | 3.3 / 3.6 |
| VM Nomic 640 | cold | -27.3 / 13.0 | — | -29.6 / -25.5 | -25.3 / 2.2 | 31.5 / 36.0 |
| VM Nomic 640 | warm | 33.7 / 44.0 | 63.6 / 70.4 | -32.3 / -26.3 | -25.9 / -7.4 | 30.6 / 37.4 |
| VM MiniLM 12 | cold | -0.6 / 1.2 | — | -0.2 / 8.5 | 1.2 / 21.7 | 4.0 / 5.0 |
| VM MiniLM 12 | warm | 21.3 / 27.8 | 27.8 / 32.2 | 0.1 / 1.8 | 1.8 / 4.1 | 4.1 / 6.6 |
| VM MiniLM 640 | cold | -32.0 / -22.6 | — | -28.6 / -17.3 | -20.4 / 4.5 | 27.1 / 36.6 |
| VM MiniLM 640 | warm | 26.4 / 41.8 | 48.8 / 62.1 | -29.5 / -15.9 | -20.1 / 11.7 | 28.2 / 36.7 |
| D14 Nomic 12 | cold | -0.3 / 0.4 | — | 0.0 / 2.9 | 1.6 / 5.2 | 3.5 / 6.3 |
| D14 Nomic 12 | warm | 51.4 / 98.2 | 94.8 / 110.8 | 0.0 / 2.8 | 2.1 / 6.5 | 3.5 / 10.5 |
| D14 Nomic 640 | cold | -31.7 / -16.5 | — | -32.1 / -28.9 | -24.2 / -16.9 | 30.2 / 35.2 |
| D14 MiniLM 12 | cold | -0.1 / 2.3 | — | -0.2 / 0.5 | 1.6 / 4.1 | 3.9 / 4.9 |
| D14 MiniLM 12 | warm | 32.7 / 97.2 | 35.6 / 172.0 | -0.1 / 1.1 | 1.8 / 2.8 | 3.1 / 3.8 |
| D14 MiniLM 640 | cold | -32.1 / -23.9 | — | -32.0 / -25.5 | -24.7 / -15.2 | 30.1 / 46.0 |
| D4 Nomic 12 | cold | -0.3 / 0.5 | — | -0.1 / 2.0 | 1.8 / 2.4 | 3.1 / 3.9 |
| D4 Nomic 12 | warm | 97.6 / 157.4 | 115.0 / 149.6 | 0.0 / 1.0 | 1.6 / 2.8 | 3.5 / 5.1 |
| D4 Nomic 640 | cold | -27.2 / -17.7 | — | -29.2 / -20.7 | -24.0 / -2.5 | 29.7 / 39.3 |
| D4 MiniLM 12 | cold | -0.6 / 3.0 | — | 0.5 / 2.8 | 1.6 / 4.0 | 3.8 / 5.3 |
| D4 MiniLM 12 | warm | 104.5 / 185.5 | 44.6 / 166.8 | 0.0 / 3.5 | 2.0 / 6.8 | 3.2 / 5.4 |
| D4 MiniLM 640 | cold | -31.6 / -17.9 | — | -30.4 / -26.1 | -25.0 / -16.7 | 30.6 / 34.6 |

No cold proposal produced a quote or an embedding. Every exact key and
supported source reached the configured request, with no insertion on
ambiguity. The second Mac MiniLM 640 cold supported pair took 501,635 µs
for words (timeout, zero bytes) and 363,743 µs for configured (951 bytes).
We retain the pair and disqualify MiniLM. This does not attribute the
timeout to the encoder. In D14 Nomic 12 the tenth warm proposal baseline
and fourth configured detail turn also crossed the overall deadline.

## Work inside the probe

The passive path reuses its word inventory, checks all grants around
encoding, and decodes the current vectors concurrently with preparation.
It carries just enough information to verify the full authorized set after
the pinned read. The local adapter uses ReqLLM's provider preparation
directly. No question rebuilds the index. Publication still checks the
generation and writes the completed replacement as one unit.

Five additional calls per warm probe path collect stage counters. They
never enter the pairs. The table shows **calls / total ms** on selected
runs. Journal through dispatch use OTP call-time counters for scheduled
work, including operations shared with word lookup. Metadata and embedding
use elapsed callback time. Stages overlap, can be nested and exclude
unfinished callback time, so adding the columns would be misleading.

| Run | Path | Journal | Candidates | Vector file | Permission hooks | Ranking | Snapshot checks | Dispatch | Metadata | Embedding |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Mac Nomic 12 | detail | 10 / 9.37 | 5 / 2.89 | 5 / 1.17 | 280 / 1.28 | 5 / 0.14 | 15 / 3.64 | 5 / 0.01 | 15 / 27.55 | 5 / 62.97 |
| Mac Nomic 12 | proposal | 10 / 10.34 | 5 / 2.99 | 5 / 1.20 | 190 / 0.95 | 5 / 0.12 | 10 / 2.69 | 5 / 0.01 | 10 / 18.49 | 5 / 70.57 |
| Mac Nomic 640 | detail | 10 / 354.66 | 5 / 69.22 | 5 / 63.86 | 10320 / 19.08 | 5 / 3.24 | 15 / 16.68 | 5 / 0.00 | 15 / 24.06 | 5 / 74.86 |
| Mac Nomic 640 | proposal | 10 / 354.88 | 5 / 72.22 | 5 / 64.32 | 7090 / 13.85 | 5 / 5.34 | 10 / 9.85 | 5 / 0.01 | 10 / 17.44 | 5 / 69.56 |
| Mac MiniLM 640 | detail | 10 / 376.68 | 5 / 98.28 | 5 / 35.24 | 10320 / 26.70 | 5 / 8.00 | 15 / 9.66 | 5 / 0.01 | 15 / 26.14 | 5 / 36.61 |
| Mac MiniLM 640 | proposal | 10 / 364.99 | 5 / 86.55 | 5 / 34.37 | 7090 / 12.20 | 5 / 1.87 | 10 / 6.82 | 5 / 0.01 | 10 / 17.53 | 5 / 33.80 |
| VM Nomic 640 | detail | 10 / 265.52 | 5 / 77.09 | 5 / 70.48 | 10320 / 21.55 | 5 / 6.28 | 15 / 15.68 | 5 / 0.01 | 15 / 17.57 | 5 / 122.86 |
| VM Nomic 640 | proposal | 10 / 256.42 | 5 / 80.29 | 5 / 69.56 | 7090 / 17.80 | 5 / 4.84 | 10 / 10.40 | 5 / 0.01 | 10 / 12.40 | 5 / 87.82 |
| VM MiniLM 640 | detail | 10 / 222.51 | 5 / 83.74 | 5 / 34.63 | 10320 / 21.24 | 5 / 1.78 | 15 / 11.90 | 5 / 0.01 | 15 / 14.37 | 5 / 37.46 |
| VM MiniLM 640 | proposal | 10 / 225.06 | 5 / 84.77 | 5 / 34.46 | 7090 / 17.08 | 5 / 2.59 | 10 / 10.74 | 5 / 0.01 | 10 / 10.29 | 5 / 36.38 |

The [raw profiles](timing.jsonl) also record slot inventory, permission
passes, vector scoring and publication. For example, the Mac Nomic 640
build performed 40 document calls, 41 snapshot checks and one publication
(1,712 µs of scheduled work). The five supported paraphrases made 15
metadata calls and 15 snapshot checks, including the check after source
expansion. No profile contains prompts, project paths, excerpts or
vectors. [Reproduction instructions](README.md#reproduction) include
the host labels and exact policy revision.
