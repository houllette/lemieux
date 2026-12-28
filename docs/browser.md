# Browser verification

Use `lmx browser verify` to check a running app without a model. Use the
same checks after edits, or let an agent inspect a page and try individual
actions with your permission. The supported extension is
`Lemieux.Extensions.Browser`. It ships with Lemieux, defaults to
[Blood Browser](https://github.com/context-dot-dev/blood-browser) and stays
off until you configure it. Adding the library, starting `lmx` or reading
status never installs or launches a browser.

## First run

```sh
lmx browser status
lmx browser install blood
lmx browser doctor
```

Only `install blood` downloads anything. The installer checks the compressed
asset, executable and notices against SHA-256 digests in `lmx`. It places
the [pinned release](https://github.com/context-dot-dev/blood-browser/releases/tag/v0.1.12)
in `$LMX_HOME/browsers/blood/0.1.12/` under a platform directory. The
default home is `~/.lmx`. The local driver rechecks the executable on launch.
A different existing installation is left alone. On a machine without a
state directory, set `LMX_HOME` explicitly or specify a trusted executable.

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
collapsed. Use a single space between words. The local drivers check which
element is under the center of each text range and control. This excludes
content behind a blocking dialog but can miss visible fragments of a long
line. It cannot prove pixel accuracy. URL and control label matches are exact.
Each plan input uses a new observation and requires one matching operation
and label. Truncated control lists, duplicate labels, stale references,
changed form state, disabled or covered controls stop the action. Inspect a fresh
snapshot to choose another target. Never repeat uncertain input until
you have reconciled it with application state.

`verify` exits 0 on a pass, 1 on a failed or refused run, and 2 on invalid
configuration or input. Valid runs produce JSON on stdout. With the default
`auto` policy, naming the allowed origins on the command line authorizes
this direct check's browser calls. Explicit ask and deny rules still apply.
A plan alone grants nothing. When the origins come only from personal
settings, the normal unattended policy applies. Calls that would ask are
denied by default.

## Give an agent browser access

```sh
lmx --browser-origin http://127.0.0.1:4000 --max-requests 12
```

This starts a regular agent session. Model requests can incur charges. The
browser tools make no independent classifier, helper or search requests.
They use the session's [request and cost limits](cli.md#session-limits).
When the harness has no request limit, the extension supplies a default
of 64 direct requests for the session. For jobs, `--max-total-requests` and
`--max-total-cost-usd` also cover children and auxiliary calls.
To enable app input, add `--browser-input`.

| Tool | Effect |
| --- | --- |
| `browser_open` | Launch a fresh browser on the requested allowed URL and return the first snapshot. |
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
resume. A browser never attaches to your everyday profile.

For persistent access put `browser` in your personal `~/.lmx/config.json`.
The following settings show the default engine and limits.

```json
{
  "browser": {
    "origins": ["http://127.0.0.1:4000"],
    "engine": "blood",
    "input": false,
    "render": false,
    "viewport": [1280, 900],
    "max_steps": 40,
    "timeout_ms": 15000,
    "lifetime_ms": 300000
  }
}
```

Up to 16 exact HTTP(S) origins are allowed. Add WS(S) only alongside the
matching HTTP(S) origin. Use `localhost` or `127.0.0.1` for local apps.
Keep loopback and public origins in separate configurations. Wildcards,
userinfo, other private networks and file URLs are rejected. Repeating
`--browser-origin` replaces the entire list and clears inherited input
and render grants. `--browser none` or `"disabled_extensions": ["browser"]`
disables the extension. Explicit agent and restricted profiles keep their
own catalogs.

`max_steps` is 1–200 and covers calls across opens. A plan consumes a
step for opening, two per input (snapshot and action), and one per wait or
verification. Closing is always possible. `timeout_ms` is 1–60000 per
operation and `lifetime_ms` is 1–1800000 per live browser, including idle
time. The viewport ranges from 320×240 to 1920×1200. Observations are
bounded to 6,000 text characters and 150 actions. Inspect `truncated`
before drawing conclusions about missing content. `actions_truncated`
specifically flags an incomplete set of controls.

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

Opening a URL runs app scripts and permits requests to the granted origins
even with input off. Blood uses its [MCP origin policy](https://github.com/context-dot-dev/blood-browser/blob/v0.1.12/docs/MCP.md).
Chromium uses explicit direct routes, pinned host mappings and an unavailable
default proxy. These controls do not replace operating-system egress
isolation. Use a host-controlled environment for untrusted applications.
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

For agent access apply `{Browser, opts}` through `Lemieux.Harness.assemble/2`
or pass `browser: {Browser, opts}` to `Lemieux.Extensions.coding/3`. Apply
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
