# Memory in the 1.7.0 Hex package

A clean embedding project resolved [lemieux 1.7.0](https://hex.pm/packages/lemieux/1.7.0)
from Hex. The [example](../../../examples/episodic_memory.exs) completed and
**109 tests passed** on macOS 27.3 arm64, Elixir 1.20.5 and Erlang/OTP 29.2.
The only direct dependency was `{:lemieux, "== 1.7.0"}`. The
[consumer lock](consumer.lock) includes `req_llm` 1.33.0. Its SHA-256 is
`94991c923ebf652a07b61609136000a835492296e5b65aeedf057ac808f6463e`.

## What the consumer saw

Session B received the approved span from A with its original citation.
An outstanding correction contributed zero bytes. After recovery only
the corrected value was available, including through explicit expansion.
Unrelated requests, a second project and the disabled control received
no evidence. Withdrawal survived a restart, kept both values out of the
next summary and stopped a required request before dispatch. The warning
`required memory unavailable (stale)` is the expected last check.

A separate application with a transactional backend also passed its
access-control, persistence and retrieval checks against the exact Hex
version in an isolated test environment. Replacing its Git pin changed
only the dependency declaration and lock entry. All 180 scripted outcomes
matched the original pin, including decisions to clarify or search again.
No backend or saved-document migration was needed for this host.
Deployment and live conversations were outside the check.

## Repeat the clean consumer run

Run this in Bash from a checkout containing this report and the
[v1.7.0 tag](https://github.com/houllette/lemieux/releases/tag/v1.7.0)
(`fde1cb667ee8895731c82aa26297138e18df466a`). Only the test inputs, helpers,
example and toolchain pins come from Git. The script checks the Hex package
checksum and loaded module path. It uses a scripted provider and leaves
the temporary project available for inspection.

```bash
set -euo pipefail
work=$(mktemp -d)
git archive v1.7.0 .tool-versions examples/episodic_memory.exs \
  test/support/continuity_fixtures.ex test/support/memory_backend.ex \
  test/fixtures/agent_memory/v1.json test/lemieux/extensions/continuity \
  test/lemieux/memory/adoption_test.exs test/lemieux/memory/backend_test.exs |
  tar -xf - -C "$work"
cp docs/qualification/2026-12-29-memory/consumer.lock "$work/mix.lock"
cd "$work"
cat > mix.exs <<'MIX'
defmodule Consumer.MixProject do
  use Mix.Project
  def project do
    [app: :consumer, version: "0.1.0", deps: [{:lemieux, "== 1.7.0"}]]
  end
end
MIX
cat > test/test_helper.exs <<'TEST'
ExUnit.start(assert_receive_timeout: 5_000)
Code.require_file("support/continuity_fixtures.ex", __DIR__)
Code.require_file("support/memory_backend.ex", __DIR__)
TEST
export MIX_ENV=test LMX_CONFIG=none
mise exec -- mix deps.get --check-locked
mise exec -- mix compile --warnings-as-errors
mise exec -- mix run -e '
  ~c"1.7.0" = Application.spec(:lemieux, :vsn)
  {:hex, :lemieux, "1.7.0", _, _, _, "hexpm", checksum} = Mix.Dep.Lock.read()[:lemieux]
  "b3b4410442f73fb6282a257ee7477ffa3233d9ceaef57a530de724db189adb9c" = checksum
  beam = :code.which(Lemieux.Extensions.Continuity) |> to_string() |> Path.expand()
  true = String.starts_with?(beam, Path.expand("_build/test/lib/lemieux/ebin/"))
  IO.puts(beam)
'
mise exec -- mix run examples/episodic_memory.exs
mise exec -- mix test test/lemieux --warnings-as-errors --seed 101 --max-cases 4
```

## Evidence for the tiered memory epic

The first run above covers the embedding interfaces. The table also
links to the separate CLI tests and measurements used to review
[the epic](https://github.com/houllette/lemieux/issues/307).

| Area | Evidence and limits |
| --- | --- |
| Capture and continuity | [Capture](../../../test/lemieux/extensions/continuity/capture_test.exs), [resume and forks](../../../test/lemieux/extensions/continuity/characterization_test.exs) and [delivery](../../../test/lemieux/extensions/continuity/episode_delivery_test.exs) cover committed spans, gaps, duplicate recovery and fresh sessions. |
| Required evidence | [Request preparation](../../../test/lemieux/extensions/continuity/recall_test.exs) checks priority, grants, missing evidence, pinned retries and budgets. A citation cannot grant permission to act. |
| Derived evidence | [Compaction](../../../test/lemieux/extensions/continuity/compaction_test.exs) and [project isolation](../../../test/lemieux/extensions/continuity/isolation_test.exs) cover stale summaries, expiry and withdrawal, including identical text in two projects. Revocation limits future use. Hosts retain responsibility for prior disclosures and backups. |
| Disclosure and cost | [Expansion](../../../test/lemieux/extensions/continuity/episode_tool_test.exs) and [relationship lookups](../../../test/lemieux/extensions/continuity/relationships_test.exs) enforce scope and limits. [Background evaluations](../../../examples/agents/standing/MEASUREMENTS.md#background-work-decisions) account for optional work separately. |
| Compatibility | [Adoption](../../../test/lemieux/memory/adoption_test.exs) and [backend](../../../test/lemieux/memory/backend_test.exs) exercise disabled intervals, rollback, scoped v1 documents and retirement markers. Follow the [adoption guide](../../memory-adoption.md) before changing storage. |
| Episodic quality | [Recorded comparison](../../../examples/agents/standing/MEASUREMENTS.md) separates automatic hits, explicit search, corrections, abstentions, bytes, latency and storage. |
| Released package | The example, lock and embedding tests above cover [M12](https://github.com/houllette/lemieux/issues/319). |
| Configured search | [Index](../../../test/lemieux/cli/project_memory/index_test.exs), [concurrent changes](../../../test/lemieux/cli/project_memory/probe_test.exs) and [CLI controls](../../../test/lemieux/cli/project_memory_search_test.exs) cover rebuilds, changed permissions, review and fallback. |
| Automatic quotations | [M18](../../../test/fixtures/memory_qualification/README.md) and the [follow-up trial](../../../test/fixtures/memory_recheck/README.md) separate ranking, actual delivery, unsupported insertions and timing. Keep new semantic-only proposals out of automatic delivery. |

The separate [offline replay](../../../examples/agents/standing/MEASUREMENTS.md#repeat-the-comparison)
verified 408 of 408 delivered citations with zero stale selections.
Local episodes supplied evidence for 8 of 12 prompts automatically, withheld evidence
on all 8 negative controls and found 7 of 11 targets in the first three
explicit results. Scripted ranking and extraction each introduced one
irrelevant quotation without improving automatic hits. Both remain deferred.

In the later decision-search trial, each encoder ranked 143 of 144 targets
in the first three. Nomic and MiniLM delivered 97 and 96 correct quotes
respectively, with zero wrong insertions. Both missed the required 111.
In the [shipping policy replay](../../agent-memory.md#qualifying-automatic-quotes)
on these same questions, words alone supplied 88 correct quotations and
reviewed aliases supplied 103. Configured `auto` supplied 54 with either
encoder. All four withheld evidence on all 328 controls. Use configured
search for inspection. Switch to search-only or disable the encoder to
return to word matching as described in the
[configuration guide](../../agent-memory.md#search-by-topic).

A [separate reader experiment](reader.md) tested whether a stronger model
could answer from those excerpts and detect conflicting proposals. It used
the published questions and did not change the qualification decision.
