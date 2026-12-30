# Support, compatibility and upgrades

Lemieux 1.x has supported source and automation contracts. This page says which parts are supported and which are
experimental, which platforms `lmx` runs on, and how to upgrade the library,
the binary and your extensions. The license is
[Apache 2.0](https://github.com/houllette/lemieux/blob/main/LICENSE).

Ask questions in [GitHub Discussions](https://github.com/houllette/lemieux/discussions),
report bugs as [issues](https://github.com/houllette/lemieux/issues), and
report vulnerabilities privately as [SECURITY.md](../SECURITY.md) describes.
Help is best effort; a small reproduction and the output of `lmx explain`
(reviewed before you share it) get the quickest answer. Never attach a crash
dump, a transcript or a log to a public issue: they can hold keys and source.

## What is supported

*Supported* means a documented contract covered by offline tests. Beginning
with 1.0, supported source and automation contracts remain compatible throughout
1.x; every user-visible change has a changelog entry. *Experimental* interfaces
are outside that stable public API and may change in a minor release, with
their changes and any required migration documented. Provider/model task
quality and external service behavior require separate qualification.

| Surface | Status |
| --- | --- |
| `lmx`: terminal UI, `lmx run`, sessions, resume and fork | Supported |
| Sessions, tools, transcripts, resume and fork in the library | Supported public contracts |
| `Lemieux.Harness`, `Lemieux.Extension` and the shipped extensions | Supported composition API; extensions are trusted code, and host policy wins |
| Model providers through ReqLLM | Supported integration; which models your account can use is up to the provider (see [providers](providers.md)) |
| MCP client and OAuth sign-in | Supported; each server's consent and refresh behaviour is its own |
| Claude Code skills, commands, plugins, hooks and `.mcp.json` | A documented subset; see [Claude Code compatibility](#claude-code-compatibility) |
| A2A 1.0 peers and the read-only A2A service | Implemented for peers you configure; see [A2A](a2a.md) |
| The `todo` plan, verification after edits, host-verified completion, delegation to the read-only scout | Supported optional features; how well they work depends on the task and the model |
| [Lemieux Teams](teams.md) | Start explicitly from **F6**, `/team`, `--team` or `--swarm`. The `Lemieux.Agent.Team` embedding API and coordination protocol are experimental during 1.x. |
| System One compaction | Bundled with `lmx`, which turns it on only when you configure a System One provider: a TypeSafe key, an Ixway gateway or one you declare ([trust model](../SECURITY.md#what-lmx-sends-and-where)); the library does not depend on it |
| [System One inference](configuration.md#system-one-inference) | Local repeat encoding and tool suggestions run by default in `lmx` and the coding recipe. Scoring uses `systemone_provider` or an inference override. Scoring and host-authorized extraction are experimental. |
| Ixway gateway routing and hosted learning | Optional integration; not needed to use Lemieux (see [Ixway](ixway.md)) |
| Harness learning, tuning, confirmation, benchmarking, feedback and checkpointed agent composition | Experimental |
| Reusable agent directories, `Lemieux.Agent.Definition`, `Lemieux.Agent.Channel`, `lmx run --agent` and `lmx explain --agent` | Experimental during 1.x. The ordinary session and transcript contracts apply to each run. |
| [Browser verification](browser.md) | Supported extension and CLI commands. Standard `lmx` sessions use Blood on demand. Embedders provide an engine or host driver. |
| The browser-automation example (`computer_use`) | Experimental, with its own prerequisites |

Every documented module in the experimental namespaces (`Lemieux.Learning`,
`Lemieux.Benchmark`, `Lemieux.Experiment`, `Lemieux.Asset`,
`Lemieux.Feedback`, `Lemieux.Reflection`, `Lemieux.Evidence`,
`Lemieux.Agent` and `Lemieux.Contract`) opens its documentation with
"**Experimental.** Not part of the stable public API.", and so does every
`mix lemieux.*` task. That includes `Lemieux.Learning.Overlay`, whose Elixir
API is experimental although `lmx` uses it to apply a learned overlay
(`.lmx/harness.json`), as well as `Lemieux.Contract` and `Lemieux.Evidence`,
whose digests and run-evidence records supported core modules such as
`Lemieux.Session` and `Lemieux.Extension.Profile` use internally.

### Claude Code compatibility

`lmx` reads much of what a Claude Code setup contains, but not all of it.

What works:

- instruction files: `CLAUDE.md`, `CLAUDE.local.md`, `AGENTS.md`,
  `AGENTS.override.md`, `~/.claude/CLAUDE.md` and `~/.codex/AGENTS.md`, with
  `@path` imports confined as the
  [trust model](../SECURITY.md#guarded-by-default) describes;
- bounded personal and repository `.claude/rules` files, with scoped rules
  activated before matching native file operations; see
  [Claude rule files](configuration.md#claude-rule-files);
- Agent Skills from `.agents/skills`, `.claude/skills`, `~/.lmx/skills` and
  `~/.claude/skills`; legacy slash commands from `.claude/commands`;
- subagent definitions (`.claude/agents`), used as read-only delegation
  targets;
- plugins from a local directory or a Git URL, and from marketplaces given as
  a local directory, a GitHub `OWNER/REPO`, a Git URL or a `marketplace.json`
  URL, with plugin sources that are relative, `github`, `url` or `git-subdir`;
  a selected plugin's skills, commands, agents, hooks and MCP servers;
- hooks in Claude Code's settings format, through `--hooks` or a plugin, for
  `PreToolUse`, `PostToolUse`, `UserPromptSubmit`, `Stop`, `SessionStart`,
  `SessionEnd` and `Notification`, exec form and the `CLAUDE_PROJECT_DIR`,
  `CLAUDE_PLUGIN_ROOT` and `CLAUDE_PLUGIN_DATA` variables included;
- the repository's `.mcp.json`, after a trust prompt, and
  `lmx mcp import claude` for your user-scope servers.

What does not:

- the other hook events and the `prompt`, `http` and `mcp_tool` hook types
  (skipped with a warning); the hook fields `if`, `async`, `asyncRewake`,
  `once` and `shell`; comma-separated matchers;
- a repository's own `.claude/settings.json` hooks, which never run unless you
  pass them with `--hooks`;
- npm, archive and command plugin sources; LSP servers, monitors, themes,
  executables and settings in plugins; plugin options (`userConfig`).

The [compatibility table](configuration.md#compatibility-and-trust-boundary)
and the [hooks guide](hooks.md#what-is-not-supported-yet) give the details.

## Platforms

| Where | Status |
| --- | --- |
| macOS, Apple Silicon and Intel | Release archives covered by the signed checksums, and an installer; the archives are not signed or notarized by Apple |
| Linux x86-64, glibc 2.34 or newer | Release archives covered by the signed checksums, and an installer: Ubuntu 22.04+, Debian 12+, Fedora, RHEL 9+, Rocky, Alma, openSUSE, Amazon Linux 2023. Needs CA certificates and `awk` |
| Windows x86-64 | Experimental. A release archive covered by the signed checksums, without an installer or automatic updates; needs Git Bash, which Git for Windows installs. Under WSL2, use the Linux build inside WSL |
| Linux arm64, musl distributions such as Alpine | No binary; use the source checkout |
| Source checkout | Wherever the pinned Erlang and Elixir build: `mise exec -- mix lmx` runs any `lmx` command |
| The library | Elixir `~> 1.19`. CI compiles it as a dependency on Elixir 1.19.0 with OTP 27, and runs the test suite on Elixir 1.19 with OTP 28 and on the toolchain `.tool-versions` pins |

Installations are per user: only the user who installed `lmx` can run and
update it, and the installer refuses to run as root unless you name a prefix.
Each release's notes state the minimum macOS version of its macOS archives.
[Installing and updating lmx](releases.md) has the install steps, the
platform notes and what the installer refuses.

Two different kinds of signing apply. Every release signs two files with the
project's Ed25519 key: the checksum list `SHA256SUMS`, which the installer
checks, and the update manifest `update.json`, which an installed `lmx`
checks. Both list each archive's SHA-256, so the archives are covered without
being signed themselves. Operating-system code signing (Apple's Developer ID
and notarization, Microsoft's Authenticode) is not done, which is why the
macOS archives should be installed with `install.sh` rather than unpacked in
Finder.

## Public API

The supported library surface is the documented functions of `Lemieux`,
`Lemieux.Supervisor`, `Lemieux.Session`, `Lemieux.Store`,
`Lemieux.Provider`, `Lemieux.Tool`, `Lemieux.Environment`, `Lemieux.Hooks`,
`Lemieux.Extension`, `Lemieux.Harness`, and the behaviours a harness selects.
`Lemieux.Testing` and `Lemieux.Providers.Scripted` ship for host tests. The
[embedding](embedding.md) and [extension](extensions.md) references say which
contract to use.

Internal modules marked `@moduledoc false`, session process state, `lmx`'s
private assembly and the terminal UI's native code are not extension APIs. Do
not depend on `:sys.get_state/1` in an extension. `lmx` itself gets no
privileged core API.

Pre-1.0 migration notes remain in the changelog. Throughout 1.x:

- Patch releases fix bugs while preserving supported contracts. Minor releases
  add compatible behavior; removal or incompatible changes to supported APIs
  require a new major version.
- A supported API is deprecated in a minor release with a replacement and a
  changelog entry before removal in a later major release. Security fixes can
  tighten invalid or unsafe behavior; the advisory and changelog explain any
  action required.
- Documented session events and telemetry names, guaranteed keys and units,
  tool/provider/store/hook callbacks, harness fields and extension API version
  are part of the contract. Consumers ignore additive metadata fields and use
  documented accessors rather than internal process state.
- `lmx run` JSON and stream-JSON shapes, documented exit statuses, CLI flags and
  supported configuration keys are automation contracts. New optional fields
  and commands can be added; incompatible changes require a major release.
- The transcript schema and extension API have independent version numbers.
  A new schema includes readers for every version the release claims to
  support; 1.0's baseline includes entry schemas 1 through 5 and extension API 1.
  An incompatible extension API change requires both a new extension API number
  and a major Lemieux release. OTP/Elixir compatibility checks still apply.
- The latest stable release receives security fixes. Older minor/major releases
  are not maintained as separate security branches; upgrade to the latest
  stable. The policy and response targets are in [Security](../SECURITY.md).

Experimental namespaces, experimental commands and private implementation
modules are excluded from the 1.x source/automation promise. Their presence in
the same package does not make experimental learning or browser task quality a
supported guarantee. The stable host keeps its documented opt-out and recovery
paths when experimental integrations evolve.
[Transcript compatibility](transcript-compatibility.md) is versioned
separately.

## Extension bundles

A compiled extension bundle built by `mix lmx.extension.build` against a
release of Lemieux records an extension API version. It loads into an `lmx`
with the same extension API version and the same OTP major version, running
the Elixir the bundle was built with or a newer one of the same major
version. So a newer Elixir in `lmx` needs no rebuild, and an older one does.
A bundle without an extension API version, such as one built from a Git
revision that predates it, loads only into an `lmx` with exactly the
Lemieux, Elixir and OTP versions it was built with. `lmx explain` prints
those three versions. A script extension compiles in the running VM and only
has to satisfy its declared `lemieux` requirement, and the extension API
version if it names one.

## Providers

Usage and cost are reported only when they are known. A configured key or a
model catalog entry proves neither that your account may use the model nor
that a tool loop works with it; the
[validation matrix](providers.md#validation-matrix) says which provider
paths the test suite exercises. Use request limits when pricing cannot
support a dollar limit.

## Upgrading Lemieux and extensions

Releases that change dependencies, native code, retained callbacks or live
process state require a complete restart on every platform instead of a hot
update. Save unsent drafts before restarting and resume with `lmx -c` or
`lmx --resume SESSION`; [Installing and updating lmx](releases.md) carries
the release-specific upgrade notes (for the latest release, see
[Upgrading from 1.7.0 to 1.7.1](releases.md#upgrading-from-170-to-171)).
Supported 1.x library contracts, personal config version 1 and extension
API 1 remain compatible across 1.x releases.

Read the changelog and this page before you replace a runtime. Keep the
previous binary and a copy of your session directory, and never edit a
transcript file to force compatibility.

1. Save the output of `lmx explain` to a private file. It is sanitized, but
   can still name local paths and installed tools.
2. Install the new release (an installed `lmx` usually does this itself). Run
   `lmx --version` and `lmx explain --no-user-extensions` to check the base
   runtime.
3. Run `lmx extension list`: it says, for each installed extension, whether
   this runtime would load it. Rebuild each one it refuses against the
   versions it prints: update the extension's `lemieux` dependency and lock
   file, run its tests, then `mix lmx.extension.build`. Options kept in
   `"extension_options"` in `~/.lmx/config.json` survive a rebuild; options
   kept only in a bundle's manifest do not, because a build replaces the
   whole bundle.
4. Select the extensions again and compare with
   `lmx explain --explain-against FILE`: tool names, wrappers, limits and
   extension order. This makes no model request, but selected extensions
   still run their initialization code, and gateway discovery can use HTTP.
5. Resume a copy of a session first. Check its hooks, environment and limits.
   Request and spending limits include what the session already used; raising
   a limit is a decision about the whole session, not a reset.

`--no-user-extensions` gets you past a startup that a selected extension
breaks. It does not get past a resume that needs the code which changed the
session's saved tool catalog; an embedding host can supply a replacement
catalog instead. Purely additive tools disappear when their extension is no
longer selected.

Two bundles that carry the same dependency module need compatible versions
and a fresh VM: bundles are not hot-replaced, and their dependencies are not
isolated from each other. Services belong under your host's supervision, not
in an extension's initialization.

Limits given by flag, environment variable or personal config override the
ones a transcript recorded; with no new value, the recorded limits survive a
resume. An embedding host owns its policy and must supply its limits again.
Callbacks, tool structs, credentials and environments are never restored from
a transcript as executable authority.

To roll back, restore the older binary and the matching bundles. An older
reader may refuse a transcript that newer code extended; use your copy rather
than deleting entries it does not know. See the
[schema rules](transcript-compatibility.md).

### Installed release updates

Installer-managed macOS and Linux releases verify signed updates. Save an
unsent draft before restarting. A fresh, untouched screen can restart on
its own. In a source checkout, use `mix lmx update` or `/update` to
fast-forward a clean branch, then run `mix deps.get` and restart.
See [updates](releases.md#updates-from-the-tui) and
[recovery and rollback](releases.md#recovery-and-rollback).

### If an install or update was interrupted

The installer and the updater take turns through a lock file,
`PREFIX/share/lmx/.update-lock` (by default
`~/.local/share/lmx/.update-lock`), which holds the process id of whoever has
it. When `lmx` says "installation is busy; retry when the update completes",
wait for the other installer or update to finish and try again. The
installer waits up to 150 seconds for the lock by itself, saying so, and then
stops with "installation is busy: an lmx update or another install is
running".

If one was interrupted, run `lmx update` or the installer again; `--replace`
is needed only when `PREFIX/bin/lmx` is not a launcher the installer wrote.
The installer reuses a version directory already on disk only when its files
match the verified archive exactly, and it reclaims a lock whose recorded
process is gone; it never takes a lock from a live process, or an empty one.

An interrupted recovery can leave `.update-lock.recovery` beside the lock. In
that case, stop every `lmx` and installer process, check that none is left,
remove `.update-lock.recovery` and an empty `.update-lock`, and run the
installer again. Never remove a lock while an installer or an update is
running.
