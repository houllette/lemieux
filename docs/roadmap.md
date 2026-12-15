# Roadmap

Lemieux is at 1.5.0. Its changes are listed in the
[changelog](../CHANGELOG.md). This page lists the work that is
still open, so that a contributor can see where help is useful and what
"done" means for each item.
It is not a promise of dates. Before you begin a large change, start a
conversation in
[Discussions → Ideas](https://github.com/houllette/lemieux/discussions/categories/ideas),
as [Proposing larger changes](../CONTRIBUTING.md#proposing-larger-changes)
describes.

What already works is described in the guides and module documentation; this
page holds only what remains.

## Release scope and qualification

The 1.0 release established the supported loop, sessions, tools, CLI and extension
contracts. Each release retains those contracts, aligns the guides with actual defaults,
enforces the repository's required checks, and qualifies the exact candidate's
installation, terminal, provider and embedding paths. The maintainer's
[release qualification](https://github.com/houllette/lemieux/blob/main/RELEASING.md#qualification) records the source,
archive hashes, model/transport and observed results. A passing offline gate
does not fill an unrun live or human check.

These broader feature issues remain open after the 1.1 implementation work:

| Work | Remaining scope |
| --- | --- |
| [Repository context #44](https://github.com/houllette/lemieux/issues/44) | The bounded read-only extension and syntax index ship; additional adapters, integrations and matched benefit evaluations remain. |
| [Browser verification #45](https://github.com/houllette/lemieux/issues/45) | A supported browser workflow beyond the experimental example. |
| [Tool programs #46](https://github.com/houllette/lemieux/issues/46) | A bounded execution capability and its policy/effect qualification. |
| [Learning #47](https://github.com/houllette/lemieux/issues/47) and [qualification #79](https://github.com/houllette/lemieux/issues/79) | The complete research objective remains open. #79 gates claims of improved outcomes or economics; the stable runtime does not depend on such a claim. |
| [Typed assets #80](https://github.com/houllette/lemieux/issues/80) and [qualified exports #81](https://github.com/houllette/lemieux/issues/81) | Further qualification and productization of experimental assets and packages. |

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
- **Delegation.** Measure whether read-only investigators make the parent
  agent faster or more accurate before widening what they may do (V3).
- **Research tools.** Evaluate web research quality on tasks it has not
  seen (V6).
- **Harness learning.** Confirm that a learned harness overlay generalizes to
  new tasks and models before recommending regular self-improvement
  cycles (V9). Ordinary CLI/TUI sessions now reuse scoped, unconfirmed
  experience with inspect/undo/opt-out controls. Supported verification failures
  can trigger a fixed isolated refinement inside an existing finite job allowance.
  Independent efficacy, qualified persistent promotion and automatic selection
  of new typed assets remain separate gates; scripted task-local replay is not
  their qualification evidence.
  The [1.1 qualification workflow](learning-qualification.md#planning-the-11-learning-work)
  adds provider-free registration review, complete execution binding, actual
  per-kind usage evidence and embedded export dependency checks. These checks
  prepare the remaining work in #79–#81; they do not supply hosted confirmation.
  The [selective follow-up](qualification/2026-11-06-rsi-selective/README.md)
  records complete synthetic and Pint calibration, public/private verification
  disagreement and no eligible mechanism trial. Stronger observable feedback
  and reviewed case curation (V2) precede the next mechanism campaign; fresh,
  adequately powered independent confirmation remains V9 work.
  The [hosted pilot](qualification/2026-10-20-default-learning/README.md) records
  stock-path reuse and the unresolved efficacy and recovery work for V2/V9.
  The [staged study](qualification/2026-10-20-learning-study/README.md) adds
  calibration, seeded stream comparisons, a pinned repository supplement and
  explicit power requirements. Independent efficacy remains unestablished.
  The [research sequence](qualification/2026-10-21-research-sequence/README.md)
  adds whole-record reflection, an experience-withheld improver control and
  separate quality/efficiency endpoints. Its hosted profile mechanism passed;
  reviewed skills were applied, while helper execution and setting changes
  were not demonstrated. These observations do not establish efficacy.
  The [repository qualification](qualification/2026-10-23-repository-learning/README.md)
  adds complete learned-skill export, a fresh native consumer and rollback,
  measured v5 text-skill use, and an interrupted Pint calibration. Its expanded
  accumulated allowance and interrupted attempts remain historical evidence.
  The later selective follow-up uses its own bounded allowance. Capability
  improvement and independent confirmation remain pending.

## Acceptance and experiments still to run

Each item needs new evidence. A previous run or a passing offline test does
not qualify another model, account, runtime or deployment.

The [public-feedback follow-up](qualification/2026-11-06-rsi-feedback/README.md)
adds matched failure/repair controls to case curation. Additive public checks
detect an arithmetic regression in a retained Pint artifact, with a passing
reviewed reference. Its capped hosted calibration completed both arms, which
both passed public verification; the frozen selector admitted no mechanism
target. This is one exposed development case, with no demonstrated learning
benefit. Independent confirmation (V9) and #47, #79, #80 and #81 remain open.

The [December 15 local study](qualification/2026-12-15-local-learning/README.md)
found that every control already solved the exposed tasks. The on-demand
procedure and local archive are development demonstrations. Wider activation
and a qualified export remain conditional on #79.

The [completed V2 review](qualification/2026-12-15-feedback-cohort/README.md)
approved 3 of 20 consecutive items, below the required 10. All three caught
their reintroduced defects. Median review time per approval was 5 minutes
4 seconds. Retire mining every session as the proposed source of cases for
this workflow. Keep bounded capture and recall. Review observed failures
with reproducible checks, and register a fresh cohort before evaluating a
different source. Resume #79 only when a recurring failure gives updated
guidance a chance to change a later decision.

| ID | What remains | What counts as done |
| --- | --- | --- |
| V1 | Independently confirm a revised recipe for the guided extension builder (`lmx --build-ext`). The current recipe was chosen on development cases and was never confirmed. | Freeze baseline, candidate, runtime, graders, fresh cases and budget before running; report both arms, failures, authoring cost, complete usage and exposure. See [confirmation](agent-extensions.md#confirmation-and-qualified-export). |
| V2 | The first prospective review missed its target. Qualify a redesigned source separately before relying on it for cases. | Register the source and review 20 consecutive items. Approve at least ten distinct mechanical or environmental cases. Require median curation time per approval of at most 30 minutes and a detected regression for every approval. |
| V3 | Show that delegation helps on tasks that challenge a parent with iterative shell access, across served models. | Meet the correctness, latency, token, write-safety and fact-retention thresholds in [the delegation gate](subagents.md#evaluation-gate). |
| V4 | Complete an MCP OAuth flow against hosted servers: consent, an authorized call, a warm restart and a token refresh, with an account entitled to the server. | Discovery and client registration alone do not establish consent or tool access. Keep sanitized observations under the [MCP authorization contract](mcp.md#oauth-ownership-and-security). |
| V5 | Qualify each advertised provider/model path for a release. | Follow [provider validation](providers.md); label results by runtime, account and model, and unrun paths as unrun. |
| V6 | Establish web research quality beyond selected development questions. | Use unseen tasks, independent source-support review, repetitions and account-side cost. Passage presence and fetched-URL citations do not prove entailment or source quality. See [web tools](web-tools.md). |
| V7 | Run the assembled hosted-learning staging proof: Lemieux, an orchestrating host and Ixway analytics together. | Retain the evidence package [cross-system acceptance](acceptance.md) requires: restart, isolation, accounting and exact rollback. Separate repository CI is insufficient. |
| V8 | Keep the test suite fast and race-free as coverage grows. | Measure the current revision, platform and toolchain; fix bottlenecks and reproducible races without weakening assertions or masking failures with retries. |
| V9 | Confirm a learned harness candidate on fresh external tasks before recommending scheduled self-improvement cycles. | Keep the campaign archives and the cycle ledger. Confirm on unseen cases on every served model; cases the search inspected are development evidence. |

The [November 6 feedback provenance audit](https://github.com/houllette/lemieux/blob/83236206769dd0e70689b5ab89d239eb53f05032/docs/qualification/2026-11-06-rsi-provenance/README.md)
found missing citations in two mined records and permissive legacy answer
graders. The first 20 retained records were reviewed retrospectively, with no
new case approvals or curation timings. The Requests development calibration
admitted no mechanism trial. Those records were excluded from the December
prospective review.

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

- Broader prompt optimization, asset consolidation and discovery edit surfaces
  wait on independent confirmation and reviewed feedback cases. Preserve
  regression coverage and provenance.
- Specialist scouts, clean-context verifiers and broader delegation topologies
  wait on V3. Local coordination and mutation reservations belong to an
  explicitly selected host; the library starts no coordination daemon.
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
