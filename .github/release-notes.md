# Lemieux 1.4.0

You can now give a recurring task its own agent directory and check the
answer against a JSON schema. To carry a decision into the next run,
enable project memory and name the key the agent needs.

## What changed

- Inspect an agent offline with `lmx explain --agent DIR`. Run it with
  `lmx run --agent DIR --output-format json -`. Elixir hosts can also bind
  a conversation to an inbox or thread. The host controls delivery and
  approvals. [Reusable agents](https://hexdocs.pm/lemieux/1.4.0/reusable-agents.html)
  are experimental.
- [Agent memory](https://hexdocs.pm/lemieux/1.4.0/agent-memory.html) is off by
  default. Use `--agent-memory session` for one conversation or
  `--agent-memory project` for decisions that should survive across runs.
  Review saved project decisions with `lmx agent-memory list`.
- System One inference runs locally by default to shorten repeated lines in
  file reads and suggest relevant MCP tools. Set
  `"systemone_inference": {"mode": "off"}` to disable it. Choosing a shared
  `systemone_provider` also enables eligible inference requests to that provider.
- Prompt caching keeps more of the conversation reusable on supported APIs.
  The `/context` report shows estimated savings when prices are available.
  Compaction stops on billing and quota failures.
- Resuming with a new job limit preserves the other limits. File searches
  warn when results are incomplete. ACP setup accepts Zed's appended arguments.

See the [full changelog](https://github.com/houllette/lemieux/blob/v1.4.0/CHANGELOG.md).

## Update from 1.3.0

**Restart on every platform.** New modules, session state and provider
dependencies require a fresh process. Save unsent drafts. On macOS and
Linux, stage with `lmx update` or `/update`. On Windows, install manually.
Restart and resume with `lmx -c` or `lmx --resume SESSION`. Existing
transcripts, personal config version 1 and extension API 1 remain compatible.

## Install

On macOS or Linux:

```sh
curl -fsSL https://github.com/houllette/lemieux/releases/latest/download/install.sh | sh
```

The installer needs curl and Python 3.8 or newer, verifies signatures and
checksums, and installs per user under `~/.local`. Add `~/.local/bin` to PATH.

| Platform | Support |
| --- | --- |
| macOS, Apple Silicon and Intel | macOS 15 or later. Use the installer for the unsigned archives. |
| Linux x86-64 | glibc 2.34 or newer, CA certificates, `awk` and `libgcc_s` |
| Windows x86-64 | Experimental. Unpack the archive manually and use Git Bash. |
| Linux arm64 or musl | Use a source checkout. |

The release-signing public key is `X7aGNLOgOV+bz13CuG4x4AVnhKmsPIH8eYvBrajsiG8=`.
[Verification and installation details](https://github.com/houllette/lemieux/blob/v1.4.0/docs/releases.md)
explain the signature and checksum chain and platform limits.

For an embedding application, use `{:lemieux, "~> 1.4"}`. The library requires
Elixir 1.19 or newer and OTP 27 or newer. The host owns credentials, storage
and policy. See [First embedded agent](https://hexdocs.pm/lemieux/1.4.0/first-embedded-agent.html).

## Trust and experimental scope

`auto` remains the default. Workspace edits run automatically. Commands run
automatically inside an available OS sandbox and ask for approval otherwise.
MCP, web and eval tools ask either way. The installed binary ignores a working
directory's `.env`.
See [the trust model](https://github.com/houllette/lemieux/blob/v1.4.0/SECURITY.md#what-lmx-trusts-by-default).

Windows, browser automation, ACP draft v2 and learning and benchmark APIs
remain experimental.
