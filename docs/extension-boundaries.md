# Which extensions should move out of Lemieux?

For 1.x, keep the public coding recipe and the modules it returns in
`:lemieux`. Move a separately installable tool, adapter or release dependency
when its host can select it without breaking existing callers. Keep a
working offline coding experience in every installed `lmx`.

The independent [Word Count](https://github.com/houllette/lemieux_word_count)
and [Relations Memory](https://github.com/houllette/lemieux_relations_memory)
projects illustrate the difference between a portable tool and a native
storage adapter. Relations provides keyed storage and optional
[relationship lookup](agent-memory.md#migrate-a-relations-installation).
The memory planner and delivery receipt stay in Lemieux.
The release still includes
[System One Compaction](https://hex.pm/packages/lemieux_systemone_compaction/0.1.0)
at an exact Hex version. Its provider configuration remains optional.
A first launch with no personal pins makes no extension registry request.
[Package installation](extension-packages.md) covers adding other extensions.

## What extraction would change

`Lemieux.Extensions.coding/3` returns an ordered keyword list. Applications
delete, replace and interleave these specifications before assembly.
`Lemieux.CLI.Runtime` also supplies workspace, permission, store and
interactive settings, then adds its own entries. For example, continuation
runs before verification and discovery runs after the host filters tools.
Those choices affect which hooks fire and what data can leave a session.

An extension that depends on Lemieux cannot simply become a dependency
of Lemieux itself. That would make a cycle. Moving implementations out
without replacing the dependency would leave existing callers with missing
modules. Making them personal pins would change availability at startup,
the meaning of `--no-user-extensions`, and the position of the extensions
in the recipe. It would also change the arguments to initialization.
For example, `Lemieux.Extensions.Budget.init([])` succeeds, while
`Lemieux.Extensions.Budget.init(config: %{})` rejects the unknown option.
Packaged extensions receive the latter convention.

The three extracted directories already lived outside the source package.
At revision `3bb3acfc`, `MIX_ENV=prod mix hex.build` produced a 2,929,664-byte
archive with no `dist/` or `examples/` entries. Of 7,919,698 uncompressed
bytes under `lib/`, 815,228 were in the 89 files under
`lib/lemieux/extensions/` (about 10%) and 1,322,248 in
`lib/lemieux/cli/` (about 17%). This measures source, not startup time,
release size or memory. Package support adds code to the CLI. The immediate
benefit is independent maintenance and a stable installation path.

## Map of the shipped modules

Run this in a clean development build to update the counts.

```sh
mix run --no-start scripts/extension_boundaries.exs
```

The script groups modules by the first name under `Lemieux.Extensions` and
counts distinct modules outside each family that directly import one of
its functions. It reads the application's compiled BEAM files without
initializing the extensions. The 1.4.0 tag had 29 implementations of
`Lemieux.Extension` here. The addition of `Knowledge` brings that to 30.
A count of zero misses references passed as data, callbacks, pattern matches,
transcript identifiers and downstream applications.

| Families | What has to move with them or stay stable |
| --- | --- |
| ApplyPatch, Budget, Checkpoints, Elixir, EnvironmentContext, FinalResult, Goal, Hooks, Interactive, Writers | Each has zero direct outside callers. Start a future split with a small opt-in tool such as ApplyPatch. Check public options, tool names, policy and lifecycle before moving the others. |
| Planning, Continuation, Workflow, Watches, Verify | Preserve plan updates, stop ordering, job lifetimes and transcript projection. Planning has five direct outside callers and Verify has six. |
| Workspace, Permissions, Capture, Delegation | Keep the host responsible for roots, approvals, retention and child grants. Workspace has 20 outside callers. Permissions and Capture each have seven. |
| AgentMemory, SourceMemory, Knowledge | Share the retrieval contract and evidence types. SourceMemory has nine outside callers. Keep indexing, credentials and external services in their hosts. |
| A2A, A2UI, MCP, MCPDiscovery, Web, SystemOne.Inference | Preserve transport negotiation, explicit grants, tool filtering and provider opt-in. Inference and the separately shipped compactor are different extensions. |
| RepositoryContext, Search | RepositoryContext calls Search. Keep the search interface available to the learning tools too. |

## How to qualify a smaller 2.x library

1. Prototype a minimal runtime containing the loop, transcript, harness,
   extension behaviours and shared data types. Compile the CLI and default
   recipe as downstream consumers. Keep a compatibility package for callers
   who want the full recipe. Verify that the minimal application starts no
   Lemieux processes and includes no registry, UI or database dependency.
2. Move one opt-in extension first. Preserve module and tool identities,
   schemas, option validation and result shapes. Compare the current and
   candidate ordered recipes and `lmx explain` output in a clean home, with
   disabled entries, a custom profile and a named agent.
3. Run the same scripted calls, tool approvals, failure cases and resume
   fixtures through both hosts. In particular, replay transcripts with a
   changed tool policy, a missing package and a replacement tool catalog.
   Require explicit migration for any identity that cannot be preserved.
4. Pin the default set in the distribution, build and test each installed
   platform without Mix, and test offline first launch and recovery. Measure
   source bytes, archive size, startup and resident memory separately before
   deciding whether to split a second family.

A future split needs a compatibility decision and release qualification.
No public coding recipe or default module is removed in 1.x by the package
loader.
