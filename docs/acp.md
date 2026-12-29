# Editor connections with ACP

Configure an ACP editor to launch `lmx` with `args: ["acp"]`. Existing CLI
options, credentials, permission rules, sandbox selection and budgets apply.
The adapter starts native Lemieux sessions; the editor does not get a second
execution policy. To use a checkout, compile first, then launch
`mix lmx acp`. Mix compilation output is not protocol traffic.

## Use Lemieux in Zed

Install `lmx`, then open Zed's Agent Settings → External Agents → Add Agent →
Add Custom Agent. Merge this entry into your user settings, replacing the
command with your installed launcher's absolute path:

```json
{
  "agent_servers": {
    "Lemieux": {
      "type": "custom",
      "command": "/absolute/path/to/lmx",
      "args": ["acp"],
      "env": {}
    }
  }
}
```

Select **Lemieux** from the Agent Panel's new-thread menu. Zed starts the
process and supplies the project's working directory through ACP. An absolute
command path avoids depending on the environment a GUI launch inherits.

Run `lmx acp setup` in a terminal to choose a model and, when needed, save a
provider key. Setup exits after saving and makes no model request. It uses the
same private configuration writer as the terminal UI. Editors advertising
terminal authentication can offer this setup inside their own terminal.
The editor appends `setup` to the configured ACP arguments, retaining flags
such as `--config`. Packaged Unix launchers also support the earlier v1
`_meta["terminal-auth"]` capability with a complete terminal task.
After setup, a new session reloads the configuration.
Create an explicitly selected config file before setup. A private JSON file
containing `{}` is enough to start.

Credentials and defaults belong to [Lemieux's configuration](configuration.md),
normally `~/.lmx/config.json`, or the process environment. Zed's saved provider
credentials do not automatically configure Lemieux. The installed binary
reads no `.env` file. Separate named entries can select different configurations
with `"args": ["acp", "--config", "/absolute/path/to/config.json"]`.

For a source checkout, compile before connecting an editor. A launcher script
should change to the checkout and execute `mix lmx "$@"`; keep the editor's
arguments as `["acp"]` so terminal setup runs `mix lmx acp setup`.
Keep compilation output off stdout. Recompiling the same build while
an editor starts it can temporarily remove a beam. Use a separate build for
interactive qualification or wait for compilation to finish before reconnecting.

Zed's supported installation paths and configuration are documented in
[External Agents](https://zed.dev/docs/ai/external-agents). Public distribution
uses the ACP Registry; agent-server extensions are deprecated.

### Troubleshooting

- Agent missing from the menu: check that the entry is in the running Zed
  instance's user settings. A second macOS launch can reuse the existing
  application even when a different data directory was requested.
- Process fails to start: check the absolute executable path, its permissions,
  and `lmx help acp` in your terminal. For source runs, finish compilation first.
- Missing credentials: run `lmx acp setup` with the same `--config` flags as
  the editor entry, or supply credentials in the agent process's environment.
- If the provider rejects a credential, replace the saved key or environment
  variable and start a new thread. Setup reuses an existing credential.
- Wrong files or working directory: open the intended project in Zed. A loaded
  session must match its recorded absolute working directory.
- On 1.7.0, if another editor cannot reopen a closed thread, finish any
  other active work and exit the original agent process before retrying.
  Its watch journal can remain locked after the transcript closes. Leave
  the lock files in place.
- If an approval shows only `bash`, `edit` or `write`, reject it unless
  you can verify the command or target. Starting with 1.7.1, these titles
  include the command or path.
- Protocol errors: run `dev: open acp logs` in Zed and check the negotiated
  version. Record the Zed/lmx versions and OS/architecture when reporting a
  problem, and remove credentials and private source from shared logs.

The transport is newline-delimited JSON-RPC 2.0 on stdin/stdout. stdout is
reserved for packets. Each input frame is limited to 1 MiB; a connection owns at
most 16 open sessions. EOF cancels work, closes sessions and releases their
transcript locks. A partial frame at EOF is discarded.

## Supported contract

The implementation follows the upstream
[ACP schemas](https://github.com/agentclientprotocol/agent-client-protocol/tree/main/schema).
Initialization negotiates version 1 or 2; v2 remains a draft. Higher versions
negotiate down to 2, version 0 receives an unsupported-version error, and
malformed versions are rejected. Terminal setup is advertised only when the
client supports terminal authentication and the host uses a configuration file.

| Operation | Behavior |
| --- | --- |
| `session/new` | Requires an existing absolute `cwd`; connects explicitly supplied stdio MCP servers. |
| `session/list` | Reads durable user conversations, 50 per page; optional `cwd` filter and opaque cursor. |
| `session/load` (v1) | Loads a closed session or reuses an idle attached session; replays retained conversation before replying. |
| `session/resume` | Reopens a closed session under current host authority or reuses an idle attached one, with matching `cwd` and MCP configuration. Version 2 replays only for `replayFrom: {type: "start"}` and supplies current state before replying. |
| `session/prompt` | Accepts text and resource links; unsupported content is rejected before a model request. Resource links become named references for the model, without an automatic external fetch. |
| `session/update` | Streams text/thinking and tool activity. Version 2 also sends message replacement and foreground state updates. |
| `session/request_permission` | Parks an actual tool call. Only a correlated `allow_once` response authorizes it. Rejection, malformed responses and cancellation grant nothing. |
| `session/cancel` / `session/close` | Cancels work and discards late permission replies. Close also releases the transcript lock and, since 1.7.1, the thread's watch journal. |
| `session/set_config_option` | Changes an offered model or reasoning setting through the native session API. Session setup returns `configOptions`; changes emit `config_option_update`. Busy or unsupported changes are rejected. |
| `elicitation/create` | Requests a form for native questions when the client advertises form support. Missing, declined or cancelled responses grant no consent. |
| `fs/read_text_file` / `fs/write_text_file` (v1) | Uses advertised client methods for text access inside the existing host filesystem policy. |

Version 1 holds the prompt response until completion and returns `stopReason`.
Version 2 replies with the persisted user `messageId` when accepted, echoes
that message, and reports completion with `state_update: idle`. Clients must
use their negotiated version's lifecycle. There is no automatic retry of a
prompt that failed. Version 1 rejects busy prompts. Version 2 holds up to 16
additional prompts until current work ends, replies only after insertion, and
cancels uninserted prompts when the foreground work is cancelled.

Tool updates include kinds, file locations, execution states and readable
results. File-tool writes report diffs when both sides fit within 64 KiB of
valid text. Shell-command edits are outside this diff capture.

### Editor filesystem behavior

For v1 clients advertising filesystem support, native file tools can read
unsaved editor text and write through the editor. The existing sandbox remains
outside the adapter: hidden paths, read-only restrictions, symlink confinement,
and normal tool approvals still apply. A failed editor operation is returned
as an error; it is never retried as a local disk write.

Existing UTF-8 text files up to 512 KiB use client reads. The editor can
also supply unsaved text before a file exists on disk. Zed can return an
empty buffer for a missing path. Since 1.7.1, an empty buffer counts as
missing only if the local path is absent. An existing empty file still
needs a read before replacement. Directory, binary and larger-file reads
retain the local behavior, including streaming for large files.

New writes use the client when write support is advertised. Hosts with a
custom environment keep it. Draft v2 tools use the host environment.

The adapter does not advertise images, audio, embedded resource contents,
HTTP/SSE MCP transport, additional roots, client terminal delegation, or session
deletion. Shell tools run through the host environment. Unsupported replay cursors are
rejected. This is protocol qualification with local fixtures; individual
editor releases still need interactive testing before claiming compatibility.

## Optional Lemieux extensions

Version 1 initialization advertises `_meta.lemieux`; version 2 uses the
namespaced key `_meta["com.github.houllette.lemieux/capabilities"]`.
Both describe `question`, `steer`, `fork` and `configure`. To receive legacy
questions, the client sets `capabilities._meta.lemieux.question: true`
(version 1: `clientCapabilities`). The agent sends a JSON-RPC request named
`_lemieux/question` containing `sessionId` and the native questionnaire. The
client returns `{answer: "text"}` or the structured questionnaire answer.
Standard form elicitation takes precedence when supported. Unsupported clients
receive no question request; the tool records that no
answer was provided, rather than waiting forever or inventing consent.

`_lemieux/steer` takes `{sessionId, text}` and uses the public steering seam.
These are namespaced extensions, not standard ACP methods. Use
`session/cancel` to interrupt a turn.

`_lemieux/fork` takes `{sessionId, atSeq?}` on an idle session and returns the
new `sessionId`, using the transcript's safe-boundary checks. The fork retains
history and restrictions but mounts current host authority. No tool is replayed.
`_lemieux/configure` takes `{sessionId, model}` or `{sessionId,
reasoningEffort}` (one setting per request). Public session validation rejects
busy or unsupported changes; permissions and budgets cannot be widened through
this endpoint. Standard `configOptions` also expose model and reasoning choices.

## Offline editor and protocol qualification

The test fixture drives the real session loop with `Lemieux.Providers.Scripted`.
It makes no hosted model request. Compile it before attaching an editor:

```sh
MIX_ENV=test mix compile --warnings-as-errors
```

Configure an editor to run `mix` from the checkout with arguments
`["run", "--no-compile", "--no-deps-check", "test/fixtures/acp_agent.exs"]`,
`MIX_ENV=test`, and `LMX_ACP_TEST_SESSIONS` naming a disposable transcript
directory. A wrapper should change to the checkout before invoking Mix.
Use a separate compiled build if developing while the fixture is open.

The fixture accepts these prompts:

| Prompt | Behavior |
| --- | --- |
| `hello` | Streams a fixed response. |
| `lmx-acp:read` | Reads `example.txt`. |
| `lmx-acp:edit` | Replaces `before` with `after` in `example.txt`, through normal approval. |
| `lmx-acp:write` | Creates `created.txt`. |
| `lmx-acp:shell` | Runs a fixed `printf` command through normal approval. |
| `lmx-acp:question` | Asks a native question. |
| `lmx-acp:wait` | Holds a response for cancellation testing. |

Create `example.txt` containing `before` in a disposable workspace. Record the
editor/lmx versions, negotiated protocol and platform while checking:

1. Agent discovery, startup, streaming, and model/reasoning selectors.
2. File reads, unsaved text reads where supported, edits and displayed diffs.
3. Approval and rejection, including proof that rejection leaves files alone.
4. Questions, cancellation during work, and late permission/filesystem replies.
5. Thread restoration, editor restart, history import and transcript locks.
6. Resource links and configured stdio MCP forwarding.
7. Disconnect cleanup and useful startup/protocol errors.

For independent protocol checks, the experimental
[ACP TCK](https://agentclientprotocol.com/libraries/testing) can launch the same
fixture. Pin the TCK revision; a passing run is not official ACP certification:

```sh
acp_sessions="$(mktemp -d)"
LMX_ACP_TEST_SESSIONS="$acp_sessions" uvx \
  --from git+https://github.com/agentclientprotocol/acp-tck@f050441441ca4faafd1d4e58761125304d06743d \
  acp-tck --cancel-prompt __lmx_acp_wait__ --report-json /tmp/lmx-acp-v1.json \
  -- env MIX_ENV=test mix run --no-compile --no-deps-check test/fixtures/acp_agent.exs
```

Repeat with `--protocol-version 2` for the draft contract. Review failed,
skipped and unexercised requirements separately. Keep reports outside the
repository. Packaged release qualification also runs provider-free ACP
handshakes through the real launcher in `test/release_stdin_smoke.py`.

### Qualification results for the v1.2.2 review

| lmx build | Client and platform | Result |
| --- | --- | --- |
| Integration PR #197 source fixture | Zed 1.28.1, macOS arm64, ACP v1 | Interactive edit approval, diffs and question forms. [PR #197](https://github.com/houllette/lemieux/pull/197) |
| Signed v1.2.1 archive, commit `29e456ebfff53673e9f6f7baf7d1cb00fd159db1` | Automated stdio client and terminal, macOS 27.2.1 arm64, ACP v1 | Workspace paths, streaming, selectors and persistence, file tools and diffs, approvals, shell output, forms, resource links, stdio MCP, cancellation, disconnect and transcript reload passed. Packaged negotiation and EOF passed for both protocol versions. First-run terminal setup crashed at key entry. [v1.2.1 release](https://github.com/houllette/lemieux/releases/tag/v1.2.1) |
| Local archive built from `429f80f` with the ACP fixes, version string `1.2.1` | Automated stdio client and terminal, macOS 27.2.1 arm64 | The v1 protocol checks repeated successfully. Setup accepted a hidden fixture key on first run, saved it privately and reused it on a later run. Blank key input cancelled setup, and invalid model input left the saved config intact. Mock invalid and expired credentials returned an actionable message in v1. Draft v2 emitted distinct IDs for concurrent approval requests and ignored late replies after cancellation. |
| `429f80f`, source fixture | Experimental ACP TCK, macOS 27.2.1 arm64 | Zero failures at `f050441441ca4faafd1d4e58761125304d06743d`. Mandatory v1 tests had 31 passes and 1 skip. Draft v2 had 30 passes and 4 skips. |

The v1 skip was the optional `$/cancel_request` behavior. The native
`session/cancel` path passed. The draft v2 skips were three auth descriptor
checks and one agent-request ID check. The no-config fixture advertises no
auth methods, and the TCK prompt did not trigger an agent request.
The two targeted draft v2 TCK tests for the terminal descriptor and its
capability gate passed on the local archive after the fix.

For the later interactive run and its remaining blockers, see
[signed v1.7.0 qualification](#signed-v170-qualification).

## ACP Registry distribution

Lemieux is available as a custom agent. Registry publication is tracked in
[issue #199](https://github.com/houllette/lemieux/issues/199).

<a id="signed-v170-qualification"></a>

### Signed v1.7.0 qualification

The [v1.7.0 release](https://github.com/houllette/lemieux/releases/tag/v1.7.0)
at `fde1cb667ee8895731c82aa26297138e18df466a` was tested on **macOS 27.3
arm64**. The release signatures on the checksums and update manifest
verified against the key at the tag. All 15 listed files matched.
`lmx_macos_silicon.tar.gz` had SHA-256
`5210eac2fc64e9b167046b5fb5d81cf73b9454a35bd495f7e4157f75089a31ed`.
Its `bin/lmx` had mode 0755 and reported 1.7.0.

**Zed 1.30.2 negotiated ACP v1.** A fresh profile used custom entries
pointing to the extracted launcher, a disposable project, a loopback
provider with synthetic responses and a local stdio MCP server. No hosted
credential or model was used for the editor checks.

| Interactive check | Signed archive result |
| --- | --- |
| Discovery and setup | Found the custom entries. An invalid model and blank key left setup available to retry. Zed showed a generic exit status. Hidden fixture key entry saved a mode 0600 file. Configuration reloaded on the same connection. An existing config opened a thread directly. Mock invalid and expired credentials both gave instructions to replace the credential and start a new thread. |
| Turns and controls | The workspace matched, text streamed and the final answer appeared once. Model and reasoning changes took effect while idle. A busy change left the old value selected. Both selections survived restart. |
| Files and shell | An edit preserved unsaved text and the review showed one line removed and one added. Denied and cancelled writes left no file. Shell output and exit status 7 were visible. **Creation failed** because Zed returned an empty buffer for an absent file. Approval cards showed only the tool name for shell and file changes. |
| Context and questions | A file mention supplied its resource link. The forwarded stdio echo returned the expected value. A single question appeared once. A two-field form returned the selected option and text under the correct IDs. Decline and cancellation provided no answer. |
| Interruption and history | Stopped streaming and cancelled a parked approval. Quit with a form pending. Both agent processes exited. Restart reclaimed their stale locks, marked the interrupted call failed and allowed another turn. Reopened the other thread and imported and continued a separate thread started outside Zed. |

**Automated checks** on the signed launcher exercised v1 list, load and
resume, invalid and busy selections, unsupported image and HTTP MCP
requests, late permission, filesystem and form replies, and clean EOF
during streaming and questions. Both v1 and draft v2 passed the packaged
negotiation and EOF smoke. The v1 client that explicitly reported missing
files passed creation, which is why the editor run matters.

A separate handoff check **failed in 8 of 8 trials**. Open a thread in
process A, complete a turn, send `session/close`, keep A connected and
send `session/load` for the same thread and workspace to process B.
Repeat four times with stdio MCP and four times without it. The transcript
lock was gone, but A still owned the watch journal and B returned `-32602`.

**Post-release source** passed all eight handoffs and the v1 client checks.
In the same Zed project it reported the missing file, created it after
approval, showed the one-line addition in review and displayed the target
path and shell command before approval. Pending watches survive the handoff.
Closing a busy thread cancels the turn first, so those watches can still
notify on resume without starting a new turn.
Repeat these checks on a new signed archive before closing
[issue #198](https://github.com/houllette/lemieux/issues/198). Other
platforms and Zed with draft v2 remain unqualified.

The [registry verifiers](https://github.com/agentclientprotocol/registry/tree/796e50a8586f1e03902c282ff2c1ea6ccba98788/.github/workflows)
validated the schema and icon of a local `darwin-aarch64` draft. They
warned that Linux and Windows builds were absent. Download, checksum,
extraction and `./bin/lmx acp` passed. The authentication probe recognized
`setup(terminal)`. Each binary probe passed once with zero skips. The
stable updater advanced a disposable v1.6.0 entry to v1.7.0 and matched
the freshly generated metadata and icon. The draft remains unpublished.

### Signed v1.3.0 qualification

The [v1.3.0 release](https://github.com/houllette/lemieux/releases/tag/v1.3.0)
at `26341a8d61449ebbc38b5c8fec3b1682beda0c33` includes the editor integration
and terminal key-entry fix. The following checks ran on macOS 27.2.1 arm64.
The [registry verifiers](https://github.com/agentclientprotocol/registry/tree/f14e0424168ee30e8aee43f9e3c10276570345f8/.github/workflows)
ran against a local entry containing only `darwin-aarch64`.

| Check | Result |
| --- | --- |
| Signed manifest and archive layout | Verified the Ed25519 signature with the key pinned at the tag. All 15 listed files matched. The Apple Silicon archive SHA-256 was `345b33bbc1efd6ea9bbb93a638579e45b9a85f749e8ea3bd69ffc14bfda0ab64`. Its `bin/lmx` had mode 0755 and reported 1.3.0. |
| Registry metadata and binary | Schema, icon, versioned URL and download checks passed. The verifier extracted the archive and launched `./bin/lmx acp`. The packaged stdio smoke passed v1 and draft v2 negotiation and EOF. |
| Registry authentication | Failed twice with `No authMethods in response` under the verifier's v1 `_meta["terminal-auth"]` capability. |
| Zed terminal command | Zed 1.31.0 appends the standard terminal method's arguments. Replaying this with the signed launcher produced `lmx acp acp setup`, which exited 1. Direct `lmx acp setup` in a fresh terminal passed hidden key entry, cancellation and existing-config setup. A v1 session then opened on the original connection. [Zed command resolution](https://github.com/zed-industries/zed/blob/v1.31.0/crates/project/src/agent_server_store.rs) |
| Registry update rehearsal | In a disposable registry checkout, the upstream stable updater advanced an Apple Silicon entry from signed v1.2.2 to v1.3.0. Its metadata and icon matched a fresh generation from the verified v1.3.0 manifest. |

A local Apple Silicon archive built from the post-v1.3.0 changes passed the
same upstream binary and authentication probes. With an offline
fixture key on a controlling terminal, standard v1, draft v2 and legacy v1
each passed missing-credential handling, cancelled and invalid setup, hidden
key entry, private config persistence, existing setup and session startup on
the original connection. The v2 run used a named configuration file.

The interactive signed-release checklist in
[issue #198](https://github.com/houllette/lemieux/issues/198) remains open.
There are no qualified platforms for a registry submission yet. Installation
from Zed's public registry can be tested once the entry has been accepted.

### Publishing and updating the entry

The Lemieux release maintainer owns the entry, platform selection and follow-up
with registry reviewers. For each stable release:

1. Download the release's `SHA256SUMS`, `SHA256SUMS.sig` and target archives.
   Verify the signature against the key pinned at the tag, then check the
   archives against that manifest. Follow the [release verification procedure](releases.md).
2. Complete the signed-release editor checklist above on every platform to be
   listed. Record the release commit, archive digest, OS/architecture, Zed
   version, negotiated protocol and outcomes. Include terminal setup from a
   fresh profile and session startup through the installed launcher.
3. From the Lemieux checkout, generate the two submission files into a local
   checkout of the registry. Use the entire verified manifest. Repeat
   `--platform` for each qualified platform. For example, after qualifying
   Apple Silicon:

   ```sh
   python3 scripts/acp_registry.py --version X.Y.Z --checksums /path/to/SHA256SUMS \
     --platform darwin-aarch64 --output /path/to/registry
   ```

4. Review `lemieux/agent.json` and `lemieux/icon.svg`. Check the project ID,
   name, version, repository, docs and license against the tag. For each
   platform check the archive digest, extracted command, permissions and
   `["acp"]` arguments. From the registry checkout run the following checks.
   Run both binary probes on each declared platform and inspect their pass
   and skip counts.

   ```sh
   uv run --with jsonschema .github/workflows/build_registry.py --agents lemieux
   python3 .github/workflows/verify_agents.py --agent lemieux --type binary
   python3 .github/workflows/verify_agents.py --agent lemieux --type binary --auth-check
   ```

5. Submit the entry and icon via the
   [registry contribution process](https://github.com/agentclientprotocol/registry/blob/main/CONTRIBUTING.md).
   After acceptance and registry publication, install from a fresh Zed profile,
   find Lemieux in the new-thread menu, complete setup and open a thread.
   Check the version in the ACP initialization response.
6. For subsequent releases, the registry polls GitHub Releases hourly. Qualify
   the listed platforms as part of release testing. In a disposable checkout,
   run `python3 .github/workflows/update_versions.py --agents lemieux --channels stable --apply`
   against the previous entry and compare it with a fresh generation for the
   new release. Repeat the verifier and fresh-profile checks. If a platform
   loses qualification or the updater misses an asset, the maintainer submits
   a correction upstream and verifies the published entry.
