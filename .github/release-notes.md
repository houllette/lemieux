# Lemieux 1.7.1

Shortened links in terminal tables now open the full destination. In Zed,
you can create files, review commands before approval and reopen threads
in another agent process. Existing sessions need no migration.

## What changed

- When a Markdown table shortens a link, clicking its label, URL or
  ellipsis opens the full destination, including the query and fragment.
- Zed can create a new file when the editor returns an empty buffer for a
  missing path. Replacing an existing empty file still requires a read.
- ACP approval titles show the shell command or file path so you can
  review it before granting permission.
- Closing a thread releases its watch journal. Another agent process can
  reopen the thread and resume pending watches while the original process
  keeps serving other threads.

See the [full changelog](https://github.com/houllette/lemieux/blob/v1.7.1/CHANGELOG.md).

## Update from 1.7.0

Restart on every platform. Save unsent drafts. On macOS and Linux, stage
with `lmx update` or `/update`. On Windows, install the new archive manually.
Restart and resume with `lmx -c` or `lmx --resume SESSION`.
In Zed, finish active turns and stop the old agent process before reopening
a thread.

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
[Verification and installation details](https://github.com/houllette/lemieux/blob/v1.7.1/docs/releases.md)
explain the signature and checksum chain and platform limits.

For an embedding application, use `{:lemieux, "~> 1.7"}`. The library requires
Elixir 1.19 or newer and OTP 27 or newer. The host owns credentials, storage
and policy. See [First embedded agent](https://hexdocs.pm/lemieux/1.7.1/first-embedded-agent.html).
For persistent reasoning with GPT-6.3 Astra, see the
[ReqLLM override](https://hexdocs.pm/lemieux/1.7.1/providers.html#persistent-reasoning-with-gpt-6-3-astra).

## Trust and experimental scope

`auto` remains the default. Workspace edits run automatically. Commands run
automatically inside an available OS sandbox and ask for approval otherwise.
MCP, web and eval tools ask either way. The installed binary ignores a working
directory's `.env`.
See [the trust model](https://github.com/houllette/lemieux/blob/v1.7.1/SECURITY.md#what-lmx-trusts-by-default).

Windows, browser automation, ACP draft v2 and learning and benchmark APIs
remain experimental.
