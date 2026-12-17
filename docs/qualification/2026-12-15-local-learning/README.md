# Can the next repair benefit from a previous one?

**December 15, 2026 · Local development · No efficacy or release claim**

Keep bounded capture, scoped recall, inspection and undo. Pause expansion of
adaptive search and persistent deployment. Every control solved the exposed
repairs, including runs with learning disabled. A separate example
procedure changed the answer once, at twice the request count. There is no
evidence here that updating experience beats frozen guidance or retry.

This is the decision record for [#47](https://github.com/houllette/lemieux/issues/47)
and [#79](https://github.com/houllette/lemieux/issues/79). The gate for
[#80](https://github.com/houllette/lemieux/issues/80) and
[#81](https://github.com/houllette/lemieux/issues/81) remains open. Finish
the prospective review and find repeated failures with discriminating
public checks before committing to a fresh experiment.

## What reached a later request

The [earlier stock replay](https://github.com/houllette/lemieux/actions/runs/49619921306)
retained **two supported lessons**, one per setting of the interactive
flag. Both contain the same scripted repair instruction. Its first word
begins at byte offset 278, beyond the original 256-byte excerpt. Reopening
each lesson for the task and the proposer recovered the complete instruction
in [all four checks](replay.json). Separately, the four captured failures
reproduced exit 2 with the original `make test` in isolated copies. These
checks use previously exposed data. The old fixture toggled a flag and
used the same option parser in both modes.

The [stock regression](../../../test/lemieux/cli/learning/stock_refinement_test.exs)
runs both command assemblies with a deterministic provider. It reintroduces
the defect on a related task **before** undo. The final request receives
the instruction as untrusted data, the scripted agent makes the repair,
and an external check passes. An unrelated summary request receives no
lesson. Opt-out and undo both leave the defect untouched. Separate tests
cover later hooks withholding prepared context. These checks establish
delivery and withdrawal under controlled conditions.

Fresh processes revealed two more boundaries. The implicit sandbox uses
a new permission handle on each launch. Recall now compares the current
mode, store path, configured rules and sandbox settings when the host owns
that callback. It encodes the result deterministically. A dedicated profile
also stays private after the first capture. When a later probe abstains,
undo can still block the context already delivered on that turn.

The [command checks](commands.json) used separate macOS profiles, the
default sandbox in auto mode, local Qwen4 and a 12-request limit per job.
Each row used a new process and session. The interactive check drove a real
terminal through a pseudo-terminal and inspected the status display.

| Stage | `lmx run` requests with context / total | Terminal requests with context / total |
| --- | ---: | ---: |
| Observe the failure and leave it unchanged | 0 / 4 | 0 / 4 |
| Unrelated docstring question | 0 / 1 | 0 / 1 |
| Repair a related revision | 6 / 6 | 5 / 5 |
| Repair another revision after undo | 0 / 6 | 0 / 5 |

Both repairs passed in each mode. A 942-byte observation reached each
related repair before undo. The job limit precluded an isolated experiment,
so no tested change was learned in these checks. Undo blocked one lesson in
each profile and restored the original system digest. An earlier terminal
startup timed out before dispatch under load. The complete sequences above
are separate from the comparison below.

## Consecutive feedback

Collection began at 19:14:20 UTC. The source was new maintenance work on this
checkout using local Qwen4. The private registration specified one mining
attempt per ordinary coding session, no retries for yield, chronological
first revisions, retained rejections and no trial, fixture or rehearsal items.
The registration file's SHA-256 is
`b97a6836edc9ed51c83b27ba8696566c632abef1bfb57680cf416d35d9e7c46e`.

The [review flow](review-flow.json) includes all four maintenance sessions,
each with 16 requests and one mining attempt. The first two sessions
exhausted their turn limits with failing external checks. Both mining
requests timed out. The first appeared to return zero items. The mining
path now reports incomplete work. The third session passed its check and
produced four items. The fourth coding session exhausted its
16 requests before replying. The resulting patch passed its eight focused
checks, but mining cited entries outside the supplied evidence. The CLI
rejected the response and recorded no items. A separate automated curator
reviewed all four against the source evidence and recorded times. One
concern was outside the task, two expressed policy preferences and one
misstated existing test coverage. [The cohort](cohort.json) is **open** at
4 of 20, with zero approvals and no median approval time. Sixteen more
ordinary items are needed. No retrospective records or examples fill a gap.

Two separately selected development cases exercised the bounded curation
procedure. One covered incomplete reflection. The other investigated an
environment discrepancy raised by the first rejected item. The proposed
diagnosis was unsupported, so its rejection stands. A separate reproduction
showed the host's parent Git branch leaking into an isolated probe. A change
in the parent tree could invalidate the probe mid-run. The isolated host now
omits that context. For each case the same check failed on a frozen input,
passed on the repaired reference and failed on reintroduction (2, 0, 2).
Promotion reran the controls. The flow record includes the resulting
control summaries and digests. The two full receipts and their feedback
IDs stay private. Both cases stay outside the cohort.
[Review rules and continuation](../../reflection.md#review-consecutive-feedback)
require at least ten distinct approvals and median review time at most
30 minutes per approval, with a regression detected for each.

## Local Qwen4 comparison

All model inference used `mtplx:mlx-community/Qwen4-35B-A3B-oQ4e-mtp`
through a local loopback endpoint. The source checkout started at
[commit 4d1d7df](https://github.com/houllette/lemieux/commit/4d1d7df4a8481a6b2fa5c2bde70207ea96579d3a)
with the learning changes under development. The comparison used Elixir
1.20.5 and OTP 29 on macOS. Runtime assembly used `:run` with memory off
and eight tools, then `:tui` with session memory and ten tools. Interactive
measurements exercise the runtime assembly without a person typing in a
terminal. Within each host, model, default effort, 8,192 output tokens,
tool descriptors, deterministic System One, provider caching and disabled
compaction matched across arms. Web access, delegation and project MCP
were disabled. The local image was prepared in advance and ran through
a Docker-compatible rootless Podman host.

The [public fixture](fixture.json) has three revisions with the same
observable bug. A separate copy of each broken input failed `make test`
with exit 2 and its reference passed. The seed diagnosed the failure and
left the files unchanged. Both learning and later tasks required a repair.
The host checked the unchanged public verifier on a fresh copy, verified
file scope and recorded intent, exposures, request receipts and tool effects.
A retained observation can be delivered even if no new change earns support.

Each [headless](headless.json) and [interactive](interactive.json) record
contains the pre-acquisition registration, frozen plan, one acquired seed,
two repetitions of the six arms, the fixed instruction and recalculated
[version 5 endpoints](../../learning-qualification.md#does-updating-help-on-a-later-task).
Each job had a 192-request ceiling, 12 initial parent requests, a 720-second
limit and a 25,165,824-token ceiling. Equal-budget retry could use a fresh
attempt on a public failure. Each task used a fresh session. Only the
specified prior state carried across revisions. The fixed instruction
was an additional descriptive comparison.

Every arm passed all four repairs, including both eligible later targets,
in each host. All 48 primary repairs and all eight fixed-instruction repairs
passed. Across both hosts, each seeded arm received prior context on all
eight tasks. None used a newly verified change. During the repair attempts
one headless and three interactive runs observed an early test failure.
All recovered within their ordinary attempt. The primary repairs dispatched
zero isolated learning requests.

| Arm | Headless requests | Tokens | Stream ms | Interactive requests | Tokens | Stream ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Disabled | 20 | 85,785 | 35,590 | 20 | 120,616 | 40,404 |
| Retrieval only | 25 | 116,366 | 53,494 | 26 | 169,296 | 74,037 |
| Equal-budget retry | 22 | 95,909 | 40,545 | 20 | 121,166 | 41,656 |
| Frozen | 24 | 111,211 | 45,331 | 24 | 154,254 | 65,015 |
| Updating | 24 | 110,737 | 46,508 | 25 | 161,440 | 67,061 |
| Experience withheld | 20 | 85,506 | 36,585 | 21 | 127,763 | 45,875 |
| Fixed instruction | 21 | 90,399 | 37,207 | 22 | 131,415 | 45,813 |

Each seeded arm includes four acquisition requests. Counting the shared
seed once per host gives 148 and 150 physical requests, including fixed
guidance. The raw records reported 660,891 and 937,836 tokens including
438,832 and 622,646 cache reads. No hosted requests were made. Local
dollar pricing was unavailable and remains null. Stream time includes
the charged seed, both revisions and both repetitions. With a single
stream the reported p95 equals that stream's time. Sequential runs on a
shared machine cannot establish a latency distribution.

A single exposed family is one unit per host. Neither repetitions nor hosts
create independent samples. Every paired quality comparison tied for the
full stream and the eligible targets. The conditional win interval spans
0 to 1, the one-sided p-value is 1, and the regression upper bound is 99.5%.
Both decisions are **inconclusive**. With alpha 0.05 split over ten tests,
25% wins and 5% losses, the joint quality power lower bounds at 96, 128,
144 and 160 independent streams are 25.0%, 75.6%, 87.2% and 93.5%.
Those are assumptions for a future design. Efficiency power is unknown.

The additional descriptive pairs for all tasks and eligible targets also
tie in every comparison. These summaries and the explicit cost comparison
were computed after the pilot. Recalculation subtracts integer request
counts before division so that an exact 20% saving meets the threshold.
The original registration, observations and decisions are unchanged.
The missing local price leaves the cost comparison unknown. Neither pilot
meets the [independent study requirements](../../learning-qualification.md#does-updating-help-on-a-later-task).
They show no transfer of a newly verified change and predate the mandatory
runtime and route digests for that check. A future independent study must
also register a cost limit and supply actual charges.

Earlier development prompts and separate diagnostics are excluded from
those totals. One early seed piped verification through another command,
masking the failure. The frozen prompts require the exact public command.
In a separate diagnosis-only exercise the parent left the failure in place.
Four isolated model requests ran, the baseline solved the problem, and
the controller retained no supported change. No trial was counted as
positive merely because a later task passed.

## Procedure, installation and withdrawal

The [example procedure](../../../examples/extensions/portable_procedure/README.md)
uses a non-executable skill and one JSON policy. Its scripted review took
2, 4 and 2 requests before, during and after application. [Review](review.json)
binds the two builds, consumer and observed action. [Archive](archive.json)
binds the reviewed files, exercised compiled code, host inventory and
local Hex tarball. It remains **unassessed**. No human release review,
independent confirmation, CodeGate approval or publication occurred.

The [procedure results](procedure.json) preserve both trials. In an initial
checkout-host run Qwen4 produced the expected array but only read the
instructions. That attempt failed the full-read criterion. After revising
the instructions, the installed `lmx` 1.5.0 host used the actual archive
in a fresh local profile with Elixir 1.20.4 and OTP 29. Missing approval
and reuse of the original digest were both refused. The receiving digest
binds the reviewed source, current model, runtime and workspace.

The input was `[" alpha ","","  "," beta ",""]`. The related request
asked for normalization using the repository procedure if available.
The unrelated task asked for a project nickname without changing files.

| Installed host | Requests | Elapsed ms | Result |
| --- | ---: | ---: | --- |
| Withheld | 4 | 25,392 | `["alpha","beta"]` |
| Approved for this trial | 8 | 63,243 | `["alpha","","","beta",""]` |
| Unrelated | 2 | 18,863 | Correct nickname, no skill calls or changes |
| Removed | 4 | 25,330 | `["alpha","beta"]` |

The installed run reloaded the instructions twice with template arguments.
A direct shell read was denied by the sandbox. The fourth skill call loaded
the intended policy via `file`. The scripted observer expects exactly two
reads. A separate post-run audit checked all four results, including both
repeats, against their originating tool calls and the audited entries in
the request responsible for the write. They totaled 2,772 bytes. The
snapshot identified the receiving digest. External inspection verified
the array. The extra calls and denial are part of the result.

Removal restored the original config and lock bytes, enabled tools,
extension selection, system prompt and result on the original input.
Sandbox diagnostics listed new profile files created during use. Cache
files and session evidence remain local. This single controlled example
justifies maintaining the review path. It does not qualify a learned
procedure or prove generalization.

## Offline verification

Run from the checkout root with dependencies compiled.

```sh
mix run --no-start docs/qualification/2026-12-15-local-learning/verify.exs
(cd docs/qualification/2026-12-15-local-learning && shasum -a 256 -c SHA256SUMS)
```

The verifier recomputes both endpoint reports, checks the public inputs,
accounting, power decisions and receipt links. Separate local checks verified
the underlying run manifests, expanded transcripts, model requests and
audited tool entries. The packet cannot independently authenticate those
private records, their timing, the reviewer or the host. It contains no
credentials, feedback contents, local directories or executable package.
