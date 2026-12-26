# Agent-to-agent communication

Lemieux can ask configured agents and export a bounded, read-only repository
service. A2A is opt-in at both ends. Loading the library or launching `lmx`
starts no A2A server, discovers no remote HTTP peers and spends no peer quota.

Both the client and server support the eleven operations in
[A2A 1.0.1](https://a2a-protocol.org/v1.0.1/specification/) across JSON-RPC,
HTTP+JSON and gRPC. The wire version is `1.0`. The HTTP bindings stream with
Server-Sent Events (SSE). gRPC uses HTTP/2. Erlang distribution is a separate
custom binding for trusted runtimes.

The embedding host operates the listener, terminates TLS, authenticates and
authorizes each call, and selects the server for that tenant. Use HTTPS for
all production endpoints, including discovery and gRPC. The library starts
no listener and requires no web framework or database.

For binary gRPC in an Elixir host, include `{:protobuf, "~> 0.17.1"}` alongside
`:lemieux`. The standalone `lmx` build already includes it. With the dependency
absent, JSON-RPC and HTTP+JSON work as usual and negotiation skips gRPC.
The server can also accept decoded requests from a host's generated stubs.

Host-selected read-only tools can use native background tasks. A peer's task
stays working until command results are consumed, under its original request
reservation and execution deadline. Cancellation revokes completion and stops
owned commands. The A2A file export policy still refuses shell execution:
remote tools must enforce the host's exported data scope; a local shell is
never substituted for that environment.

## Ask a configured peer from lmx

Add this to your personal configuration (`~/.lmx/config.json`, or `--config`):

```json
{
  "version": 1,
  "a2a_peers": {
    "backend": {
      "url": "https://backend.example.org/a2a",
      "binding": "HTTP+JSON",
      "tenant": "engineering",
      "bearer_env": "BACKEND_A2A_TOKEN"
    }
  }
}
```

Set the credential environment variable separately. `bearer_env` is optional
for endpoints that require no credential. Endpoints cannot contain credentials,
query strings or fragments. Set `binding` to `JSONRPC` (the default),
`HTTP+JSON` or `GRPC`. Copy `url` and any `tenant` from the same interface.
Omit `tenant` if absent. The optional `extensions` array lists the extension
URIs this host implements. Only configured names are available to the model.
The host controls the route and credentials.

`/a2a` lists the configured names without a network call. `/a2a ask backend
where is request authentication enforced?` submits a normal prompt that uses
`ask_agent`. The same tool works in headless sessions. Its operations are
`ask`, `card`, `task`, `cancel` and `list`; `task_id` continues an interrupted
task, and `answers` supplies a questionnaire response. Results retain task IDs,
status, source artifacts and the full structured question. Peer content is
labelled untrusted. Ordinary tool policy, output limits and transcript rendering
still apply. `/tools disable ask_agent` disables it for the current session;
`"disabled_extensions": ["a2a"]` disables the shipped recipe.

Each prepared extension has an eight-call allowance and a sixty-second call
deadline. Failures consume the allowance. A host can set `:max_calls` and
`:timeout` on `Lemieux.Extensions.A2A`. Re-preparing a host creates a new
allowance: this is a session guard, not a tenant-wide quota. A timed-out ask
may still be running remotely; use `list` and `task` to find it before retrying.
Disabling the tool does not cancel work already accepted by a peer.

Peer requests disclose their message to the peer and can spend its provider
quota. Local task usage metadata does not include that remote spend. Returned
remote usage is evidence, not an invoice, a subscription saving or local billed
cost. Credentials stay in host executor state and never enter descriptor or
extension provenance. Peer configuration is supplied again on resume rather
than restored as authority from a transcript.

An embedder can use the extension without a CLI:

```elixir
{:ok, harness} = Lemieux.Harness.assemble(%Lemieux.Harness{}, [
  {Lemieux.Extensions.A2A,
   peers: %{"backend" => %{"url" => "https://backend.example.org/rpc"}},
   max_calls: 4, timeout: 30_000}
])
```

Hosts that use slash commands also pass
`commands: [Lemieux.Conversation.Command.A2A]` to this extension. The CLI does
that itself; the protocol layer depends on no terminal host.

## Discovery and trust

`Lemieux.A2A.card/2` fetches `/.well-known/agent-card.json` at the supplied
origin. `negotiate/2` selects the first usable interface in the agent's order.
Pass `bindings: [:http_json, :jsonrpc]` to restrict the choices and
`extensions: [uri]` for supported extensions. An unmet required extension
fails selection. The returned options include the binding, advertised
capabilities, matching extensions and any tenant. They carry no credentials.

```elixir
alias Lemieux.A2A

origin = "https://backend.example.org"
{:ok, _card, endpoint, route} = A2A.negotiate(origin, verify_card: trusted_keys)
true = endpoint in allowed_endpoints
opts = [auth: {:bearer, token}, timeout: 30_000, verify_card: trusted_keys] ++ route

{:ok, result} = A2A.ask(endpoint, "Where is auth checked?", opts)

case result do
  %A2A.Task{state: :completed} = task -> A2A.Task.text(task)
  %A2A.Task{} = task -> {task.id, task.state, task.message}
  %{"messageId" => _} = reply -> A2A.Message.text(reply)
end
```

Check the exact endpoint against host policy before attaching credentials.
The client never follows a discovered URL automatically. For known routes
you can also set `:binding`, `:tenant` and `:extensions` directly. The older
`Lemieux.A2A.Transport.HTTP.discover/2` returns just the card and JSON-RPC URL.
Use `negotiate/2` to retain routing and capability checks.

### Confirming extensions

An agent card tells you what the peer offers. To see which extensions the
peer confirmed for one call, pass `:on_extensions` alongside the negotiated
options. The callback runs in the caller after the client validates the
response, including the end of a stream.

```elixir
report = fn uris -> IO.inspect(uris, label: "Confirmed extensions") end
Lemieux.A2A.ask(endpoint, "List entry points", [on_extensions: report] ++ opts)
```

The callback receives each requested URI the peer confirmed once. An empty
list means no confirmation, including when an older peer omits the header.
The client skips the callback for public discovery and errors. Keep it short.
If it raises, the exception reaches the caller after the peer has already
processed the request. Never use an acknowledgement as an authorization check
or as proof that a retry ran the task again.

### Caching public cards

Use `A2A.Discovery.fetch(origin, verify_card: trusted_keys)` for conditional
public discovery. Keep the third element of `{:ok, card, entry}` in the calling
VM and supply it as `previous: entry` on the next fetch. The client honors
`max-age`, revalidates stale entries using ETag or Last-Modified, and checks
the signature again on reuse. Private, varying and authenticated responses
bypass storage. Discard the entry on an error or policy change. For an
authenticated session use the extended card when offered. Replace it after
a version change and discard it at sign-out.

### Card signatures

To require a valid signature, pass `verify_card: trusted_keys` on **each**
public or extended card fetch. Keep key material and algorithm choices under
host control. For example, with a pinned Ed25519 public key and a signing
callback held separately on the server, use the following options.

```elixir
verify = fn input, signature ->
  :crypto.verify(:eddsa, :none, input, signature, [public_key, :ed25519])
end
trusted_keys = %{"current" => %{alg: "EdDSA", verify: verify}}
sign_card = {%{"alg" => "EdDSA", "kid" => "current"}, sign_bytes}
```

The server adapter takes `sign_card: sign_card`. The signer receives JWS input
and returns raw signature bytes. `A2A.Signature` uses RFC 8785 canonical JSON
and the schema's field presence rules. Verification requires one trusted,
active signature. Update the key map for rotation, expiry (`:not_before` and
`:expires_at` as UTC DateTimes) and revocation (`revoked: true`). It never
fetches a peer's key URL. Without `:verify_card` signatures are unchecked.

When testing peers, include cards with empty values. For example, the
[Python SDK 1.4.1 verifier](https://github.com/a2aproject/a2a-python/blob/v1.4.1/src/a2a/utils/signing.py)
removes empty maps recursively. It can reject a signed security requirement
with an empty scope list. Lemieux preserves the required scheme even when it
takes no scopes. Dropping that entry could allow a change to authentication
requirements to go undetected.

## Direct client operations

| A2A operation | Call on `Lemieux.A2A` |
| --- | --- |
| SendMessage | `ask(endpoint, message, opts)` |
| SendStreamingMessage | `ask(endpoint, message, [stream: watcher] ++ opts)` |
| GetTask | `task(endpoint, id, opts)` |
| ListTasks | `list(endpoint, filters, opts)` |
| CancelTask | `cancel(endpoint, id, opts)` |
| SubscribeToTask | `subscribe(endpoint, id, [stream: watcher] ++ opts)` |
| CreateTaskPushNotificationConfig | `create_push_config(endpoint, id, config, opts)` |
| GetTaskPushNotificationConfig | `push_config(endpoint, id, config_id, opts)` |
| ListTaskPushNotificationConfigs | `list_push_configs(endpoint, id, filters, opts)` |
| DeleteTaskPushNotificationConfig | `delete_push_config(endpoint, id, config_id, opts)` |
| GetExtendedAgentCard | `extended_card(endpoint, opts)` |

Use string keys for protocol maps. For example,
`%{"contextId" => context, "pageSize" => 20, "includeArtifacts" => true}`
lists a context with artifacts. Task listings also support `status`,
`statusTimestampAfter` and `historyLength`. Pass the opaque `nextPageToken`
as `pageToken` with the same filters until it is empty. A task page defaults
to 50 entries and omits artifacts unless requested. `"historyLength" => 0`
omits history.

A send can return a task or a direct Message. `:input_required` pauses for
an answer. `:auth_required` pauses for authorization through the trusted
host. Never put credentials in the conversation. `:completed`, `:failed`,
`:canceled` and `:rejected` are final. Unknown IDs are errors. Terminal
tasks never accept continuations. To answer a questionnaire, send a new
message to its task.

```elixir
{:ok, done} = Lemieux.A2A.ask(endpoint, %{
  "taskId" => paused.id,
  "parts" => [%{"data" => %{"answers" => [
    %{"text" => "production"}, %{"text" => "v2"}
  ]}}]
}, opts)
```

Questionnaire answers follow the question order. Choice questions use
`selected`, rankings use `ranked`, numeric questions use `number`, and text
questions use `text`. Incomplete or invalid answers leave the task waiting.
Legacy single-question tasks can still accept a text continuation.

### Retrying a message

Before the first attempt, save the complete result of
`Lemieux.A2A.Message.new/1`. Reuse that map and the same principal for a retry
against a Lemieux server. This applies to answers too. A string alone gets a
fresh ID on every call. A repeated `messageId` with different content,
context or task is rejected. Delivery options and RPC IDs can change.
An identical retry returns the current task or the retained direct reply,
even across bindings. A task may already be waiting for a **different**
answer. Use a fresh ID for that answer. The server compares the message
with protobuf defaults, byte encodings and equivalent JSON numbers normalized.
Use strings for exact numbers outside the safe IEEE 754 integer range.

The binding lives on one server while the task runs and for `retention_ms`
after it ends (one hour by default). Retries do not extend retention. A
private `task_directory` preserves accepted IDs across restart even if the
history view was trimmed. Interrupted work becomes failed on recovery.
Older journals can restore only the IDs still present in their history.
After expiry, on another instance, or after a restart without a journal,
sending again can create new work. Other implementations may omit deduplication.

### Handling client failures

The standard clients return readable errors by default. With
`error_format: :structured` they return `{:error, %Lemieux.A2A.Error{}}`.
Match `kind: :rpc, code: -32001` for a missing task over JSON-RPC. Unknown
integer codes survive polling and SSE. HTTP and gRPC use `:http` or `:grpc`
with their respective `status`. Recognized A2A details carry a shared `reason`
such as `"TASK_NOT_FOUND"`. Other kinds include `:transport`, `:deadline`,
`:invalid_request`, `:invalid_response` and `:incomplete_response`. Structured
errors omit peer text and credentials. The host decides whether to retry.

Client options include `:history_length`, `:return_immediately`, `:metadata`,
`:accepted_output_modes`, `:push_config`, `:max_response_bytes` (default 2 MB)
and `:max_frame_bytes` (default 256 KB). Redirects and automatic retries are
disabled. `:timeout` bounds the whole request including streaming. Use HTTPS
for credentials, custom headers and push setup. Plaintext development calls
with these options are restricted to local endpoints. For private CAs use
`tls: [cacertfile: path]` or `tls: [cacerts: der_certificates]`. Client
certificates use `:certfile` and `:keyfile` in the same list. Peer verification
stays enabled. A host-managed `:finch` pool must support HTTP/2 for gRPC.

### Streaming and reconnection

Run streaming calls in a separate process to consume events concurrently.
The watcher receives `{:a2a, id, event}`. Events include `{:status, task}`,
`{:delta, text}`, `{:artifact, artifact, append?, last?}` and a direct
`{:message, reply}`. The call returns the accumulated result when the stream
closes. A task can pause for input. A subscription opened during that pause
can remain open for the answer. Authorization can also complete while a stream
is open. Premature EOF during active work is an error. Retrieve the task or
subscribe again after disconnect. Reconnection never resends a message.

## Export a repository service

Mount the runtime and server explicitly. Give each server a separate private
journal directory and keep both journal and transcript stores outside the
exported checkout:

```elixir
children = [
  {Lemieux.Supervisor, name: MyHost.Runtime},
  {Lemieux.A2A.Server,
   supervisor: MyHost.Runtime,
   provider: provider,
   store: Lemieux.Store.JSONL.new("/private/a2a/transcripts"),
   model: model,
   cwd: "/work/backend",
   name: "Backend source guide",
   interfaces: [
     {:jsonrpc, "https://backend.example.org/rpc"},
     {:http_json, "https://backend.example.org/a2a"},
     {:grpc, "https://backend.example.org"}
   ],
   tenant: "engineering",
   task_directory: "/private/a2a/tasks",
   read_paths: ["lib/**", "docs/**", "mix.exs"],
   max_requests: 8,
   max_total_requests: 128}
]
```

The server checks its task-session options once, when it is mounted. With a
provider or store that is not a `{module, state}` pair, or no model, it
refuses to start: `start_link/1` returns
`{:error, {:invalid_session_options, key}}`, where `key` is `:provider`,
`:store` or `:model`, rather than failing every remote ask later. The value
itself is never put in the reason, because providers and stores carry
credentials.

`Lemieux.A2A.Policy` resolves the host harness before choosing read-only tools.
It constructs a fresh session with its own task system prompt. Operator entries,
operator system prompts, host tools, hooks, MCP connections and restoration
metadata are not inherited. AskUser is included only when explicitly equipped.
Custom tools declared read-only are trusted host code; the declaration does not
sandbox arbitrary Elixir code.

The environment rejects writes, shell execution and paths outside the checkout,
including escaping symlinks. Common credential/configuration paths, `.git`,
transcripts and the configured private stores are excluded. `:read_paths` and
`:deny_paths` further restrict exported data. File-name exclusions cannot prove
that every allowed source file is free of secrets; a host should select its
exported files deliberately. Custom tools that bypass the environment need
host-enforced data isolation.

Defaults are four concurrent tasks, 128 retained tasks, one-hour terminal
retention, a three-minute execution deadline (including time awaiting answers),
64 KB input, 256 KB output, sixteen subscribers per task, eight provider
requests per task, twelve turns, and a server-wide 128-request allowance.
The subscriber ceiling is fixed. Admission reserves
the full request allowance and never refunds it, including after failures. This
conservative ledger survives restart when a journal is configured. Session
`:max_cost_usd` retains its refusal to spend when pricing is unknown. Budgets,
source revision/dirty state and reported usage appear in task metadata; absent
cost remains unknown. Source metadata is a working-tree observation at task
creation, not a frozen checkout. It is read through
`Lemieux.Checkpoint.Git.revision/1` and `status/2`, which run nothing the
repository configures: an exported checkout may be one that agents' commands
also write, and a plain `git status` on the host would run a
`core.fsmonitor` or filter planted in its `.git/config`.

Cancel replies contain the canceled task immediately. Finished, failed and
canceled tasks release sessions, monitors, timers and subscriptions. Session
death becomes a failed task. A lifecycle guard cleans up sessions if the server
itself dies. Terminal results expire; active tasks end by their deadline before
retention can remove them.

Use `:server_name` to select registration, or nil for an anonymous server, and
`:server` on direct client/server calls to select an instance. When mounting
multiple children, give each an explicit `Supervisor.child_spec/2` ID.

## Attach a host listener

Advertise only the interfaces you actually mount, in preference order. Use one
server and journal per tenant. Choose it from the authenticated request and
trusted routing policy. The public card carries `:tenant` on each interface.
The server checks the selected tenant on every operation. Omit the server
option for a single agent without tenant routing.

Authenticate and authorize **every** operation in the host. Pass the resulting
stable, opaque identity as `:principal`. An unknown task and another caller's
task both return `TaskNotFound`. This also applies to subscriptions and push
configuration. Define `:security_schemes` and `:security_requirements` using
the [wire schema](https://github.com/a2aproject/A2A/blob/v1.0.1/specification/a2a.proto).
They describe credentials. The host handles challenges, OAuth grants, scope
checks, certificate verification, access revocation, request size limits and
quotas shared across instances. Use one request process per stream.

Clients send `A2A-Version: 1.0`. Missing and empty versions mean 0.3 under
the specification, so these adapters return `VersionNotSupported`. For gRPC
use lowercase metadata names. Pass incoming headers as string pairs. Retain
duplicates for validation. `A2A-Extensions` carries comma-separated URIs.
Set `:extensions` on the server to a list of AgentExtension maps, for example
`[%{"uri" => "urn:example:citations:1", "required" => true}]`. Declare only
extensions the host implements. Missing required extensions fail before
admission. Unknown optional extensions are ignored.

On success, `Handler.http/3` and `REST.dispatch/5` include `a2a-extensions`
in the returned headers when at least one extension is active. Forward the
headers even when opening an SSE stream. Each URI appears once in server
declaration order. This is the same selection the initial `:prepare_message`
callback receives. A retry negotiates its own response headers and reuses
the retained result.

### Public discovery and extended cards

Serve `GET /.well-known/agent-card.json` with
`A2A.REST.discovery(headers, server: server)`. It returns
`{status, response_headers, payload}`. Send no body on a 304. The public
card omits filesystem paths, model routes and credentials. The ETag covers
the full card. `:max_age` defaults to 300 seconds. Set `:last_modified`
only if the host tracks changes to the entire published representation,
including signatures.

Configure `extended_card: fn principal, public_card -> ... end` on the
server to enable GetExtendedAgentCard. Resolve the caller's permitted card
as `{:ok, %A2A.Card{}}` or return `:error` for `ExtendedAgentCardNotConfigured`.
Without the callback the server advertises no extended card and reports
`UnsupportedOperation`. Extended HTTP responses have `private, no-store`
cache policy. Set `:sign_card` on the discovery and request adapters to sign
both representations.

### JSON-RPC

```elixir
opts = [server: server, principal: authenticated_identity]
{status, fields, envelope} = A2A.Handler.http(body, headers, opts)

output =
  if fields["content-type"] == "text/event-stream" do
    envelope["result"]
    |> A2A.Handler.responses(opts)
    |> Stream.map(&A2A.SSE.frame(A2A.JSONRPC.reply(envelope["id"], &1)))
  else
    [JSON.encode!(envelope)]
  end
```

Write `status` and `fields`, then each chunk of `output` as it arrives.
Protocol errors use the JSON-RPC envelope even on HTTP 200. An initial
error is an ordinary JSON response. Lower-level `Handler.dispatch/2` and
`Handler.open_stream/2` take the parsed service options, including `:version`.

### HTTP+JSON

Use `A2A.REST.dispatch(verb, target, body, headers, opts)` with the uppercase
method, raw path and query **after** the base URL, and the same authenticated
options. Write the returned status, headers and JSON payload. For SSE,
enumerate `A2A.Handler.responses(payload, opts)` and frame each item with
`A2A.SSE.frame/1`. HTTP+JSON uses `application/a2a+json`. The subscription
client follows the schema's GET mapping. The server also accepts POST as
described by the specification text.

### gRPC

Mount `lf.a2a.v1.A2AService` over HTTP/2 with TLS. A server using generated
stubs can call `A2A.GRPC.dispatch(method, fields, metadata, opts)` with
ProtoJSON maps. For binary requests, pass one unframed protobuf message to
`A2A.GRPC.handle(method, bytes, metadata, opts)`. On success write the returned
protobuf bytes. For either entry point, pass `return_metadata: true` to get
`{:ok, response, fields}` and send `fields` as initial gRPC metadata before
the first message. This carries extension acknowledgements. The default
success tuple remains `{:ok, response}`.

For server streaming, use `A2A.GRPC.decode(op, :output, bytes)`
to obtain the initial response, enumerate `A2A.Handler.responses(first, opts)`
and encode **each** response once with `A2A.GRPC.encode(op, :output, item)`.
The host's gRPC library owns framing and trailers. On error use the returned
status code and `A2A.GRPC.encode_status/1` for `grpc-status-details-bin`.
The bundled client uses uncompressed messages.

For any binding, enumerate on the process that opened the stream. On a write
failure halt enumeration. If it never starts, call `A2A.Handler.close_stream/2`
for the task. Closing a stream leaves the task available for retrieval.
The stream helper emits a snapshot, ordered artifact and status changes, and
a last-chunk marker for streamed text. Set `streaming: false` on the server
to disable sending and subscribing over streams.

### Message content and authorization

The repository service handles text and structured questionnaire answers.
It never downloads a peer's URL. Use `:prepare_message` to support more input
types and declare `:input_modes` and `:output_modes` accordingly. The callback
gets a validated Message and context including the principal, metadata,
active extensions and accepted output modes. Return a prompt, direct Message,
rejection or a function to render structured artifacts as described by
`Lemieux.A2A.Content`. These callbacks run within the server. Keep them fast
and local. A renderer keeps intermediate model text private.

A host can hold work for a separate credential flow by returning
`{:auth_required, "Approve in the portal", {:prompt, text}}`. The task
retains its capacity reservation and deadline. Authenticate the grant and
verify its scope outside the protocol. Only then call the local
`A2A.Server.resolve_authorization(id, :granted, opts)` with the original
owner's principal and server. Use `:denied` to reject. The optional
`:authorization_message` callback may discuss or decline a request.
A peer message cannot grant access. Never expose the local grant function
as a peer method. Cancellation, restart or expiry of the deadline prevents
release of the held prompt.

### Push notifications

Push is off by default. To enable it, install a fast, principal-specific
`:push_target` policy on the server. For example, pin the complete URL.

```elixir
push_target = fn
  "team-a", "https://hooks.example.org/tasks" = url -> A2A.Push.https(url)
  _, _ -> :error
end
```

Apply network egress controls, including DNS and private address restrictions.
Never turn an arbitrary peer URL into a destination. `Push.https/1` disables
redirects and automatic retries. A host can instead return `{:ok, deliver}`
where `deliver.(headers, json_body)` enqueues a delivery. Each live config has
a serial worker. Registration on an existing task sends its current snapshot.
Task state changes send snapshots with available artifacts. The worker makes
one bounded attempt per event. A custom queue can provide durable retries.

Pass a TaskPushNotificationConfig as `:push_config` when sending, or
register it on an existing task. Use a separate random token per config.
Keep it and any authentication credentials with the recipient. Readback
omits them. The receiver can call `A2A.Push.verify(config, headers, payload)`
with the expected `taskId`, its private config, lowercase headers with
duplicates rejected, and the decoded StreamResponse. Validate the sender,
rate-limit deliveries, handle duplicates idempotently and acknowledge
accepted payloads with HTTP 2xx. The server allows eight configs per task.
Delete a config to stop delivery. Registrations live only in the running
server and credentials never enter the journal.

## Recovery and ownership of durable workflows

Without `:task_directory`, the projection and admission ledger are in memory.
With it, the server atomically replaces a private task journal at transitions
and usage reports. Completed results and ownership survive restart. Lost
active or interrupted executions become failed with an explicit restart reason;
provider calls are never silently replayed. Corrupt or unwritable journals fail
closed. This is process-crash recovery, not an fsync/power-loss guarantee. One
server owns one directory; concurrent writers are unsupported.

The durable session transcript remains separate. An orchestrating host, an
application that embeds Lemieux and runs durable workflows, owns workflow
graphs, human inboxes, exactly-once effects, long-lived resumption, database
task stores, distributed quotas and scheduling. The task projection provides
the protocol boundary such a host can build on without moving a web server or
database into the core library.

For trusted BEAM peers, `Lemieux.A2A.ask(:"backend@host", "question")` uses
distribution. Erlang distribution uses TCP and normally epmd. A shared cookie
authorizes arbitrary VM RPC; read-only A2A policy does not sandbox a cookie
holder. `nearby/0` lists connected peers that actually serve A2A; it creates no
atoms from unrelated epmd advertisements.

## Validation

Run `mix test test/lemieux/a2a` and `mix test.distributed` for local and
trusted-node coverage. The following optional checks use loopback listeners,
ephemeral keys and a scripted provider. Installation needs network access.
The checks make no hosted model requests.

### Official SDK and compatibility kit

From the checkout root with the pinned Elixir toolchain and dependencies
installed, create two isolated Python environments.

```sh
work=$(mktemp -d)
python3 -m venv "$work/sdk"
"$work/sdk/bin/python" -m pip install 'a2a-sdk[grpc,signing]==1.4.1'
MIX_ENV=test LMX_CONFIG=none mise exec -- mix run scripts/a2a_sdk_smoke.exs "$work/sdk/bin/python"

git clone https://github.com/a2aproject/a2a-tck.git "$work/kit"
git -C "$work/kit" checkout --detach 5e6f37c2d38eb3d7684686243c34d365c83df49b
python3 -m venv "$work/tck"
"$work/tck/bin/python" -m pip install -e "$work/kit"
run_a2a_kit() {
  MIX_ENV=test LMX_CONFIG=none mise exec -- mix run scripts/a2a_tck.exs "$work/tck/bin/python" "$work/kit" "$@"
}
run_a2a_kit -- -rs
run_a2a_kit --minimal -- -rs
run_a2a_kit --required-extension -- -k missing_required_extension
run_a2a_kit --unconfigured -- -k extended_card_not_configured
```

The [kit](https://github.com/a2aproject/a2a-tck) overwrites its `reports`
directory on each run. Preserve `compatibility.json` between runs to compare
requirement IDs. The profiles exercise mutually exclusive capabilities.
The fixture assigns a fresh synthetic principal to each pytest case because
unrelated cases reuse message IDs. Calls within a case share that principal
across bindings. Only the kit's local webhook receiver can receive a POST.
The placeholder CRUD destination is a no-op.

The kit also lists manual requirements and some with no automated test.
Use the following additional evidence and check real hosts separately.

| Area | Additional check |
| --- | --- |
| Discovery, versions and card signatures | ExUnit verifies selection, caching, unknown versions, key rotation, validity and revocation. The SDK check verifies signatures in both directions. |
| Binding equivalence and transport security | Both clients exercise all 11 methods over HTTPS and gRPC over TLS. The Elixir probe checks unary and streaming extension acknowledgements, rejects an unknown CA and missing credentials, checks owner isolation and recovers the same task across bindings. TLS alerts from the negative probe are expected. |
| Authorization and scoping | ExUnit covers task visibility, notification management, auth-required discussion, grant, denial, restart and cancellation. Production certificate policy, token issuance, scope enforcement and egress controls belong to the host. |
| Custom binding | The distributed suite exercises `urn:lemieux:a2a:distribution`. A breaking change to a custom binding requires a new URI. |

For schema updates, review the pinned proto digest in `scripts/a2a_bindings.py`
and the upstream notices. With `protoc` on PATH, regenerate both the operation
table and Elixir messages from the pinned kit and inspect the diff.

```sh
mise exec -- mix deps.compile protobuf
mise exec -- "$work/tck/bin/python" scripts/a2a_bindings.py "$work/kit"
```
