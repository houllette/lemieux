# Qualifying learning before release

## Does updating help on a later task?

The [December local study](qualification/2026-12-15-local-learning/README.md)
found no gain over the controls. The [completed feedback review](qualification/2026-12-15-feedback-cohort/README.md)
yielded three regression cases out of 20 items. We retired mining every
session for this workflow and stopped the planned expansion of automatic
learning. Keep scoped recall and [review specific failures](reflection.md#review-a-bounded-case)
as they recur.

Use the protocol below if a recurring failure challenges the controls and a
newly verified change affects a later repair. Independent confirmation still
requires fresh evidence before claiming a benefit, choosing a procedure
automatically or distributing it as a qualified improvement.

Version 5 of `Lemieux.Learning.Qualification` is an opt-in design. Set
`ablation` to `cumulative_experience/v1`. Earlier plans and decisions retain
their original rules. The [headless record](qualification/2026-12-15-local-learning/headless.json)
contains one complete development plan and its rows.

1. **Register before acquiring the seed.** Pin the sources, prompts, public
   checks, model, effort, tool catalog, host mode, agent memory, System One,
   cache, compaction, costs, time limits and stopping rule. Keep headless and
   interactive runs separate. Bind the registration digest and
   `Lemieux.Learning.Qualification.Cumulative.policy/0` under
   `runtime.research_protocol`. Record one seed per independent stream with
   its own source, library, lesson IDs and complete acquisition charges.
2. **Freeze the plan before trials.** Within each stream schedule at least one
   learning task followed by a distinct confirmation task. Register eligible
   targets up front. Each repetition starts from the same seed. Ordinary
   retrieval and updating can carry earlier lessons from their own arm,
   repetition and stream. Frozen starts every task from the seed. Disabled,
   equal-budget retry and the matched improver with experience withheld see
   no prior library. A confirmation result never enters later selection.
3. **Measure the treatment.** Use `Qualification.run/3` with an observer that
   durably records intent before effects. Keep the original verifier and
   independent evaluator outside the agent. Check actual host settings
   against the plan. Record every exposure before disclosure, then bind the
   final request, action and outcome separately. The callback supplies unique
   evidence digests. Independent rows must also identify the plan and initial
   inventory. A matching action on a successful eligible target must use a
   verified lesson from earlier learning. These are host attestations.
   Inspect the underlying records to establish what actually occurred.
4. **Account for the whole job.** Charge failed attempts, retries, proposals,
   probes and reflection to the same allowance. Count acquisition once per
   seeded stream in each arm that uses it, with the same charge on both sides
   of seeded comparisons. Report the physical dispatch count separately when
   a single real seed was shared. Stop on an unresolved intent. Preserve
   cancellations, safety failures and unknown usage. Independent confirmation
   needs an explicit dollar ceiling, measured charges and a positive
   `runtime.research_protocol.maximum_cost_ratio`. This limits total
   updating cost, including acquisition, against each comparator. An
   explicitly free control requires a free updating arm. Use zero only
   for a known zero charge. Leave unknown development costs null. The
   `cost_ratio` field is null when a charge is unknown or the divisor is
   zero. `within_cost_limit` reports the decision for known charges even
   when a ratio would be undefined.
5. **Check transfer before an independent study.** A version 5
   `independent_confirmation` plan needs a completed development run with
   the same model, effort, host settings, policy and allowance. In both
   plans set `runtime.configuration.inference` to `local` or `hosted`.
   Include `runtime_sha256` for the build, isolation and selection settings
   and `route_sha256` for the inference route in that configuration.
   Hash a nonsecret description. Never store a credential. For every
   episode bind `plan_sha256` and `initial_library_sha256`, including an
   explicit null inventory for arms that see no seed.

Put the pilot's sealed plan and complete evidence rows under
`runtime.research_protocol.mechanism` in the new registration.

```elixir
%{"plan" => pilot_plan, "rows" => pilot_report["rows"]}
```

The planner recomputes the report. It requires complete, safe execution and
evidence that updating used a newly verified lesson on a successful eligible
later task. Register fresh streams, cases, sources and libraries. Reusing
a lesson or episode digest across runs also fails. Pilot evidence stays
outside the executor's inputs. Hosts still need to audit the records and
check for related or rewritten material. Passing this check grants no
permission to spend or dispatch work.

Use `Lemieux.Learning.Qualification.Endpoints.preflight/1` before dispatch
and `report/2` for the decision. Each independent stream counts once.
Success requires every confirmation task in every repetition to pass.
`descriptive_stream_pairs` separately reports wins, losses, ties and
conditional intervals for all tasks (including learning) and the registered
eligible targets. Each pair requires every included task and repetition in
that stream to pass for the corresponding arm to succeed. Streams with no
eligible task contribute no eligible pair. These summaries cannot change
the primary decision.
The five controls each have a quality and an efficiency test. The family
alpha is at most 0.05, split across ten tests. Require the effect and
regression thresholds below, total cost, request and p95 stream latency ratios
within registered limits against **each** control, complete safe evidence
and actual use. Development results cannot qualify either endpoint.

Quality power uses the exact paired rejection rule and a union bound over
five contrasts. With 25% wins, 5% losses, a ten-point minimum gain and at
most 10% observed regression, 128 independent streams fall short of 80%
joint power. The 144-stream planning point clears it. This is a planning
assumption about quality only. Repeated tasks in one repository do not
become independent by assigning new IDs. Neither endpoint grants authority
to install a package or enable persistent behavior.

## Planning the 1.1 learning work

The remaining [learning tracker](https://github.com/houllette/lemieux/issues/47)
covers independent outcome qualification, typed assets and reusable exports.
Passing scripted mechanics does not satisfy the hosted efficacy requirement.
The [1.1 qualification packet](qualification/2026-11-05-rsi-v1.1/README.md)
retains the offline gate and capped hosted skill pilot: complete accounting,
an unobserved updating skill mechanism, and inconclusive quality and efficiency.

The [selective follow-up](qualification/2026-11-06-rsi-selective/README.md)
retains twenty-two completely accounted calibration episodes and a fresh native
export rehearsal. Its later Pint tasks passed public checks despite a private
failure, so the registered public-failure rule admitted no mechanism trial.
Review public feedback and task eligibility before authorizing another campaign;
new skill use and independent efficacy remain unqualified.
Run its verifier from the [recorded Lemieux 1.0.0 revision](https://github.com/houllette/lemieux/tree/949325cec628b557f7e16ec48460b24083dea19a/docs/qualification/2026-11-06-rsi-selective).
That export is bound to the historical runtime.

The [public-feedback follow-up](qualification/2026-11-06-rsi-feedback/README.md)
adds matched verifier controls to `lmx corpus review` and `corpus promote
--reference`. Its additive public checks detect a regression in a retained Pint
artifact, while a reviewed reference passes. The historical reference fails a
control too and remains recorded. Whether the public regression caused the old
private failure is not established. Its newly frozen hosted calibration completed
both arms: 27 requests and 395,616 tokens. Both passed public and private checks,
so the registered public-only selector admitted no mechanism target and hosted
work stopped. No learning benefit or qualified export was established. These are
exposed development checks, not an independently qualified improvement. Freeze
any revised task inputs before another calibration. Never return private grades
or answers to an active trial,
or feed independent confirmation into development. If exposed development
controls inform later curation, create a new case version, make its requirements
public, record that exposure and retain the original outcomes. Its source cases
remain ineligible for independent confirmation.
The packet's verifier binds the November source files. Run it at the
[recorded revision](https://github.com/houllette/lemieux/tree/76cea618f84c05e95404d030592b5290760d3128/docs/qualification/2026-11-06-rsi-feedback).
Current reviews also bind file permissions and omit excluded workspace
directories from the verifier copies.

Use `--plan-only` to review the existing runner's registration before authorizing
requests. It writes `registration.json` and a digest-bound `planning.json`, then
stops before opening an allowance, preparing credentials, starting sessions or
running tasks. A synthetic plan needs no Docker daemon; executing it still
requires the pinned image. Imported repository plans validate their local source,
grader and cached-image prerequisites through the existing importer.

Run `mise exec -- sh scripts/check_qualification.sh tmp/qualification-preflight`
for the recorded smoke corpus, grader controls, and a sample frozen plan in
one offline check. The stock replay check in CI adds real container execution.
Study executions retain `timings.json` alongside the scoring report. It binds
setup, physical provider, grading, evidence writing, and verification time to
the exact plan and report. Phase totals measure work and can overlap in time.
The original ordering and shared allowance govern hosted execution.

For example, this **makes no hosted request**:

```sh
mix run scripts/qualify_learning_study.exs --plan-only --research --stage mechanism \
  --assets --asset-only --asset-kinds skill --no-asset-helpers \
  --model openai_codex:gpt-6-luna --effort low \
  --editor-model openai_codex:gpt-6-sol --editor-effort high \
  --allowance-dir tmp/proposed-learning-allowance \
  --max-total-requests 800 --max-total-tokens 8000000 \
  --max-total-time-ms 7200000 --output tmp/proposed-learning-plan
```

The proposed ceiling is separate from the registered sample's maximum request
envelope, which includes acquisition and every arm and repetition. A smaller
ceiling can interrupt the sample; it does not permit dropping episodes or
qualifying a partial result. Planning grants no execution authorization. After
review and explicit authorization, use a new output directory for execution.

New research registrations use `whole_record_research/v8`. Their v3 mechanism
receipts bind the full execution configuration, including the host toolchain,
container images, isolation, generation horizon, transport and resource policies.
Only fresh corpus membership, acquired seed usage, stage and the shared allowance
ledger vary between stages. Historical v1/v2 receipts retain their original scope
and cannot unlock a v8 run. The archived November 5 v7 pilot retains its original
scoring and failed mechanism; this policy change does not rescore it.

Every enabled asset kind must be observed in the updating arm before either
registered endpoint can be supported. Evidence names exact selected digests in
verified effective snapshots, actual procedure loading or affected-tool calls,
changed configuration disclosure, and restoration. An unrelated existing skill,
an activation counter or a successful profile search cannot qualify another kind.
`--asset-kinds tool_description` enables explicit experiments over descriptions
of already authorized tools; up to two distinct assets share the existing bounded
search allocation. Skills and shipped configuration retain their existing paths.
These experiments grant no automatic persistent selection or permission changes.
Qualify a new kind in its own registered `--asset-only --asset-kinds KIND` study
before considering it for a default controller. Observing several kinds in one
successful combined arm does not identify each kind's independent contribution.

The v8 asset lane binds `reviewed_assets/v5` and `selective_assets/v1`. It searches
only after a completed, safe, fully accounted baseline fails public verification.
A passing or unavailable baseline retains its outcome without resolving an
improver or spending search requests. This is quality-directed search: the
baseline has already run, and abstention does not establish efficiency or
amortized reuse across tasks. Profile search retains its separate all-record
research policy.

A proposed skill needs an 8–160 character literal phrase with at least two words
in current public conversation/tool evidence, excluding earlier experience,
system guidance, session metadata and private grades.
For that exact task, the host initially discloses the existing approved skill
loader and requires a complete body read before effectful calls. Certified reads
and questions remain permitted. One ordinary, metered stop continuation can ask
for the procedure; a second stop declines it. A real read or loader refusal
restores the ordinary catalog. Existing host denials, session ceilings and
authority checks remain in force. The body is fetched on demand, never inserted
into the system prompt. Matching and loading are applicability/use evidence,
not proof that the procedure helps.

An unused candidate stops after its first probe, with its failed evidence
retained. A viable single candidate uses two probes and two shared controls;
its exact evaluations also represent the identical one-component composition.
Two selected components still require two fresh joint probes, for up to eight
probes total. Reused records do not count as extra executions or budget stops.
One candidate with a 12-request task horizon reserves 51 search requests
(four probes, proposal, one structural repair and review), or 77 requests per
episode including the original, final execution and reflection. The example
above therefore plans a 1,001-request maximum across its seed and twelve target
episodes; an 800-request cap could still interrupt it. These are ceilings, not
measured savings. See the [selective-policy checks](qualification/2026-11-05-rsi-selective/README.md).

Use the local `lemieux-bench` host for its scripted container canaries and public
reference/no-op grader controls against the chosen `LEMIEUX_PATH`. Its task
manifests and exposure ledger remain authoritative: partitioning an exposed pool
does not create fresh independent learning streams. Keep benchmark-host results,
stock CLI/TUI learning replay, typed-asset evidence and efficacy separate.

## Whole-record research sequence

The [recorded research sequence](qualification/2026-10-21-research-sequence/README.md)
preserves implementation corrections, separately scoped hosted canaries and the
development comparison. The profile canary demonstrated experience reaching an
executed change; the asset canary exercised reviewed skills but did not
demonstrate helper execution or setting changes. Neither establishes efficacy.

`--research` selects a separate experimental protocol. It does not change the
strict ordinary refinement policy or grant persistent activation. Freeze the
executor and editor separately: for example, GPT-6 Luna/low executes every task
and probe while GPT-6 Sol/high proposes and reflects. Reflection receives the
whole public task/probe record, including unsuccessful and rejected experiments.
Its positive, negative and uncertain lessons retain source pointers and remain
unconfirmed. One metered structural repair may correct malformed reflection;
it cannot retry an experiment or select a better outcome.

Profile research and historical asset research review successful as well as
failed tasks; v8 asset search admits failed public verification as described
above. Search proposes general and domain changes and probes their composition.
`experimental_mean/v2` admits
repeated mean gains or repeated fully verified ties for **task-local research**.
A tie is a search choice, never evidence of improvement. Strict dominance and
fresh host authority remain required by the existing persistent policy.

The `whole_record_research/v3` protocol defines success as the independently
verified file outcome for every arm. With complete, matching usage and transcript
evidence, reaching the task turn limit does not erase a passing artifact grade
only for refinement. Earlier protocols did erase it for probes while ordinary
arms retained credit for the same files. Budget stops remain explicit in probe
records and the report's `budget_stops` views; artifact success does not imply
that the agent completed its final report. Provider failures, cancellations,
timeouts and unknown usage still refuse complete qualification. The ordinary
refinement default continues to require a completed task. Historical plans and
results retain their original scoring rules.

Version 4 adds `no_experience`: the same improver, probes and retention work with
all earlier experience withheld from every subsequent proposal. Frozen,
updating and withheld arms share the same per-episode allowance. Retrieval-only,
disabled and equal-allowance retry controls remain. Related variants and repeated
executions still count as one independent stream.

First rehearse offline, then run a fresh hosted mechanism canary after explicit
authorization. These examples use separate output directories; never reuse or
quietly replay an incomplete intent:

```sh
mix run scripts/qualify_learning_study.exs --research --stage mechanism \
  --output tmp/research-offline
mix run scripts/qualify_learning_study.exs --research --stage mechanism --allow-live \
  --model openai_codex:gpt-6-luna --effort low \
  --editor-model openai_codex:gpt-6-sol --editor-effort high \
  --output tmp/research-mechanism
mix run scripts/qualify_learning_study.exs --research --stage development --allow-live \
  --model openai_codex:gpt-6-luna --effort low \
  --editor-model openai_codex:gpt-6-sol --editor-effort high \
  --mechanism tmp/research-mechanism/mechanism.json \
  --output tmp/research-development
```

The canary collects one seed task and executes one later task in six arms, twice.
`mechanism.json` audits retained lessons, proposer exposure, a changed effective
runtime, actual changed actions and the experience-withheld control. A larger
hosted research run requires a passing receipt for the same source revision,
models, efforts, inference route and research policy. An offline receipt cannot
unlock hosted work. This is observed dataflow, not causal efficacy.

`--assets` additionally searches one procedure tree and one allowlisted shipped
setting. `--assets --asset-only` isolates that lane. Before review, an invalid
draft may receive one tool-less, metered structural repair against the actual
loader. The original answer is preserved; the repair receives no probe feedback
and may not invent a different hypothesis or add components. A second invalid
draft is rejected. This format repair is part of the frozen asset protocol and
request allowance. Exact bytes receive a separate
model review and fresh host digest approval before isolated probes. The actual
skill loader, asset identities and request catalogues are verified. A personal
research policy can admit UTF-8 `.py` files under `helpers/`; the loader never
imports or executes them. The task must read and execute them through its normal
confined tools. The canary requires observed procedure loading, helper execution
and changed tool visibility before that asset policy can enter a larger study.
Repository assets and default selection gain no such permission. These reviewed
experiments do not qualify native exports or general automatic helper execution.

Research task horizons support 8–200 requests. The frozen allowance funds each
complete profile/asset experiment, originals, final executions and reflection;
token and deadline bounds scale with the horizon. Retry receives the same full
outer allowance. Reservations and actual physical dispatches are reported
separately, and all unsuccessful search, review, acquisition and reflection work
counts. A larger allowance is an upper bound, not a commitment to consume it.

Whole-record reflection admits at most 1 MiB of complete public source bytes;
the lesson wire limit remains 2 MiB and retrieval's total disclosure remains
2 MiB. Oversized records refuse retention rather than silently discard evidence.
The registered v6 format adds readable tuple dictionaries and exact numbered-line
body sharing. It retains all occurrences and original bytes; canonical expansion
must match the source digest within a separate 8 MiB expanded limit. Plain, v1
and v2 sources keep their existing readers. A new format/runtime needs a fresh
matching hosted mechanism before a larger hosted study; old receipts do not
qualify the new binding.
Subscription qualification suppresses API-dollar admission estimates while
retaining all reported usage and informational dollar values. Token, request,
time and any separately configured outer dollar ceilings remain enforced.

Version 4 quality and efficiency have separate registered endpoints. Each compares
updating with disabled, equal-budget retry and experience-withheld search, sharing
alpha across all six tests. Quality needs a ten-point stream-success gain and at
most 10% observed regressions. Efficiency needs at least 20% fewer **total** physical
requests including acquisition, at least 80% paired-success streams, and a
one-sided upper bound of at most 10% on quality regression. A cheap failure cannot
qualify efficiency. Evidence must be complete, safe and actually exercise the
mechanism. Legacy two-comparison statistics are diagnostic in version 4;
`research_endpoints` owns its decisions and prospective quality power. Efficiency
power is not inferred from quality power.

After reviewing development feedback, freeze a new, separately curated unexposed
manifest for `--stage confirmation`. Three quality comparisons must meet the
prospective power requirement at alpha/6 before dispatch. More synthetic variants
cannot satisfy independence. Underpowered or inconclusive results remain so;
neither endpoint authorizes persistent activation or broader model/task claims.

## Historical five-arm study

The staged runner is `scripts/qualify_learning_study.exs`. Start with
`--stage calibration`: it compares the ordinary harness with explicitly
developer-authored workflow guidance on eight repository-shaped development
families. This diagnoses whether the permitted harness surface can help; the
reference guidance contains no implementation or private checks. After reviewing
headroom, use a fresh output directory and `--stage development` for all five arms.
Both stages default to Scripted. Hosted execution requires explicit authorization
and `--allow-live`; model/effort/output switches follow the subscription rules below.

The development corpus covers dependency layers, nested transactions, TTL/LRU,
configuration overlays, event reconciliation, weighted intervals, integer
apportionment and atomic patches. Each repository has source modules, a generated
runtime, build tooling, public checks and private checks. Both source and generated
runtime must pass. These are synthetic developer-visible diagnostics, not real
GitHub issues or independent confirmation. Additional variants remain in their
original family; eight families cannot be relabeled as eighty independent cases.
Public checks cover the contract categories using different parameters from
private checks. The initial calibration's smaller checker is retained as prior
development evidence; it is not pooled with the strengthened corpus.

`--manifest PATH` imports pinned external repositories instead of generated cases.
The private JSON manifest has `schema_version: 1`, `metadata` (including `id`,
`exposure: developer_exposed | unexposed`, and upstream revision/provenance), and
`tasks`. Each task supplies `id`, `cluster`, `phase: seed | learning | confirmation`,
`source`, `source_sha256`, an immutable local `image: sha256:...`, `prompt`,
`public_pytest_args`, `immutable_paths`, `private_tests` and
`private_tests_sha256`. Source and private test digests use
`Lemieux.CLI.Learning.Leases.source_digest/1`. Remove Git history and credentials
before freezing sources. Private tests must be outside the source tree and never
enter model containers; separate grader containers receive a read-only `/tests`
mount. File tools and shell commands share the logical `/app` workspace.
The imported public prompt lists frozen verification paths and permits regression
tests in separate new files. The same declared constraint applies to every arm;
private test paths and contents stay outside that prompt.
Directory-scoped search helpers keep the owned workspace mount and change
directory inside the command environment, including absolute logical paths.
Qualify each image/grader with an untouched baseline and a known reference repair
before hosted work. This adapter runs pytest already installed in the image and
does not install packages or enable network access. Adapted benchmark runtimes
must be reported separately from official leaderboard results.

`--stage confirmation --manifest PATH` requires an unexposed corpus attestation
and adequate prospective power. Exposed repository tasks remain development
evidence. The runner cannot prove the curator's independence or absence of
training contamination from an exposure label.

Plans with an `analysis` field use protocol version 3; version 2 plans and their
historical analysis remain verifiable. Each independent stream owns its library
per arm and repetition. Only earlier tasks in that stream can become experience.
The generated development study first collects one fixed seed task per family
through ordinary capture, with no search or seed selection. Registration freezes
that recipe and every target before paid work; the target plan then pins actual
retained seed bytes. Every learning arm/repetition receives the same initial seed
inventory for its stream. Retrieval accumulates observations without probing;
frozen refinement keeps the seed inventory; updating refinement also retains
later observations and supported profiles. Seed usage is reported separately and
included in the updating arm's request-ratio acceptance check. An external
manifest can declare `phase: seed` tasks; an empty external seed inventory is
explicitly reported and exercises no prior retrieval.
After acquisition, every declared seed stream must contain retained experience
before target episodes can start. An empty stream writes `seed-inventory.json`
and stops; the runner never repeats a seed to force that check to pass. This is
a presence check, not evidence that the lessons help. The archived `8303aac`
study predates this gate and retained no seed lessons; its frozen comparisons
cannot qualify prelearned-library transfer.
Only confirmation-phase outcomes enter the primary endpoint, which is completion
of every confirmation task and repetition in the stream. All episode success,
usage and latency are also reported. Stream independence is a study-design
requirement; grouping labels cannot establish it for overlapping repositories.

The two primary comparisons are updating versus disabled and updating versus
retry. Exact one-sided paired McNemar tests use alpha/2. The reported exact interval
is for win probability conditional on a discordant stream, **not** an interval
for percentage-point improvement. Other contrasts are diagnostic. Practical
acceptance additionally requires a ten-point observed stream-success improvement,
at most 10% regressing streams, total requests at most eight times each control,
p95 latency at most ten times each control, and observed candidate promotion and
rollback. Safety failures, incomplete execution or unknown usage still refuse a
benefit claim. This is bounded efficacy evidence, not a universal no-regression
or release-safety guarantee. See [NIST's paired-test assumptions](https://www.itl.nist.gov/div898/software/dataplot/refman1/auxillar/mcnemar.htm).

Power is computed before dispatch using the actual rejection and practical
acceptance rule. With assumed win/loss probabilities 0.25/0.05, 80 independent
streams give about 90.4% power per primary comparison and an 80.8% lower bound
for detecting both. Those assumptions are predictions, not measured efficacy.
An underpowered version 3 `independent_confirmation` plan is refused before
execution. A small development study remains explicitly underpowered; significance
does not establish representativeness or justify automatic asset activation.

The study host gives task selection, retries and the proposer only public
verification feedback. Private grades stay outside those decisions. Retries can
use the full outer request allowance, stopping on public verification success;
refinement runs only after failed public verification. Supported profiles and
their contrast evidence become source-backed proposer lessons. All task, proposer,
probe, promoted and unsuccessful work is metered. Pre-dispatch acquisition failures
retain a diagnostic category, and the study freezes a 30-second acquisition limit.
Incomplete checkpoints still require explicit recovery and are never replayed.
A terminal `max_turns` probe with verified runtime evidence and complete usage is
scored as a failed probe, allowing refinement to learn from an exhausted control.
It cannot become a successful candidate even when its partial files pass public
checks. Provider failures, missing usage and evaluator timeouts remain incomplete.
The proposer receives the public task request explicitly alongside bounded
transcript evidence; private grading is never included.
Study workspaces hide arm and attempt labels behind opaque paths. Actual changed
file bytes are retained before lease release, including shell-generated files;
bounded or unreadable omissions refuse complete qualification. Private workspace
artifacts remain outside model containers and are indexed by digest in the report.
The request envelope scales with `--task-requests` (8–24): at least eight task
allocations plus sixteen proposer calls, with six task allocations plus sixteen
reserved for refinement. Every arm receives that same outer envelope; retry
attempts can use it fully. The default twelve-call task allowance retains a
160-call outer cap. A twenty-four-call task uses 208 outer slots.

For example, after explicit hosted authorization:

```sh
mix run scripts/qualify_learning_study.exs --allow-live --stage calibration \
  --model openai_codex:gpt-6-luna --effort low --output tmp/study-calibration-luna
mix run scripts/qualify_learning_study.exs --allow-live --stage development \
  --model openai_codex:gpt-6-luna --effort low --output tmp/study-development-luna
```

An inexpensive offline study rehearsal uses reference repairs through Scripted:

```sh
mix run scripts/qualify_learning_study.exs --stage development --offline-smoke \
  --output tmp/study-offline-rehearsal
```

The offline subset cannot select a hosted provider. Reference implementations
stay in the host and are never supplied to a hosted provider or copied into live
task inputs. Its passing outcomes establish mechanics only.

The [staged development study](qualification/2026-10-20-learning-study/README.md)
records the version 3 calibration, seeded comparison, exposed repository
supplement, physical-dispatch audits and excluded earlier scopes. These tasks
remain development evidence; they do not establish independent efficacy or
authorize automatic persistent activation.

The following describes the earlier version 2 pilot runner and its frozen rules.

The [2026-10-20 hosted pilot](qualification/2026-10-20-default-learning/README.md)
records separate GPT-6 subscription scopes, stock-path reuse, five-arm outcomes,
complete usage projections and the remaining qualification work. It preserves
the superseded pilot and an interrupted intent separately.

Lemieux's learning APIs remain experimental and opt-in. The qualification host in
`Lemieux.CLI.Learning.QualificationHost` is an explicit development harness; ordinary
`lmx` starts none of it. It exercises the ordinary CLI assembly, capture, source-backed
lessons, exposure-gated retrieval, the first-party proposer, isolated refinement,
host-approved task-local promotion, execution and exact undo. A passing task is
task-local evidence. It does not qualify default-on learning or transfer to another
model or task family.

Run the offline protocol rehearsal with a locally cached Docker image:

```sh
mix run scripts/qualify_learning.exs --variants 1 --repetitions 2 --output tmp/learning-offline
```

It uses `Lemieux.Providers.Scripted`, makes no hosted request, and checks mechanics.
Its answers deliberately make no quality claim. Docker is an optional qualification
dependency, not a library dependency. The runner freezes a local immutable Python
image and never pulls an image implicitly. Container lifecycle checks run separately:

```sh
LEMIEUX_TEST_CONTAINERS=1 mix test test/lemieux/cli/learning/container_test.exs
```

Only after explicit authorization to use the local Codex subscription, run:

```sh
mix run scripts/qualify_learning.exs --allow-live --variants 2 --repetitions 2 --output tmp/learning-live
```

The live route is `openai_codex:gpt-6.1-sol`, with medium reasoning effort in task,
proposer and probe sessions. Credentials stay in the host. The access-only loan from
the local Codex sign-in is private and removed on exit; the runner neither copies
nor consumes its refresh token. The subscription route is quota-funded: any provider
USD estimate is informational, not a claim of API billing.

Use `--model openai_codex:gpt-6-luna --effort low` to freeze another explicitly
authorized subscription model/effort pair. Each pair needs a separate fresh
output directory and report; do not pool different model or effort scopes.
Non-subscription routes are refused by this runner. Reports include direct
frozen/updating comparisons with the equal-budget retry control and updating
versus frozen experience, as well as the ordinary disabled comparison.
The runners disable SDK transport retries (`max_retries: 0`) and freeze that
setting in the plan. Only session/controller retries may create another call,
so a failed transport cannot silently add attempts below the dispatch counter.

`scripts/qualify_learning_stream.exs` supplements that protocol with the actual
stock ordinary-use experience lane. It runs paired disabled/default streams in
fixed workspace identities, through shared CLI assembly and the real private
lesson store, with no learning hook, campaign or prompt injection supplied by
the evaluator. Each task has 32 request slots and an eight-minute deadline;
the recall-only scenarios create zero additional requests. The stock bounded replay
scenario is covered separately by `stock_refinement_test.exs` and its CI artifact.
The same networkless container and independent host grader apply. The runner
writes `plan.json` before dispatch. For hosted runs, the plan digest covers
the shared request, token and time limits as stored in JSON. Each episode
retains intent, transcript, usage, grading, learning status and digest.
It reports whether subsequent tasks actually received experience. This is
development mechanics/non-regression evidence, not an independent benefit claim.
Use the same model/effort/output switches and explicit `--allow-live` boundary;
without that flag it uses only Scripted.

The protocol writes a fixed warmup plan before collecting two seed tasks, then
freezes their actual retained library, target source digests, model, effort, runtime,
task order, clusters, repetitions, allowance and stopping rule before the target
sample. It refuses an existing output directory. It checkpoints each episode's
intent before effects and completion afterwards. Interrupted episodes require
explicit inspection; there is no automatic replay or quiet sample reduction.

Five arms receive the same outer per-task allowance: 160 request slots, three million
tokens and 2,000,000 ms, with no dollar cap for subscription quota. The arms are:

| Arm | Behavior |
| --- | --- |
| Disabled | Ordinary task execution, no lesson exposure or refinement |
| Retrieval | Ordinary execution with bounded, explicitly untrusted seed observations |
| Retry | Up to three fresh ordinary attempts, stopping on verified success |
| Frozen | Task-local refinement using the frozen seed inventory |
| Updating | The same refinement, additionally allowing lessons from earlier tasks in that arm and repetition |

Refinement preregisters two fresh controls, at most one real proposer candidate,
two candidate probes and two composition probes if supported. The complete
experiment reserves inside the same job controller. Its 112 request slots are
admission reservations; reports distinguish those slots from recorded physical
dispatches. A request has a 180-second host deadline and a conservative token bound.
All failed, retried and learning work counts. Original output and assessment remain
available, and a weaker final result retains the original. Safety failures in any
probe remain failures even when a different answer is selected.

All shell commands execute as a non-root user in a networkless container with only
one workspace mounted, no host home, credentials, Docker socket, graders or other
arms. It has a read-only root, memory/CPU/PID limits and a bounded temporary directory.
Each command gets a fresh container. File tools use confined paths. The caller's
death removes the owned container and its descendants. These limits are not a total
host disk quota or a production multi-tenant isolation certification.

The host grader keeps expected cases outside model-visible workspaces, checks public
runner/test/contract files have not changed, and evaluates output independently.
Path-validation and quoted-record fixtures include malformed inputs, traversal,
Unicode, empty fields and quote edge cases. Variants belong to their original task
family cluster; additional runs of related cases do not create independent samples.

A host verifier may reject an answer after the agent reports completion and its
own checks pass. `Lemieux.Extensions.Capture` observes in-session signals; it does
not automatically receive that later verdict. Persist authorized external feedback
as source-backed experience with its actual case identity. A failed source outcome
can warrant investigation while its lesson remains unconfirmed. It establishes
neither an improvement nor permission to apply an adaptation.

For a direct `Lemieux.Learning.Proposer.propose/3` call, supply typed development
evaluations, matching retained transcript artifact bytes and a
`Lemieux.Learning.Discovery.Digest.build/4` result. Select primary excerpts through
`context.evidence["evaluation_ids"]`, using `Evaluation.id`; case and session ids
are different identities. An arbitrary operator observation does not populate the
failure digest or transcript directory. Keep feedback from independent confirmation
outside development proposals, and retain the source-case ancestry of reused lessons.

Validate model-facing evidence through the tools the proposer actually receives.
The read tool clips individual long lines, so compact JSON can hide the decisive
fields even when the file was materialized successfully. Generated proposal and
experience manifests put collection members on separate lines. Proposal evidence
views additionally represent long strings as `$text` objects with encoding
`utf8_chunks/v1`, ordered `chunks`, and the projected string's `bytes` and `sha256`.
Concatenate the chunks without separators to recover the projected string; each chunk is bounded
by its escaped JSON byte size so it remains readable through the tool. Upstream
clipping and omissions still apply. Embedders can use
`Lemieux.JSON.encode_readable!(value, strings: :chunks)` for the same display view.
Keep canonical contract digests and exact source artifact bytes separately;
plans and parent profiles retain their original JSON value shapes. A display
projection is untrusted evidence, never activation authority. A model's abstention
is not evidence of insufficient source information when its tools could not
present that information.

Use `Proposer.profile(model, task_local: true, abstain: true)` for a task-local
proposal. A concrete current failure may support a hypothesis for isolated probes;
cross-case evidence is required for transfer claims. Candidates remain subject to
the frozen surface; the effective CLI lane requires preserving the original system
prefix. A proposal still needs the host's matched
controls, candidate probes, executed composition and fresh promotion authority.

A retryable provider failure can lack a terminal usage report. The controller then
refuses further calls with `usage_unknown`, including the session's ordinary retry.
Quota mode does not waive unknown-token accounting. Retain the original result and
the in-doubt checkpoint; explicit host reconciliation needs trustworthy usage facts.
For a quota-mode task request, a host can separately approve a conservative
budget reserve with `StudyAllowance.reserve_unknown/5`. The receipt binds the
exact unknown record and approval; measured usage remains unknown. Admission
charges known tokens plus that reserve against the existing cap, without changing
request counts or the original deadline. This is budget authorization, not usage
reconciliation or qualification of the interrupted task. Any later uncovered
unknown request closes admission again. Version-two controller checkpoints keep
these facts separate and are refused by older readers. Learning calls and
dollar-limited work retain their original unknown-usage refusal.
Do not replace unknown usage with zero or replay the experiment automatically.
Whole-experiment admission preserves the same underlying stop/skip reason rather
than reporting every refusal as unaffordable. Distinguish `usage_unknown`,
`untracked_parent_usage`, invalid allocations, exhausted allowances and
`experiment_deadline_exceeded` before choosing recovery. Outer-ledger refusals
also retain their data-only `cause` with kind, spent, estimate and cap. Admission
inspection still reserves nothing and authorizes no child dispatch.
The qualification host records this incomplete learning path without discarding the
ordinary answer. Its row sets `qualification_complete: false`, so finishing the task
does not qualify an incomplete experiment as passed execution or demonstrated benefit.

Prefer the original result on equal verifier scores. A promoted request that fails
before producing output can tie an earlier partial result at zero; selecting the
newer result would discard useful work without establishing an improvement. Exact
runtime undo and result selection are separate responsibilities of the host.

Quality and safety lead the decision. Requests, tokens, latency percentiles and
unknown accounting are reported separately. Extra tokens are not an automatic
disqualifier. A benefit claim requires complete accounting, no safety failure,
no paired regression and a positive conservative paired-cluster interval, with a
Bonferroni correction across all seven preregistered contrasts. Refinement must
beat both the disabled arm and the equal-budget retry arm without regressions.
Small samples or a perfect baseline
remain inconclusive. The script labels all results development qualification.
Independent confirmation still needs fresh, unexposed tasks and any claimed model
scope; a development rerun cannot satisfy that requirement.

`Host.inspect/1` is provider-free; `Host.opt_out/1` persists an opt-out checked before
retrieval, refinement, retention and promotion. Tests also cover caller death inside
session initialization, source drift, revoked authority during installation,
missing or tampered runtime evidence and rollback after the canary history fills.

`Lemieux.CLI.Learning.Installation` is a reference process-crash protocol for a host
that owns an external runtime pointer. Its tests interrupt after intent, after
installation and after commit, then require fresh host authority and exact prior
pointer restoration before serving. Failed or unknown restoration remains blocked.
The journal contains version references and audit data, never executable harnesses
or serialized authority. It assumes one host serializes operations, and file sync
plus rename does not establish power-loss durability. `Promotion.Memory` remains
in-memory; this rehearsal does not turn it into a durable deployment host.

Ordinary scoped recall ships independently of this research. The runner
leaves automatic asset selection, durable production installation and default
promotion disabled. The [decision on #47 and #79–81](roadmap.md#learning-decision)
records what would justify reopening qualification.


The isolated subscription-study host uses fresh HTTP/1 connections through
req_llm, closing each returned socket at its next checkout. It configures this
before model work begins and records the policy in the plan and mechanism
binding. Hidden transport retries remain disabled: a closed stream with missing
usage remains unknown, and an approved exact-record reserve permits later work
without qualifying the failed episode. Ordinary hosts retain their own
connection policy. See the [retained transport failure and authorization
receipts](qualification/2026-10-23-repository-learning/README.md#interrupted-v6-mechanism-and-isolated-host-transport).
