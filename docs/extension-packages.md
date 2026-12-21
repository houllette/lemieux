# Extension packages

A fresh `lmx` has a working coding setup. Start it as usual. No registry
account, extension install or separate service is needed. Use
`lmx extension catalog` to see what is included and where to find examples.
Run `lmx explain --no-user-extensions` to inspect the recipe on this machine.
[Extension boundaries](extension-boundaries.md) explains which defaults ship
with the library and which the installed host brings along.

| I want to… | Start here |
| --- | --- |
| Change a default | [Settings and disabled extensions](configuration.md#defaults-lmx-turns-on-and-the-keys-that-change-them) |
| Add a personal prompt or hook | `lmx extension new audit` creates a local script |
| Ship tested Elixir code | `lmx extension new lemieux_audit --project` creates a Mix project |
| Install a reviewed package | `lmx extension add NAME@VERSION` for a published build, or [use a local archive](#try-a-local-package) |
| Use a database or a native library | [Service integrations](#service-integrations) |
| Embed an extension | Add its Mix dependency and call [`Lemieux.Harness.assemble/2`](extensions.md) in your host |

Package commands require `lmx` 1.5.0 or later. With `lmx` 1.4.0, use
local scripts, compiled directories or MCP. See [the 1.4 path](first-extension.md#using-lmx-140).

If you switch between clients, leave the 1.4.0 profile on local directory
names. Both clients read it. Use a separate existing file with `--config PATH`
or `LMX_CONFIG` for 1.5.0 sessions that use packages. Version 1.4.0 rejects
object pins. Version 1.5.0 stores a lock beside its config.

## Try a package from Hex

[Word Count 0.1.0](https://hex.pm/packages/lemieux_word_count/0.1.0)
adds a local `word_count` tool. Review the
[source](https://github.com/houllette/lemieux_word_count) before
confirming. The installed client needs neither Mix nor a model key.

```sh
lmx extension add lemieux_word_count@0.1.0
lmx extension info lemieux_word_count
lmx extension doctor
lmx explain --no-delegate --no-project-mcp
```

Look for `hexpm · installed` and the archive SHA-256 in `info`. The
`explain` output lists `word_count` in the tools and `lemieux_word_count`
in `packages`. Run `lmx extension remove lemieux_word_count` to undo the
selection. The cached files stay available for a later install.

## Try a local package

To test your own changes before publishing, use a fresh profile or remove
the Hex selection first. Review [Word Count](https://github.com/houllette/lemieux_word_count)
and build it with the versions in that repository's `.tool-versions`.
Building the source runs the project's Mix code on the developer's machine.

```sh
git clone https://github.com/houllette/lemieux_word_count.git
cd lemieux_word_count
mix deps.get --check-locked
mix test
MIX_ENV=prod mix bundle
MIX_ENV=prod mix hex.build
lmx extension add lemieux_word_count@0.1.0 --archive lemieux_word_count-0.1.0.tar
lmx extension doctor
lmx explain --no-delegate --no-project-mcp
```

An archive is an explicit local trust decision. Compare the SHA-256 with
a value obtained from the author over a trusted channel. It has no
registry attestation. A recipient who already has the archive needs only
the last three commands, with no Elixir installation.

## Install and pin

Use `lmx extension add NAME@VERSION` for a compatible Hex build. Use the full
version, including any prerelease identifier. Wildcards, ranges, build
metadata, Git URLs and arbitrary package repositories are refused.
The names `lemieux`, `lmx` and `lemieux_systemone_compaction` are reserved
for the installed distribution. You already have those applications.
See [System One configuration](compaction.md#optional-system-one-projection-before-compaction)
to enable the compactor.

The command appends a pin to `~/.lmx/config.json`. You can also edit this
file yourself. Merge the example into your settings, keeping any other
entries. The `audit` script must already exist for this particular recipe.

```json
{
  "version": 1,
  "extensions": [
    "audit",
    {"hex": "lemieux_word_count", "version": "0.1.0"}
  ],
  "extension_options": {
    "lemieux_word_count": {"note": "Count words locally."}
  }
}
```

Config order matters. Local names and package pins run in the order
listed, followed by typed `--extension` and `--extension-dir` flags.
Select each package once and give it a distinct name. The loader rejects
a name collision instead of choosing a build silently. Personal options
override manifest defaults. A project never opts you into a package.
A named agent definition keeps its own tools and prompt.

After a manual edit, use `lmx extension sync`. On an interactive first
launch with missing pins, lmx offers to sync before taking over the terminal.
The default answer is no. A missing local archive produces restoration
instructions before any registry request. If another process changes
your pins or lock during confirmation, review the new selection and retry.
Headless sessions never fetch. For a reviewed,
unattended restore, provision a private config and its trusted lock, then run
`lmx extension sync --locked --yes`. For a named config use `--config PATH`
on management commands too, or set `LMX_CONFIG`. `--config none` ignores
personal config and cannot be an installation destination.

| Command | Effect |
| --- | --- |
| `lmx extension list` | Show local directories and configured packages without executing them |
| `lmx extension info NAME` | Check a package's origin, version, archive checksum and lock location |
| `lmx extension doctor` | Verify the selected set, cache bytes, compatibility and compiled module conflicts without loading code |
| `lmx extension update NAME` | Look up a newer stable version of a public Hex pin and ask before changing it |
| `lmx extension update NAME@VERSION` | Choose a specific upgrade or downgrade. Use `--archive FILE` for a local build |
| `lmx extension remove NAME` | Remove a package selection and receipt, retaining personal options and cached files |
| `lmx extension sync --locked` | Restore the exact selection and checksums for this OTP major without changing the lock |
| `lmx extension inventory` | Print host versions, extension API, available capabilities and application versions as JSON |

Adding, updating and syncing require confirmation. Use `--yes` only after
reviewing the exact build. An unattended update requires a version.
Changes take effect in a fresh process. Selecting personal extensions
also affects [automatic lmx updates](releases.md).

## Verification and recovery

Packages execute with the privileges of lmx. Review the publisher, code
and dependencies before installing. A registry signature authenticates
the package bytes. It cannot establish that a publisher is trustworthy.
A tool sandbox does not isolate Elixir code running in the same VM.

The public registry client uses `hex_core` and its trusted roots. It
checks the signed key lists, package origin, release status and outer
checksum, then validates the Hex archive in memory. It selects just the
current OTP directory. No package build, source script or dependency
resolver runs at installation. Versions flagged as retired or carrying a
registry advisory are refused on fetch. Offline startup does not refresh
advisories. A local archive always requires the user's own trust check.

The default lock is `~/.lmx/extensions.lock`. A file named `config.json`
uses `extensions.lock` beside it. Other config paths get the suffix
`.extensions.lock`. The lock identifies each package, origin, archive hash,
OTP major, shared application requirements and digest of all installed
files, including `priv`. The cache lives under `~/.lmx/extensions/.hex`
or `$LMX_EXTENSIONS_DIR/.hex`. Protect both directories from untrusted
writers. Keep a trusted copy of the lock with your private configuration.
Never commit a config containing keys.

- **Another machine.** Copy the pins and lock. Run a locked sync.
  Supply `--archive FILE` for a single local package or `--archive DIR`
  with files named `NAME-VERSION.tar` for a set. With `--archive`, all
  missing builds must be available locally. Sync never looks up the name
  of a previously local package on Hex, even after a manual version edit.
  To move it to Hex, request a different published version explicitly with
  `lmx extension update NAME@VERSION` and omit `--archive`. To switch to
  the same version on Hex, review the public release, remove the local
  selection and add the public pin. This creates a new receipt.
- **Changed file.** Start with `lmx --no-user-extensions`. Inspect the
  reported directory, move the affected cache entry aside and restore
  from the trusted lock. A malformed lock requires a trusted replacement.
- **Different OTP or dependency versions.** Run `lmx extension inventory`.
  If the same archive includes a matching build for this OTP major,
  review and run an ordinary sync to refresh the lock. Otherwise select a
  compatible version. The same locked version must retain its archive hash.
- **Failed update.** The active selection changes only after the whole
  set passes preflight. Staged cache files may remain. On interruption,
  check config and lock together before retrying. If no other sync is
  running, an empty `.sync` guard directory left by a crash can be removed.
- **Resuming.** A transcript never installs code. A package that changed
  existing tools must match the recorded identity, including its digests.
  Restore that version and lock or use an embedding host with an explicit
  replacement tool catalog. A package that only added a tool may be removed.

`lmx explain` runs trusted initialization and reports the active package
identities. Review its local diagnostic paths before sharing. Use
`lmx extension doctor` first. A successful check does not execute scripts,
test callbacks or prove that a service is available.

## Build for publication

Start with [the project generator](first-extension.md). An extension is an
ordinary Mix package. Choose a unique Hex name, use it as the OTP app
and manifest name, and implement `Lemieux.Extension`, `Lemieux.Extension.Routes`
or both. Test initialization with the CLI's string-keyed `config:` map.
Keep credentials and opaque handles out of `describe/1`.

With the package-aware builder, include `lmx` in `package: [files: …]`.
Declare a compatible `:lemieux` requirement. Use `lmx: [requires:
["knowledge", "mcp"]]` in `project/0` for features your extension needs.
Capabilities identify APIs. User consent and service access are separate.

```sh
lmx extension inventory > host.json
mix deps.get --check-locked
mix test --warnings-as-errors
MIX_ENV=prod mix lmx.extension.build --package --host host.json
MIX_ENV=prod mix hex.build
MIX_ENV=prod mix hex.build --unpack
```

If Rebar reports an empty application or Hex finds no files in a checkout
whose path contains brackets, build from a clean copy in a plain directory.
Some build tools interpret those characters as a file pattern.

`--host` is optional. It lets the builder recognize apps present only in
the target release. Without it, the shared set comes from Lemieux's
application tree. Use `--lemieux '~> 1.4'` to state compatibility when
building against a checkout for testing. Replace development path and
Git pins with published dependency requirements before publishing.
The generated `mix bundle` alias also works with 1.4.0's builder for a
project whose only runtime dependency is Lemieux. Switch to the package
builder before adding runtime dependencies.

A package may contain more than one `lmx/otp-MAJOR/` tree. Build each
target with its own toolchain in a clean environment, then combine only
the reviewed directories in one archive. Each tree contains
`extension.json`, `lib/APP/ebin/APP.app`, compiled modules and optional
`lib/APP/priv/` data. The manifest extends the
[compiled directory contract](extensions.md#the-directory) with a
`package` object. For example, a client with no private dependencies can
declare the following.

```json
{
  "name": "lemieux_arcana_client",
  "version": "0.1.0",
  "lemieux": "~> 1.4",
  "requires": {},
  "capabilities": ["knowledge", "mcp"]
}
```

The loader checks extension API and OTP equality, compatible Elixir,
the declared Lemieux range, requested capabilities and exact versions
of shared applications. Other portable runtime dependencies travel with
the package. Conflicting app names or module implementations are refused.
The loader starts no OTP applications. Use a separate host or service for
processes, NIFs and native dependencies.

Review the license, third-party notices, links, files and version. Check
the package on a clean installation using `--archive` before release. The
generated CI runs checks and builds locally. The generated project has
no `mix docs` task. Run `MIX_ENV=prod mix hex.publish package --dry-run`
to check the package alone. Only the maintainer should omit `--dry-run`
to publish the reviewed production tree. For HexDocs, configure ExDoc
and run `mix hex.publish docs` where `mix docs` works.

After publication, install the public pin in a fresh profile. Compare
the digest in `lmx extension info NAME` with the published archive.
If the local archive differs, check its metadata and every file before
using the release. Even a change in metadata order changes the digest.

## Service integrations

- [System One Compaction](https://hex.pm/packages/lemieux_systemone_compaction/0.1.0)
  is a release dependency. It needs no personal pin and sends no conversation
  to a scorer until a provider is configured. Use
  `"disabled_extensions": ["systemone_compaction"]` to omit it.
- [Arcana](https://github.com/houllette/lemieux_arcana) serves a restricted
  collection over MCP to 1.4 clients. Its
  [portable client](https://hex.pm/packages/lemieux_arcana_client/0.1.0)
  uses a personal stdio connection on a knowledge-capable host. First
  [configure the server and authorize both tools](https://github.com/houllette/lemieux_arcana/tree/main/client#grant-access).
  Grant automatic lookup only if the server may receive the task and the
  model may receive cited passages. Then run
  `lmx extension add lemieux_arcana_client@0.1.0` and `lmx extension doctor`.
  PostgreSQL credentials and ingestion stay with the server.
- [Relations Memory](https://github.com/houllette/lemieux_relations_memory)
  provides host-owned keyed storage and graph lookup for Continuity.
  [Remove the former injection hook](agent-memory.md#migrate-a-relations-installation)
  when adopting the adapter. The installed binary needs no graph database.
