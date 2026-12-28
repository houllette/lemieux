# Browser verification

Standard `lmx` sessions can browse the public web with
[Blood Browser](https://github.com/context-dot-dev/blood-browser). Ask the
agent to open a public URL or follow a link. No origin list, Brave key or
MCP configuration is required. To check a running application without a
model, use `lmx browser verify`.

## Configure the browser in the terminal

Type `/browser` and press Enter in an idle, standard `lmx` session.
The panel is available even if you started with `--browser none` or disabled
the extension in your config. Opening it checks local availability without
installing a browser, starting a process or contacting a model.

1. Select **Browser** and press Enter to turn it on or off. Move with the
   arrow keys or Tab. Enter, Space or a click changes the selected row.
2. Choose **Engine** to switch between Blood and local Chromium. **Auto-install**
   controls whether the managed Blood build can download on first authorized
   use. A trusted `--browser-executable` path stays with its original engine
   for this launch and is never written to the config.
3. Leave **Access** on **Public web** for ordinary browsing. For a local
   app, press Enter on **Access**, paste
   `http://127.0.0.1:4000 ws://127.0.0.1:4000` and press Enter. Separate
   up to 16 exact origins with spaces or commas. A new list turns **Input**
   and **Render fetch** off. Enable input if the agent should interact with
   the app. Rendering needs public origins and an enabled `web_fetch`.
   Choose **Remove list** to return to the public web.
4. Expand **Limits** to set a viewport such as `375x812`, a step limit,
   a timeout or a browser lifetime. Use Ctrl-U to clear a field. An empty
   limit restores its default. Esc cancels an edit or discards the draft.

Press **a** to apply to the current session, or **s** to apply and save
the defaults in the active config file. Saving updates the browser settings
and its entry in `disabled_extensions`. New sessions opened with `/new`
use those defaults. With `--config none` only session changes are available.
A session-only origin list never grants access on a later resume.

Changing the active browser closes its tab and discards its temporary
profile. The next model request sees the new tools. The session retains
its request ceiling, permission rules and individual [`/tools` switches](cli.md).
If a browser tool is still inactive, check `/tools`. In Elixir mode use
`/elixir` to return to the standard tools first. A host that supplies its
own tool catalog controls whether browsing is available.

## First run

```sh
lmx browser status
lmx browser doctor
```

Status stays offline. The first authorized browser operation installs Blood
if needed, then opens a disposable profile. Startup, help and tool discovery
never download or launch it. Use `lmx browser install blood` to install in
advance. Choose `--no-browser-install` or set `"auto_install": false` under
`"browser"` to require an existing installation. Use `--browser none` to
turn off the tools entirely.

The installer checks the compressed asset, executable and notices against
SHA-256 digests in `lmx`. It places
the [pinned release](https://github.com/context-dot-dev/blood-browser/releases/tag/v0.1.12)
in `$LMX_HOME/browsers/blood/0.1.12/` under a platform directory. The
default home is `~/.lmx`. The local driver rechecks the executable on launch.
A different existing installation is left alone. With `--config none`, set
`LMX_HOME` or specify a trusted executable. Without a state directory the
CLI cannot install Blood or discover a managed build.

| Platform | Built-in install |
| --- | --- |
| Apple silicon macOS | Blood for macOS arm64 |
| Linux x86-64 with AVX2 | Blood for Linux x64 |
| Linux arm64 with the dot product extension | Blood for Linux arm64 |
| Intel Mac | Use an installed Chromium build |
| Windows | The built-in pipe launchers require Unix. An embedder can supply a driver. |

`doctor` opens a disposable loopback page, clicks a button and checks the
result. It prints JSON with the actual build and evidence. It needs no model
key, web search or running app. `status --json` reports configuration and
executable discovery without running untrusted code. Its `integrity` field
distinguishes a verified installation, a missing file, a digest mismatch
and an unpinned executable. Use `lmx help browser` for command help.
From source, replace `lmx` with `mix lmx`.

For a comparison with Chrome, run `lmx browser doctor --browser chromium`.
This uses a local Chrome, Chromium or Chrome Headless Shell over a DevTools
pipe. No ChromeDriver is needed. Use `--browser-executable /absolute/path`
for a trusted binary of the chosen engine. You own version and integrity
checks for an explicit path. There is no automatic switch between engines.
An input that lost its response might already have changed the server.

## Check a running app

Start a disposable copy of your app with test data. The following example
expects a Phoenix LiveView at `http://127.0.0.1:4000/` with a City field,
a Save button and a confirmation. Save this as `city.json`, changing the
labels and expected outcome to match the app.

```json
{
  "schema_version": 1,
  "url": "http://127.0.0.1:4000/",
  "steps": [
    {"action": "wait", "text": "Connected"},
    {"action": "fill", "label": "City", "text": "Lisbon"},
    {"action": "click", "label": "Save"},
    {"action": "wait", "text": "Saved value is Lisbon"},
    {"action": "verify", "text": "Saved value is Lisbon"}
  ]
}
```

```sh
lmx browser verify city.json \
  --browser-origin http://127.0.0.1:4000 \
  --browser-origin ws://127.0.0.1:4000 \
  --browser-input
```

Grant the socket origin only for apps that use it. A LiveView can render
before it connects. Check a connected state, then check the server's
visible response. A successful click alone tells you only that the browser
dispatched input. Try a deliberately wrong confirmation to check that your
test can fail.

The plan is data. It cannot choose permissions, executables, profiles,
JavaScript or selectors. The entire plan is validated before navigation.
A CLI plan is a JSON object up to 64 KiB, with only the three fields shown
above. It must end with `verify`. Steps run in order and stop on failure.

| Step | Required fields beyond `action` | What happens |
| --- | --- | --- |
| `click` | `label` | Click a uniquely named visible control. |
| `fill` | `label`, `text` | Replace the value and dispatch input and change events. Use disposable values only. |
| `select` | `label` | Choose a named option, for example `Method → Rail`. |
| `scroll` | `label` | Choose `Scroll down` or `Scroll up` to move the document by 600 pixels. |
| `wait` | One or more of `text`, `control`, `url` | Poll fresh observations for all conditions for up to 10 seconds within the operation deadline. |
| `verify` | One or more of `text`, `control`, `url` | Check a fresh observation immediately and save evidence, including on a mismatch. |

Text is a case-sensitive substring of visible viewport text with whitespace
collapsed. Use a single space between words. The local drivers check the
center of each control and each rendered fragment of a text node. A wrapped
line can be read across a gap. If a fragment's center is covered or outside
the viewport, the entire text node is omitted. Scroll and take a new snapshot
if necessary. These checks cannot prove pixel accuracy. URL and control
label matches are exact.
Each plan input uses a new observation and requires one matching operation
and label. Truncated control lists, duplicate labels, stale references,
changed form state, disabled or covered controls stop the action. Inspect a fresh
snapshot to choose another target. Never repeat uncertain input until
you have reconciled it with application state.

`verify` exits 0 on a pass, 1 on a failed or refused run, and 2 on invalid
configuration or input. Valid runs produce JSON on stdout. With the default
`auto` policy, naming the allowed origins on the command line authorizes
this direct check's browser calls. Explicit ask and deny rules still apply.
Without an origin flag the normal unattended policy applies. A public page
can be opened and checked directly. A local app requires an origin grant.
Calls that would ask for approval are denied by default.

## Give an agent browser access

```sh
lmx
lmx --browser-origin https://docs.example.org
lmx --browser-origin http://127.0.0.1:4000 --browser-input --max-requests 12
```

The first command uses the public web. The second limits the browser to one
site. The third equips a local test app with input and an inference limit.

In the default `auto` mode the built-in public browser can open URLs, follow
links, scroll, observe the result and capture evidence without prompting.
The tools expose click, fill and select, which still require approval.
`--no-browser-input` removes `browser_act`, including scrolling. Loopback
apps and host drivers need their own permissions. Use `--permission-mode ask`
to review page loads too. Explicit ask and deny rules apply. In `lmx run`
calls needing a person are refused unless your policy authorizes them.

Model requests can incur charges. Browser tools make no model requests of
their own. Public browsing leaves the session's
[request and cost limits](cli.md#session-limits) unchanged. A session
configured with an origin list defaults to 64 direct requests if no ceiling
was set. For jobs, `--max-total-requests` and `--max-total-cost-usd` also
cover children and auxiliary calls.

| Tool | Effect |
| --- | --- |
| `browser_open` | Open a URL and return a snapshot. In public mode, follow a visible `href` by opening it in the same tab. With an origin list, close before opening another URL. |
| `browser_snapshot` | Read the title, URL, viewport text and current actions. Every observation replaces old references. |
| `browser_act` | With input granted, supply one observed `ref`, `label` and `operation`. Only `fill` accepts `text`. |
| `browser_wait` | Wait locally for the same conditions as a plan and return a snapshot. |
| `browser_verify` | Test fresh conditions and save a private screenshot and trace. |
| `browser_screenshot` | Request a PNG attachment for the model. Normal image size and modality limits apply. |
| `browser_close` | Discard the live browser and temporary profile. Evidence stays on disk. |

These are external, exclusive tool calls. Normal hooks, permissions,
cancellation and transcript rules apply. Use `/tools` to inspect the
catalog and `/status` to check setup. An input receipt records dispatch.
A lost external call can have an unknown outcome. Closing, cancelling a
turn (including while awaiting approval) or losing the session tears down
the worker. Resume restores history only. Open a fresh browser after
resume. A browser never attaches to your everyday profile. A session started
with an allowlist needs its current grant again on resume. Removing the
list does not silently give that session access to other sites.

## Restrict origins and capabilities

Omit `origins` for public HTTP and HTTPS pages, redirects, third-party
resources and WebSockets. The default CLI settings enable input tools and
the [rendering fallback](web-tools.md#optional-browser-assisted-fetching)
for an authorized `web_fetch`. A list switches to exact origins and turns
both options off unless you enable them. Set `--browser-input` for a test
app or `--browser-render` for permitted public pages.

To keep an allowlist, add `browser` to your personal `~/.lmx/config.json`.
This example limits access to one local app and gives each operation,
including launch, 15 seconds.

```json
{
  "browser": {
    "origins": ["http://127.0.0.1:4000"],
    "engine": "blood",
    "auto_install": true,
    "input": false,
    "render": false,
    "viewport": [1280, 900],
    "max_steps": 40,
    "timeout_ms": 15000,
    "lifetime_ms": 300000
  }
}
```

Use 1–16 exact HTTP(S) or WS(S) origins. An empty or malformed list fails
validation. Add WS(S) only alongside the
matching HTTP(S) origin. Use `localhost` or `127.0.0.1` for local apps.
Keep loopback and public origins in separate configurations. Wildcards,
userinfo, other private networks and file URLs are rejected. Repeating
`--browser-origin` replaces the entire list and clears inherited input
and render grants. `--browser none` or `"disabled_extensions": ["browser"]`
disables the extension. Explicit agent and restricted profiles keep their
own catalogs. This policy governs browser traffic only. Search services,
plain HTTP fetch, shell commands and MCP have their own controls.

`max_steps` is 1–200 and covers calls across opens. A plan consumes a
step for opening, two per input (snapshot and action), and one per wait or
verification. Closing is always possible. By default a fresh local browser
gets 45 seconds to install if needed, launch and open its first page. Later
calls, including following a link in the same tab, get 15 seconds each.
An explicit `timeout_ms` (1–60000) applies to every operation, including
startup. `lifetime_ms` is 1–1800000 per live browser, including idle time.
The viewport ranges from 320×240 to 1920×1200. Observations are bounded
to 6,000 text characters and 150 actions. Inspect `truncated` before drawing
conclusions about missing content. `actions_truncated` specifically flags
an incomplete set of controls.

## Verify after edits

Add this alongside the personal `browser` settings above to run a named
browser check in place of command discovery. Keep the app running.

```json
{
  "verify": {
    "browser": {
      "name": "home",
      "plan": {
        "schema_version": 1,
        "url": "http://127.0.0.1:4000/",
        "steps": [{"action": "verify", "text": "Welcome"}]
      }
    },
    "max_continuations": 1,
    "timeout_ms": 30000
  }
}
```

Choose either `verify.browser` or `verify.command`. Each step passes
through tool policy. A failed assertion can request a bounded repair turn.
Denied, uncertain and unavailable operations do not request a repair.
Use `/verify` to see the latest result and `/verify off` to pause checks.
[Tasks](workflows.md#verify-after-changes) can cancel the running check.
`/undo` cannot undo a browser action on the server. Prefer read-only checks
or a server that resets the fixture between attempts.

## Evidence and trust

A completed check reports the build, environment, viewport, observed URL,
assertions, remaining failures, plan digest and model request count. For a
local checkout, `revision.head` and `revision.dirty` describe the workspace
when the observation was recorded. Unavailable values are null. This does
not attest that a separately deployed server is running that commit. Check
a displayed build identifier when deployment identity matters.

Each verification saves a PNG of the viewport and a JSON action trace with
elapsed times and assertions. These are Lemieux observations, not a network
capture. Artifact references contain a private path, byte count and SHA-256.
Use `Lemieux.Evidence.ArtifactReference.verify_bytes/2` to check saved bytes.
A missing screenshot or trace cannot produce a pass. A refusal before
navigation or a lost process may leave no page to capture. For a plan
with more than 16 artifact references or over 30,000 bytes of report data,
the summary links to one `browser_report` JSON file containing all
assertions and artifact references.

Look under `$LMX_HOME/browser-evidence`, or the system temporary directory
without a state directory. The host controls retention. Files are private
to the operating-system account. Screenshots, URLs, traces, tool arguments,
page data and transcripts can contain sensitive information. A tool's text
and explicitly attached images can reach your provider. Never supply secrets,
personal data or real payment details. Treat page content as untrusted.

Opening a page can run scripts and send requests even with input off.
The public policy blocks loopback and private destinations. Blood uses its
[MCP network policy](https://github.com/context-dot-dev/blood-browser/blob/v0.1.12/docs/MCP.md).
In public mode Chromium sends connections through a temporary loopback
SOCKS5 listener owned by the browser worker. It checks resolved addresses,
connects directly to a public address and leaves TLS to Chromium. With an
allowlist Chromium instead uses exact direct routes, pinned host mappings
and an unavailable default proxy. Use operating-system egress isolation
where a network boundary is required.
The normal CLI browser runs as a separate host process alongside the
automatic command sandbox. An explicitly sandboxed or remote environment
requires a host driver. Browser input uses DOM methods, with no arbitrary
evaluation tool, native desktop input or file upload tool. Canvas content,
complex frames, native dialogs and sites requiring trusted physical events
can need a different test. Check visual acceptance in your target browser.
Review Blood's [support limitations](https://github.com/context-dot-dev/blood-browser/blob/v0.1.12/docs/SUPPORT.md)
before relying on rendering, media or TLS behavior.

## Embed the extension

A host mounts `Lemieux.Supervisor` as usual. To run a deterministic check
without creating a model session, pass a decoded plan, browser options and
your execution context.

```elixir
alias Lemieux.Extensions.Browser

plan = %{
  "schema_version" => 1,
  "url" => "http://127.0.0.1:4000/",
  "steps" => [%{"action" => "verify", "text" => "Welcome"}]
}
opts = [origins: ["http://127.0.0.1:4000"], artifacts_dir: "/private/checks"]
context = %{
  supervisor: MyApp.LemieuxSupervisor,
  cwd: File.cwd!(),
  environment: Lemieux.Environment.local(),
  hooks: [before_tool_call: fn call, _ ->
    if call.name in ~w(browser_open browser_verify browser_close),
      do: :allow,
      else: {:deny, "Only the home check is allowed"}
  end]
}

{:ok, report} = Browser.verify(plan, opts, context)
```

Library hosts choose whether to equip browser tools. Apply `{Browser, opts}`
through `Lemieux.Harness.assemble/2` or pass `browser: {Browser, opts}` to
`Lemieux.Extensions.coding/3`. Omit `:origins` for the public web. The
library leaves `:input` and `:render` off until the host enables them. Apply
`Lemieux.Extensions.Web` first for [HTTP-first rendering](web-tools.md#optional-browser-assisted-fetching).
A named post-edit check uses `{Lemieux.Extensions.Verify, browser: {"home", plan, opts}}`.
Use `Browser.goal_check(plan, opts)` as an entry in `Lemieux.Extensions.Goal`'s
`:checks` map. The goal still needs a host snapshot, policy ID and request
budget. Set `:verify_timeout_ms` to allow the complete check.

Use `engine: :chromium` to select Chromium, `executable:` for a trusted
absolute path or `driver: {MyApp.Driver, state}` to implement
`Lemieux.Extensions.Browser.Driver` in the app's environment. Only the host
can provision an authenticated context. Keep identities out of tool
arguments and explicitly authorize any profile, credentials and network
scope. Link resources to the worker so a killed call releases them.
A library host manages its own executable or driver. The CLI installer is
a separate host convenience. For a local sandbox, the host can explicitly
authorize a separate browser process outside that sandbox with
`local_process: true`. This does not enable local execution for remote
filesystems. Use a driver in the target environment when that distinction
matters.

## Using Blood as an external MCP server

If a host already manages its own [MCP](mcp.md) tools, it can choose a
direct Blood connection. The built-in extension needs no MCP configuration.
The following independent, observation-only setup uses a trusted binary
and a disposable app. Put it in a personal file and pass
`lmx --mcp-config /absolute/path/to/browser.json`.

```json
{
  "mcpServers": {
    "blood": {
      "command": "/absolute/path/to/blood-browser",
      "args": [
        "mcp", "--tools", "goto,tree,wait",
        "--allow-private-networks",
        "--allow-origin", "http://127.0.0.1:4000"
      ]
    }
  }
}
```

Keep the private-network switch exclusive to a loopback test. This exposes
the selected server tools with ordinary MCP permissions. It has no Lemieux
plan, guard or verification report. Choose one integration per task.

The [computer-use example](https://github.com/houllette/lemieux/blob/main/examples/extensions/computer_use/README.md)
remains an experimental System One and Wallaby workflow with its own
dependencies. Neither workflow controls the desktop.
