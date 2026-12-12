# Where a second model earns its keep

**Keep the general loop unchanged by default.** For a large, unfamiliar
tool catalog, try a single batch on a fast hosted scorer or the two-stage
selector on a local one. For repeated log output,
start with the deterministic encoder. When a host already knows the inputs
and required fields, test an explicit read plan and extraction with a
fallback. Leave the generator in charge of open-ended diagnosis.

[Methods and reproduction](README.md) · [Workflow delegation](WORKFLOWS.md) · [Evidence and reasoning](EVIDENCE.md) · [Clairic results](EXTRACTION.md) · [How to opt in](../../../../../../docs/configuration.md#system-one-inference) · [Measurements](results/trials.csv)

These are development measurements on synthetic tasks, collected on
11–12 December 2026 on a branch of Lemieux 1.3.0 at `548c78ea`. Jev
decisions ran on TypeSafe. Luna, Terra and Sol ran through the native Codex
subscription route. Gemma, Qwen, Clef Flash, Nimble and both sizes of
Clairic ran locally. Dollars below are **API equivalents per verified
success**. A failed attempt adds cost and time. Actual subscription charges
and local hardware costs are outside this comparison.

## What to try first

| Workload | Intervention and comparison | Verified answers | Cost per success | Median time | Availability |
| --- | --- | ---: | ---: | ---: | --- |
| Mixed short tasks, logs and MCP | [Adaptive against ordinary](#what-happened-in-the-full-agent-loop) | 35 vs 25 of 36 | −52% | −16% | Opt in. All gains came from MCP. |
| 64 tools | [One Jev batch against lexical top two](#a-single-batch-can-beat-the-tree-on-a-hosted-scorer) | 49 vs 35 of 54 | −46% | −19% | Opt in with `wide_discovery`. |
| Two failing CI jobs | [Plan reads and encode repeats against ordinary](EVIDENCE.md#two-failing-ci-jobs) | 14 vs 11 of 18 | −59% | −47% | `log_runs` ships. The host must supply the plan. |
| Closed directory | [Plan selected lookups and log read against all schemas](WORKFLOWS.md#let-the-host-start-the-work) | 46 vs 46 of 48 | −75% | −54% | Experiment with prior authorization. |
| Three fields per record | [Full Clairic, Jev and Terra against Terra](EXTRACTION.md#live-handoff-on-new-records) | 19 vs 20 of 20 | −28% | 6.53 vs 1.42 s | Host extraction API. Keep independent checks. |

The rows answer different questions. Read each across, with its own
control. The last row applies a hypothetical hosted price to local
extraction and measures local latency. These percentages cannot be
combined to forecast a session.

## What happened in the full agent loop

The primary ReqLLM rerun used 12 tasks on three generators. Each block ran
the same seven policies on every task, plus four diagnostic arms on the
subsets where they apply. There were 300 sessions. Log analysis, large
catalogs and ordinary short tasks have equal weight here. Real users are
unlikely to see that exact mix.

| Policy | Verified | Generation calls | Jev calls | USD/pass | Median | p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Ordinary loop | 25/36 | 108 | 0 | 0.004043 | 4.21 s | 10.89 s |
| Deterministic | 30/36 | 100 | 0 | 0.002618 | 3.42 s | 8.83 s |
| Effort alone | 25/36 | 106 | 36 | 0.004045 | 4.67 s | 10.28 s |
| Adaptive | **35/36** | 89 | 50 | **0.001935** | 3.55 s | 9.14 s |
| Batched | 34/36 | 90 | 121 | 0.002223 | **3.40 s** | 11.45 s |
| Always | 34/36 | **82** | 203 | 0.002389 | 3.55 s | 15.85 s |
| Shadow | 25/36 | 105 | 283 | 0.004169 | 4.79 s | 9.71 s |

**Adaptive** cut cost per success by 52% and median time by 16% relative
to the ordinary loop. Against the deterministic control it cost 26% less
per pass but took 3.7% longer at the median. It gained 10 answers and lost
none against baseline. The family-level paired 95% bootstrap interval for
the accuracy difference is +8.3 to +52.8 percentage points. Against the
deterministic control it gained five and lost none, interval 0 to +33.3
points. All gains came from the four MCP tasks. Even zero observed losses
across twelve independent families would allow an upper 95% bound of 26.5%
on the chance of a losing family. These cases cannot establish general
equivalence within two points.

In the same paired resampling, adaptive cost per pass was 26% to 74% of
baseline, with median time at 51% to 108% of baseline. Against deterministic
the intervals widened to 46%–104% for cost and 65%–129% for median time.
The promised speedup is particularly sensitive to the mix of tasks.

**Always** avoided the most generations. It also sent 111,038 tokens
to the decision service, on top of 72,434 uncached input tokens to the
generator. Its serial decisions took 19.1 seconds, 11.1% of elapsed time.
It requested high effort on 52 of 82 turns and low effort on none. The
remaining time includes generation, tools, network variation and startup.
In one 16.38 s Sol task only 0.46 s was decision time. The p95 regression
is observed end to end. Removing the measured time for every decision,
while keeping subsequent work fixed, would put always at 2.97 s median
and **14.75 s p95**. Even free decisions would still leave it at
$0.002251 per pass. Adaptive would reach 3.39 s median and 8.85 s p95.

| Generator | Ordinary | Deterministic | Adaptive | Always | Always USD/pass vs ordinary |
| --- | ---: | ---: | ---: | ---: | ---: |
| Luna | 8/12 | 9/12 | 12/12 | 10/12 | +39% |
| Terra | 8/12 | 10/12 | 11/12 | 12/12 | −41% |
| Sol | 9/12 | 11/12 | 12/12 | 12/12 | −45% |

This difference matters. A decision costing fractions of a cent can be
expensive relative to another turn on the lowest-priced model. The earlier
SDK holdout scored 36/36 with `always`. The ReqLLM repeat missed two Luna
lookups. The values, order and provider conditions changed as well. These
runs cannot assign the change to the client library.

**Shadow** proposed the right initial schemas on 12/12 lookups. With those
proposals withheld the generator passed only one. It then kept searching,
triggering more decisions, and reached the 14-call scoring ceiling on every
catalog task. Shadow recommended shortening only two log views, neither
missing a marked line. Its usage cannot predict the cost of acting on a
decision that would end a search.

For the 12 short trials, every policy passed. Median time was 2.86 s for
the ordinary loop, 2.89 s for deterministic and 3.24 s for always. Paying
for general intent and risk classification on these tasks bought no
observed improvement.

```sh
python3 -B report.py --runs 'fresh-*' --group model,arm
python3 -B report.py --runs 'fresh-*' --group kind,arm
python3 -B report.py --runs 'fresh-*' --detail decisions
python3 -B report.py --runs 'fresh-*' --pair baseline adaptive
python3 -B report.py --runs 'fresh-*' --pair deterministic adaptive
```

### What if most tasks are short?

Here is the same primary sample reweighted to an illustrative 10% log
investigations, 5% large-catalog lookups and 85% short tasks. Each class
retains the original balance of generators. This hypothetical mix tests
how sensitive the results are to usage. Latency percentiles come from the pooled
distribution after weighting.

| Policy | Expected verified | USD/pass | Median | p95 |
| --- | ---: | ---: | ---: | ---: |
| Ordinary | 95.4% | 0.001521 | 2.88 s | 6.12 s |
| Deterministic | 97.5% | 0.001311 | 2.94 s | 5.63 s |
| Adaptive | 99.6% | 0.001234 | 3.02 s | 5.20 s |
| Always | 99.2% | 0.001410 | 3.35 s | 16.38 s |

Adaptive's cost advantage over deterministic shrinks to 5.8% here. With
the log share held at 10%, raising large catalogs to 25% increases that
advantage to 20.5% while the median is 16.7% slower. The single slow Sol
observation now has enough weight to determine the always-on p95. Change
the three relative weights to see the trade-off for a different traffic mix.

```sh
python3 -B report.py --runs 'fresh-*' --arms baseline deterministic adaptive always --mix 10 5 85
```

### Restrict the tree to discovery

To isolate the value of asking fewer questions, repeat the 12 holdout
families with fresh values and all three generators. `focused` uses the
same discovery tree as `always`. It preserves distinct lines, encodes
repetitions in Elixir and leaves reasoning effort alone. This is a new
measurement of all five arms. The timing of the controls also changed.

| Policy | Verified | Generations | Jev | USD/pass | Median | p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Ordinary | 25/36 | 107 | 0 | 0.003992 | 4.42 s | 9.88 s |
| Deterministic | 29/36 | 102 | 0 | 0.002747 | 4.54 s | 13.49 s |
| Adaptive | 35/36 | 89 | 50 | 0.001862 | 3.80 s | 10.29 s |
| Always | 36/36 | 78 | 195 | 0.002226 | 3.54 s | 9.82 s |
| Focused | 35/36 | 80 | 24 | 0.001659 | 3.16 s | 11.76 s |

The focused policy won ten pairs and lost none against ordinary. Against
deterministic it won six and lost none. Its cost per success was 42% of
ordinary (paired 95% interval 24–61%) and 60% of deterministic (39–85%).
Yet its p95 was 119% of ordinary. The two slowest focused trials were
Luna on `cross` and Sol on `change`. In the first, both correct schemas
were present. Luna spent all five turns making eight discovery calls.
In the second, no decision model ran. Timing variation alone can swamp
the effect of the helper in a sample this small.

Always had a perfect score here and the best p95. Focused spent 25% less
per success but lost the `cross` task. Adaptive missed `bridge` instead.
Both misses were on Luna. On the 10/5/85 mix, focused would cost
$0.001171 per success against $0.001329 for deterministic, a 12% saving
that misses the 20% threshold. Its p95 would still be 11.76 s.

```sh
python3 -B report.py --runs 'focused-*'
python3 -B report.py --runs 'focused-*' --pair baseline focused
python3 -B report.py --runs 'focused-*' --pair deterministic focused
python3 -B report.py --runs 'focused-*' --mix 10 5 85
```

## Tool discovery

On the four positive lookups across three generators, `tree` alone exposed
the right tools and solved 12/12 tasks. It made 24 decisions, 30 generations,
cost $0.001106 per success and took 3.25 s at the median. Offering all 64
schemas also solved 12/12 with 24 generations, at $0.009727 per success and
3.36 s median. The latter had a faster p95, 5.88 s versus 8.69 s. The
deterministic top two passed 6/12. Manual discovery passed 1/12 under a
five-turn ceiling.

A larger test uses 27 questions across three new 64-tool catalogs, including
six questions with no applicable operation. A selection-only probe found
the right initial set or withheld it correctly 26/27 times with Jev's
two-stage tree. The full agent still needs to call the right operation and
answer correctly. With the original five-turn prompt, Luna solved 22/27
with the tree and 26/27 with always. Manual discovery solved only the six
negative questions. The wording about returning `NONE` for an unavailable
operation and the turn limit could both disadvantage manual search.

### Local generators

The same pattern appeared with local generation and hosted Jev. In the
`hold-gemma` and `hold-qwen` blocks, **all improvements were in tool
discovery**. Gemma passed 4/4 log tasks and 3/4 short tasks with each
general policy below. Qwen passed 1/4 and 2/4 respectively. Using a tree
did not fix those misses.

| Generator | Ordinary | Deterministic | Adaptive | Always | Tree alone, MCP subset | All schemas, MCP subset |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Gemma 4 12B | 9/12 | 9/12 | 10/12 | 11/12 | 4/4 | 4/4 |
| Qwen 3.8 27B | 3/12 | 5/12 | 6/12 | 7/12 | 4/4 | 2/4 |

With Gemma on the earlier development mix, adaptive scored 11/12 with
each of local Clef Flash, local Nimble and hosted Jev. The two local
scorers used the previous SDK in those blocks. The selection-only tests
below used ReqLLM for all three.

### Initial selection on the larger directories

Each scorer sees the same 27 goals and the same catalogs. A positive hit
requires **all** the right tools in the first selection. A negative hit
requires no suggestion. Extra schemas are counted separately. The two
stages of the tree can finish early when no group qualifies.

| Method | Positive | Negative | Extra schemas | Decisions | Median wall time |
| --- | ---: | ---: | ---: | ---: | ---: |
| Two lexical matches | 11/21 | 0/6 | 39 | 0 | — |
| Jev, score eight | 16/21 | 6/6 | 1 | 27 | 0.13 s |
| Jev, tree | 20/21 | 6/6 | 0 | 49 | 0.26 s |
| Jev, all 64 | 21/21 | 5/6 | 1 | 27 | 0.18 s |
| Clef Flash, score eight | 16/21 | 5/6 | 3 | 27 | 7.48 s |
| Clef Flash, tree | 19/21 | 5/6 | 2 | 48 | 10.69 s |
| Nimble, score eight | 16/21 | 5/6 | 6 | 27 | 2.87 s |
| Nimble, tree | 16/21 | 5/6 | 11 | 49 | 13.21 s |
| Clef Flash, all 64, 60 s deadline | 17/21 | 5/6 | 4 | 27 | 24.85 s |
| Nimble, all 64, 60 s deadline | 12/21 | 4/6 | 21 | 27 | 24.60 s |

Asking about every operation in a single call cost Jev 127,943 input
tokens across the 27 probes, versus 97,966 for the tree. The tree spent
less on inference but paid for more round trips. Both local models hit the
20-second deadline on **all** wide calls. Six failures per model withheld
tools on negative questions and earned a nominal hit. Those runs had
zero valid hits. Use `--detail catalog` to distinguish the two.

Even with a minute per request, the local models selected better using
the tree. Clef Flash had 24 valid hits in the tree and 22 on the wide
batch. Nimble had 21 and 16. One of Nimble's misses (`reference`) was a
server error after 29.5 s. A separate retry succeeded in 26.4 s. It
doesn't replace the failure. The wide batch also exposed 21 unnecessary
schemas on Nimble. Moving the same model to faster hardware could change
the latency conclusion without fixing any of those extra selections.

### Did the prompt or turn limit cause the manual failures?

We ran the same 27 questions on Luna with two instructions and two
turn limits. The original text says to return `NONE` if no offered
operation answers the question. The directed version tells the agent
to search and enable a hidden match before concluding it is absent.
Positive questions require one or two specific successful operations.
Negative questions require `NONE` and no successful remote operation.

| Prompt and limit | Manual positive | Manual negative | Tree positive | Tree negative | Empty manual searches |
| --- | ---: | ---: | ---: | ---: | ---: |
| Original, 5 | 0/21 | 6/6 | 17/21 | 5/6 | Unrecorded |
| Original, 9 | 1/21 | 6/6 | 18/21 | 5/6 | 53/54 |
| Directed, 5 | 1/21 | 6/6 | 18/21 | 6/6 | 29/31 |
| Directed, 9 | 1/21 | 6/6 | 17/21 | 6/6 | 28/29 |

Neither intervention closed the gap. None of the 54 manual attempts
with nine turns exhausted its allowance. The existing [search](../../../../../../lib/lemieux/extensions/mcp_discovery.ex)
requires **every** query term to occur in the name or description.
Giving the generator more turns to repeat empty searches has limited
value. An alternative worth comparing is to offer near matches when
an exact search fails. These trials only test the existing search.

```sh
python3 -B report.py --runs 'catalog-luna-*' 'catalog-directed-*' 'catalog-long-*' 'catalog-time-*' --arms baseline tree --group variant,arm --detail catalog
```

### A single batch can beat the tree on a hosted scorer

We repeated the directed nine-turn comparison on Terra. Each row covers
the same 27 cases on both generators. These 540 sessions include the
nine-turn directed Luna baseline and tree above. The additional lexical
control exposes eight likely schemas instead of two. The index supplies
only names and descriptions in the user prompt. The generator must still
enable the operations. The staged control asks about eight and expands
to all 64 only after a valid empty vote.

| Policy | Luna | Terra | Verified | Generations | Jev | USD/pass | Median | p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Manual | 7 | 18 | 25/54 | 177 | 0 | 0.002592 | 3.96 s | 10.38 s |
| All schemas | 21 | 27 | 48/54 | 103 | 0 | 0.003789 | **3.04 s** | **4.47 s** |
| Compact index | 19 | 27 | 46/54 | 208 | 0 | 0.004052 | 6.10 s | 13.60 s |
| Deterministic | 14 | 21 | 35/54 | 170 | 0 | 0.001600 | 3.88 s | 14.47 s |
| Eight lexical | 19 | 25 | 44/54 | 148 | 0 | 0.001881 | 3.65 s | 8.98 s |
| Adaptive discovery | 19 | 25 | 44/54 | 157 | 82 | 0.001023 | 3.84 s | 10.73 s |
| Staged | 21 | 25 | 46/54 | 152 | 69 | 0.000989 | 4.01 s | 9.27 s |
| One wide batch | 22 | 27 | 49/54 | 132 | 54 | **0.000864** | 3.14 s | 8.39 s |
| Discovery tree | 23 | 27 | **50/54** | 146 | 118 | 0.000900 | 3.49 s | 13.93 s |
| Always | 23 | 25 | 48/54 | 142 | 410 | 0.001131 | 4.42 s | 8.92 s |

**Where one batch helped.** Relative to manual search, one
batch cost 67% less per success and took 21% less time at the median.
Against deterministic top two it cost 46% less and took 19% less time.
It gained 24 and 14 answers respectively with no paired losses. The
paired 95% intervals for accuracy gains were +31 to +57 and +15 to +39
points. The p95 ratios were 0.81 and 0.58 but the upper interval limits
were 1.54 and 1.57. All 27 questions share three directories.

This is the clearest case here for trying a single hosted decision.
It meets the point targets against those two controls. Against eight
lexical candidates, though, the median improvement was only 14% and
there were two losses. Against all schemas it gained six answers on
negative cases and lost five on positives, with 88% higher p95.
Luna answered every positive and failed every negative with all
schemas. Terra got both sets right. The result depends on how often
unanswerable requests occur and which model receives the tools.

**Selection is only one step.** Wide discovery initially exposed the
needed tools in 42/42 positive trials, yet only 37 produced verified
answers. The tree began with 40/42 and verified 38. The tree's extra
calls after searches meant the two arms sent similar total Jev input
(253,817 tree, 257,506 wide). A small index also adds up across requests.
It used 329,503 fresh generation input tokens against 52,510 for wide,
and took 76 more generation calls.

Use [`wide_discovery`](../../../../../../docs/configuration.md#system-one-inference)
to try the single batch on a route with adequate context and throughput.
The 64-tool study used an evaluation selector. When moving it into the extension we
compared the serialized ReqLLM bodies for all four prompt variants on
all 27 tasks using a local adapter. All 108 matched byte for byte. The
feature retains the first-prompt limit and leaves larger catalogs to
manual discovery. On a local scorer with slow wide batches, start with
`discovery` in `always` mode, with no other scored features.

```sh
python3 -B report.py --runs 'catalog-long-*' 'catalog-terra-*'
python3 -B report.py --runs 'catalog-long-*' 'catalog-terra-*' --group model,arm --detail catalog
python3 -B report.py --runs 'catalog-long-*' 'catalog-terra-*' --pair deterministic wide
python3 -B report.py --runs 'catalog-long-*' 'catalog-terra-*' --pair lexical wide
python3 -B report.py --runs 'catalog-long-*' 'catalog-terra-*' --pair fixed wide
```

### How cheap and fast do the decisions need to be?

**The pooled speedup hides two smaller ones.** A single batch beat
the deterministic control by 19% at the median across both models.
On Luna alone it took 3.69 s against 4.03 s, a 9% reduction. Terra
took 2.97 s against 3.37 s, a 12% reduction. The middle observations
in the pooled samples come from different tasks. Neither model by
itself cleared the 15% time target.

The table replaces each measured decision with the same price per
million input tokens and the same delay per call. Each row compares
with deterministic on the same tasks. Prices are in USD. The ceilings
would leave 20% savings per success and 15% savings at the median,
respectively. The two calculations are separate.

| Workload and policy | Jev share of cost | Price ceiling | Delay ceiling |
| --- | ---: | ---: | ---: |
| 64 tools, wide on Luna | 56.9% | 0.0298 | Even 0 ms misses |
| 64 tools, wide on Terra | 16.5% | 0.1841 | 21 ms |
| 64 tools, wide pooled | 25.6% | 0.1213 | 259 ms |
| 64 tools, tree pooled | 23.7% | 0.1170 | 25 ms |
| Mixed tasks, adaptive | 1.5% | 0.2698 | Even 0 ms misses |
| Mixed tasks, always | 5.7% | Even free misses | Even 0 ms misses |

At $0.042 per million, one wide batch cost 4% less per success than
deterministic on Luna and 49% less on Terra. Luna gained eight answers,
Terra six. Median decision times were 114 and 109 ms. Terra is the
stronger case for testing this policy on cost grounds. With the mixed
tasks, adaptive would need a constant delay of at most 14 ms just to
match the deterministic median. A faster endpoint alone cannot justify
turning on every check.

```sh
python3 -B report.py --runs 'catalog-long-*' 'catalog-terra-*' --group model,arm
python3 -B report.py --runs 'catalog-long-*' 'catalog-terra-*' --pair deterministic wide --limits
python3 -B report.py --runs 'catalog-long-*' 'catalog-terra-*' --pair deterministic tree --limits
python3 -B report.py --runs 'fresh-*' --pair deterministic adaptive --limits
python3 -B report.py --runs 'fresh-*' --pair deterministic always --limits
```

## Which model should reason?

In `tiers-*` we compared three fixed Codex models with three ways to
choose between them before the first generation. Every policy used
the same focused discovery and log settings. There were 432 sessions
on 72 tasks across 44 families. They include four short tasks, four
MCP requests, ten log questions, sixteen combined workflows, thirty
repository investigations and eight changes to actual files.
See [how routing works](README.md#controls-and-policies).

| Policy | Luna / Terra / Sol choices | Verified | Generations | Routing calls | USD/pass | Median | p95 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Always Luna | 72 / 0 / 0 | 54/72 | 324 | 0 | **0.002191** | 8.89 s | 22.71 s |
| Always Terra | 0 / 72 / 0 | **70/72** | 255 | 0 | 0.008059 | 6.54 s | 17.78 s |
| Always Sol | 0 / 0 / 72 | **70/72** | 272 | 0 | 0.018057 | 7.98 s | 36.25 s |
| Prompt length | 9 / 16 / 47 | 69/72 | 270 | 0 | 0.015882 | 7.08 s | 21.97 s |
| Batched questions | 0 / 72 / 0 | 69/72 | 254 | 72 | 0.008740 | 6.40 s | **15.56 s** |
| Simplicity first | 0 / 72 / 0 | **70/72** | 254 | 144 | 0.009176 | **6.09 s** | 16.88 s |

Each arm also used 40 Jev discovery calls. All six passed every edit.
These edits specify exact changes and paths, so they leave little room
for architectural mistakes. Luna failed 13 repository investigations,
four combined workflows and one log question. It saved 73% per success
against Terra but used 23 recovery reads against two, took 36% longer
at the median and lost 16 pairs without a win.

**The most expensive model was not consistently stronger.** Sol solved
both investigations Terra missed. Terra solved both Sol missed.
Sol cost 2.24 times as much per success, with a paired 95% interval
of 1.68 to 2.86 times. Its median was 22% higher and p95 twice as high.
The length rule sent 47 tasks to Sol and cost 97% more per pass than
staying on Terra.

**The first decision tree never switched models.** All 216 routing
calls succeeded. The tree followed the exception branch 57 times and
the complex-reasoning branch 15 times. Neither it nor the batch found
joint scores strong enough to leave the middle tier. The median time
spent asking was 167 ms for the tree and 105 ms for the batch.

The three policies that used Terra on every task are useful repeats.
They all missed the same two dependency investigations. For one the
fact was correct and the source was wrong. The batch also missed one
workflow. Staying on Terra used 493,617 fresh generation input tokens.
The tree consumed 560,279, despite making one fewer generation. Its 14%
higher cost per pass and 7% lower median reflect run variability as well
as routing overhead. Neither could be a benefit of changing tiers.

```sh
python3 -B report.py --runs 'tiers-*'
python3 -B report.py --runs 'tiers-*' --detail tiers
python3 -B report.py --runs 'tiers-*' --group kind,arm
python3 -B report.py --runs 'tiers-*' --pair tier_mid tier_low
python3 -B report.py --runs 'tiers-*' --pair tier_mid tier_high
python3 -B report.py --runs 'tiers-*' --pair tier_mid tier_tree
```

### Can a different question make the router useful?

We repeated all 72 tasks with four controls and three alternative
questions in `contrast-*`. The *economy* policy asks about complex
reasoning and only moves down to Luna. The *complexity first* tree
also moves up to Sol and verifies simplicity before moving down. The
*work profile* question picks one of mechanical work, localized
interpretation and investigation. All models and policies were named
before starting each block. No policy could change the model halfway
through a task.

| Policy | Luna / Terra / Sol choices | First | After resuming | Generations | Routing calls | USD/pass | Median | p95 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Always Luna | 72 / 0 / 0 | 54 | 54/72 | 365 | 0 | **0.001987** | 9.13 s | 22.41 s |
| Always Terra | 0 / 72 / 0 | 68 | 68/72 | 254 | 0 | 0.007963 | 6.24 s | **15.87 s** |
| Always Sol | 0 / 0 / 72 | 57 | **71/72** | 268 | 0 | 0.017746 | 8.57 s | 36.34 s |
| Prompt length | 9 / 16 / 47 | 57 | 70/72 | 275 | 0 | 0.017030 | 8.62 s | 28.49 s |
| Economy | 2 / 70 / 0 | **70** | 70/72 | 250 | 72 | 0.008920 | **5.66 s** | 15.93 s |
| Complexity first | 2 / 28 / 42 | 66 | **71/72** | 271 | 74 | 0.016479 | 7.29 s | 37.55 s |
| Work profile | 10 / 14 / 48 | 54 | 70/72 | 290 | 72 | 0.016928 | 8.47 s | 41.16 s |

Each row also used 40 discovery calls. The first column of grades
counts interruptions as failures. The remaining call, cost and latency
figures describe completed sessions. Keep the interrupted attempts in
mind when interpreting any policy that used Sol.

**The question changed the choices.** The work profile sent every
repository investigation and combined workflow to Sol, and all eight
edits to Luna. Seven edits passed. One successful rename encountered
a tool error and took seven generations and 91.33 s. The choice took
79 ms. Compared with Terra alone, the work profile cost 2.13 times as
much per success, with four wins and two losses after resuming, two
wins and sixteen losses on first attempts.

Complexity first used Sol on 25 of 30 repository investigations and
all sixteen combined workflows. On completed sessions it traded four
wins for one loss against Terra, at 2.07 times the cost per pass. The
paired family interval for accuracy was −0.5 to +12.3 points. The
remaining error was the same `callgraph-signal-quota-pager` case that
Sol missed on its own. On first attempts the tree won three and lost
five against Terra.

**The economy result is easy to misread.** It used Luna only on
`schedule` and `plain`. Both were already correct on Terra. The two
additional passes came from `invoices` and `failure_pair`, which both
policies sent to Terra. In the investigations, both policies used Terra
and both missed the same two tasks. The economy arm used 554,746 fresh
generation input tokens against 466,753 and cost 12% more per success.
The 95% ratio intervals for cost and median time span 0.85–1.37 and
0.79–1.14. There is no clear advantage to deploying this classifier.

### What the interruptions cost

Of the 504 scheduled sessions, 50 had an interrupted first attempt.
All 50 were among the 209 routed to Sol. There were 41 interruptions
on initial attempts at repository investigations, seven on workflows
and one each on edits and logs. In all, **67 server errors** added
186 generation requests and 754.54 s of measured work. All 544 Jev
calls across attempts succeeded. Sol's final grade was 205/209 after
resumption, up from 157/209 on first attempts. Those totals cover many
of the same tasks across policies. The three models received different
mixes. The earlier `tiers-*` comparison had no such interruptions.
These data describe a particular service window.

| Policy | Interruptions | Extra measured time | Median including retries | p95 including retries |
| --- | ---: | ---: | ---: | ---: |
| Always Sol | 18 | 222.04 s | 9.78 s | 47.39 s |
| Prompt length | 21 | 165.46 s | 8.72 s | 43.40 s |
| Complexity first | 9 | 104.90 s | 7.29 s | 53.04 s |
| Work profile | 19 | 262.15 s | 9.64 s | 59.55 s |

Full cost per pass is unknown for these four policies. During repeated
interruptions of the dependency investigation at tag 145583, we ran
the separate 200-session Terra service-and-run comparison before
resuming that tag. The scheduled order within each block was unchanged.
The times sum attempts and exclude gaps between runs.

```sh
python3 -B report.py --runs 'contrast-*'
python3 -B report.py --runs 'contrast-*' --detail tiers
python3 -B report.py --runs 'contrast-*' --group kind,arm,model
python3 -B report.py --runs 'contrast-*' --detail attempts
python3 -B report.py --runs 'contrast-*' --detail attempts --group model
python3 -B report.py --runs 'contrast-*' --first-attempt --group kind,model
python3 -B report.py --runs 'contrast-*' --pair tier_mid tier_choice
python3 -B report.py --runs 'contrast-*' --pair tier_mid tier_choice --first-attempt
python3 -B report.py --runs 'contrast-*' --pair tier_mid tier_gate
python3 -B report.py --runs 'contrast-*' --pair tier_mid tier_gate --first-attempt
python3 -B report.py --runs 'contrast-*' --pair tier_mid tier_save
```

## What should ship by default?

Keep the new features **off by default**. The [decision rule](README.md#decision-rule)
requires quality, price, median and tail latency to hold together.
The most promising changes each depend on something specific the host
knows about its workload.

* **Large, unfamiliar catalogs.** Try `wide_discovery` with a fast batch
  scorer on at most 64 operations. For slow wide batches try `discovery`
  in `always` mode on its own. Compare with the same tools offered in
  full and a fixed lexical shortlist. Record positive and unavailable
  operations separately. The experiment cleared the pooled point
  targets against manual discovery and two lexical suggestions, but
  it lost positive tasks against the full catalog.
* **Repeated output.** Start with `log_runs`. No scorer needs the text.
  [Scoring variable blocks](EVIDENCE.md#require-a-positive-signal) still
  traded context for recovery reads and missed answers. Keep the full
  log for exact questions. Repeated [effort checks](WORKFLOWS.md#how-often-should-we-ask)
  often chose the same setting as a fixed policy.
* **Known sources and typed fields.** Approve the specific reads and
  schedule independent ones together. Try local rules, then [Clairic
  on a restricted source](EXTRACTION.md#what-happens-in-the-loop-with-a-known-ci-contract).
  Validate which event a value belongs to. Retain the original source
  for escalation. Full Clairic plus Jev accepted ten correct records
  directly in the [live handoff](EXTRACTION.md#live-handoff-on-new-records).
  The complete route missed one that Terra alone answered correctly.
  A faster extractor would still leave that quality question open.
* **Open-ended work.** Let the configured generator decide what to do
  next. A [directory shortcut](WORKFLOWS.md#when-every-lookup-has-convincing-evidence)
  can cite the wrong job perfectly. [Independent service and run checks](WORKFLOWS.md#check-the-service-and-the-run-separately)
  answered 27/120 tasks directly without an observed error, covering
  only eleven goals. A classifier can send nearly every investigation
  to an expensive model. Neither policy earned general control over
  the loop.

For adoption, [enable one feature](../../../../../../docs/configuration.md#system-one-inference)
for a known route. Use shadow measurements to reject poor suggestions
before changing requests. Then randomize actual execution by task, keep
the same tool approvals, count every failed attempt and compare against
the simplest permitted control. Include independent tasks and new
directories. Another pass over these same files can measure variation
but cannot establish production quality.
