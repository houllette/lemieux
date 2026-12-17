# Lemieux 1.6.0

Lemieux uses less memory with many concurrent sessions. The terminal adds a
searchable MCP prompt picker, clearer tool and token status, and model
discovery for Baseten and configured OpenAI-compatible servers.

## What changed

- Idle sessions and memory stores shrink their heaps. Queued turns are copied
  when a worker slot opens, and large transcripts are read in chunks.
  Embedders can set `hibernate_after: :infinity` to disable session hibernation.
- Open `/prompts` to find an MCP prompt and fill its arguments before
  submitting. The terminal shows the running shell command and keeps
  scrollback steady while displaying partial costs and cumulative token usage.
- Full auto lets file tools reach sibling projects under the starting
  directory's parent. An explicit sandbox still sets the boundary. Use
  `auto` for workspace-only file tools.
- A2A 1.0.1 adds HTTP+JSON and gRPC, signed agent cards, tenant-aware
  discovery and push notifications. Send `A2A-Version: 1.0` on requests.
  Embedded binary gRPC requires the optional Protobuf dependency.
- The standalone client includes the December LLMDB catalog refresh and
  updates ReqLLM. Hex embedders using Astra persistent reasoning still need
  the [ReqLLM override](https://hexdocs.pm/lemieux/1.6.0/providers.html#persistent-reasoning-with-gpt-6-3-astra).

See the [full changelog](https://github.com/houllette/lemieux/blob/v1.6.0/CHANGELOG.md).

## Update from 1.5.0

Restart on every platform. Save unsent drafts. On macOS and Linux, stage
with `lmx update` or `/update`. On Windows, install the new archive manually.
Restart and resume with `lmx -c` or `lmx --resume SESSION`.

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
[Verification and installation details](https://github.com/houllette/lemieux/blob/v1.6.0/docs/releases.md)
explain the signature and checksum chain and platform limits.

For an embedding application, use `{:lemieux, "~> 1.6"}`. The library requires
Elixir 1.19 or newer and OTP 27 or newer. The host owns credentials, storage
and policy. See [First embedded agent](https://hexdocs.pm/lemieux/1.6.0/first-embedded-agent.html).

## Trust and experimental scope

`auto` remains the default. Workspace edits run automatically. Commands run
automatically inside an available OS sandbox and ask for approval otherwise.
MCP, web and eval tools ask either way. The installed binary ignores a working
directory's `.env`.
See [the trust model](https://github.com/houllette/lemieux/blob/v1.6.0/SECURITY.md#what-lmx-trusts-by-default).

Windows, browser automation, ACP draft v2 and learning and benchmark APIs
remain experimental.
