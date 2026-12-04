# Lemieux 1.3.0

Rex can reopen a saved conversation after a terminal restart. Embedding hosts
can experiment with automatic, cited recall across sessions through Relations.

## What changed

- On Unix, `lmx` can report the active transcript to a terminal that supports
  OSC 7577. Rex users can enable restoration with a trust rule. Rex also shows
  when a repository's MCP servers need approval.
- `lmx run` emits valid UTF-8 in both JSON modes when the shell has no locale.
  A missing `--resume` target exits with status 2 before opening the TUI.
  The FAST badge stays in place when the rest of the header scrolls.
- The optional Relations example captures approved messages and tool observations.
  A later session can receive cited evidence from its authorized graph. The host
  controls capture and redaction. The example runs independently of the CLI.
- ACP terminal setup works for fresh installs and reports rejected provider
  credentials. macOS shell commands now use the session provided by ExCmd.

See the [full changelog](https://github.com/houllette/lemieux/blob/v1.3.0/CHANGELOG.md).

## Update from 1.2.2

**Restart on every platform.** The terminal initializes a new resume reporter,
and the standalone runtime includes updated dependencies. Save unsent drafts,
stage the update with `lmx update` or `/update`, then restart and resume with
`lmx -c` or `lmx --resume SESSION`. Existing transcripts, personal config
version 1 and extension API 1 remain compatible.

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
[Verification and installation details](https://github.com/houllette/lemieux/blob/v1.3.0/docs/releases.md)
explain the signature and checksum chain and platform limits.

For an embedding application, use `{:lemieux, "~> 1.3"}`. The library requires
Elixir 1.19 or newer and OTP 27 or newer. The host owns credentials, storage
and policy. See [First embedded agent](https://hexdocs.pm/lemieux/1.3.0/first-embedded-agent.html).

## Trust and experimental scope

`auto` remains the default. Workspace edits run automatically. Commands run
automatically inside an available OS sandbox and ask for approval otherwise.
MCP, web and eval tools ask either way. The installed binary ignores a working
directory's `.env`.
See [the trust model](https://github.com/houllette/lemieux/blob/v1.3.0/SECURITY.md#what-lmx-trusts-by-default).

Windows, browser automation, ACP draft v2 and learning and benchmark APIs
remain experimental.
