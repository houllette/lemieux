# Lemieux 1.5.0

Choose persistent reasoning on GPT-6.3 Astra, search decisions from your
session and install pinned extensions from Hex.

## What changed

- For GPT-6.3 Astra, enter `/provider openai`, `/model gpt-6.3-astra` and
  `/effort persistent`. Use `/effort default` to switch it off. This
  [OpenAI Responses mode](https://hexdocs.pm/lemieux/1.5.0/providers.html#persistent-reasoning-with-gpt-6-3-astra)
  can use more tokens. It requires direct OpenAI access. The standalone
  client includes the updated ReqLLM revision. Hex embedders can use the
  Git override in the guide until ReqLLM publishes it.
- New standard interactive sessions use [session memory](https://hexdocs.pm/lemieux/1.5.0/agent-memory.html).
  Find a decision with `/agent-memory search session QUERY`. Pass
  `--agent-memory off` to opt out. Headless runs still default to off.
  Project storage, automatic recall and embeddings each require an explicit choice.
- Explore [extension packages](https://hexdocs.pm/lemieux/1.5.0/extension-packages.html)
  with `lmx extension catalog`. Install a reviewed version with
  `lmx extension add NAME@VERSION` and check it with `lmx extension doctor`.
- Configure [Codex Pooler](https://hexdocs.pm/lemieux/1.5.0/providers.html#use-codex-pooler)
  to discover models and stream tool calls through your pool.

See the [full changelog](https://github.com/houllette/lemieux/blob/v1.5.0/CHANGELOG.md).

## Update from 1.4.0

**Restart on every platform.** Save unsent drafts. Rename any extension
route named `codex_pooler` before updating because the client now uses
that name. On macOS and Linux, stage with `lmx update` or `/update`. On
Windows, install manually. Restart and resume with `lmx -c` or
`lmx --resume SESSION`. Existing sessions without memory keep that choice.
If you still use 1.4.0, keep its config separate from new package pins.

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
[Verification and installation details](https://github.com/houllette/lemieux/blob/v1.5.0/docs/releases.md)
explain the signature and checksum chain and platform limits.

For an embedding application, use `{:lemieux, "~> 1.5"}`. The library requires
Elixir 1.19 or newer and OTP 27 or newer. The host owns credentials, storage
and policy. See [First embedded agent](https://hexdocs.pm/lemieux/1.5.0/first-embedded-agent.html).

## Trust and experimental scope

`auto` remains the default. Workspace edits run automatically. Commands run
automatically inside an available OS sandbox and ask for approval otherwise.
MCP, web and eval tools ask either way. The installed binary ignores a working
directory's `.env`.
See [the trust model](https://github.com/houllette/lemieux/blob/v1.5.0/SECURITY.md#what-lmx-trusts-by-default).

Windows, browser automation, ACP draft v2 and learning and benchmark APIs
remain experimental.
