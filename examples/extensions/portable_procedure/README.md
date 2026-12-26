# Portable procedure

An owner-supplied native Mix agent loads a typed procedure through Lemieux's
ordinary session and skill tool, writes a verifiable artifact, and restores its
original harness. The offline review uses only `Lemieux.Providers.Scripted`.
The separate receiving extension uses the model and permissions its host
already selected. Installing the dependency starts no Lemieux runtime.

Run the complete review command from the repository root:

```sh
mise exec -- mix run examples/portable_asset.exs --output tmp/portable-asset-review
```

The output directory must be new. An interrupted or failed run keeps its evidence.
The command copies this project's selected source files verbatim, materializes
the procedure data, exports through `Lemieux.Learning.Extension.Export`, and
freezes two builds of the exported package. Each episode executes in a fresh
consumer process with its own session. The adapted episode reads the skill
instructions and `references/rules.json` through the actual skill tool before
constructing its write call. An owner-side observer checks the complete
results against the request that produced the write and its active snapshot.
Changing or withholding the policy changes the observed outcome.
The command also creates a fresh Mix consumer with the exported project as a
path dependency, resolves against the checkout's lock, compiles and runs it,
and compares its installed result and asset identity with the frozen run.
Dependency resolution can use Hex. No step calls a hosted model.

The command above builds dependencies from scratch. For repeated local tests,
run it with `MIX_ENV=test` and append `--reuse-dependencies` with a new output
directory. The consumer resolves its own dependencies first. It can reuse
compiled Hex packages and Git dependencies pinned to a full commit when
the lock entries match exactly. Lemieux and the exported procedure always
build in the new consumer. Inspect `consumer/timings.json` for the reused
applications and time spent in each step.

| Episode | Normalized records | Scripted requests | Active procedure |
| --- | --- | ---: | --- |
| Original harness | `["alpha","beta"]` | 2 | None |
| Approved procedure | `["alpha","","beta"]` | 4 | Exact exported asset ID/digest |
| Original harness after undo | `["alpha","beta"]` | 2 | None |

`review.json` binds the exact driver, package inventory, frozen builds, observed
asset identity, artifacts, request counts and rollback checks. Inspect `package/`
for the installable native source and `before/`, `applied/`, `after-undo/` for
the actual files. `consumer/installed.json` and its command logs retain the
fresh installation evidence, resolved lock digest and runtime versions, including
the absence of an application callback on the library and native example.
Reassembling the original harness removes the adaptation;
it does not undo files a completed task already wrote.

The source template is under `procedure/`. The runtime tree under
`priv/learned/` is created inside the output project, so no generated asset,
approval or session history is committed to this example. The native manifest
declares every runtime file and its transitive dependencies.

## Install the exported native project

Use a fresh consumer with a path dependency on the emitted `package` directory:

```elixir
defp deps do
  [{:portable_procedure, path: "/absolute/path/to/portable-asset-review/package"}]
end
```

This example requires the current checkout. Set
`LEMIEUX_EXTENSION_BASE` to the checkout's absolute path before `mix deps.get`.
The exported `mix.exs` is owner-supplied source and reads that host input; the
package contains no compiled dependencies or credentials.

Pass a scripted profile with model `test:portable-procedure`, tools
`["read", "write"]`, and options `enabled: true` and `asset_sha256` matching
the retained review report (JSON keys are strings). `PortableProcedure.configure/1`
validates the installed source against the current host context before its
explicit, example-only digest approval. `Lemieux.Agent.run/3` then accepts a
workspace containing `records.json` and the returned runtime options. Override
`sessions_dir:` with storage owned by that invocation. See the
[embedding/export contract](../../../docs/harness-learning.md#typed-candidates-and-portable-exports)
for supplying a live host's own approval rather than this offline example policy.

## Rehearse a local lmx installation

Use only the owner-written source you have reviewed. Loading a native
extension runs code with your user privileges. Keep the receiving profile
and workspace disposable. Record the existing config, lock and output of
`lmx explain` before installing. Use the same Elixir, OTP and Lemieux
versions for review and the receiving host.

From the checkout, inspect `review.json` and set `REVIEW_SHA` to its
reviewed `sha256` field. Keep that pin separately. Both commands below
operate offline with respect to models.

```sh
lmx extension inventory > tmp/receiving-host.json
mix run --no-start examples/portable_archive.exs \
  --review tmp/portable-asset-review --sha256 "$REVIEW_SHA" \
  --host tmp/receiving-host.json --output tmp/portable-archive
```

The archive builder checks the frozen sources, both builds, installed Mix
consumer, lock and observer. It compares the distributed BEAM chunks with
the exercised consumer, checks every source and bundle file in the resulting
Hex tarball, then installs into a private verification cache. A changed pin
or incompatible host stops the rehearsal. Keep the failed directory for
inspection. Compare `archive.json` with the tarball and the receiving host
inventory before loading anything.

Use a new shell and a fresh directory outside the workspace. Set `LMX_HOME`,
`LMX_CONFIG`, `LMX_EXTENSIONS_DIR` and `LMX_SESSIONS_DIR` to dedicated
locations. Configure only the intended local model and its loopback endpoint.
Set `RECEIVING_MODEL` to its exact provider-qualified name and `WORKSPACE`
to the absolute path of the empty receiving workspace. From the checkout
compute the candidate identity without activating it.

```sh
mix run --no-start \
  -r examples/extensions/portable_procedure/lib/portable_procedure.ex \
  -r examples/extensions/portable_procedure/lib/receiver.ex -e '
  {:ok, review} = PortableProcedure.Receiver.review(
    "tmp/portable-archive/project/priv/learned",
    System.fetch_env!("RECEIVING_MODEL"), System.fetch_env!("WORKSPACE"))
  IO.puts(JSON.encode!(review))'

lmx extension add portable_procedure@0.1.0 \
  --archive tmp/portable-archive/portable_procedure-0.1.0.tar
lmx extension info portable_procedure
lmx extension doctor
```

Check that the lock's archive and bundle hashes agree with `archive.json`.
Compare the candidate's `source_sha256` with the original `asset_sha256`.
Review the new binding separately. In the disposable config, under
`extension_options.portable_procedure`, supply `model`, `workspace_sha256`
and `source_sha256` from that review. Set `approved_sha256` to the **new**
`asset_sha256` only after approving this scope. A missing or copied source
approval fails initialization. A changed model, workspace or missing tool
denies the request. The receiver grants no new permissions.

Run `lmx explain` inside `$WORKSPACE`. Verify the package hashes, active
`PortableProcedure.Receiver` and enabled `skill` tool. A model run is a
separate decision. The [local trial](../../../docs/qualification/2026-12-15-local-learning/README.md)
records the trigger, withheld and unrelated controls, extra reads, actual
write and removal. Check the active asset in the session's harness snapshot.
Use `Lemieux.Store.read/2` to expand stored references before auditing
request and tool-result digests.

Remove with `lmx extension remove portable_procedure`. Remove the temporary
options and restore the saved config and lock. Verify both files, run
`lmx extension doctor` and compare `lmx explain` with the original selection.
Recheck the same input in a fresh session. Removal leaves the cache and
previously written files intact. See [extension packages](../../../docs/extension-packages.md)
for interrupted changes and recovery.

## Qualification and review

The package and report remain **unassessed**. The deterministic baseline is
deliberately missing the empty-record rule; this demonstrates dataflow and
packaging mechanics, not learned efficacy, statistical independence, model
transfer or automatic promotion. The root confirmation regression separately
exercises the sealed comparison and qualified export APIs with explicit fixture
evidence. No fixture receipt is presented as real release evidence here.

The command reports every missing CodeGate category, including microVM and
held-out evidence. It never manufactures passing gates or reviewer approval.
A qualified native export still needs the existing independent confirmation
workflow plus complete byte-bound CodeGate evidence and human review. A real
host obtains fresh scope, runtime, permission and approval inputs on each use.
The source's checksums grant no authority.

Run the example's own gate from the root:

```sh
scripts/check_example.sh portable_procedure
```

The root suite also executes the documented review command, verifies its report
and package, and checks that rerunning into the same directory preserves the
original evidence. The full local gate is `mix precommit.full`.

Example code is Apache-2.0 licensed, like Lemieux; its [LICENSE](LICENSE)
is included in the exported native package.
