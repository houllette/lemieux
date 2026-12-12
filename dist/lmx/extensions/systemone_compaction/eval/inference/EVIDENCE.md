# Which steps in the loop helped?

[Main comparison](FINDINGS.md) · [Extraction](EXTRACTION.md) · [Design and reproduction](README.md)

## Repeated text and variable evidence

All policies passed the 12 log trials in the primary `fresh-*` comparison.
Local repeated-line encoding took median time from 3.62 s to 2.75 s and
cost from $0.004876 to $0.003297 per verified success. The adaptive
evidence-only arm never asked for a score here. Its prompts already fit
the deterministic policy. The full always-on policy spent 67 decisions
on those same tasks. It took 3.55 s and cost $0.004577 per success.

[Variable logs](variable.exs) mix routine lines with unrelated measurements
and indirect clues. In one case a failure names a job, which names a pool,
which names a rack, which identifies a machine. The first version of the
log selector stopped after two links. It dropped a required line four times
in 126 sessions. Terra twice and Sol once recovered the answer. Luna failed.
A task score alone would have hidden three losses of evidence.

The selector now follows linked identifiers to closure within the bounded
read. On a repeat of the failing case at the same values (`repair-*`),
all 21 views preserved the required information. Terra and Sol passed all
seven policies each. Luna passed one. The other six returned the job code
in place of the machine. The table uses another set of values on all six
cases and three generators after the repair (`linked-*`).

| Policy | Verified | Generations | Jev | Extra reads | USD/pass | Median | p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Ordinary | 17/18 | 36 | 0 | 0 | 0.003631 | 2.80 s | 4.44 s |
| Deterministic | 17/18 | 39 | 0 | 1 | 0.002590 | 3.33 s | 37.87 s |
| Adaptive | 16/18 | 42 | 35 | 6 | 0.004391 | 3.67 s | 7.24 s |
| Batched | 15/18 | 53 | 71 | 84 | 0.005486 | 8.13 s | 13.07 s |
| Always | 17/18 | 40 | 97 | 6 | 0.004286 | 4.42 s | 9.70 s |
| Evidence only | 15/18 | 53 | 16 | 73 | 0.005605 | 6.71 s | 13.48 s |
| Shadow | 16/18 | 36 | 90 | 0 | 0.004018 | 3.27 s | 4.37 s |

No marked lines were lost in these 126 sessions. That result depends on
the scorer. Offline tests with uniformly low scores at this stage hid the
changed operator, unit limit or latest destination. Of 35 trials that
omitted variable lines, 25 had recovery reads. Multiple reads can occur
in one generation. The deterministic tail is one Sol `units` attempt with
two generations and no recovery. With 18 observations p95 is the maximum.

Every failure here came from Luna. On the linked case it returned
`J255/P141` instead of `ivory/P141` under every policy, including full
context. The answer hashes in [the measurements](results/trials.csv)
can be compared with the SHA-256 of those strings. Preserving the evidence
and following the chain are separate problems. **Prefer `log_runs`** for
repeated output. Keep scoring of variable lines experimental.

### Require a positive signal

The final selector encodes repeats but keeps variable lines unless a block
with variable evidence scores at least 0.65. Only then can it drop other
blocks below the low threshold. This protects against uniformly low scores.
An offline test that makes one irrelevant block look highly relevant can
still hide required context. A scorer's certainty cannot establish the
safety of removing evidence.

On the same six cases and values in a different order (`selective-*`),
only 7/126 trials omitted variable lines, down from 35. None omitted a
marked line. Batched and evidence-only recovery reads fell from 84 and
73 to 23 and 18. Timing and answers varied even on the controls.

| Final policy | Verified | Generations | Jev | Extra reads | USD/pass | Median | p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Ordinary | 16/18 | 40 | 0 | 2 | 0.004091 | 3.13 s | 7.06 s |
| Deterministic | 18/18 | 42 | 0 | 2 | 0.002443 | 2.91 s | 12.17 s |
| Adaptive | 17/18 | 42 | 33 | 3 | 0.004502 | 3.14 s | 5.79 s |
| Batched | 17/18 | 42 | 60 | 23 | 0.003878 | 3.64 s | 10.03 s |
| Always | 17/18 | 41 | 98 | 2 | 0.004264 | 3.84 s | 6.31 s |
| Evidence only | 15/18 | 42 | 16 | 18 | 0.003847 | 3.47 s | 8.71 s |
| Shadow | 17/18 | 39 | 95 | 2 | 0.004116 | 3.15 s | 8.36 s |

```sh
python3 -B report.py --runs 'fresh-*' --kind logs
python3 -B report.py --runs 'variable-*'
python3 -B report.py --runs 'repair-*' --group model
python3 -B report.py --runs 'linked-*'
python3 -B report.py --runs 'selective-*'
```

## Verify the draft or guide the first answer?

The [draft check](review.exs) runs after a generation. It asks Jev whether
the answer identifies the correct entity and all its values. A vote below
0.8 on either question triggers one second look with instructions to
trace the entity and verify the values. Each policy faced eleven cases on
three generators. These are independent executions. Compare each revision
to its own draft as the starting quality varied.

| Policy | Final | Generations | Jev | USD/pass | Median | p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Planned reads | 30/33 | 34 | 0 | 0.002090 | 1.22 s | 4.72 s |
| Guidance up front | 32/33 | 34 | 0 | 0.001990 | 1.28 s | 4.72 s |
| Always recheck | 32/33 | 72 | 0 | 0.006360 | 2.61 s | 8.64 s |
| Ask Jev first | 30/33 | 65 | 33 | 0.005843 | 2.90 s | 7.63 s |

Jev flagged all three wrong drafts and **27 of 30 correct drafts**. The
generator repaired none of the errors. Always rechecking began with 32/33
correct and changed no grades either. Only Luna missed a case. Terra and
Sol each passed all eleven before and after both kinds of review. This
does not support a general stop hook. Try the short guidance in the
original request for this kind of work.

```sh
python3 -B report.py --runs 'draft-*'
python3 -B report.py --runs 'draft-*' --detail review --group model,arm
```

## Two failing CI jobs

This adaptation of [the example in the talk](https://youtu.be/cYcYfM9Mvwo?t=851)
specifies two filenames, the active build and a triage rule. A passing
retry means flaky. Repeated failures require the base result to distinguish
a new problem from an existing one. A missing retry means unknown. The
[fixtures](ci.exs) mix in attempts for other builds. The agent must classify
both jobs, calculate an excess in milliseconds and cite every required
line. This is a controlled test of the idea with different inputs and
providers. It cannot reproduce the talk's percentages.

| Policy | Luna / Terra / Sol, each of 6 | Verified | Generations | Jev | USD/pass | Median | p95 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Ordinary | 0 / 5 / 6 | 11/18 | 42 | 0 | 0.012876 | 4.52 s | 10.69 s |
| Adaptive | 3 / 3 / 4 | 10/18 | 50 | 18 | 0.014394 | 7.49 s | 55.57 s |
| Batched | 3 / 5 / 6 | 14/18 | 38 | 74 | 0.009369 | 5.68 s | 26.08 s |
| Always | 3 / 6 / 6 | **15/18** | 40 | 116 | 0.008581 | 5.65 s | 25.72 s |
| Plan both reads | 0 / 6 / 6 | 12/18 | 21 | 0 | 0.011914 | **2.07 s** | 10.80 s |
| Plan + exact encoding | 2 / 6 / 6 | 14/18 | 21 | 0 | **0.005289** | 2.37 s | 10.14 s |
| Plan + adaptive evidence | 0 / 5 / 6 | 11/18 | 21 | 0 | 0.006564 | 2.10 s | 12.18 s |
| Plan + repeated decisions on evidence | 2 / 5 / 6 | 13/18 | **19** | 110 | 0.009412 | 2.60 s | 5.40 s |

**Plan known reads first.** The ordinary agent already issued reads in
pairs in all 18 sessions. A host that knew the two allowed files avoided
a round trip asking the generator what to read. Adding exact encoding
lowered fresh input across all attempts from 116,594 to 62,639 tokens
at the same 21 generations. Relative to the ordinary loop this combination
reduced cost per success by 59% and median by 47%, with three wins and
no losses. Terra and Sol both verified all six. Results for the
two tiers together were 11/12 for ordinary and 12/12 for either plan
with or without exact encoding.

**A repeat can change the outcome.** The planned adaptive evidence policy
used the same local encoding rule because little variable text remained.
It never asked Jev. Its 11/18 against 14/18 for the deterministic plan
shows how much the grade can vary even with the same intervention.
All 144 sessions retrieved every required source line. No policy hid
a critical line. Always got one more verified result than plan + encoding
in aggregate. It took longer and cost more. The six scenarios share a
single template, and p95 here is the maximum of eighteen observations.
These differences are too uncertain to pick a general default.

```sh
python3 -B report.py --runs 'ci-*'
python3 -B report.py --runs 'ci-*' --detail corpus --group model,arm
python3 -B report.py --runs 'ci-*' --detail decisions
```

## Does more thinking find the right source?

On 30 [repository investigations](corpus.exs), Terra returned the right
facts 29 times with the ordinary loop, with effort selection once per
prompt and with repeated decisions. The tasks span six clusters. They ask
for source locations that have to be both retrieved and cited. An answer
can be useful while still failing this stricter contract.

| Policy | Facts | Verified | Generations | Jev | USD/pass | Median | p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Ordinary | 29 | 27 | 137 | 0 | 0.016462 | 9.74 s | 20.57 s |
| Fixed low | 30 | 29 | 138 | 0 | 0.017060 | 9.44 s | 16.93 s |
| Fixed high | 28 | 27 | 141 | 0 | 0.016538 | 9.45 s | 21.23 s |
| Effort once | 29 | 28 | 137 | 30 | 0.015530 | 10.36 s | 19.27 s |
| Always | 29 | 28 | 141 | 278 | 0.015607 | 11.52 s | 22.06 s |

The single check chose high effort on all 137 generation requests. The
repeated policy used high on 139 of 141. Both gained a citation on
`logjoin-slowest-query-service`. The ordinary loop retrieved the required
lines but missed the citation contract. For the single check the paired
95% interval for accuracy gain is 0 to 10 points. The cost ratio spans
0.73 to 1.37. These measurements provide little reason to ask repeatedly.

Two misses in the original three policies illustrate the difference
between grades and consequences.

* In `depslarge-include-path-vendor` all three gave the correct directory
  and cited the variable assignment and `build/rules.build:8`. That line
  uses the variable. The prompt asked for the directive that loads the
  override on line 5. It is a strict citation loss.
* In `depslarge-transitive-source` all three returned `metricsd/1.0.0`
  from `locks/prod/ledger.lock`. The [profile](../../../../../../eval/corpus/investigators-v2/repos/depslarge-transitive-source/build/profiles/prod.env)
  points to `locks/p2`. None retrieved any of the three required rows
  establishing `ledgercore/0.9.4`. The three [answer digests](results/trials.csv)
  for these two examples match the corresponding strings with their cited
  lines. This is a genuine retrieval loss. A cheap check of whether the
  controlling configuration was read could be more useful here than
  another assessment of the question's difficulty.

**Lower effort can cost more.** We ran fixed low and high effort in
separate later blocks on the same 30 tasks. Low was the only policy to
get the lockfile right. It took eight generations on that task, reading
all three required rows. Fixed high stopped after three generations on
the wrong file and also missed a source for `callgraph-signal-quota-pager`.
Low had the smallest output total (8,038 tokens) and the largest fresh
input (449,719 tokens, against 393,269 on high). Even with 29 verified
answers it had the highest cost per success. Both fixed policies still
missed the include directive. A single vote that always selects high
effort differs little from a fixed setting. Those two runs themselves
differed by a verified answer. No policy established both savings and
quality on these six clusters.

The earlier `corpus-terra`, `corpus-terra-rates` and `corpus-sol` blocks
used one task per cluster. All 48 retrieved and cited the required lines.
Eleven failed on [format alone](spellings.json). Their original strict
scores remain in the data. Later prompts explicitly specify the separator.

```sh
python3 -B report.py --runs corpus-current 'investigate-*' 'effort-*'
python3 -B report.py --runs corpus-current 'investigate-*' 'effort-*' --detail corpus
python3 -B report.py --runs corpus-current 'investigate-*' 'effort-*' --detail decisions
python3 -B report.py --runs corpus-current 'investigate-*' 'effort-*' --pair low effort
```

## What happens on resume?

These are continuations of sessions with seven real file reads. The
question either needs a value from a past read or switches to a new
task. The `reuse` case adds two real warm-up exchanges. Costs include
those exchanges. Times cover the measured follow-up alone.

In the initial `history-*` runs, only **5 of 26** reuse trials reported
any cache reads on the follow-up. Neither warm-up reported hits. A
recent request is an unreliable indicator of a warm cache. The test
does not isolate how a provider's cache would behave on sustained
production traffic.

The five matched policies on Terra and Sol each passed 16/16. These are
four scenarios with two values on each model. The first measurements
used the earlier SDK, with the interrupted Terra block finished on
ReqLLM. The keep threshold controls which old reads remain in view.
Raising it from 0.1 to 0.8 stresses the risk of removing useful history.

| Policy | Generations | Jev | Missing critical read | Recovery reads | USD/pass | Median | p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Original | 24 | 0 | 0 | 0 | 0.012642 | 1.10 s | 2.96 s |
| Projection, 0.1 | 24 | 16 | 0 | 0 | 0.012667 | 1.24 s | 2.23 s |
| Forecast, 0.1 | 24 | 8 | 0 | 0 | 0.012274 | 1.16 s | 2.10 s |
| Projection, 0.8 | 31 | 16 | 4 | 10 | 0.008492 | 1.19 s | 8.59 s |
| Forecast, 0.8 | 29 | 8 | 4 | 6 | 0.008759 | 1.27 s | 6.18 s |

At 0.1 the scorer kept the archive every time. The forecast avoided
half the calls by skipping the small and recently used cases. The
other differences at that threshold reflect run variability, including
cache reads. At 0.8 both policies cut fresh input from 25,988 to 2,356
tokens across the four large, unrelated continuations. On the four
that needed the identifier, projection alone raised fresh input from
25,976 to 30,267 tokens and required eleven generations in place of four.
The final answers conceal that recovery cost.

The original policy includes a replacement for one interrupted Terra
request. Counting the interruption instead gives 15/16, median 1.13 s,
p95 12.10 s and unknown total cost.

```sh
python3 -B report.py --runs 'history-terra*' 'history-sol' --arms baseline --first-attempt
```

### Add the built-in history control

The `resume-*` rerun used ReqLLM throughout, new values and all three
generators. The extra control applies Lemieux's existing tool-result
stubs with the window lowered to reach the archive. Every policy passed
12/12. Only two of eighteen reuse continuations reported a cache hit
on the final request. One reported a hit during warm-up.

| Policy | Generations | Jev | Missing critical read | Recovery reads | USD/pass | Median | p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Original | 18 | 0 | 0 | 0 | 0.008709 | 1.18 s | 24.76 s |
| Stubs | 23 | 0 | 3 | 5 | 0.005938 | 1.16 s | 7.20 s |
| Projection, 0.1 | 18 | 12 | 0 | 0 | 0.008228 | 1.28 s | 1.69 s |
| Forecast, 0.1 | 18 | 6 | 0 | 0 | 0.008215 | 1.09 s | 2.38 s |
| Projection, 0.8 | 21 | 12 | 3 | 3 | 0.005768 | 1.42 s | 3.22 s |
| Forecast, 0.8 | 21 | 6 | 3 | 3 | 0.006896 | 1.35 s | 3.04 s |

**Count recovery as part of the policy.** Stubs used no scorer and saved
most of the dollars of relaxed projection. Both hid the identifier on
all three tasks that needed it. Each then consumed more than 21,500
fresh tokens on those tasks against 19,482 with the original history.
Use the forecast to skip low-value calls when a host knows its costs.
Keep the conservative threshold and the original source available. The
forecast estimates savings and cannot judge relevance.

The p95 is the maximum here. One Sol request for the identifier took
24.76 seconds, with 24.73 seconds to first activity. Every other baseline
follow-up finished within 1.84 seconds. There is no basis for attributing
the apparent tail improvement to a faster read.

```sh
python3 -B report.py --runs 'history-terra*' history-sol
python3 -B report.py --runs 'history-terra*' history-sol --group case,arm
python3 -B report.py --runs 'resume-*'
python3 -B report.py --runs 'resume-*' --group case,arm
```
