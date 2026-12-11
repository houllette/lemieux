# Five-minute activity digest

The host supplies the start of a five-minute window and a list of timestamped
events. It validates the events and passes those in the window to an agent.
The agent returns a summary and highlights. The host can close the session,
hold the digest for approval, and publish it later using the job's session ID and window start,
plus the definition, store, and destination directory.

The [profile](profile.json) supplies the instructions, one-request budget, and
empty tool catalog. The [schema](result.schema.json) defines the two output
fields. The [host](host.exs) chooses the window and writes the file. An
application can call it from a scheduled job.

## Try a window offline

Start `iex -S mix` from the checkout root and run:

```elixir
alias Lemieux.Agent.Definition
alias Lemieux.Providers.Scripted

dir = "examples/agents/activity-digest"
Code.require_file(Path.join(dir, "host.exs"))
events = File.read!(Path.join(dir, "events.json")) |> JSON.decode!()
start = ~U[2026-01-01 12:00:00Z]
{:ok, prompt} = ActivityDigest.prepare(start, events)
File.mkdir_p!("tmp/activity-digest")
File.write!("tmp/activity-digest/window.json", prompt)

{:ok, definition} = Definition.load(dir)
{:ok, _} = Lemieux.Supervisor.start_link(name: DigestExample.Runtime)
store = Lemieux.Store.JSONL.new("tmp/activity-digest/sessions")
answer = ~s({"summary":"Inventory sync completed.","highlights":["Synced 62 records."]})
provider = Scripted.new([Scripted.complete(answer)])

{:ok, run} =
  Definition.run(definition, prompt,
    supervisor: DigestExample.Runtime, provider: provider, store: store)

job = %{session_id: run.session_id, window_start: start}
{:ok, path} = ActivityDigest.deliver(definition, store, job, "tmp/activity-digest/output")
JSON.decode!(File.read!(path))
```

The event at 12:00 enters this window. The event at 12:05 belongs to the next
one. The destination filename uses the window's start in Unix microseconds from
the job. A prompt hook can redact or rewrite the input without changing the
delivery destination. The output contains the validated digest. Repeating delivery
with the same bytes succeeds. Different bytes for that window return
`{:error, :delivery_conflict}` and preserve the first digest. Delivery uses a
host-owned directory on a filesystem supporting hard links. Keep the definition
used for the run. Delivery checks both its profile digest in the saved harness
snapshot and its schema digest in the validation report.

## Use the same input with lmx

With credentials for the profile's model, run the following against the file
prepared above. This command makes a model request.

```sh
lmx run --config none --agent examples/agents/activity-digest --output-format json - \
  < tmp/activity-digest/window.json
```

Use `mix lmx` from a source checkout. On exit status zero, read
`structured_result.value` and retain `session_id` together with the window
start and store location. The host chooses when that result is approved for delivery.

Run `mix test test/lemieux/activity_digest_example_test.exs` for a scripted
comparison of both entry points, adjacent and empty windows, failure to
validate, and delivery retries after the sessions have ended.
