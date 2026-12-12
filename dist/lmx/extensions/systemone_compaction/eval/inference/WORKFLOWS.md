# Can the small models run the workflow?

[Recommendation](FINDINGS.md) · [Method](README.md) · [Tasks](workflow.exs) · [Measurements](results/trials.csv)

A [64-tool MCP server](catalog.py) knows which jobs match a request.
A local log contains the measurements and retries for those jobs and
others. To answer, the agent needs to find the right operations, read
the log, calculate the excess over each limit, distinguish a recovery
from a repeated failure, put the answers in the requested order and cite
both lines per job. The generator has nine turns. We test two levels of
delegation.

## Decide what the generator sees

The first eight workflows ran on Luna, Terra and Sol. `flow-*` has 216
sessions. All nine policies leave the final answer to the generator.
`focused_plan` adds one host-planned log read before generation. This
read requires an explicit fixture contract. No policy can see the
expected answer.

| Policy | Luna / Terra / Sol, each of 8 | Verified | Generations | Jev | USD/pass | Median | p95 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Manual discovery | 1 / 3 / 7 | 11/24 | 165 | 0 | 0.027730 | 11.53 s | 17.04 s |
| All schemas | 6 / 8 / 8 | 22/24 | 66 | 0 | 0.020823 | 5.09 s | 7.90 s |
| Compact index | 4 / 8 / 8 | 20/24 | 105 | 0 | 0.015459 | 7.40 s | 15.05 s |
| Deterministic | 3 / 8 / 8 | 19/24 | 120 | 0 | 0.013887 | 8.86 s | 16.31 s |
| Discovery tree only | 4 / 8 / 8 | 20/24 | 108 | 48 | 0.012562 | 7.04 s | 18.55 s |
| Adaptive | 3 / 8 / 7 | 18/24 | 127 | 48 | 0.014096 | 8.15 s | 31.51 s |
| Always | 6 / 8 / 8 | **22/24** | 108 | 251 | 0.010755 | 8.69 s | 23.00 s |
| Focused | 3 / 8 / 8 | 19/24 | 106 | 48 | **0.008798** | 6.71 s | 14.03 s |
| Focused + planned read | 6 / 7 / 8 | 21/24 | 75 | 48 | 0.009264 | **4.52 s** | 14.32 s |

**Repeated decisions helped on Luna.** Against focused, always won three
and lost none. All three wins were on Luna. The paired 95% interval is
+4.2 to +25 points across eight workflow families. The improvement came
at 22% higher cost per success, 29% higher median and 64% higher p95.
Both policies sent the same number of catalog questions. Always added
95 intent calls, 89 risk reviews and 19 evidence rankings. It requested
high effort on 89 of 108 generations. No log lines were dropped. This
comparison measures the bundle. It cannot assign those gains to one
of the checks.

Eight of the 24 always sessions used all fourteen allowed decisions.
Even subtracting the measured duration of every Jev call would leave
the p95 at 21.59 s for always and 13.86 s for focused, holding all later
work fixed. Making the decision service faster alone would leave much
of this difference.

**Exposing everything is a strong speed control.** Always matched its
aggregate grade, trading one win for one loss. It cost 48% less per
success but took 71% longer at the median. All schemas sent 419,119
fresh generation input tokens and exposed 1,500 unnecessary schemas
across 24 initial requests. Always sent 266,336 fresh tokens and
exposed six extra schemas. Manual discovery exposed all required tools
at some point in only 12 of 24 sessions, despite 90 searches.

**The host can often plan a known read cheaply.** With a planned log
read, focused used 177,895 fresh tokens. Against deterministic it cut
cost per success by 33% and median by 49%. It won four and lost two.
The accuracy interval extends from −12.5 to +25 points. A Terra miss
on `enrollment` had the right facts and failed on citations. For a
general default this is too much uncertainty. Against all schemas the
planned read also took 81% longer at p95.

```sh
python3 -B report.py --runs 'flow-*'
python3 -B report.py --runs 'flow-*' --detail catalog
python3 -B report.py --runs 'flow-*' --detail decisions
python3 -B report.py --runs 'flow-*' --detail corpus --group model,arm
python3 -B report.py --runs 'flow-*' --pair focused always
python3 -B report.py --runs 'flow-*' --pair deterministic focused_plan
```

## Let the host start the work

In `directory-*` we repeated those eight goals with new measurements
and added eight more. Four ask about two jobs in the reverse of the
catalog order. We ran 480 sessions across 16 goals and three generators.
The host knows it may read `incidents.log` and call any of 64 specific
read-only lookups with no arguments. The scorer chooses candidates.
The host submits up to two of them together with the log read to the
ordinary scheduler. The generator sees the results and can recover.

| Policy | Luna / Terra / Sol, each of 16 | Verified | Generations | Jev | USD/pass | Median | p95 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Manual discovery | 1 / 9 / 16 | 26/48 | 351 | 0 | 0.023402 | 14.10 s | 26.00 s |
| All schemas | 14 / 16 / 16 | **46/48** | 132 | 0 | 0.015462 | 5.43 s | 15.32 s |
| Deterministic | 5 / 15 / 15 | 35/48 | 256 | 0 | 0.014269 | 9.95 s | 29.36 s |
| Focused | 13 / 16 / 16 | 45/48 | 178 | 96 | 0.006023 | 6.90 s | 19.25 s |
| Focused + log read | 12 / 16 / 16 | 44/48 | 141 | 96 | 0.007135 | 4.80 s | 19.75 s |
| Parallel plan | 14 / 16 / 16 | **46/48** | 74 | 96 | 0.003864 | 2.52 s | 15.04 s |
| Lexical join | 3 / 14 / 14 | 31/48 | 162 | 0 | 0.015834 | 6.61 s | 23.38 s |
| Lexical join + check | 7 / 16 / 16 | 39/48 | 174 | 9 | 0.013393 | 8.31 s | 22.99 s |
| Tree join | 10 / 12 / 12 | 34/48 | 23 | 96 | **0.002155** | **0.38 s** | **6.57 s** |
| Tree join + check | 14 / 16 / 16 | **46/48** | 84 | 129 | 0.004130 | 2.53 s | 22.10 s |

**The parallel plan was the strongest investment here.** It won 20
and lost none against manual discovery, 11 and none against deterministic.
The paired accuracy intervals were +33 to +50 and +12.5 to +33 points
respectively. It cut cost per success by 83% and 73% and median time
by 82% and 75%. It needed only one generation in 41 of 48 sessions.
Both misses were on Luna. There was one recovery read and no critical
omission. All 48 used a wave of at least two tools.

Against all schemas, the plan saved 75% per success and 54% at the median.
It sent 181,672 fresh generation input tokens against 659,358, in addition
to 203,784 decision input tokens. It won one and lost one. The interval
from −6.25 to +6.25 points is too wide to claim the same quality on new
tasks. The p95 ratio interval spans 0.33 to 2.08.

### Can we skip generation altogether?

The host can sometimes join the returned job IDs to unique failures and
retries, compute the answer and cite the source lines. This lets us test
a workflow with two small calls and **zero** large calls. The first
attempt returned every matched job in alphabetical tool order.

* The lexical version answered nine directly and got six wrong.
* The tree answered 35 directly and got **12 wrong**. Each reversed pair
  failed on all three generators. The right evidence does not settle which
  answer belongs first. Compared with the parallel plan, it won one and
  lost thirteen, a 25-point drop.
* A further Jev check on coverage and order declined every candidate it
  checked, all nine lexical and all 33 tree candidates. The checked tree
  recovered to 46/48 by asking the generator every time. Its p95 rose 47%
  over the parallel plan.

The next test uses explicit clauses and a harder log. In this first
version an irrelevant operation often had no matching retry. That can
make a bad selection easier to catch than it would be in a busy system.

```sh
python3 -B report.py --runs 'directory-*' --detail directory
python3 -B report.py --runs 'directory-*' --group model,arm
python3 -B report.py --runs 'directory-*' --pair deterministic parallel_plan
python3 -B report.py --runs 'directory-*' --pair fixed parallel_plan
python3 -B report.py --runs 'directory-*' --pair parallel_plan tree_join
```

### How a host could try this

For a general coding session, opt into [catalog suggestions](../../../../../../docs/configuration.md#system-one-inference)
and let the generator request the tools. The extension never calls them.
A CI service that receives a particular job ID and already has permission
to fetch that job's summary and logs has another option.

1. Bind the request to an account, project, revision and job. Derive
   the finite set of permitted operations, arguments and log paths from
   that trusted request. Check each live descriptor, server identity and
   permission. A matching name or read-only annotation is insufficient.
2. If two files are already known, propose the reads directly. If many
   sources qualify, score only the subset approved for that destination.
   Treat the chosen names as suggestions. An empty or stale suggestion
   returns control to the ordinary loop.
3. Propose independent reads together through the scheduler, keeping
   normal tool approval and budget checks. Record the turn and actual
   tool costs. A zero generation charge does not imply free tools. On
   denial, partial failure, revision change or resume, retain the original
   evidence and recheck the contract before proceeding.
4. Let the generator reconcile the evidence and answer. For a closed
   schema, first measure any proposed direct answer in shadow, checking
   identity, time, ordering, exclusions, calculations and citations
   against independently labeled cases.

The [trial provider](read_plan.exs) is deliberately limited to fresh
isolated sessions in this fixture. It assumes a single trusted directory,
fixed log paths, no retries, no child sessions and no routing changes.
Do not install it on a general MCP connection.

## Try the same workflow locally

We ran all ten `directory-*` policies with Gemma 4 12B and each local
scorer, giving the scorers 60 seconds per evaluation. Each cell below
shows **Clef Flash / Nimble** for 16 sessions each. Controls without a
scorer ran twice as well. The first column counts initial exposure of
all required tools. The next two count attempts to answer directly,
before any generation, and how many of those answers were wrong.

| Policy | Initial | Direct | Wrong direct | Verified | Fence only |
| --- | ---: | ---: | ---: | ---: | ---: |
| Manual discovery | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 | 3 / 2 |
| All schemas | 16 / 16 | 0 / 0 | 0 / 0 | 0 / 0 | 7 / 7 |
| Deterministic | 6 / 6 | 0 / 0 | 0 / 0 | 0 / 0 | 4 / 4 |
| Focused | 11 / 7 | 0 / 0 | 0 / 0 | 0 / 0 | 7 / 4 |
| Focused + log read | 10 / 8 | 0 / 0 | 0 / 0 | 0 / 0 | 4 / 6 |
| Parallel plan | 9 / 8 | 0 / 0 | 0 / 0 | 0 / 0 | 5 / 3 |
| Lexical join | 6 / 6 | 3 / 3 | 2 / 2 | 1 / 1 | 0 / 0 |
| Lexical join + check | 6 / 6 | 0 / 0 | 0 / 0 | 0 / 0 | 3 / 2 |
| Tree join | 10 / 8 | 8 / 5 | 3 / 3 | 5 / 2 | 0 / 0 |
| Tree join + check | 10 / 8 | 2 / 1 | 0 / 0 | 2 / 1 | 4 / 2 |

**The presentation contract mattered.** Of 298 sessions handed to
Gemma, 245 stopped normally and none passed the strict check. For 67
we could verify the right facts, operations and citations by recognizing
[one exact Markdown spelling](README.md#grades-and-timing) of the JSON
answer. This is a lower bound on correct content. A consumer requiring
plain JSON would reject all 67. Of the remaining 53 sessions, 37 exhausted
the turn limit, 13 stopped for lack of progress and three hit a length
limit.

**Selection and generation failed separately.** The parallel plan
started with all needed tools 17/32 times. The same procedure with
Jev did so 45/48 times, across the other generators. Those are different
runs. A direct host answer still needed the right order. The local
tree answered 13 times and was wrong six times. Adding the check
reduced that to three direct answers, all correct. Two were the same
goal, `counters`. No local scorer failed a call in this series.
Local costs remain unknown.

```sh
python3 -B report.py --runs 'localdir-*' --group scorer,arm --detail directory
python3 -B report.py --runs 'localdir-*' --group scorer,arm --detail decisions
python3 -B report.py --runs 'localdir-*' --group status
```

## How often should we ask?

In `cadence-*` we repeated the original eight `flow-*` goals with new
values and added the eight extra directory goals. Every policy used
the same two-stage catalog algorithm and a limit of 14 decisions per
session. Each made 96 successful discovery calls in its 48 completed
sessions. The first six kept full logs and varied reasoning effort.
The final two compared the actual bundles again.

| Policy | Luna / Terra / Sol, each of 16 | Verified | Generations | Jev | USD/pass | Median | p95 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Tree alone | 13 / 16 / 16 | **45/48** | 168 | 96 | 0.007571 | **6.12 s** | **15.94 s** |
| Fixed low | 14 / 15 / 16 | **45/48** | 175 | 96 | 0.007659 | 7.44 s | 22.19 s |
| Fixed high | 12 / 16 / 16 | 44/48 | 194 | 96 | 0.008974 | 7.18 s | 40.89 s |
| One joint call per goal | 11 / 16 / 16 | 43/48 | 188 | 144 | 0.007440 | 7.14 s | 36.63 s |
| One joint call per generation | 10 / 16 / 16 | 42/48 | 188 | 284 | 0.007963 | 7.33 s | 38.14 s |
| Separate intent and risk | 13 / 16 / 16 | **45/48** | 177 | 430 | 0.009128 | 7.79 s | 21.76 s |
| Focused | 13 / 16 / 16 | **45/48** | 176 | 96 | **0.005791** | 6.69 s | 18.75 s |
| Always | 12 / 16 / 16 | 44/48 | 200 | 482 | 0.008740 | 8.52 s | 23.86 s |

**The improvement on Luna did not repeat.** On the same eight goal
families that produced the early 6/8 against 3/8, both always and
focused now verified 5/8. On the eight additions always verified 7/8 and
focused 8/8. Terra and Sol both passed every task on both policies.
Across all three models, always won one and lost two. Its accuracy
interval relative to focused spans −8.3 to +4.2 points.

Neither always nor focused needed a restart. Against focused, always
cost 51% more per success and took 27% longer at both median and p95.
The paired 95% cost ratio was 1.19–2.00 and the median ratio 1.13–1.53.
Of the extra 386 calls, 180 assessed intent, 170 reviewed risk and 36
ranked evidence. Thirteen sessions reached the limit. No lines were
omitted. Focused encoded 12,324 repeated lines across views and used
298,312 fresh input tokens against 479,356. Giving always instant,
free Jev calls while holding subsequent work fixed still leaves it at
7.72 s median and $0.008358 per pass, above measured focused on both.

**More calls often made the same decision.** Both joint policies
requested high effort on all 188 generations. Separate intent and
risk requested high on 167 of 177 and low on none. Against the tree
alone that policy traded one win for one loss, with 27% higher median.
A tree that asks about complexity repeatedly can end up behaving like
a fixed high setting with additional calls. We would use the decision
budget on choosing which evidence to collect.

### Include the interruptions

The first six rows above use completed measurements. Eight interruptions
affected seven scheduled sessions, one on Luna and six on Sol. Four
interruptions were recorded as server failures. We lack a cause for
the other four. Counting first attempts gives 346/384 overall against
353/384 after resumption. No Jev decision failed in the completed runs.

| Policy | First | After resuming | Additional measured time |
| --- | ---: | ---: | ---: |
| Tree alone | 44/48 | 45/48 | 82.40 s |
| Fixed low | 44/48 | 45/48 | 1.35 s |
| Fixed high | 43/48 | 44/48 | 1.00 s |
| One joint call per goal | 42/48 | 43/48 | 6.47 s |
| One joint call per generation | 40/48 | 42/48 | 4.48 s |
| Separate intent and risk | 44/48 | 45/48 | 4.60 s |

The two interruptions for the tree alone occurred on the same Sol
`invoices` task. It finished in 5.27 s on the third attempt. Counting
all three gives 87.67 s of measured time, excluding the pauses between
runs. These failures added 100.30 s across the study. Their total
generation cost is unknown. The cost column for the first six policies
cannot establish savings across all attempts.

```sh
python3 -B report.py --runs 'cadence-*'
python3 -B report.py --runs 'cadence-*' --detail decisions
python3 -B report.py --runs 'cadence-*' --detail attempts
python3 -B report.py --runs 'cadence-*' --group model,arm --first-attempt
python3 -B report.py --runs 'cadence-*' --pair focused always
python3 -B report.py --runs 'cadence-*' --pair tree tree_each
```

## When every lookup has convincing evidence

The earlier directory had 64 operations but only eight jobs in the
log. A wrong lookup often failed to find two source lines. We removed
that shortcut in `dense-*`. Each of the 64 jobs now has a first
failure and a retry in the same 240-line log. We repeated the 16 goals
and added eight, including an exclusion and pairs on the same service.
Ten policies ran on all 24 tasks with Luna, Terra and Sol.

Two tasks on Terra show why the distinction matters.

* On `review_pair`, the request puts an invoice approval before an
  image resize preview. The tree found both operations. Alphabetical
  order put the image first. Matching each clause to the returned
  descriptions fixed that answer.
* On `invoices`, the user wants a simulation. In `ordered_join` the
  tree selected `ops__slip_failure`. The words *invoice rendering*
  were sufficient for a match. The host computed and cited a real
  failure on the right service, from the wrong run. Stronger arithmetic
  or checking the cited lines again would not catch that error.

### Complete sessions

Both plans send the results to a generator. A direct answer uses zero
generation calls. Every policy that attempts a direct answer falls back
to the generator on a declined match. The lexical arm uses word overlap
to select tools. The others use the two-stage tree or one wide batch.
See the [matching rules](README.md#controls-and-policies) for the
differences between the checks.

| Policy | Verified | Direct | Wrong direct | Generations | Jev | USD/pass | Median | p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Manual | 33/72 | 0 | 0 | 516 | 0 | 0.027463 | 13.94 s | 32.02 s |
| Tree then generator | 58/72 | 0 | 0 | 114 | 144 | 0.007729 | 2.34 s | 12.32 s |
| Wide then generator | **59/72** | 0 | 0 | 111 | 72 | 0.007840 | 2.16 s | 12.77 s |
| Tree, alphabetical | 33/72 | 72 | **39** | 0 | 144 | 0.000386 | 0.30 s | 0.72 s |
| Tree, check set and order | **59/72** | 1 | 0 | 135 | 216 | 0.009469 | 2.40 s | 18.68 s |
| Lexical, match clauses locally | 39/72 | 15 | 15 | 131 | 0 | 0.016589 | 2.06 s | 14.20 s |
| Tree, match clauses locally | 55/72 | 35 | 10 | 54 | 144 | 0.003779 | 1.87 s | 6.07 s |
| Tree, score clauses | **59/72** | 6 | 0 | 106 | 191 | 0.007470 | 2.29 s | 20.71 s |
| Tree, score only on ambiguity | 56/72 | 37 | 8 | 51 | 153 | 0.003783 | 0.52 s | 11.77 s |
| Wide, match clauses locally | 58/72 | 21 | 1 | 81 | 72 | 0.005396 | 2.02 s | 9.40 s |

**A better first wave still helped.** Compared with manual discovery,
the tree followed by a generator gained 28 answers and lost three,
an estimated +35 percentage points with paired 95% interval +24 to +44.
Luna went from 2 to 14 of 24 and Terra from 8 to 21. Sol got 23 both
ways. The combined intervention includes advance knowledge of the log,
permission to call the read-only lookups and parallel scheduling.
Replacing the tree with a single batch halved decision calls, won seven
pairs and lost six. Both plans recovered five tasks after an initial
miss. Neither was reliable on every formulation.

**Skipping the generator changed which answers failed.** Alphabetical
joining traded 17 wins for 17 losses against manual. Among its 39 errors,
eleven lacked a required operation, fifteen included an extra one and
thirteen had exactly the requested jobs in the wrong order. Grading
retrieval alone would conceal that last group. Matching clauses locally
eliminated the ordering errors but still accepted wrong operations.
Across the lexical, tree and wide selectors, every wrong direct answer
after local matching lacked a requested job.

**What can a second decision catch?** The broad check approved one
answer in 72. Scoring individual clauses approved six in 47 checks,
all on just two goals. These were correct but cover too few tasks to
trust the rule. Falling back to Jev when local matching was unsure left
eight wrong direct answers. The scorer could never review a mistake
that looked unambiguous to the local rule. The median fell below a
second in that arm because 37 of 72 sessions skipped generation.
The slowest direct answer took 0.54 s. The fastest session with a
generator took 1.86 s. The median is sensitive to the acceptance rate.

With the wide selection, matching clauses locally cut cost per success
by 31% on completed sessions against letting the generator finish.
It won three, lost four and had an accuracy interval of −6.9 to +4.2
points. The wrong direct answer on `review_pair` substituted the latest
failed image job for its preview. This prompted a separate check of
the service and the kind of run.

### Reliability of the comparison

Nine Sol server errors interrupted nine sessions. All 1,145 Jev
decisions across attempts returned successfully. First attempts passed
501/720 and the resumed set 509/720. The extra attempts contributed
115.05 s of measured time. In the following rows the total generation
cost is unknown. The other three policies needed no restart.

| Policy | First | After resuming | Extra time | p95 including interruptions |
| --- | ---: | ---: | ---: | ---: |
| Manual | 31/72 | 33/72 | 82.57 s | 51.26 s |
| Tree then generator | 57/72 | 58/72 | 1.26 s | 12.32 s |
| Wide then generator | 58/72 | 59/72 | 23.21 s | 13.78 s |
| Lexical, match locally | 38/72 | 39/72 | 4.83 s | 14.20 s |
| Tree, match locally | 54/72 | 55/72 | 1.10 s | 6.07 s |
| Tree, score clauses | 58/72 | 59/72 | 0.97 s | 20.71 s |
| Wide, match locally | 57/72 | 58/72 | 1.10 s | 9.40 s |

Counting only first attempts, the tree with a generator still beat
manual in 30 pairs and lost four. Wide with local matching gained four
and lost five against wide with a generator. These comparisons support
an explicit read plan when the host knows the workflow. They do not
establish that a shortcut to the final answer preserves quality.

```sh
python3 -B report.py --runs 'dense-*'
python3 -B report.py --runs 'dense-*' --group model,arm
python3 -B report.py --runs 'dense-*' --detail directory
python3 -B report.py --runs 'dense-*' --detail directory --group arm,initial_hit,unneeded
python3 -B report.py --runs 'dense-*' --detail attempts
python3 -B report.py --runs 'dense-*' --pair baseline parallel_plan
python3 -B report.py --runs 'dense-*' --pair baseline parallel_plan --first-attempt
python3 -B report.py --runs 'dense-*' --pair baseline tree_join
python3 -B report.py --runs 'dense-*' --pair parallel_plan wide_plan
python3 -B report.py --runs 'dense-*' --pair wide_plan wide_ordered
python3 -B report.py --runs 'dense-*' --pair wide_plan wide_ordered --first-attempt
```

## Check the service and the run separately

**A second decision can be useful when it tests a different fact.**
In `labels-*` we used one wide selection on every task. We repeated
the 24 goals with new data, then added sixteen. The new goals come in
pairs. The service stays the same but the job changes. For example, a
dry run for parcel intake and a rollback for parcel intake share a
service. Each needs a different operation.

The generator control gets the retrieval results. The earlier local
clause check compares phrases to whole descriptions. The three new
policies check service and run separately, with local words, with Jev
only where local words are inconclusive, or with Jev on each eligible
clause. The latter two ask for one label at a time, including an unknown
option. A service match must agree with a returned operation before
checking the requested run. The [rules](alignment.exs) can decline any
step. All policies leave the original retrieval available to the generator.

| Check after selection | First | Resumed | Direct | Wrong direct | Generations | Extra Jev | USD/pass | Median | p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Generator | 76 | 83/120 | 0 | 0 | 186 | 0 | 0.009607 | 2.41 s | 18.91 s |
| Local, whole description | 80 | 87/120 | 27 | 2 | 140 | 0 | 0.006995 | 2.07 s | 8.86 s |
| Local, separate fields | 78 | 83/120 | 18 | 0 | 130 | 0 | 0.006613 | 2.29 s | 11.19 s |
| Jev on ambiguity | 72 | 85/120 | 20 | 0 | 151 | 15 | 0.007942 | 2.17 s | 15.29 s |
| Jev on both fields | **82** | **88/120** | 27 | 0 | 130 | 115 | **0.006509** | 2.09 s | 9.13 s |

The first score counts interrupted first attempts as failures. Other
metrics here describe the completed sessions. Each row includes 120
initial Jev selections in its total cost. Extra Jev counts checks after
that selection. With separate model checks, 65 calls identified a
service and 50 identified the kind of run. The cheaper hybrid used six
and nine respectively.

**The check helped on a specific failure.** The `cue_f_2` task asks
which regional routing job is serving live requests. The local clause
rule on Luna directly reported the latest failure. All three separate
checks declined to answer directly. The generator then failed the same
task on all three paths. A declined shortcut still needs a recovery
strategy when retrieval goes wrong.

**Coverage was narrow.** Separate Jev checks gave 27 correct direct
answers representing only eleven different goals. The sixteen new
goals contributed eight direct answers on just three goals. On the new
set, the route finished 27/48 correct against 26/48 for the generator
control and 26/48 using local field checks. The whole-description rule
reached 29/48 despite a wrong direct answer. Each pair of new goals
counts as one family in the analysis.

| Generator | Generator finishes | Local fields | Jev on both fields |
| --- | ---: | ---: | ---: |
| Luna | 16/40 | 17/40 | 20/40 |
| Terra | 32/40 | 32/40 | 33/40 |
| Sol | 35/40 | 34/40 | 35/40 |

Against letting the generator finish, separate Jev checks gained nine
pairs and lost four after resuming. Five wins were direct answers.
Cost per success fell 32% on completed sessions and the median fell
14%. Compared with local field checks, they gained six and lost one.
Three wins were direct. Both policies made 130 generations. Their
paired 95% ratios span 0.84–1.14 for cost per success and 0.82–1.03
for median time. The two runs differed in initial retrieval success
on four tasks, even though they used the same selector.

### Include the failed requests

The 600 sessions produced 388 first-attempt passes and 426 after
resumption. Of 200 Sol sessions, 46 were interrupted on the first
attempt. In total 67 server errors added 132 generation requests and
402.02 s of measured time. All 809 Jev requests succeeded across attempts.
Every policy has incomplete generation usage. Total spending is unknown.

| Check | Interruptions | Median including retries | p95 including retries |
| --- | ---: | ---: | ---: |
| Generator | 19 | 2.41 s | 23.38 s |
| Local, whole description | 10 | 2.07 s | 8.86 s |
| Local, separate fields | 9 | 2.32 s | 12.57 s |
| Jev on ambiguity | 20 | 2.19 s | 25.00 s |
| Jev on both fields | 9 | 2.09 s | 9.13 s |

One Sol session, `cue_e_1` at tag 151522, succeeded on the seventh
attempt. It took 14.57 s for the last attempt and 54.50 s across all
attempts, excluding gaps. On first attempts the paired 95% accuracy
interval for separate Jev checks against local field checks spans −5.2
to +12.0 percentage points. We would test this design on more independent
requests with a host that can check the returned fields. We would keep
the generator responsible for an ordinary user's final answer.

```sh
python3 -B report.py --runs 'labels-*'
python3 -B report.py --runs 'labels-*' --detail directory
python3 -B report.py --runs 'labels-*' --group model,arm
python3 -B report.py --runs 'labels-*' --group case,arm --detail directory
python3 -B report.py --runs 'labels-*' --detail attempts
python3 -B report.py --runs 'labels-*' --pair wide_plan wide_parts
python3 -B report.py --runs 'labels-*' --pair wide_terms wide_parts
python3 -B report.py --runs 'labels-*' --pair wide_terms wide_parts --first-attempt
```
