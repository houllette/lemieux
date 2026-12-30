# Roadmap

Lemieux is at 1.7.1. Its changes are listed in the
[changelog](../CHANGELOG.md). This page lists the work that is
still open, so that a contributor can see where help is useful and what
"done" means for each item.
It is not a promise of dates. Before you begin a large change, start a
conversation in
[Discussions → Ideas](https://github.com/houllette/lemieux/discussions/categories/ideas),
as [Proposing larger changes](../CONTRIBUTING.md#proposing-larger-changes)
describes.

What already works is described in the guides and module documentation; this
page lists outstanding work and the evidence needed to revisit retired proposals.

## Release scope and qualification

The 1.0 release established the supported loop, sessions, tools, CLI and extension
contracts. Each release retains those contracts, aligns the guides with actual defaults,
enforces the repository's required checks, and qualifies the exact candidate's
installation, terminal, provider and embedding paths. The maintainer's
[release qualification](https://github.com/houllette/lemieux/blob/main/RELEASING.md#qualification) records the source,
archive hashes, model/transport and observed results. A passing offline gate
does not fill an unrun live or human check.

The [1.7.0 memory qualification](qualification/2026-12-29-memory/README.md)
covers the published Hex dependency. New semantic matches remain available
for inspection until they meet the automatic delivery criteria.

The [signed Zed checks](acp.md#signed-v170-qualification) found file creation
and cross-process thread handoff failures. Repeat the editor checks on a
signed release with the fixes for [#198](https://github.com/houllette/lemieux/issues/198)
before submitting any platform to the [ACP Registry](https://github.com/houllette/lemieux/issues/199).

Two extension proposals remain open.

| Work | Remaining scope |
| --- | --- |
| [Repository context #44](https://github.com/houllette/lemieux/issues/44) | Connect a production language server through the [existing extension](repository-context.md). Compare it with search and read on the same tasks, models and budgets. Include cold indexing, changes, stale results and denied paths. |
| [Tool programs #46](https://github.com/houllette/lemieux/issues/46) | Deferred until a repeatable task shows how much latency or context the existing tool calls spend on coordination. Any proposed execution environment must preserve per-call permissions, budgets, cancellation and records of completed effects. |

[Browser verification](browser.md) now covers [#45](https://github.com/houllette/lemieux/issues/45).
Use separately authorized trials on your target applications and browsers
to measure task reliability.

Windows remains experimental. Platform signing, Linux arm64 binaries and the
research acceptance items below retain their own completion criteria.

## Next

- **Platform-signed binaries.** Sign the macOS archives with an Apple
  Developer ID and notarize them, and sign the Windows archive. Today the
  macOS archives have to be installed with the install scripts rather than
  unpacked in Finder, and the Windows build is experimental. Releases
  themselves are already signed: the installer and `lmx`'s updater check an
  Ed25519 signature on the release checksums and update manifest.
- **Omarchy's agent selector.** Offer `lmx` to Omarchy upstream as a
  default agent: the `omarchy-agent` arm in
  [Desktop launchers and Omarchy](desktop.md#starting-lmx-from-a-launcher-or-an-agent-selector)
  and an entry in `omarchy-default-agent`, plus usage reporting for its agents
  widget. Done when `omarchy default agent lmx` works on a stock Omarchy
  install; `lmx` itself never patches Omarchy's files.
- **Provider coverage.** Record which provider and model paths have been run
  end to end for each release (V5 below), and add recipes for more ReqLLM
  providers.
- **Delegation.** Measure read-only scouts and [Lemieux Teams](teams.md)
  separately against a single agent (V3). For Teams, compare accepted
  changes, missed dependencies, repair work and total usage with and
  without peer messages.
- **Research tools.** Evaluate web research quality on tasks it has not
  seen (V6).

## Learning decision

[Learning #47](https://github.com/houllette/lemieux/issues/47) ends with a
narrower scope. Keep [scoped recall, inspection, undo and opt-out](harness-learning.md#ordinary-use-experience-and-controls)
in ordinary sessions. When a failure recurs,
[record its entry and verify the repair](reflection.md#review-a-bounded-case).
Keep the three reviewed cases for development regression checks.

**V2 concluded below target.** The [prospective review](qualification/2026-12-15-feedback-cohort/README.md)
approved 3 of 20 consecutive items against a minimum of 10. All three
caught the reintroduced defect. Median review time per approval was
5 minutes 4 seconds. We retired mining every session as a source for this
corpus. Evaluating a different source would require a [new registration](reflection.md#review-consecutive-feedback)
before collection. Do not pool selected cases with the completed review.

**V9 stops before independent confirmation.** In the
[local study](qualification/2026-12-15-local-learning/README.md), Qwen4
solved all 48 repairs across six arms and all eight with a fixed instruction.
Updating used more requests than disabled and no newly verified change
transferred. There is no evidence here to recommend recurring campaigns,
automatic selection or a qualified export. The on-demand procedure and
package remain development examples.

Reconsider these proposals only if the evidence changes.

- [Qualification #79](https://github.com/houllette/lemieux/issues/79) needs
  a recurring failure that simpler controls still miss. First demonstrate
  that a newly verified change alters a later repair. Then [register an
  independent comparison](learning-qualification.md#does-updating-help-on-a-later-task)
  on fresh streams, including acquisition costs, before claiming a benefit.
- [Procedure #80](https://github.com/houllette/lemieux/issues/80) needs a
  supported recurrence and measured value from using the procedure over
  simpler guidance. Verify selection, use, abstention and withdrawal.
- [Distribution #81](https://github.com/houllette/lemieux/issues/81) needs an
  independently qualified improvement, review of the exact package and
  authority from the receiving host. Verify installation and rollback there.

Earlier studies remain available for comparison. The
[hosted pilot](qualification/2026-10-20-default-learning/README.md),
[staged study](qualification/2026-10-20-learning-study/README.md) and
[research sequence](qualification/2026-10-21-research-sequence/README.md)
document the original controls. The
[repository study](qualification/2026-10-23-repository-learning/README.md),
[selective follow-up](qualification/2026-11-06-rsi-selective/README.md)
and [public feedback review](qualification/2026-11-06-rsi-feedback/README.md)
explain why later work required stronger checks and evidence of actual use.

The [November 6 feedback provenance audit](https://github.com/houllette/lemieux/blob/83236206769dd0e70689b5ab89d239eb53f05032/docs/qualification/2026-11-06-rsi-provenance/README.md)
found missing citations in two mined records and permissive legacy answer
graders. The first 20 retained records were reviewed retrospectively, with no
new case approvals or curation timings. The Requests development calibration
admitted no mechanism trial. Those records were excluded from the December
prospective review.

## Acceptance and experiments still to run

Each item needs new evidence. A previous run or a passing offline test does
not qualify another model, account, runtime or deployment.

| ID | What remains | What counts as done |
| --- | --- | --- |
| V1 | Independently confirm a revised recipe for the guided extension builder (`lmx --build-ext`). The current recipe was chosen on development cases and was never confirmed. | Freeze baseline, candidate, runtime, graders, fresh cases and budget before running; report both arms, failures, authoring cost, complete usage and exposure. See [confirmation](agent-extensions.md#confirmation-and-qualified-export). |
| V3 | Show that delegation helps on tasks that challenge a parent with iterative shell access, across served models. | Meet the correctness, latency, token, write-safety and fact-retention thresholds in [the delegation gate](subagents.md#evaluation-gate). |
| V4 | Complete an MCP OAuth flow against hosted servers: consent, an authorized call, a warm restart and a token refresh, with an account entitled to the server. | Discovery and client registration alone do not establish consent or tool access. Keep sanitized observations under the [MCP authorization contract](mcp.md#oauth-ownership-and-security). |
| V5 | Qualify each advertised provider/model path for a release. | Follow [provider validation](providers.md); label results by runtime, account and model, and unrun paths as unrun. |
| V6 | Establish web research quality beyond selected development questions. | Use unseen tasks, independent source-support review, repetitions and account-side cost. Passage presence and fetched-URL citations do not prove entailment or source quality. See [web tools](web-tools.md). |
| V7 | Run the assembled hosted-learning staging proof: Lemieux, an orchestrating host and Ixway analytics together. | Retain the evidence package [cross-system acceptance](acceptance.md) requires: restart, isolation, accounting and exact rollback. Separate repository CI is insufficient. |
| V8 | Keep the test suite fast and race-free as coverage grows. | Measure the current revision, platform and toolchain; fix bottlenecks and reproducible races without weakening assertions or masking failures with retries. |

A provider listing a model in its catalog proves neither account entitlement
nor remaining subscription quota. Live work needs explicitly selected
provider, model and effort candidates and an explicit request or dollar
allowance.

## Hosted integration still to complete

A hosted deployment adds two systems to Lemieux
([Hosted harness learning](host-integration.md)):

- [Orchestrating host adoption](host-integration.md#orchestrating-host-adoption):
  authorized evidence, case authority, isolated discovery and confirmation,
  one registry, monitored activation and rollback. This work belongs to
  whichever host application adopts the contract.
- [Ixway analytics adoption](host-integration.md#ixway-analytics-adoption):
  versioned projections, advisory findings, provenance, exposure closure,
  evidence quality and disposition delivery. This is separate from
  [Ixway inference routing](ixway.md), which ships.

Verify observation first, independent fitness second, shadow discovery third,
and reviewed activation after rollback works. The
[runbook](acceptance.md) defines acceptance. `Lemieux.Feedback.Flow`,
`Lemieux.Experiment.State` and `Lemieux.Experiment.CodeGate` are the
host-facing contracts. Without a host, activation remains a reviewed overlay
file (`.lmx/harness.json` or `~/.lmx/harness.json`).

## Conditional follow-ups

These proposals wait on evidence and have no scheduled implementation:

- Broader prompt optimization, asset consolidation and additional discovery
  settings depend on the [learning evidence](#learning-decision).
- Expansion beyond single-node Teams, specialist scouts and broader
  verifier roles depends on V3. The host supplies grants and resources.
  Mounting the library starts no coordination daemon.
- Structured compaction sections remain opt-in until a paired workload
  demonstrates better obligation retention without unacceptable overhead.
- Remote receipt reconciliation, hermetic builds and automatic activation require
  a host with the relevant service, data or isolation. `/usage` now reports
  supported account windows; additional provider capabilities still need their
  own authorized reporting seam. Code release remains human-owned.

## Not planned

- A web framework or database dependency in the core library.
- Hand-written provider adapters: providers belong in ReqLLM.
- An application callback that starts Lemieux on its own: hosts mount
  `Lemieux.Supervisor` themselves.

## Maintaining this index

Give new work an owner and an observable completion test. On completion,
remove its entry and update the owning guide with supported behavior and limits.
Keep reports in ignored `tmp/` directories or a host-owned artifact store.
Recover old plans with `git log -- docs/PATH.md` and
`git show COMMIT:docs/PATH.md`; do not add a parallel history index.
