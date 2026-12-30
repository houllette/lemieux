# Examples

Runnable programs that show Lemieux from the smallest embedded session up to
whole-task agents. Every example below has an offline check (tests, a scripted
benchmark or a compile) that needs **no API key and makes no model calls**; the
"Live use needs" column says what a real run needs on top of that. Examples
need Elixir 1.19 or newer; `mise install` in the repository sets up the pinned
toolchain.

New here? Run the first one from the repository root, then read
[Your first extension](../docs/first-extension.md) with [Word Count](https://github.com/houllette/lemieux_word_count) open.

```sh
mise exec -- mix run examples/first_session.exs
# Hello from Lemieux   (the first run compiles dependencies first; upstream
#                       packages print some warnings, which are harmless)
```

Where an example runs `lmx` and you have no installed binary, use
`mise exec -- mix lmx` from the repository root instead: it runs the same
commands from this checkout.

To author a reusable agent or compare model answers on known inputs, try
[the four-case reviewer and digest experiment](agents/README.md).

## Start here

| Example | What it shows | Offline check | Live use needs |
| --- | --- | --- | --- |
| [`first_session.exs`](first_session.exs) | A complete embedded session with a scripted model | `mix run examples/first_session.exs` | Nothing; see [First embedded agent](../docs/first-embedded-agent.md) for a real provider |
| [`teams.exs`](teams.exs) | A lead, a claimed task and a direct question that wakes a retained specialist | `mix run examples/teams.exs` | Nothing |
| [`knowledge.exs`](knowledge.exs) | Cited search and a revision-checked fetch from a small in-memory handbook | `mix run examples/knowledge.exs` | Nothing |
| [`source_memory.exs`](source_memory.exs) | A registered export gets a prior decision in a fresh session, with a check against the provider request | `mix run examples/source_memory.exs` | Nothing |
| [`episodic_memory.exs`](episodic_memory.exs) | [Capture, correct and withdraw](../docs/memory-adoption.md) a job setting across sessions and restarts on Unix | `mix run examples/episodic_memory.exs` | Nothing |
| [Saved-diff reviewer](agents/pr-review/README.md) | One reviewer profile and result schema used from Elixir and `lmx run` | `mix test test/lemieux/pr_review_example_test.exs` | Credentials for the model in the profile |
| [Review chat](agents/review-chat/README.md) | Two participants share a thread across restart, with a separate application inbox and a native build tool | `mix test test/lemieux/review_chat_example_test.exs` | Host authentication, delivery and model credentials |
| [Five-minute activity digest](agents/activity-digest/README.md) | A host selects a time window, runs a reusable agent, and delivers the saved result to a fixed destination | `mix test test/lemieux/activity_digest_example_test.exs` | Credentials for the model in the profile |
| [`lemieux_word_count`](https://github.com/houllette/lemieux_word_count) | One deterministic tool packaged as an extension, built into a bundle `lmx` loads | `mix test`, then follow its archive walkthrough | A provider key to chat with it |
| [`extensions/planning`](extensions/planning/README.md) | The smallest **script** extension: one `.exs` and an `extension.json`, no Mix project, adding a deterministic `plan_order` tool | The root suite; `lmx explain --extension-dir examples/extensions/planning` | A provider key to chat with it |
| [`extensions/relay`](extensions/relay/README.md) | A one-file **model route**: an OpenAI-compatible server you run, registered under the provider name `relay` so `--model relay:ID` and `--router relay` reach it and nothing else does | The root suite; `RELAY_API_KEY=none lmx explain --extension-dir examples/extensions/relay --model relay:@default` | A server speaking `/v1/chat/completions` and `RELAY_API_KEY` |

## Agents built on the library

Most examples use `lemieux` from Hex (`~> 1.0`) by default.
`portable_procedure`, `learned_skill_witness` and `computer_use` use a local checkout. To run any example against this
checkout, run `export LEMIEUX_EXTENSION_BASE="$PWD"` from the repository root.
For examples that call a model, set `LMX_MODEL` to `provider:model`
(`RESEARCH_MODEL` for the research benches).

Use `scripts/check_example.sh NAME` for an offline check. It points the
example at this checkout and restores the original lockfile afterwards.

| Example | What it shows | Offline check | Live use needs |
| --- | --- | --- | --- |
| [`extensions/review`](extensions/review/README.md) | A review agent that validates the paths and lines it reports | `mix test`; `mix lemieux.extension.eval bench/compare.exs` (scripted) | A host's provider, model and key |
| [`extensions/verifier`](extensions/verifier/README.md) | Run the project's own tests after a change, retry once on failure | `mix test` | `LMX_MODEL` and its provider's key |
| [`extensions/research`](extensions/research/README.md) | Search, fetch and quote-checked citations | `mix test`; `mix lemieux.extension.eval bench/compare.exs` (local fixture pages) | A model and its key, and `BRAVE_SEARCH_API_KEY`; the live benches default to an Ixway route, `RESEARCH_MODEL` picks another |
| [`extensions/security`](extensions/security/README.md) | Wrapping an external tool (Nmap) in bounded tools, with a hook that keeps scans to configured targets | `mix test` | `LMX_MODEL` and its key; Nmap only if you actually scan |
| [`extensions/capture`](extensions/capture/README.md) | A `session_end` hook that turns failed sessions into draft eval cases | `mix test` | Nothing of its own: it drafts from the sessions you already run |
| [`extensions/portable_procedure`](extensions/portable_procedure/README.md) | Source-preserving typed asset export, real on-demand skill use and exact harness rollback | `mix run examples/portable_asset.exs --output NEW_DIRECTORY`; `scripts/check_example.sh portable_procedure` | Offline only; hosted qualification is separate |
| [`extensions/learned_skill_witness`](extensions/learned_skill_witness/README.md) | Actual archived learned text, explicit receiving-scope derivation, native export and fresh-consumer byte witness | `mix run examples/learned_skill_export.exs --source ARCHIVE --output NEW_DIRECTORY`; `scripts/check_example.sh learned_skill_witness` | Offline packaging evidence; effectiveness and release qualification remain separate |
| [`extensions/builder`](extensions/builder/README.md) | The guided extension builder exercised as an ordinary extension | `mix compile` | `LMX_MODEL` and its key, with dollar caps or quota request bounds |

## Independent extensions

[Relations memory](https://github.com/houllette/lemieux_relations_memory)
provides keyed storage, migration and relationship lookup for an
embedded host. The [offline comparison](agents/standing/MEASUREMENTS.md#relationship-questions)
checks the native index against aliases and reverse links.
[Arcana](https://github.com/houllette/lemieux_arcana) serves authorized
documents over MCP or in process. Its [small client](https://github.com/houllette/lemieux_arcana/tree/main/client)
adds automatic lookup to a package-aware lmx after an explicit grant.

## Experimental integrations

| Example | What it shows | Offline check | Live use needs |
| --- | --- | --- | --- |
| [Built-in browser checks](../docs/browser.md) | Verify a running app without inference | `mix lmx browser doctor` | Blood or Chromium |
| [`extensions/computer_use`](extensions/computer_use/README.md) | Experimental headless **browser** use (not desktop control) | `mix check` | Chrome and ChromeDriver, a System One provider (a local model such as Ollama's, or `JEV_API_KEY` for TypeSafe, billed), and a text model key |

System One compaction (formerly Jev compaction), which used to live here, is
part of the `lmx` release:
[`lemieux_systemone_compaction`](https://github.com/houllette/lemieux_systemone_compaction).

## Research drivers (maintainers)

`experiments/` and `discovery/` are the scripts behind the measurements in
[Evaluation gates](../docs/evaluations.md) and
[Harness learning](../docs/harness-learning.md). They make **live, billed or
quota-consuming** model calls and are not needed to use or extend Lemieux.
Read a script's header before running it: it names the models it calls and
the bounds it keeps. An experiment that calls a model runs only on one you
name (`LMX_MODELS`, `LMX_SOAK_MODEL`, `LMX_INVESTIGATORS_MODEL`,
`LMX_DELEGATE_BUDGET_MODEL`); none picks a provider for you. The discovery
configurations run through `mix lemieux.discovery` and
`mix lemieux.discovery.cycle`, which make no provider call without
`--allow-live`. `experiments/transcript_labels.exs` reads your own
`~/.lmx/sessions` and sends anonymized digests of them to two model providers;
it refuses to send anything without `--allow-live`, and
`LMX_LABELS_DIGEST_ONLY=1` writes the digests locally for you to inspect.

The synthetic tasks these drivers and the evaluation gate run on are in
[`eval/`](../eval/README.md).

Check an example's Mix project against this checkout the way CI does, from
the repository root: `scripts/check_example.sh NAME`, for `hello`, `review`,
`verifier`, `research`, `security`, `capture`, `builder`, `portable_procedure`,
`learned_skill_witness`, `computer_use`, `relations_memory` or `systemone_compaction`.
`hello` checks Word Count. It and the last two checks fetch reviewed Git revisions.
`extensions/planning` and `extensions/relay` have no Mix project; the root
suite checks them (`test/lemieux/planning_example_test.exs`,
`test/lemieux/relay_example_test.exs`).

## License

Example code is part of Lemieux and licensed under Apache-2.0 (see the root
[LICENSE](../LICENSE)). You may copy it into your own extension; keep the
license notice if you redistribute substantial portions. `extensions/computer_use`
also adapts MIT-licensed code; its [NOTICE](extensions/computer_use/NOTICE)
carries that license.
