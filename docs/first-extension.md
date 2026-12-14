# Your first extension

An extension packages changes to a session's harness: its prompt, tools,
hooks or strategies. It is trusted Elixir code. You do not need model tuning,
benchmarks, a plugin marketplace or a new agent loop to write one.

If you are deciding between saved settings, instructions, hooks and code,
start with [Customizing Lemieux](customization.md). This tutorial takes the
native-code path and adds a tool you can test without a provider key.

The `lmx` terminal UI includes `/create-extension` for guided implementation
with its usual coding tools. Open `lmx` (or `mise exec -- mix lmx` from a
source checkout), then type `/create-extension Add a tool that ...`. It also
includes `/evaluate-extension` for a bounded comparison once the code works.
These skills do not change the selected model or the session's budget, and
personal or project skills with the same names override the bundled ones.

## Choose the smallest seam

| Your change | Use |
| --- | --- |
| A capability the model can call | `Lemieux.Tool` |
| Approve, deny or observe execution | [Hooks](hooks.md) |
| Package prompt, tools and policy together | `Lemieux.Extension` |
| Store supported session settings as JSON | `Lemieux.Extension.Profile` |
| Own a multi-stage task | `Lemieux.Agent` (experimental) |
| Reusable model instructions | An Agent Skill |

Profiles are data; tools and extensions are code. An agent owns a whole task,
and that API is experimental: it is outside the stable public API. Plugin bundles
are a separate format, from the Claude Code ecosystem. See the
[extension reference](extensions.md).

## Start a project

First run `lmx extension catalog`. It lists the defaults, the small
[Word Count example](https://github.com/houllette/lemieux_word_count)
and optional integrations. The following commands use the package-aware
client. If yours lacks `lmx extension inventory`, [use the 1.4
workflow](#using-lmx-140).

With Elixir and Mix installed, generate a project in an empty directory.

```sh
lmx extension new lemieux_greeting --project
cd lemieux_greeting
mix deps.get
mix test
```

Open `lib/lemieux_greeting.ex`. The generated extension appends a prompt
note. Its test assembles a harness twice, once with keyword options and
once with the JSON map received from lmx. Change the note, run `mix test`
again and commit `mix.lock`. The included GitHub workflow tests and builds
the package. Choose a license before distributing your work.

## Run the complete example

To see how to add a tool, open a second directory and use the complete
[Word Count project](https://github.com/houllette/lemieux_word_count).
Review its [source](https://github.com/houllette/lemieux_word_count/blob/main/lib/lemieux_word_count.ex)
before running it.

```sh
git clone https://github.com/houllette/lemieux_word_count.git
cd lemieux_word_count
mix deps.get --check-locked
mix test
```

`LemieuxWordCount.WordCount` supplies the tool's name, description,
schema and deterministic `run/2`. `LemieuxWordCount` adds the tool and a
note while preserving the existing prompt and tools. Its tests drive an
agent with `Lemieux.Providers.Scripted`. Try the same extension in an
Elixir host that depends on the package.

```elixir
{:ok, harness} =
  Lemieux.Harness.assemble(Lemieux.Harness.new(), [
    {LemieuxWordCount, note: "Use word_count to check the length."}
  ])
```

Pass `harness: harness` to `Lemieux.start_session/1`.

## Install into lmx

To try [the published package](https://hex.pm/packages/lemieux_word_count/0.1.0),
run these commands from any directory.

```sh
lmx extension add lemieux_word_count@0.1.0
lmx extension info lemieux_word_count
lmx extension doctor
lmx explain --no-project-mcp --no-delegate
```

`doctor` verifies files without running the extension. `explain` runs its
initialization and shows `word_count` in the catalog without calling a
model. To customize the prompt, merge this entry into your personal
`~/.lmx/config.json`. The install command has already saved the pin.

```json
{
  "extension_options": {
    "lemieux_word_count": {"note": "Use word_count for exact counts."}
  }
}
```

To test your own generated project before publishing, run these commands
inside `lemieux_greeting`.

```sh
MIX_ENV=prod mix bundle
MIX_ENV=prod mix hex.build
lmx extension add lemieux_greeting@0.1.0 --archive lemieux_greeting-0.1.0.tar
lmx extension doctor
```

See [Extension packages](extension-packages.md)
for the host inventory, version checks, publication and locked restores.

### Using lmx 1.4.0

With the released 1.4.0 CLI, use the same Word Count source and tests.
Build directly into your personal extensions directory.

```sh
mix lmx.extension.build --name word_count
lmx explain --extension word_count --no-project-mcp --no-delegate
```

Save `"extensions": ["word_count"]` to load it each time. Set options under
`extension_options.word_count`. From a Lemieux source checkout, use
`mix lmx` in place of `lmx`. A bundle can also live elsewhere and load via
`--extension-dir PATH`. Do not select both the local bundle and the
package in one session.

### A script extension instead

An extension small enough for one file needs no Mix project and no rebuild
after an upgrade. `lmx extension new NAME` writes a directory with an
`extension.json` and one `.exs` file, which the running `lmx` compiles when it
loads it. Its manifest names only the Lemieux it was written for, as a version
(`"1.4.0"`, meaning that release line) or a requirement:

```json
{"schema_version": 1, "name": "planning", "module": "LemieuxPlanningExample",
 "script": "planning.exs", "versions": {"lemieux": "~> 1.4"}}
```

[`examples/extensions/planning`](https://github.com/houllette/lemieux/blob/main/examples/extensions/planning/README.md)
is one. It adds `plan_order`, a deterministic tool that puts steps with
dependencies in an order that works, and touches no files, network or model.
`lmx explain --extension-dir examples/extensions/planning` lists it without a
model call, and `lmx --extension-dir examples/extensions/planning` opens the
terminal UI with it. The example adds a tool `lmx` does not already have,
deliberately: two tools with the same name stop a session before its first
request.

For a capability that already exists as a service, an MCP server needs no
Elixir at all. For somewhere new to send a session's requests — a gateway or
a server of your own — a script can register a **model route** instead of
shaping the harness; [Adding a model route](extensions.md#adding-a-model-route)
and the [`relay` example](https://github.com/houllette/lemieux/blob/main/examples/extensions/relay/README.md)
show that form.

## Resume, remove and upgrade

`lmx --resume SESSION` reconstructs the session using your current
extensions. Use `lmx extension remove lemieux_word_count` to remove a
package. For a local script or directory, remove its name from your
personal config. A transforming extension can be required to
rebuild a resumed tool catalog; `--no-user-extensions` is for recovering a
startup, not a way around that requirement. See the
[upgrade guide](support.md#upgrading-lemieux-and-extensions).

`extension.json` is the manifest of a **loadable CLI bundle**.
`lemieux-extension.json` is an **export and evaluation source** manifest and
cannot be passed to the CLI loader. Word Count only needs the former,
which the build command writes. Dependencies with native code need a custom
host build.

## Add more behaviour

[Extension recipes](extensions.md#extension-recipes) covers wrapping a tool,
policy hooks and supervised dependencies.
[Agent development and tuning](agent-extensions.md) is an experimental next
step once you understand the implementation and its tests.
