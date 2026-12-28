# Lemieux 1.7.0

Standard lmx sessions can browse public sites and verify applications.
Run `lmx browser verify` without a model to check an app and save screenshots
and traces.

## What changed

- Open `/browser` to select Blood or local Chromium, limit origins and set
  timeouts. Blood installs on first authorized use. Pass `--no-browser-install`
  to prevent downloads or `--browser none` to disable browsing.
- Questionnaire answers preserve line breaks in a compact review. Pending
  task confirmations clear on disconnect.
- Recent models survive blank history entries. `lmx log` continues past tool
  calls with missing arguments.
- The standalone client refreshes the LLMDB catalog to 2026.12.3.
  Hex embedders using Astra persistent reasoning still need
  the [ReqLLM override](https://hexdocs.pm/lemieux/1.7.0/providers.html#persistent-reasoning-with-gpt-6-3-astra).

See the [full changelog](https://github.com/houllette/lemieux/blob/v1.7.0/CHANGELOG.md).

## Update from 1.6.0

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
[Verification and installation details](https://github.com/houllette/lemieux/blob/v1.7.0/docs/releases.md)
explain the signature and checksum chain and platform limits.

For an embedding application, use `{:lemieux, "~> 1.7"}`. The library requires
Elixir 1.19 or newer and OTP 27 or newer. The host owns credentials, storage
and policy. See [First embedded agent](https://hexdocs.pm/lemieux/1.7.0/first-embedded-agent.html).

## Trust and experimental scope

`auto` remains the default. Workspace edits run automatically. Commands run
automatically inside an available OS sandbox and ask for approval otherwise.
MCP, web and eval tools ask either way. The installed binary ignores a working
directory's `.env`.
See [the trust model](https://github.com/houllette/lemieux/blob/v1.7.0/SECURITY.md#what-lmx-trusts-by-default).

Windows, browser automation, ACP draft v2 and learning and benchmark APIs
remain experimental.
