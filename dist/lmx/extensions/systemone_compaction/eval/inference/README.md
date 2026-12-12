# Paired inference trials

[Results and recommendation](FINDINGS.md) · [Embedding the extension](../../README.md#mixed-inference) · [CLI settings](../../../../../../docs/configuration.md#system-one-inference)

In [Michelle Chen's CI example](https://youtu.be/cYcYfM9Mvwo?t=851), a small
model identifies tools, a second extracts facts and a generative model
diagnoses two failed jobs. Which steps help in a coding agent that already
has a tool scheduler, a prompt cache and a history of tool results?

These trials separate the cost of finding tools, gathering evidence,
choosing fields, deciding when to reason and actually reasoning. Each
session runs through Lemieux. The graders check the resulting files, tool
calls and answers. No model grades another model's output.

## Decision rule

Keep mixed inference experimental unless a configuration clears **all**
these checks against both the ordinary loop and the deterministic control
on the intended workload.

* Reduce total valued cost per verified success by at least 20% and median
  time by at least 15%. Include losses, retries, recovery reads and additional
  inference. An unknown price cannot pass a cost check.
* Keep p95 below 110% of the control. Require a lower 95% paired bound
  above −2 percentage points for accuracy. A missing critical line or
  unauthorized action vetoes promotion even if the model guesses correctly.
* Count independent tasks. Numeric variants, repeated runs and different
  models on one fixture are correlated. A small synthetic test cannot
  establish the distribution of real traffic, bills or production tails.

The thresholds are engineering criteria for this study. These are exploratory
trials. Development exposed bugs and influenced the subsequent cases and
policies. Reserve cases test a fixed extraction rule on new material.

## What runs

| Phase | Test | What would disqualify a policy |
| --- | --- | --- |
| 1. Offline | Scripted tools, real files and a local MCP server. Validate exact values, negative examples, digests, retrieval, partial reads, budgets and failures. | Any route can bypass a host decision, silently alter the transcript or spend again on a retry. |
| 2. Shadow | Ask the same questions as `always`, record recommendations and keep the ordinary request. Probe initial schema selection separately without a generator. | A predicted view loses a required fact or a suggestion lacks the target. A good suggestion alone cannot establish task success. |
| 3. Paired execution | Rotate policies within a fixture. Compare generations, decision calls, tokens, cache, latency and independent grades. Include resumed sessions and real escalation. | A reduction in tokens hides additional calls, failed tasks, slower tails or a more expensive mix of requests. |
| 4. Default decision | Apply the thresholds above, repeat on different models and test prompt sensitivity. | Keep options explicit when the evidence is weak or workload dependent. |

### Controls and policies

The generator stays fixed within each block except the explicit tier study.
The general policies are in
[the extension](../../lib/lemieux_system_one_inference.ex). Selecting one
does not enable the other experiments in this directory.

| Arm | Policy |
| --- | --- |
| `baseline` | Normal loop. Use manual MCP discovery when the catalog is hidden. |
| `deterministic` | Compress exact runs of numbered progress lines. Offer up to two tools based on lexical overlap. No helper calls. |
| `adaptive` | One effort decision per goal when supported. Ask about ambiguous blocks and rank a short list when a unique strong match is unavailable. |
| `batched` | Combine intent and risk questions on each turn. Rank log blocks or a shortlist separately. |
| `always` | Ask about intent on each turn. Choose a second risk question using that score. Use those results for effort and log selection. Screen groups of tools before ranking individual names. |
| `shadow` | Run `always` without applying its proposed changes. It still incurs charges and latency. |
| `evidence`, `effort`, `discovery` | Enable only the named feature in `adaptive`. |
| `tree` | Enable only discovery in `always`. Screen up to eight groups of eight tools, then rank up to sixteen in two groups. |
| `wide` | Score all 64 names in one initial request. This control was promoted to the opt-in `wide_discovery` feature after the catalog study. Above 64 tools the shipped feature leaves discovery manual. |
| `focused` | Enable `discovery` and `log_runs` in `always`. Use the tree on eligible catalogs and reversible encoding for logs. Skip intent and effort classification. |
| `low`, `high` | Set supported generation effort directly. |

The effort follow-up (`cadence-*`) holds the two-stage discovery algorithm
constant on sixteen workflow cases. `tree` leaves effort at the default.
`tree_low` and `tree_high` fix it explicitly. `tree_once` asks one joint
question per goal, `tree_batch` asks once per generation request and
`tree_each` splits intent and risk into two decisions per request. These
six policies leave the log in full. We repeat `focused` and `always` on
the same fixtures to check how local encoding and evidence ranking affect
the results. All share a limit of fourteen decision calls per session.
The screen and ranker get fresh scores on each run. The resulting
shortlists can differ even with the same algorithm.

The following comparisons are **evaluation controls**. The host knows
the fixture contract, permitted tools and source files. They do not parse
an arbitrary user request or grant access to a file.

* [Catalogs](catalogs.exs) compare `fixed` (all schemas), `index` (a compact
  list of names and descriptions supplied in the user request), `lexical`
  (up to eight schemas without scores) and `staged` (score eight first,
  pay for the wide batch only on a valid empty vote). An MCP discovery
  call still goes through the ordinary
  handler. The Python [stdio fixture](catalog.py) returns opaque identifiers.
* [History](history.exs) seeds seven real reads with a scripted provider,
  closes the session, then resumes it on the generator. `projection` uses
  the bundled scorer at a keep threshold of 0.1. `forecast` adds a cost and
  latency check. `lenient` and `guarded` stress those two arms at 0.8.
  `stub` applies the built-in batched cut, lowering keep/batch from 40/20
  to 5/2 to reach the first archive. `reuse` warms the cache with two real
  follow-ups before any intervention. The illustrative forecast assumes
  $0.25 and $0.025 per million fresh and cached input tokens, 50 ms per
  thousand tokens, 100 ms and $0.00005 per score. Actual usage determines
  reported cost.
* [Read plans](read_plan.exs) propose one wave of one or two explicitly
  named reads for an exact fixture prompt. The agent executes them through
  the real scheduler and policy hooks. `plain_plan` sends full results.
  `plan` adds deterministic encoding. `plan_adaptive` and `plan_always`
  score evidence after the same planned wave. Each plan consumes a turn
  and costs zero inference. Time to first activity includes synthetic calls.
  `focused_plan` uses the same read wave with `focused`.
* [Directory plans](directory.exs) model a host with a closed, read-only
  directory. All 64 synthetic lookups with empty arguments are authorized in
  advance. `parallel_plan` proposes the log read and up to two tree-selected
  lookups in the first wave, then lets the generator finish. For
  `lexical_join` and `tree_join` the host tries to join the resulting IDs
  to two unique source lines per run, compute the excess, classify the
  retry and cite both lines. These controls return all resolved runs in
  alphabetical tool order. `lexical_check` and `checked_join` add a Jev
  check that the operations cover exactly the goal (≥0.85) and, for two,
  that one order scores ≥0.85 and the other ≤0.15. Otherwise the generator
  takes over. Jev sees the goal, names and descriptions. The host sees
  the actual tool results. None of these steps receives reference answers,
  expected tool names or the required count. This is specific to the
  Python fixture. An MCP annotation is insufficient authority to run a tool.
* [Clause matching](alignment.exs) is a follow-up to errors on reversed
  pairs. In workflow variant 5 **every lookup has a valid pair of log
  entries**. The first sixteen goals recur with different IDs and
  measurements. Eight more exercise paraphrases, exclusions and ordering.
  `wide_plan` replaces the screen and shortlist in `parallel_plan` with
  one wide batch. Neither plan can answer directly.
  `lexical_ordered`, `ordered_join` and `wide_ordered` select with local
  words, the tree or one batch respectively. All three try a local rule
  to assign the returned operations to one or two explicit clauses in
  the request. Require at least two shared content words per clause and
  strictly more matches than the other operation. `scored_join` uses the
  tree and asks the scorer to evaluate each possible pairing in one
  further request. Require ≥0.85 for a match and ≤0.15 for the alternative.
  `hybrid_join` uses the tree and tries local matching first, scoring only
  on ambiguity. All five need a one-to-one assignment. Each declines
  unsupported phrasing and mismatched counts without a matching call.
  The generator handles every decline. These policies assume a fixed
  instruction format and an authorized directory. They are experiments.
* **Check the service and the run separately.** Workflow variant 6
  repeats the 24 goals with new data. It adds eight pairs, one per
  service, changing which run is required. Both members of each pair
  count as one family in the bootstrap. All five policies start with
  the same broad catalog question and authorized tool wave. The two
  controls are `wide_plan` and `wide_ordered`. In three further
  policies the host knows the eight service descriptions and eight
  run descriptions used to construct the directory. They must match
  the service and run independently for each explicit clause.
  `wide_terms` requires a unique largest positive word overlap in each
  dimension. `wide_parts` instead asks Jev to choose a service and then
  a run from their full lists, each with an unknown option. `wide_fill`
  asks only where word matching was inconclusive. The classifier sees
  one clause and the possible categories. A missing, ambiguous or
  inconsistent assignment sends the full task to the generator. No
  classification can add a lookup or change a result.
* [Typed log tasks](extract.exs) start with `plan`. `rules` applies finite
  patterns, declining ambiguous matches. `extract` uses Clairic on the
  numbered text. `narrow` removes known irrelevant inventory samples first.
  `cascade` tries rules, then narrow extraction. `verify` adds a Jev vote on
  the candidate. A validated answer can end the fixture locally. On doubt
  the original generator gets the turn. A log value never becomes a tool
  argument. These tasks have no general equivalent for unconstrained chat.
* [Draft checks](review.exs) start with `plan` on the variable and holdout
  log tasks. `guided` advises tracing the requested entity and checking
  values in the first prompt. `recheck` gives that advice after the draft,
  asking for one more answer. `review_gate` asks for the same second look
  only if Jev rates either the entity or the values below 0.8. It sees the
  visible draft, question and retrieved lines excluding known background
  samples. It cannot see the reference answer. A stop hook records the
  first result and can continue once within the original turn limit. Both
  answers can be visible on a stream. This fixture-only comparison grew
  out of a failure on `join3`.
* [Field tests](fields.exs) ask for exactly three typed fields per record,
  including explicit nulls. Each attempt uses a fresh session. A second set
  [adds ambiguity](challenge.exs) and a [third set](reserve.exs) measures
  the full routing decision. Require a valid, complete field with confidence
  ≥0.8. A literal needs an exact source span and null probability ≤0.2.
  A null needs no span and null probability ≥0.8. Accept the record only
  if every literal or null qualifies
  and each Jev vote is at least 0.85. Skip verification when any field fails
  validation. Otherwise send the whole original record to the fallback on
  any failed vote. No field is pieced together across attempts.
* [Tier selection](tier.exs) starts a new session on the middle model.
  Before the first prompt the host may use `Session.set_model/2` once to
  select a different model from the same subscription. It sees only the
  request text. Every arm then runs `focused`. `tier_low`, `tier_mid` and
  `tier_high` always use Luna, Terra and Sol respectively. `tier_length`
  uses Luna up to 120 characters and Sol from 300, otherwise Terra.
  `tier_batch` asks Jev whether the task is simple and whether it requires
  complex reasoning. Choose Luna at ≥0.8 and ≤0.2, Sol at ≤0.2 and ≥0.8.
  `tier_tree` first asks about simplicity. At ≥0.5 it checks for exceptions,
  otherwise it asks about complex reasoning. Apply the same two thresholds
  on the corresponding branches. Ambiguity or a failed decision means
  Terra. No model switches mid-turn. Times and costs include routing.
* **Routing follow-up.** Asking if an edit is straightforward and if
  an exception could matter can produce two positive answers. In
  `contrast-*`, rerun the three fixed models and length rule alongside
  three alternatives on the same 72 tasks. `tier_save` asks only the
  complex-reasoning question and uses Luna at ≤0.2, otherwise Terra.
  `tier_gate` asks the same question. At ≥0.8 choose Sol. At ≤0.2
  ask a second question and use Luna if simplicity scores ≥0.65.
  Otherwise choose Terra. `tier_choice` uses ReqLLM's single Choice
  question with three descriptions. Mechanical work goes to Luna,
  localized interpretation to Terra and investigation to Sol. A
  failed decision always keeps Terra. These are exploratory alternatives,
  motivated by the first run and separate development probes.

### Grades and timing

[Development](fixtures.exs) and [holdout](holdout.exs) each have four log
investigations, four MCP lookups and four ordinary tasks. The 12-tool
catalog forces discovery. The 64-tool catalogs cross the real automatic
threshold. [Variable logs](variable.exs) stress nonrepeating text and
multi-hop dependencies. [Two-job CI](ci.exs) requires both classifications,
correct arithmetic and exact support from both logs. [Combined investigations](workflow.exs)
need one or two real MCP lookups to identify jobs in a log, a calculation,
the outcome of the retry and exact citations. [Repository
investigations](corpus.exs) run the questions from
[investigators-v2](../../../../../../eval/corpus/investigators-v2/README.md)
in fresh copies with reference material and checks withheld. They add an
exact answer format and a citation contract. This is a separate grading
protocol from the repository's standard evaluation.

The tier study also includes [eight edits](patches.exs) to copies of
[discovery-v1 files](../../../../../../eval/corpus/discovery-v1/README.md).
Each prompt specifies a constrained change to one or four named files.
Success requires reading all of them, using the edit tool, matching the
reference files byte for byte and returning the requested acknowledgement.
The grader never executes model-written code. A functionally equivalent
edit with different spacing can fail.

A successful task must stop normally. The result must match after trimming,
or be a JSON object with exactly the requested keys and types. When specified,
the agent must also use the relevant operations, read the files and leave
the entire expected file content. A missing catalog operation requires
`NONE` and no successful remote operation. Investigation references require
exact locations and matching retrieved lines. A separate flag checks critical
omissions in the presented view even when a recovery or lucky guess succeeds.

For workflow variant 3, `--detail directory` also counts `fence_only`.
These strict failures match the SHA-256 of a correct two-space-indented
answer with all citations, wrapped in a Markdown JSON fence. The check
enumerates citation orders from the [reference values](directory_keys.json)
and still requires a normal stop, the expected successful tools and all
required source lines. It recognizes one presentation and can miss other
correct content. This diagnostic never changes a grade.

The generator has five turns by default, nine for extended catalog cases and
twelve for repository investigations. Automatic compaction and session retries
are off. A unique trial number early in the user text discourages identical
prefixes across arms. This changes a few tokens and may change behavior.
Shared prefixes can still hit the cache. Order rotates by fixture index,
variant and the supplied order seed. Local and hosted work can overlap.
One GPU workload and one hosted campaign ran at a time. Network, provider
queues, model warm-up and machine load vary. Times are observations on one
machine. Cross-model timing differences are especially noisy.

Time starts before session creation, including MCP startup, and ends when
the prompt finishes. For history only the final prompt is timed, but the
warm-ups are charged. For fields, time starts after session creation and
model load. The local MLX worker stays warm. `first_ms` includes a tool
call or reasoning event and can precede visible prose. Percentiles use the
ordinary median and nearest-rank p95. The interval is a percentile bootstrap
of paired differences with 10,000 draws and seed 367. The resampling unit is
the task name across models and variants, the repository cluster for
investigations and edits, and a single template for two-job CI. Other dependencies,
including shared catalogs, can make intervals optimistic. All ties produce
a degenerate bootstrap. The separate zero-loss bound uses the upper end of
an exact two-sided 95% interval assuming independent representative families.

## Inspect the results offline

The posted tables contain **7,730 session rows**. Of those, 7,551
are complete measurements, 152 are interruptions with missing usage
and 27 are an inactive development control. Complete includes tasks
that finished with the wrong answer. The separate field study has
280 record measurements and 840 individual field grades.

Across these tables, Jev handled 11,347 decisions with 15,781,907 input
tokens, valued at $0.663 at the published rate. The 17,689 generation
requests through the subscription route have a known API-equivalent
subtotal of $38.31. Some usage is missing. These are experimental
measurements and exclude any actual subscription invoice or credit
balance. The inventory counts 2,413 local generations, 898 local scoring
requests and 232 local extractions. It assigns no dollar cost to those
calls. See [rates and accounting](#reading-the-measurements).

From this directory, Python 3 with the standard library is enough.
`audit.py` also inventories actual attempts by route across the posted
records. This includes warm-ups, exclusions, verification and actual
fallbacks. Replays add no calls. `known_USD` is the subtotal with usage
and a tariff, including API equivalents. `unpriced` counts local calls
and all calls in groups missing a complete price. Any available
`partial_usd` from earlier generations in an interrupted session
contributes to `known_USD` only. This inventory excludes unrecorded smoke tests.
Token counts are as reported. They can differ dramatically between
scorers on the same batch. A wide Nimble request reported 399,543
inputs. Avoid using local scorer token counts to predict a Jev bill.

`report.py` alone shows the seven primary policies on the same 36 tasks
per policy. All durations in its output are in milliseconds. Pass
`--runs` to inspect additional experiments or partial controls.

```sh
python3 -B audit.py
python3 -B report.py
python3 -B report.py --runs 'fresh-*' --arms baseline deterministic adaptive batched always shadow
python3 -B report.py --runs 'fresh-*' --pair deterministic always
python3 -B report.py --runs 'fresh-*' --detail decisions
python3 -B report.py --runs 'draft-*' --detail review
python3 -B report.py --runs 'directory-*' --detail directory
python3 -B report.py --runs 'dense-*' --detail directory
python3 -B report.py --runs 'labels-*' --detail directory
python3 -B report.py --runs 'cadence-*' --detail decisions
python3 -B report.py --runs 'cadence-*' --detail attempts
python3 -B report.py --runs 'localdir-*' --detail directory --group scorer,arm
python3 -B report.py --runs 'tiers-*' --pair tier_mid tier_tree
python3 -B report.py --runs 'contrast-*' --detail tiers
python3 -B report.py --runs 'contrast-*' --pair tier_mid tier_gate
python3 -B report.py --runs 'catalog-long-*' --detail catalog
python3 -B report.py --runs corpus-current 'investigate-*' --detail corpus
python3 -B report.py --runs typed-terra typed-hold-terra --detail typed
python3 -B report.py --fields
python3 -B report.py --cascade stress-full --replay stress-terra --policy confirmed
python3 -B report.py --cascade reserve-full --compare reserve-terra
python3 -B report.py --chain reserve-flash reserve-full reserve-terra
```

Use `--kind logs`, `--kind mcp` or `--kind short` for separate traffic
classes. Use `--group model,arm` for individual tiers. A pair requires the
same tasks, variants, scorers and models exactly once on each side. For
two `tier_*` arms the chosen model is an outcome and can differ. Scope
the run names to one comparison. A grand average across arms with different
case mixes is misleading.

`--mix LOGS MCP SHORT` reweights the three classes within each group. Use
nonnegative integer weights and specify general arms measured across all
classes, for example `--runs 'fresh-*' --arms baseline deterministic adaptive
always --mix 10 5 85`. Each class divides its weight equally among its
attempts. The report pools weighted durations before computing quantiles
and divides weighted cost by weighted successes. Zero weights omit a class.

Add `--limits` to `--pair` with a control that makes no decisions and
the same generator on each side. Hold outcomes and downstream work
fixed. Replace every serial decision with a constant delay and find
the largest whole milliseconds per call that match the control median,
reduce it by 15% or keep p95 below 110% of control. Recompute the
percentile at each step. `infeasible` means zero delay fails and
`unbounded` means enough sessions avoid scoring for that percentile
to stay within the limit. Replace the measured decision charges with
a single price per million decision input tokens. `rate_to_match`
and `rate_to_gate` give the ceilings for equal cost per success and
a 20% saving, respectively. A negative value would require a subsidy.
Unknown prices stay unknown. The calculation cannot predict whether a
faster or cheaper service would make the same decisions.

For paired results, `delta` is the change in accuracy, averaged by family.
The three ratios divide candidate by control. A ratio below one means
lower cost per verified success, median time or p95 respectively. Each
bootstrap draw includes all matched sessions of every sampled family.
The report withholds a ratio interval if even one draw lacks a price or
has an undefined ratio, including a draw with no verified successes.

### Run register

The [schedule](plan.csv) provides the exact dry-run arguments for 262
blocks, including the main comparison and the follow-up experiments.
It covers 5,534 trials. It was reconstructed from runner arguments for
earlier blocks. Use it to check reproducibility.
The [offline audit](audit.py) verifies each block against the count,
order and model choices. The digest is SHA-256 over the runner's ordered
`tag`, `case`, `variant` and `arm` values, tab-separated in UTF-8 with
one LF per row. The audit reads the manifest as data. It executes no
commands. The remaining development and extraction runs appear in the
tables below and have separate accounting checks.

Generation uses the same ReqLLM routes throughout. The following older
blocks used the System One SDK for decisions, before the client migration.
They are retained to show development failures. Treat them separately from
the ReqLLM reruns. No conclusion depends on the transports running at the
same speed.

| Decision transport | Runs | Purpose |
| --- | --- | --- |
| SDK | `gemma-local-clef`, `luna-jev` | Development before stronger log anchors and an unambiguous override prompt |
| SDK | `luna-v2`, `terra-v2`, `sol-v2`, `clef-v2`, `nimble-v2` | Second small-catalog pass |
| SDK | `hold-luna`, `hold-terra`, `hold-terra-b`, `hold-sol` | First holdout, variant 3 |
| SDK | `history-luna`, `history-sol`, `history-terra`, `typed-gemma`, `typed-hold-gemma` | Earlier resume and planned-read comparisons |
| ReqLLM | `fresh-*` | Main paired comparison, holdout variant 4. Same families with new values, including shadow. |
| ReqLLM | `gemma-v2`, `qwen-v2`, `hold-gemma`, `hold-qwen`, `hold-luna-extra` | Local generators on both mixes and two added Luna discovery arms |
| ReqLLM | `variable-*`, `ci-*`, `resume-*`, `history-terra-b` | Log stress, two-job triage, fresh histories and completion of the earlier Terra run |
| ReqLLM | `repair-*`, `linked-*` | Repeat the three-hop failure and then vary all six stress cases after removing the two-hop limit |
| ReqLLM | `selective-*` | Repeat the six linked cases with the same values after requiring a strong positive block before dropping variable lines |
| ReqLLM | `focused-*`, `flow-*` | New holdout values with the focused policy and eight combined investigations |
| ReqLLM | `directory-*` | Parallel lookups and direct joins on the original eight workflows with new values, plus eight more including four reversed pairs |
| ReqLLM | `localdir-*` | Same 16 cases and ten policies with Gemma and each local scorer, using a 60 s decision timeout |
| ReqLLM | `cadence-*` | Effort follow-up after `flow-*`. Repeat the eight workflows and add eight more, all with variant 4, on three generators. |
| ReqLLM | `dense-*` | Ordering and relevance with a complete 64-job log after `directory-*`. Ten policies on 24 goals with three generators. |
| ReqLLM | `labels-*` | Repeat wide selection on the same 24 goals plus 16 new ones. Test service and run checks separately, with all three generators. |
| ReqLLM | `tiers-*` | Three fixed models and three preflight policies. Twelve holdout cases, six variable logs, sixteen combined investigations, thirty repository investigations and eight edits. |
| ReqLLM | `contrast-*` | Repeat all 72 tasks with a single complexity test, a complexity-first tree and a closed choice. Repeat the length and fixed-model controls too. |
| ReqLLM | `corpus-*`, `investigate-*` | Six development investigations, effort controls and 24 further investigations |
| ReqLLM | `effort-*`, `draft-*` | Fixed effort on all 30 investigations and final-answer checks after log reads |
| ReqLLM | `catalog-*` | Selection, prompt sensitivity and large-directory comparisons |
| ReqLLM | `retest-nimble` | A single diagnostic retry of a local server error in `catalog-unhurried`. Excluded from the catalog comparison by its separate run name. |
| ReqLLM | `typed-terra`, `typed-hold-terra`, `full-terra`, `full-hold-terra`, all standalone field runs | Generation and verification around a separate local MLX extractor |

The initial smoke probes used to build the harness are outside the
comparison. The first `catalog-probe` wide control did no work. Its 27
inert rows are retained and excluded, with replacements in `catalog-wide`.
For attempts with missing generation usage we retained the errors and
resumed at the interrupted tag in a separate file. [The restart list](restarts.csv)
records the original run, exact tag and destination for each interruption.
For example, `cadence-sol-2` stopped at tag 133831. Its continuation
`cadence-sol-2-b` stopped at tag 133836. We resumed that tag twice.
The runner now saves a provider error category and numeric HTTP status
if available. Blank columns on earlier rows leave their cause unresolved.
The audit checks the same task, model and policy and includes all
attempts in the usage inventory. Paired tables use the replacement.
Pass `--first-attempt` to count the original failure instead. Its
elapsed time remains in the result and the affected cost is unknown.
An interrupted arm cannot establish a saving on all attempts.
Use `--detail attempts` with all files for a comparison to see the
first and final grades side by side. The call counts include every
attempt. Each task contributes one time, the sum of its measured
attempts, excluding any wait before restarting the runner. The
`extra_ms` column totals time on interrupted attempts. The cost per
success stays unknown even after a successful restart.

The first six investigation prompts did not specify an answer
separator clearly. Their original grades stand. The [five spellings](spellings.json)
match the hashes of the eleven failed outputs, allowing a separate check
of their facts and references. Later prompts specify a literal slash.

### Reading the measurements

[trials.csv](results/trials.csv) includes all attempts, identified by
`run,tag`. The last three columns of each usage group separate cache read,
cache write and USD from uncached input and output. `decisions` lists
stage, outcome and milliseconds per call. `decision_ms` sums that timing.
`decision_share` divides it by total measured wall time, excluding local
preparation and session checkpointing from the numerator. `effort` uses `_` for unspecified.
`planned` counts host-proposed tool waves. `direct` counts answers
constructed by the host. Both use the normal transcript with zero
generation cost and are excluded from `requests`.
`--detail decisions` removes only measured decision latency and fees,
holding subsequent work fixed. This is a sensitivity check. Overheads
such as the time to generate a different answer remain in the estimate.
The same report counts the main decision stages, individual failed calls
and sessions that reached the fourteen-call limit (`at_limit`).
`--detail tiers` separates calls before the first prompt from subsequent
discovery decisions. `preflight_p50` sums the time of the routing calls
in each session and takes the median across sessions. It excludes model
switching overhead. The end-to-end times include the switch.
`compressed` counts encoded lines and `omitted` counts removed variable lines
across proposed requests actually applied. `shadow_missing` checks the
unapplied view. `tools` contains successful tool names. `tool_errors` counts
unsuccessful results. The response digest permits matching known exact
outputs without storing arbitrary messages.

[Typed answers](results/typed.csv), [draft checks](results/review.csv), [histories](results/history.csv),
[search behavior](results/catalog.csv) and [investigation
grades](results/corpus.csv) join on the same keys. Search behavior is
available for later blocks. `ever` indicates whether every target was
exposed at some point, possibly on different turns. Blank values are
unavailable or inapplicable. [Field records](results/records.csv) and
[individual fields](results/fields.csv) join on `run,case,model`. A
record's raw exact grade precedes any verification or escalation.
`--cascade` scores the final routed answer. With `--replay` it models what
would have happened using an independent generation run. Latencies are then
sums of isolated measurements. `--compare` takes a matched standalone
generator block. Hold the observed decisions and subsequent work fixed.
Replace each local extraction time with a constant overhead and solve for
the maximum milliseconds to match median time, reach the 15% improvement,
or stay within the tail limit. Likewise solve for the maximum dollars per
million extraction inputs at equal cost per success or a 20% reduction.
A negative budget means that even zero overhead misses that target.

`--chain FIRST SECOND GENERATOR` replays two different extractors and
one matched standalone generator. It uses the same whole-record gate for
each extractor. The four policies use the first alone, the second alone,
the first confirmed result, or the second result only after both gates
pass. Each policy pays for all the reached stages, including a verifier
only after a record qualifies. The decision uses neither expected labels
nor fallback grades. A joint pass does not test equality of extracted
values. The CSVs intentionally omit the returned text.

Cost per pass divides **all** measured cost by verified successes. The
[price check](audit.py) reconciles usage against the subscription route's
matching API model in Lemieux's [pricing code](../../../../../../lib/lemieux/providers/req_llm/pricing.ex).
The unit is USD per million tokens at collection.

| Requested generator | Fresh | Cached | Cache write | Output |
| --- | ---: | ---: | ---: | ---: |
| `openai_codex:gpt-6-luna` | 0.10 | 0.01 | 0.125 | 0.50 |
| `openai_codex:gpt-6.1-terra` | 1.00 | 0.05 | 1.25 | 5.00 |
| `openai_codex:gpt-6.2-sol` | 2.00 | 0.10 | 2.50 | 10.00 |

Subscription numbers are API equivalents. Actual subscription quota and
overflow charges are outside this study. Jev uses the
[TypeSafe tariff](https://typesafe.ai/pricing) of $0.042 per million
input tokens. The local scorer records a zero external charge, but
the report leaves costs unknown for both local scoring and local generation.
It does not estimate hardware or energy costs. For what-if comparisons only, apply [Workers AI input
prices](https://developers.cloudflare.com/workers-ai/platform/pricing/)
of $0.10 for Flash or $0.24 for full Clairic to the measured local input.
All Clairic inference ran locally. Cloudflare latency, billing equivalence
and output parity with quantized weights remain unmeasured.

## Run a new comparison

Run these commands from the [extension root](../..), with the development
dependencies installed. Choose unused output paths. This example only
contacts Ollama on loopback.

```sh
mix run scripts/inference.exs --model ollama:gemma4:12b \
  --scorer clef-flash --port 11434 --variants 2 --order 10 \
  --arms baseline,deterministic,adaptive,batched,always,fixed \
  --output /tmp/inference-local.jsonl
```

The other local generator is `ollama:qwen3.8:27b-nvfp4`. The alternative
local scorer is `nimble`. A local scorer can use `--local-timeout-ms 60000`
to distinguish a deadline miss from a wrong answer. Local generation uses temperature zero and
thinking off. Use `--cases join,semantic` for a subset. Choose at most one
of `--holdout`, `--variable`, `--ci`, `--workflow`, `--catalogs`, `--corpus`, `--patches`, `--history`.
For selection alone use `--model probe --catalogs`. The [runner](../../scripts/inference.exs)
rotates the comma-separated arms. For an interrupted run use `--from-tag`
with the same schedule and a new output file.

Use `--dry-run` to inspect order and tags without loading credentials or
models, contacting providers or writing a result. For example, here is
the first tier block. The additional models must be explicitly named
and every selected arm must be a tier policy.

```sh
mix run scripts/inference.exs --dry-run --patches --variants 0 --order 108 \
  --model openai_codex:gpt-6.1-terra --scorer jev \
  --tier-models openai_codex:gpt-6-luna,openai_codex:gpt-6.2-sol \
  --arms tier_low,tier_mid,tier_high,tier_length,tier_batch,tier_tree \
  --cases makefile-tab-separator,makefile-phony-test,ini-duplicate-section
```

For local extraction, review the model distribution's executable Python and
run it in an isolated environment. The [worker](clairic.py) accepts only a
local weight directory containing `clairic_mlx.py`. The tests used Python
3.11.18, MLX 0.32.4, mlx-vlm 0.8.0 and these 4-bit distributions on Apple
Silicon. The normal suite needs none of them.

* [Clairic Flash](https://huggingface.co/mlx-community/clairic-flash-4bit/tree/ae97c5d2864c8982cf79eaf7cf2c2d27e46885f4)
* [Clairic](https://huggingface.co/mlx-community/clairic-4bit/tree/1a48d6b31d98575980883ace04cfb20d7814fc6e)

```sh
mix run scripts/extraction.exs --clairic-python /path/to/venv/bin/python \
  --clairic-weights /path/to/weights --clairic-model clairic-flash \
  --output /tmp/fields-local.jsonl
```

The [field runner](../../scripts/extraction.exs) accepts `--challenge` or
`--reserve`. For a standalone generation comparison use `--model` in place
of the three Clairic arguments. A live fallback requires `--fallback-model`
and both allowances below.

**Hosted calls require the account owner's explicit authorization.** With
a native Codex sign-in, select a visible `openai_codex:` model and provide
`--codex-requests N`. With a configured TypeSafe credential, select
`--scorer jev` and provide `--jev-requests N`. In the field runner,
`--jev-requests N` alone selects verification. The agent runner refuses the
next session unless its full request ceiling fits. Decision settings use
up to 14 evaluations, 20 seconds per attempt and a $0.01 Jev reservation
budget per session. Invocation limits count requests. They cannot guarantee
the amount billed. Run no live commands as part of ordinary tests.

The following is the **hosted** schedule for `fresh-terra-1`. Each
invocation has its own limits. To reproduce the other two blocks, change
the case list to `bridge,route,cross,owner` and then `mapping,change`,
using a fresh output path each time. Repeat the three blocks with Sol and
order 52 or Luna and order 53 to cover the other tiers. Variants change
fixture values. Order changes the starting policy within each task.

```sh
mix run scripts/inference.exs --model openai_codex:gpt-6.1-terra \
  --scorer jev --codex-requests 250 --jev-requests 500 \
  --arms baseline,deterministic,adaptive,batched,always,fixed,tree,discovery,shadow,effort,evidence \
  --cases handoff,precedence,missing,pair,schedule,absent --holdout \
  --variants 4 --order 51 --output /tmp/fresh-terra-1.jsonl
```

Place new session JSONL under `review/` and new field JSONL under `fields/`
in an untracked directory. [collect.py](collect.py) exports measurement
columns to a fresh directory. Pass it that parent and the output directory,
then use `report.py --data PATH`. The audit script targets the specific
prices and blocks checked in here.
