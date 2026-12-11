# Review a saved diff

This reviewer takes a unified diff as its entire input. It returns a summary and
findings with a severity, file, line, explanation, and supporting evidence.
The [profile](profile.json) holds the instructions, model, empty tool catalog,
and one-request budget. The [JSON Schema](result.schema.json) defines the
output for both entry points. Edit those two files to adapt the reviewer.

## Try it offline

From the repository root, run:

```sh
mix test test/lemieux/pr_review_example_test.exs
```

The [saved diff](sample.diff) changes a stock check so a quantity of zero
counts as available. The test sends its exact bytes through both hosts and
compares the validated findings and stored reports. A scripted provider
supplies the answers, including a malformed review and an incomplete turn.

## Call it from Elixir

In `iex -S mix` at the repository root, run:

```elixir
dir = "examples/agents/pr-review"
Code.require_file(Path.join(dir, "reviewer.exs"))
diff = File.read!(Path.join(dir, "sample.diff"))

{:ok, _} = Lemieux.Supervisor.start_link(name: MyApp.Reviewers)
alias Lemieux.Providers.Scripted
provider = Scripted.new([Scripted.complete(~s({"summary":"Example response","findings":[]}))])

{:ok, %{structured_result: report, session_id: id}} =
  PRReview.run(diff,
    supervisor: MyApp.Reviewers,
    provider: provider,
    store: Lemieux.Store.JSONL.new("tmp/review-sessions")
  )

{id, report["value"]}
```

An application mounts the supervisor once and supplies its provider and store.
[PRReview.run/2](reviewer.exs) returns a validated value on success. An invalid
answer returns an error with the validation reason and session ID. The host can
look up the transcript after the session ends.

## Call it from lmx

With credentials configured for the model in the profile, this command makes
a model request. Run it from the repository root:

```sh
dir=examples/agents/pr-review
lmx run --config none --no-delegate \
  --extension-profile "$dir/profile.json" \
  --output-schema "$dir/result.schema.json" \
  --output-format json - < "$dir/sample.diff"
```

Use `mix lmx` in place of `lmx` from a source checkout. `--config none`
ignores personal CLI configuration. `--no-delegate` withholds the CLI's
repository scout so the reviewer sees only the supplied diff.

On exit status zero, read `structured_result.value` and retain `session_id`
for the transcript. The result certifies the shape of the answer. The
findings themselves are model judgments. A host can save them, ask someone
to review them, or deliver them under its own policy.
