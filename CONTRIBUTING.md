# Contributing to Lemieux

Thanks for taking a look. This repository holds `lmx`, a terminal coding
agent, and Lemieux, the Elixir runtime it is built on. Outside help is
welcome. Bug reports with a small reproduction, documentation fixes, tests,
and reports of how a provider or model handles the tool loop are all useful.

You do not need an API key to contribute. The ordinary test suite runs
offline against a scripted model and costs nothing.

- **Questions and ideas:** [GitHub Discussions](https://github.com/houllette/lemieux/discussions).
  [Getting help](https://github.com/houllette/lemieux/blob/main/.github/SUPPORT.md)
  says where everything else goes.
- **Security problems:** never in a public issue. See [SECURITY.md](SECURITY.md).
- **Conduct:** everyone who takes part follows the
  [Code of Conduct](https://github.com/houllette/lemieux/blob/main/CODE_OF_CONDUCT.md).

## Your first contribution in 15 minutes

The times below were measured on a 14-core Apple Silicon Mac; a smaller
machine takes longer. They leave out installing Erlang and Elixir, which can
take a while when Erlang compiles from source.

### 1. Get the code and the toolchain

You need [mise](https://mise.jdx.dev/) (or asdf), `git` and `python3`;
[Prerequisites](#prerequisites) lists everything. Fork the repository on
GitHub, then:

```sh
git clone https://github.com/YOUR-NAME/lemieux.git
cd lemieux
mise install                  # the Erlang and Elixir pinned in .tool-versions
mise exec -- mix deps.get     # a few seconds; say yes if Mix offers to install Hex
```

The commands below start with `mise exec --`. If mise already activates the
pinned tools in your shell, you can drop it. With asdf, add its two plugins
first (`asdf plugin add erlang` and `asdf plugin add elixir`), run
`asdf install`, and drop the prefix.

### 2. Run lmx from your checkout

```sh
mise exec -- mix lmx --version   # the first run compiles everything: about 40 s
mise exec -- mix lmx explain     # what lmx would run with, without calling a model
mise exec -- mix lmx             # the terminal UI
```

`mix lmx` takes exactly the installed binary's arguments, so every `lmx`
command in the guides works with `mise exec -- mix lmx` in its place. Add
`-C PATH` to work on another directory, and `LMX_CONFIG=none` in front to
keep your personal `~/.lmx/config.json` out of a run. Mix prints compile
progress on standard output, so run `mise exec -- mix compile` once before
you redirect `mix lmx run …` into a file.

To chat with a real model, export a provider key in your shell, or copy
`.env.example` to `.env` and uncomment the lines you fill in. `mix lmx` run
from the repository root reads the checkout's own `.env`; the installed `lmx`
never reads one. A local model served by Ollama needs no key.

### 3. Run the tests near your change

```sh
mise exec -- mix test test/lemieux/cli/commands_test.exs      # one file
mise exec -- mix test test/lemieux/cli/commands_test.exs:40   # the test at line 40
```

The first test run compiles the test environment, which takes about 40
seconds. Tests mirror `lib/`: code in `lib/lemieux/cli/` is tested from
`test/lemieux/cli/`, and [Find the right layer](#find-the-right-layer) says
where each area lives.

### 4. Make the change, test first

Add or update a test that fails without your change, then make it pass.
Review looks for:

- a test that can fail. `assert is_map(result)` on a function that always
  returns a map proves nothing;
- `@doc` and a typespec with named arguments on public functions, such as
  `@spec fetch(user_id :: integer()) :: {:ok, t()} | {:error, term()}`;
- no compiler warnings, in `lib/` or in tests;
- `async: true` unless the test touches global state, such as named
  processes or the application environment;
- a quiet, patient test: a passing run prints only dots, so a test captures
  what it writes to standard error and waits for what it started to end,
  and a test that waits for an event takes `assert_receive`'s default
  timeout rather than a shorter one;
- design reasoning next to the code it constrains, in the `@moduledoc`, the
  `@doc` or a comment, saying what would go wrong under the obvious
  alternative.

[AGENTS.md](https://github.com/houllette/lemieux/blob/main/AGENTS.md) has the
full list. It is written so that coding agents follow it, and it is the style
guide for people too.

### 5. Validate the change before opening the PR

Run a test file or a single test while editing. For example, with the pinned
toolchain installed:

```sh
mise exec -- mix format lib/lemieux/turn.ex test/lemieux/turn_test.exs
mise exec -- mix test.fast test/lemieux/turn_test.exs
```

After a failure use `mix test --failed`. In a worktree with a stale-test
manifest, use `mix test --stale` to expand the selection to changed modules.
The first stale run loads the whole suite. If a test reads a repository file
at runtime, use `@external_resource` so Mix selects the test when that file
changes. The workflow checks track `.github/workflows/ci.yml` this way.

Run the relevant native checks on macOS for terminal or process-control
changes. For ordinary source changes, report the focused local checks and
wait for the full required PR checks before merging.

For a full local check, use:

```sh
mise exec -- mix precommit    # includes the ordinary suite; it must exit 0
```

`mix precommit` runs CI's main checks locally: the dependency audits,
warnings-as-errors compilation, formatting, Credo, xref, the docs build, the
ordinary suite, a separate coverage run enforcing the 90% floor, Dialyzer,
and the checks of the `dist/lmx` release host. Coverage starts a fresh VM and
collects cases serially, avoiding contention from instrumentation; the ordinary
suite keeps its concurrency, timing and flake evidence. The first run
takes longer because it compiles the test dependencies and builds Dialyzer's
cache; subsequent runs still execute both suites. It needs network access
for the audits. `mix ci` runs the same gate without rewriting anything, as the
release workflow does. Two things to know:

- It **rewrites files**: it formats the code and regenerates the usage-rules
  block at the end of `AGENTS.md`. Commit what it changed.
- It **stops at the first failing step**, and its exit status is the result.

Run the full gate once after narrow checks pass. Changes to examples, the
package boundary or release scripts, and release preparation, use
`mix precommit.full`. It includes `precommit`.

If a step cannot run on your machine, open the pull request anyway and say
which steps you skipped; CI runs all of them. The audits come first, so
without network access the gate stops before it compiles anything. Run the
main checks yourself instead, in the test environment as CI does:

```sh
export MIX_ENV=test
mise exec -- mix compile --warnings-as-errors
mise exec -- mix format
mise exec -- mix credo --strict
mise exec -- mix test --warnings-as-errors
mise exec -- mix dialyzer
unset MIX_ENV
```

### 6. Open the pull request

- Commit with your GitHub noreply address; [Commit addresses](#commit-addresses)
  shows how. The *Commit identities* check fails otherwise.
- Title the pull request and its commits in the
  [Conventional Commits](https://www.conventionalcommits.org/) style, such as
  `fix: ...`, `feat: ...`, `docs: ...` or `test: ...`.
- Fill in the template: what changed, why, and how you tested it. One
  behaviour change per pull request is the easiest to review.
- For a user-visible change, update the guide that describes the behaviour,
  and add a line under `## Unreleased` at the top of
  [CHANGELOG.md](CHANGELOG.md), adding that heading if the file has none.

GitHub holds the CI runs of a first-time contributor until a maintainer
approves them, so checks on your first pull request may take a while to
start.

## Prerequisites

| You need | Why |
| --- | --- |
| [mise](https://mise.jdx.dev/), or asdf with its `erlang` and `elixir` plugins | Installs the Erlang and Elixir versions pinned in `.tool-versions`. CI uses exactly these; other versions can format code or report Dialyzer warnings differently. |
| `git` 2.28 or newer | Test fixtures run `git init --initial-branch`. |
| `python3` | The suite's MCP servers and process fixtures are Python scripts, and so are the release-helper tests. Without it, `mix test` stops at once with one error. |
| `make` | The discovery corpus tests run graders that call it. |
| A `kill` executable | Process tests signal with it. On Debian-based images, install `procps`. |
| macOS or Linux, as a user other than root | CI tests on Linux, and a scheduled workflow tests macOS. Some tests rely on file permissions, which root ignores. On Windows, work inside WSL2. |
| `epmd` | Only for the multi-node suite, `mix test.distributed`. It ships with Erlang, and the alias starts it. |
| Network access | For `mix deps.get`, the terminal UI's native library (downloaded from GitHub releases when it compiles) and the dependency audits. |
| About 600 MB of disk | A first `mix precommit` leaves about 520 MB of dependencies and builds. A test run leaves about 70 MB of test files under the ignored `tmp/` directory, in `tmp/*Test` directories named after the test modules; the next run replaces them rather than adding to them, and you can delete them when no test run is going. It also leaves about 70 KB, and a few empty directories, in the system temporary directory. |

Docker is only needed to run CI's actionlint and ShellCheck steps on your
machine.

## Running the tests

`mix test` runs the ordinary suite. By default it runs one case per
scheduler locally, up to seven at once. File copies and subprocesses can
slow each other down beyond that point. On a busy machine try
`mix test --max-cases 4`. CI keeps its own limit for shared runners.
Run the multi-node tests separately with `mix test.distributed`.

The default multi-node run loads the files listed in
`:distributed_test_paths` in `mix.exs`. Add a file there when you put its
first `:distributed` case in it. The ordinary suite checks the list against
compiled test tags. Use `mix test.distributed test` to discover multi-node
cases across the full test tree, or pass a test path to focus the run.

### Choose tests by the regression they prevent

Start with the public behavior that could break, then choose the cheapest
test that can demonstrate it. A scripted provider exercises the real agent
loop without a paid model; a controlled OS process exercises teardown without
waiting for a timer. Keep an integration test where the boundary itself is
the contract, even when a unit test of the same module is faster.

| Area | What the test must establish | Existing starting points |
| --- | --- | --- |
| Agent loop and host policy | Correct events and outcomes on success, refusal, budget exhaustion, provider failure and cancellation; terminal outcomes happen once. | [Session evidence](test/lemieux/session_evidence_test.exs), [budgets](test/lemieux/session/budget_test.exs), [subagent lifecycle](test/lemieux/subagent/lifecycle_test.exs) |
| Resume and persistence | A saved transcript survives partial writes and resumes with the current host's authority; repository operations cannot execute hostile hooks. | [JSONL recovery](test/lemieux/store/jsonl_test.exs), [session configuration](test/lemieux/session_config_test.exs), [hostile repositories](test/lemieux/checkpoint/hostile_repository_test.exs) |
| Process and eval isolation | Cancellation ends actual OS work; separate sessions cannot see each other's modules or credentials. | [Command gate](test/support/command_gate.ex), [eval isolation](test/lemieux/tools/eval_test.exs) |
| MCP and A2A interoperability | Exact wire fields, overlapping requests, cancellation and connection loss work across the real transport. | [MCP duplex](test/lemieux/mcp/duplex_test.exs), [A2A JSON-RPC](test/lemieux/a2a/jsonrpc_test.exs) |
| Terminal interaction | Keys and paste preserve complete user input, selected entries remain visible, and acceptance does not submit prematurely. | [History search](test/lemieux/tui/history_search_test.exs), [screen behavior](test/lemieux/tui/screen_features_test.exs) |
| Embedding and installed lmx | The library starts no processes of its own, the core reaches no host, and the packaged dependency and standalone release host work independently. | [Core boundary](test/lemieux/boundary_test.exs), [package consumer](test/package_consumer/mix.exs), [release host](https://github.com/houllette/lemieux/tree/main/dist/lmx/test) |

Assert the expected result, including a failure or refusal where relevant.
A round trip alone can miss a serializer and reader dropping the same field;
assert the wire field too. When replacing a test, keep the behavior it could
catch, and demonstrate that a deliberately broken behavior makes the new
test fail. Coverage identifies code to inspect; it does not establish that
an assertion would catch a regression. Paid-provider quality and Linux-only
process/sandbox behavior still need their respective validation environments.

### Measure speed without changing what the run measures

Temper's ignored `history-*.jsonl` records include each test's `time_us` and
the suite's `times_us.run` and `times_us.async`. Use completed suite records
to compare wall time at the same seed, concurrency, toolchain and build
state, and group test times by module to find expensive fixtures. Record
outside load too. Concurrent test durations overlap, so adding individual
savings does not predict a suite's wall-time improvement.

Avoid `--slowest` for this comparison: Mix enables tracing for it, which
runs cases serially and disables test timeouts. It helps inspect an individual
test, but it changes the conditions of the ordinary suite. Keep coverage
runs separate as well. On macOS, coverage HTML generation can need a larger
file-descriptor limit. Use `ulimit -n 4096` followed by
`mise exec -- mix test.cover` for the same serial settings as CI.

For focused runtime fingerprint tests, try
`mise exec -- mix test --preload-modules test/lemieux/learning/refinement_test.exs`.
This lets repeated comparisons read the identities of already loaded modules.
Preloading changes module availability, so keep the ordinary run for tests
of startup behavior.

The root test helper gives future child BEAM processes two schedulers each;
the parent keeps the scheduler count it booted with. This bounds contention
from concurrent eval, CLI and frozen-runtime fixtures without sharing their
VM state. Tests that change VM-global application, Logger, telemetry,
environment or working-directory state must stay serial unless they first
isolate that state. Prefer readiness and release signals to sleeps; keep
real timers in tests whose assertion is specifically about a deadline.

### Plumbline Level 5

Run `mise exec -- mix quality` on the pinned toolchain. This is the same
[Plumbline](https://hex.pm/packages/plumbline) gate that `Lint & test`
requires. It measures the current tree and verifies the complete
[approved standard](test/plumbline/standard.lock). The package and the
1.19 test matrix do not depend on Plumbline.

The [plan](.plumbline.exs) includes strict Credo, a 1,500-line file
limit, 90% coverage, Doctor, Dialyzer and the [Reach policy](.reach.exs).
It also checks the declarations hosts implement in `Store`, `Extension`
and `Provider`, [named scenarios](test/plumbline/standard.exs) for
transcripts and tool approval, and the existing lifecycle and boundary
tests. The [compiled boundary test](test/lemieux/boundary_test.exs) still
checks the direction of imports across all layers.

Use `mix plumbline --only api` or `mix plumbline --only obligations` for
focused feedback. After a full assessment, `mix plumbline.climb --limit 1`
shows the next repair. Rerun the assessment after editing the inputs.
Use `mix plumbline --report` to read the saved result. The extended
gate builds the consumer and examples before measuring because their
local build files also affect whether the result is current.
`mix plumbline.lock` previews the proposed standard without writing it.
CI compares the lock against an independent copy from the base revision.
Changing approved files, even to add a compatible declaration, needs
maintainer review of the contract and the change to its protection.
Do not regenerate snapshots or lower the standard in response to a failure.

### Coverage measures product code in the current VM

`mise exec -- mix test.cover` must reach **90% executable-line coverage**.
On the pinned toolchain, `mix quality` runs serial coverage in a fresh VM
at seed 0 and checks generated API tests separately. That one assessment
supplies coverage and Dialyzer for CI and for the local `precommit` and
`ci` gates. CI checks the Temper record from that run against every test
file and publishes the case inventory and HTML as `coverage-report`.
The ordinary suite runs without instrumentation so it still exercises
concurrent behavior and records comparable timing and flake evidence.
On macOS, raise the file-descriptor limit as described above before covering
the suite. Coverage does not establish that an assertion detects a bug or
that a scripted provider behaves like a hosted model.

The exclusion ledger is the exact list in `mix.exs`, guarded by
[coverage-policy tests](test/lemieux/coverage_policy_test.exs):

| Excluded | Why and where behavior is checked |
| --- | --- |
| Distributed transport, eval attach/runner, frozen extension consumer and existing out-of-process/optional-host task entry points | The root VM cannot observe lines executed in peers and child BEAMs, or terminal host dispatch. Distributed, eval, CLI, frozen-build and confirmation integration tests retain their boundary assertions. |
| `LemieuxTest.*`, `Lemieux.TUI.TestSupport`, and the [harness-learning fixture helper](test/support/harness_learning_fixtures.ex) | These create and inspect test fixtures. Counting them can inflate the product percentage even though they are not shipped behavior. |
| The explicitly listed compiler-derived `Inspect` implementations | The bodies are generated by Elixir. Credential-redaction assertions still test the owning structs; there is no blanket `Inspect.*` exclusion for handwritten implementations. |

Low coverage alone is not grounds for exclusion. MCP, policy hooks, provider
adapters, persistence, process execution, TUI behavior, and CLI budget/spend
decisions remain counted. The policy test checks every other compiled module
from `lib/`, so a namespace-wide exclusion cannot quietly hide new product
code. Child-VM and platform-specific checks remain separate evidence; this
percentage does not claim coverage across every process or operating system.

### Collecting flake evidence

Every root `mix test` run records its outcomes, seed, commit, dirty-tree flag,
and toolchain through [Temper](https://github.com/volcov/temper). History stays
in the ignored `.temper/` directory. Temper is a development dependency;
embedding applications and the production `lmx` release do not load it.
The separate release-host and example suites are outside this initial pilot.

Plumbline supplies its own formatter for the API, behavior and minimum-test
checks. The test alias adds Temper alongside it. These focused runs write
`history-*-contracts.jsonl` so the coverage inventory contains exactly one
full suite. CI checks recording before retention rewrites the history files.

```sh
mise exec -- mix temper.report          # findings and failing seeds
mise exec -- mix temper.report --json   # machine-readable evidence
mise exec -- mix temper.doctor          # check that recording is working
```

`mix precommit` and `mix ci` check recording and show the report after their
ordinary suite passes. After a failed ordinary run, use `mix temper.report`
directly; the failed outcomes have already been recorded.

For a change involving processes, timers, teardown, or shared state, gather
several observations before review:

```sh
mise exec -- scripts/check_flakes.sh --runs 3 --seed 101 --max-cases 4 test/lemieux/mcp/duplex_test.exs
# Widen to the ordinary suite when interference between cases is plausible:
mise exec -- scripts/check_flakes.sh --runs 3 --seed 101 --max-cases 4
```

The runner defaults to three orders (seeds 101, 102, 103), limits requests to
2–20 runs, accepts test files or line selectors, and removes any spending
opt-in. Every failed attempt keeps the command red even if a later attempt
passes. It reports after all attempts; it never retries a failure into a
successful result. Change `--seed` to explore other orders and `--max-cases`
to reproduce the concurrency of the original failure. It covers the ordinary
suite; distributed tests still use `mix test.distributed`.

Temper needs both a pass and a failure of a test on the **same clean commit**
to classify it as flaky. Divergence involving uncommitted changes is only a
suspect: an edit may explain it. A blank report after one observation proves
nothing, and repeated passing runs cannot establish that no race exists.
Intentional failing controls and mutation checks also enter local history;
record their run IDs and seeds so review does not mistake them for flakes.
Temper records evidence after execution; it does not predict fragile code.
Its analysis also does not distinguish environments within one commit, so
compare like environments and use the recorded toolchain and CI metadata
when investigating. Review timer assumptions and shared state alongside the
report. Findings can describe an older commit; check the evidence SHA before
attributing them to the change under review. Reproduce a failing seed with
the original test selection and concurrency, then replace timer sleeps with
event synchronization or fix ownership and cleanup as appropriate.

CI's pinned and floor root suites and coverage suite restore and save
history per job, toolchain, and Git ref. Rerun attempts use distinct cache
keys, and failed runs save their evidence too. Each job publishes a summary
and a `temper-*` artifact
with history, a doctor check, and human/JSON reports. Recording setup is
checked; findings are advisory and do not bypass failing tests. Retention
keeps the last 10 observed commits from 14 days, and artifacts last 14 days.
Cache eviction, canceled jobs, or concurrent saves can leave gaps; artifacts
retain each completed job's evidence independently. To inspect a downloaded
artifact, point the report at its history:

```sh
mise exec -- mix temper.report --history '/path/to/artifact/history-*.jsonl'
```

Keep histories from different CI jobs separate when investigating a flake.
For local history retention, `mix temper.clean --older-than 14 --keep-shas 10`
prunes old observations; bare `mix temper.clean` deletes all local history.

### What the suite keeps out

The suite does not depend on your machine's settings. Every run sets
`LMX_CONFIG=none` and `LMX_PROJECT_MCP=0` and unsets every other `LMX_*`
variable. Unless you select paid tests, it also removes every provider key
from its environment (each `*_API_KEY`, and each variable ReqLLM reads a key
from), takes back what the checkout's `.env` set, and stops ReqLLM loading
`.env` again. Git runs with the suite's own global configuration and no
system configuration, so `commit.gpgsign`, `core.hooksPath`, a global ignore
file, or running the suite from a pre-commit hook cannot change a result. The
suite does not replace your home directory: `~/.lmx`, `~/.claude` and
`~/.codex` are not isolated.

### Paid tests

Tests tagged `:live` or `:eval_live` call real model providers and spend real
money. You never need them to contribute, and CI does not run them. They are
excluded by default, and selecting them (with `--only` or `--include`) stops
the run before any test starts unless `LEMIEUX_ALLOW_SPEND=1` is set on the
command line for that run:

```sh
LEMIEUX_ALLOW_SPEND=1 mise exec -- mix test --only live test/lemieux/live/providers_test.exs
```

A paid run keeps your provider keys and `LMX_OLLAMA_MODEL`. A live test you
name by its line (`mix test path:LINE`) is reported as skipped, with the
reason, unless `LEMIEUX_ALLOW_SPEND=1` is set for the run; a local Ollama
server is not asked either. To run one live test:

```sh
LEMIEUX_ALLOW_SPEND=1 mise exec -- mix test --include live test/lemieux/live/providers_test.exs:LINE
```

With `LEMIEUX_ALLOW_SPEND=1` but without `--include live`, the run is not a
paid one: your keys are removed, so the hosted providers' tests skip and only
the ones that need no key (the Ollama rows) run. A test you tag `:live` or
`:eval_live` also needs `skip: LemieuxTest.Spend.skip()` at the same level
(`@tag`, `@describetag` or `@moduletag`); `test/suite_isolation_test.exs`
fails without it.

A `LEMIEUX_ALLOW_SPEND` line in `.env` is refused: ReqLLM loads that file
into every run in the checkout, so the line would approve every later paid
run. A coding agent must never set the variable. For Claude Code users, the
repository's `.claude/settings.json` denies the usual spellings of these
commands; that is a second safeguard, not a security boundary.

## Commit addresses

Every commit's author and committer addresses become public once the commit
is pushed. CI's *Commit identities* check therefore requires a GitHub noreply
address on every commit a pull request adds. Find yours under
[Settings → Emails](https://github.com/settings/emails); it looks like
`ID+USERNAME@users.noreply.github.com`. Set it in your clone:

```sh
git config user.email ID+USERNAME@users.noreply.github.com
```

To fix commits you already made, rewrite them on top of the branch you
started from, then force-push:

```sh
git rebase --exec 'git commit --amend --no-edit --reset-author' origin/main
git push --force-with-lease
```

## What CI checks

| Check | What it runs |
| --- | --- |
| Lint & test | Plumbline Level 5, static checks, both ordinary test shards, the multi-node suite and real Linux bubblewrap tests |
| Elixir floor (1.19 / OTP 28) | compilation and the suite on the oldest Elixir minor that `mix.exs` accepts |
| Security | `mix hex.audit` and `mix deps.audit` for the library and for `dist/lmx`, and lockfile drift between the two |
| Dialyzer | verifies the Dialyzer result from the protected Plumbline run, including the check for unused filters |
| Coverage threshold | verifies Plumbline's measured percentage and floor, plus any requested comparison of coverage shards |
| Hex package (pinned) and Hex package (floor Elixir 1.19.0 / OTP 27.0) | builds the package and compiles it as a dependency (`scripts/check_package.sh`) |
| Example NAME | each example project, and the bundled System One compaction extension, against this checkout (`scripts/check_example.sh NAME`) |
| Standalone release host | compilation, the format check and the tests of `dist/lmx` |
| Docs links | `elixir scripts/check_links.exs` |
| Public wording | `scripts/check_public_text.sh` |
| Lint workflows | actionlint, ShellCheck on `scripts/*.sh`, the static Linux build's checksum pins, and a check that no workflow uses a secret or a privileged trigger |
| Tutorial and release helpers | the hello-extension tutorial and the Python release-helper tests |
| Commit identities | a noreply address on every new commit |
| Secret scan (full history) | gitleaks over every reachable commit, pull-request heads included |

The pinned Linux jobs share a Mix build. Only **Compile, lint and docs**
can save it. All readers can start cold. The shared setup checks the
committed lock on the first dependency fetch, even after a cache hit.
The terminal library archive is verified against its package checksum
every time it is used.
Keep the platform, architecture, toolchain, Mix environment and project
separate when adding a cache. Dialyzer stores its PLTs independently.
The external examples fetch the pinned sources on every run and build
their packages anew. Release jobs never restore these Mix caches.

The shard planner assigns every test file once and balances the assignments
using per-file Temper timings. The scheduled CI comparison checks ordinary
shards against an unpartitioned run. It also checks three coverage shards
against a cold serial run that builds the portable extension's consumer
from scratch. These comparisons use a rotating seed shared by both sides
and include the API tests. Each pair must have the same case inventory
and the coverage runs must measure the same instrumented lines.
The comparison reports hits unique to either run and fails if the shards lose
a hit outside the source-anchored variance recorded in
[`test/coverage-variance.json`](test/coverage-variance.json). The 90% floor
still counts every instrumented line.
Choose `serial_comparison` on a manual CI run, or include `[serial CI]` in a
PR's title when starting a PR run, to request the same comparison on demand.
The matching-PR observation on `main` records when the validated tree and
base match the merge. The current main run continues to execute its checks.

Pull requests from forks get a read-only token and no secrets. The scheduled
`eval.yml` workflow runs the recorded offline evaluation; it does not run on
pull requests. Run the suite locally on macOS when changing process control
or the terminal.

`mix precommit.full` runs most of this on your machine: `mix precommit`, the
multi-node suite, the package check, every example and the Python tests. It
needs network access and `python3`, and it is slow; use it when a change
reaches the examples, the package boundary or the release scripts. Some of
its parts, and two quick text checks, also run on their own:

```sh
elixir scripts/check_links.exs                        # Docs links
scripts/check_public_text.sh                          # Public wording
python3 -m unittest discover -s test -p 'test_*.py'   # the release helpers
mise exec -- scripts/check_example.sh hello           # one example
mise exec -- python3 scripts/check_examples.py --jobs 2 capture relations_memory
mise exec -- python3 scripts/profile_tests.py --output tmp/test-profile --cases 4 8
```

The concurrency profiler records seed, scheduler count, workstation load,
wall time and each failure log. Use an idle machine and a representative
loaded session to compare the profiles. Record the source and test selection
when reporting results. To refresh the shard weights, select a completed
serial coverage run from Temper:

```sh
python3 scripts/test_shards.py profile RUN_ID .temper/history-0.jsonl > test/shard-timings.json
```

## When a local check fails

| Symptom | Fix |
| --- | --- |
| `python3 is required to run this suite, and it is not on PATH` | Install Python 3 (macOS: `xcode-select --install`; Debian or Ubuntu: `apt install python3`). |
| `this run selects tests tagged :live or :eval_live` | You selected [paid tests](#paid-tests). Drop the `--only` or `--include` option. |
| `could not remove files and directories recursively ... file already exists` | An interrupted run left read-only files behind. The suite gives its own `tmp/*Test` directories their write permission back when it starts, and a resumed discovery campaign does the same for the attempt a kill interrupted. For any other path, such as a campaign you will not resume, make sure no test run, discovery campaign or extension workbench is using it, then run `chmod -R u+w PATH && rm -rf PATH` with the path the error names. Never delete all of `tmp/`: a running discovery campaign keeps its sealed evidence there. |
| Unrelated `assert_receive` or timeout failures | The machine is busy. Run `mix test --max-cases 4`. If a failure repeats on an idle machine, open an issue. |
| Dialyzer reports `File not found` for an Erlang file | Its cache was built for another Erlang installation. Delete `_build/plts` and run it again. |
| Formatting differs from CI | Use the Elixir version pinned in `.tool-versions`. |
| `mix test.distributed` cannot start nodes | `epmd` must be able to run and listen on your machine. |
| Screens of warnings while dependencies compile | Third-party code meeting the pinned Elixir's type checker. They are harmless: `--warnings-as-errors` applies to Lemieux's own code. |

## Find the right layer

New to the vocabulary (host, session, harness, extension, transcript)? The
[documentation overview](docs/index.md) defines each term.

| Change | Start here |
| --- | --- |
| Session lifecycle and requests | `lib/lemieux.ex`, `lib/lemieux/session.ex`, `lib/lemieux/request.ex` |
| Tools and their execution | `lib/lemieux/tools/`, `lib/lemieux/environment/`, `lib/lemieux/hooks.ex` |
| Checkpoints and undo | `lib/lemieux/checkpoint.ex`, `lib/lemieux/checkpoint/` |
| Extension composition | `lib/lemieux/extension.ex`, `lib/lemieux/harness.ex`, `lib/lemieux/extensions/` |
| Context and compaction | `lib/lemieux/compaction.ex`, `lib/lemieux/compaction/` |
| `lmx` commands and configuration | `lib/lemieux/cli.ex`, `lib/lemieux/cli/`, `lib/mix/tasks/lmx.ex` |
| Terminal UI | `lib/lemieux/tui.ex`, `lib/lemieux/tui/`, `lib/lemieux/conversation/`; read `deps/ex_ratatui/usage-rules.md` first |
| Persistence and compatibility | `lib/lemieux/entry.ex`, `lib/lemieux/store/`, `test/lemieux/resume_test.exs` |
| MCP | `lib/lemieux/mcp.ex`, `lib/lemieux/mcp/` |
| Provider protocols | Upstream in [ReqLLM](https://github.com/agentjido/req_llm). Lemieux owns only the session/provider integration (`lib/lemieux/providers/`); read `deps/req_llm/usage-rules.md` first. |
| The installed binary: release, launcher, updates, notices | `dist/lmx/`, `scripts/install.sh`, `scripts/install.py` |
| The bundled System One compaction extension | [`lemieux_systemone_compaction`](https://github.com/houllette/lemieux_systemone_compaction) |
| Optional learning and evaluation | `lib/lemieux/learning/`, `eval/`, `examples/` |
| CI and release automation | `.github/workflows/`, `scripts/` |

The two `usage-rules.md` files exist after `mix deps.get`.

Design reasoning lives next to the code: in the `@moduledoc` of the module
that owns a decision, the `@doc` of the function that makes it, or a comment
on the expression it is about. `docs/` holds guides that describe current
behaviour and its limits, and the [roadmap](docs/roadmap.md) lists the work
that remains. Runnable examples and their fixtures go under
[`examples/`](https://github.com/houllette/lemieux/tree/main/examples), and
benchmark inputs under
[`eval/`](https://github.com/houllette/lemieux/blob/main/eval/README.md).
Experiment reports, transcripts and review notes do not belong in the
repository.

Many changes do not need to land in Lemieux at all. An extension can ship
your own tools, hooks, prompts and terminal UI settings; the
[customization guide](docs/customization.md) helps you choose, and
[the Word Count example](https://github.com/houllette/lemieux_word_count)
is a complete one to start from.

## Proposing larger changes

Start a conversation in
[Discussions → Ideas](https://github.com/houllette/lemieux/discussions/categories/ideas)
before you invest in:

- a new dependency, above all anything web- or database-shaped (the core
  deliberately has neither);
- a provider adapter (providers belong in ReqLLM);
- a change to the transcript format, the extension or hook contracts, or
  supervision;
- a behaviour that `lmx` turns on by default;
- a new platform or install method.

These surfaces are kept small on purpose, and a short conversation can save
you a rewrite. Bug fixes, tests and documentation fixes need no discussion
first.

A dependency change can also reach the `lmx` binary's third-party notices.
The release build stops on a bundled package whose license it cannot
identify, and on an `ex_ratatui` version whose list of Rust crates was not
regenerated; the `dist/lmx` tests check the crate list too.
[Third-party notices](https://github.com/houllette/lemieux/blob/main/dist/lmx/README.md#third-party-notices)
says what to update.

## Public contracts and documentation

Read [Support](docs/support.md) before you change callbacks, transcript
schemas, flags or extension bundle compatibility, and add a migration note to
`CHANGELOG.md` when you do. Exercise public library changes in
`test/package_consumer`, which compiles the packaged source without the
terminal UI (`scripts/check_package.sh`). The first-session example and the
hello-extension tutorial run offline in CI: keep their commands working, and
never make a deterministic example test need a model key.

`scripts/check_example.sh NAME` checks one example project against your
checkout, the way CI does; it looks for `NAME` under `examples/extensions/`,
then under `dist/lmx/extensions/`. The planning example has no Mix project,
so the root suite checks it.

## AI-assisted contributions

Lemieux is developed with coding agents, and AI-assisted pull requests are
welcome.
[AGENTS.md](https://github.com/houllette/lemieux/blob/main/AGENTS.md) (which
`CLAUDE.md` includes) tells an agent how to work here, including never to
start a paid model call you did not ask for. You are still the author:
understand every line you submit, run the tests and the gate yourself, and
say in the pull request if most of the change was generated.

## Releases and signing keys

The maintainer cuts releases, following
[RELEASING.md](https://github.com/houllette/lemieux/blob/main/RELEASING.md).
A pull request must not change `dist/lmx/release-signing.pub` or the
`RELEASE_PUBLIC_KEY` line in `scripts/install.py`: they change only when the
maintainer runs `mix lmx.release.keygen`. A test that needs a signing key
generates a throwaway one outside the checkout; the signing tasks refuse a
key inside a Git working tree.

## Reports and privacy

Use the [issue forms](https://github.com/houllette/lemieux/issues/new/choose).
A bug report needs the version (`lmx --version`, plus
`git rev-parse --short HEAD` for a source checkout), your OS and terminal, the
provider and model (never the key), a small reproduction, and redacted
`lmx explain` output. A feature proposal describes the task first, and why an
existing hook, tool or extension does not cover it.

Never post API keys, OAuth tokens, `.env` files, session transcripts or
proprietary fixtures: transcripts and logs can contain source code and
secrets. Keep keys in your shell or in files Git ignores (`.env`, `.envrc`,
`mise.local.toml`, `*.pem` and `*.key` are ignored). A test fixture that
holds a deliberately fake key needs `git add -f`.

## License

Lemieux is licensed under [Apache-2.0](LICENSE), and contributions are
accepted under the same license: inbound = outbound, as section 5 of the
license provides. There is no contributor license agreement and no sign-off
requirement. Keep existing copyright and license notices, and say where any
third-party material you copy comes from and under which license.

## Maintainer

Lemieux has one maintainer, [@houllette](https://github.com/houllette), who
reviews pull requests and decides scope, design and releases. Reviews are
best-effort. Before 1.0, a good change that widens the core may be declined:
extensions exist so that you can ship an opinion without changing Lemieux
itself.
