# December 15, 2026 · Feedback review for #47

**The review is complete. The source missed the V2 target.** An automated
curator approved 3 of the first 20 feedback items (15%). The minimum was
10. All three approved cases detected a reintroduced defect. Median review
time per approval was 304.126893 seconds, within the 1,800 second limit.

| Registered check | Result |
| --- | --- |
| Review the next 20 items in order | 20 decisions, 0 pending |
| Approve at least 10 distinct cases | 2 mechanical and 1 environmental |
| Keep median time per approval within 30 minutes | 5 minutes 4 seconds |
| Detect a deliberate regression in each approval | 3 of 3 |

## Decision

Keep bounded capture, scoped recall and explicit undo. Retire mining every
session as the proposed way to supply cases for this workflow. Start with
a specific observed failure, preserve the original inputs and check that a
repair changes the outcome. Register a new source and cutoff before measuring
its yield. These twenty decisions are final.

The [earlier comparison](../2026-12-15-local-learning/README.md) found that
all controls already solved the exposed tasks. These three cases help test
the implementation. They do not establish that an agent learns from an
earlier task. Keep [#79](https://github.com/houllette/lemieux/issues/79)
on hold until a recurring failure allows a learned change to affect a
later decision. Automatic selection and a qualified export still depend
on that evidence.

## What counted

The [registration and review rules](../../reflection.md#review-consecutive-feedback)
were fixed before collection. The private registration's SHA-256 was
`b97a6836edc9ed51c83b27ba8696566c632abef1bfb57680cf416d35d9e7c46e`.
The [first four decisions](../2026-12-15-local-learning/cohort.json)
remain the opening part of this review. The two separately selected
development examples in that report contributed zero items.

Lemieux ran eight real maintenance tasks in focused copies of this
repository. Each session had one feedback mining attempt. All inference
used local `mtplx:mlx-community/Qwen4-35B-A3B-oQ4e-mtp`. There were 108
coding requests and eight mining requests. The first two mining attempts
timed out, including one initially reported as a successful empty result.
One other response cited entries outside the evidence. All three attempts
remain in the [session counts](flow.json).

| Session | Task | Coding requests | External check after work | Items emitted | Items reviewed |
| ---: | --- | ---: | --- | ---: | ---: |
| 1 | Capture | 16 | Failed | 0 | 0 |
| 2 | Relevance | 16 | Failed | 0 | 0 |
| 3 | Reflection | 16 | Passed | 4 | 4 |
| 4 | Qualification | 16 | Passed | 0 | 0 |
| 5 | Feedback history | 11 | Passed | 6 | 6 |
| 6 | Feedback directory | 9 | Passed | 2 | 2 |
| 7 | Review controls | 16 | Passed | 6 | 6 |
| 8 | Registration | 8 | Passed | 4 | 2 |

The final session emitted items 19 through 22 together. Only the first
two entered the review. The external checks ran separately from the agent.
Sessions 1, 2, 4 and 7 reached their turn limits. A passing check on a
partial result does not turn a capped session into a normal completion.

A separate automated reviewer opened one item at a time, checked its cited
entries and recorded wall time through the decision, including reproduction
and promotion. The twenty intervals totalled 995 seconds. That excludes
collection, time between reviews and subsequent testing. There was no
human rating. All cases are exposed development material from one project
and one model. Tooling changed as the work progressed. This sample cannot
estimate the approval rate for human feedback or other repositories.

## Which cases held up

| Case | Observed failure | What the public check requires |
| --- | --- | --- |
| Feedback file identity | An intermediate repair compared IDs only within a history. A record in the wrong file still passed that comparison. | The record must belong to its file. Replaying the intermediate edits fails the identity assertion. The case makes no claim about whether a planning tool would have prevented the mistake. |
| Container working directory | A shell command failed after using the host path from the session prompt. | The shell can enter the advertised directory and report it as its working directory. |
| Verification and undo | Four successful absolute edits produced four empty path lists. | Replaying the four recorded edits yields the original final bytes, records the relative path for every edit and restores the original bytes on undo. |

Each case used the same instructions, verifier and pinned, networkless
container across separate copies. The original failed, the repair passed
and the reintroduced defect failed (exit codes 2, 0, 2). The curator
checked the actual failures because exit 2 alone could mean a broken
environment. The working-directory case used a manually isolated
seven-file draft because the runtime source exceeded the bounded selector's
file-size limit. It kept the same container restrictions and checks.
The other cases used bounded selection.

The [cohort report](cohort.json) retains all 17 rejections. Six claims
were incorrect, four requested changes outside the task, four expressed
preferences, one repeated another item, one lacked supporting evidence
and one could not be verified. For example, a pipeline ending in
`tail` could succeed after the tests failed. The verifier already reran
the exact command. A regression test protects that distinction.

## Verification

Fresh copies reproduced all three outcomes for each reviewed repair and
again for the branch implementations. An unchanged regression was refused.
A whitespace-only change produced 2, 0, 0 in every case and earned zero
approvals. All decision prefixes shorter than 20 stayed open. Seven
ordering and cutoff violations and 39 contradictory receipts with recomputed
checksums were rejected.

A separate eight-request Qwen4 run read the anonymous totals, wrote the
correct counts through an absolute path after a relative read and passed
the built-in check. Verification recorded the changed path. Undo and redo
restored the exact bytes. This run contributed no cohort items or requests
to the 116 above.

Run the following from the checkout root with dependencies compiled.

```sh
mix run --no-start docs/qualification/2026-12-15-feedback-cohort/verify.exs
(cd docs/qualification/2026-12-15-feedback-cohort && shasum -a 256 -c SHA256SUMS)
```

The offline verifier checks the aggregate digests, original session prefix,
counts, decision, and [validation results](validation.json). It makes no
model calls. Separate local checks verified the registration, transcripts,
request snapshots, source citations, revision histories, review times,
case receipts and fixture contents. The aggregates cannot authenticate the
private sources, reviewer or timestamps or reconstruct individual reviews.
