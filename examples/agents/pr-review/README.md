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
alias Lemieux.Agent.Definition

dir = "examples/agents/pr-review"
{:ok, reviewer} = Definition.load(dir)
diff = File.read!(Path.join(dir, "sample.diff"))
store = Lemieux.Store.JSONL.new("tmp/review-sessions")

{:ok, _} = Lemieux.Supervisor.start_link(name: MyApp.Reviewers)
alias Lemieux.Providers.Scripted
provider = Scripted.new([Scripted.complete(~s({"summary":"Example response","findings":[]}))])

{:ok, %{structured_result: report, session_id: id}} =
  Definition.run(reviewer, diff,
    supervisor: MyApp.Reviewers,
    provider: provider,
    store: store
  )

{id, report["value"]}
```

An application mounts the supervisor once and supplies its provider and store.
`Definition.load/1` reads the two files once. A host can reuse the resulting
definition for independent sessions. A completed review returns a validated
value. An invalid answer returns an error with the validation reason and
session ID. The host can look up the transcript after the session ends.

## Call it from lmx

With credentials configured for the model in the profile, this command makes
a model request. Run it from the repository root:

```sh
dir=examples/agents/pr-review
lmx run --config none --agent "$dir" --output-format json - < "$dir/sample.diff"
```

Use `mix lmx` in place of `lmx` from a source checkout. `--config none`
ignores personal CLI configuration. The profile's empty tool list lets the
reviewer work solely from the supplied diff.

On exit status zero, read `structured_result.value` and retain `session_id`
for the transcript. The result certifies the shape of the answer. The
findings themselves are model judgments. A host can save them, ask someone
to review them, or deliver them under its own policy.

## Approve a comment and label

The [host example](host.exs) starts with a job accepted for a selected
repository and PR. When the reviewer finishes, the host records the job ID,
repository, PR number, head SHA, diff digest and review session ID. The approval screen
shows the saved review and records the user's decision against that exact job.
Continue the IEx example above with a fixture commit for an unchanged PR.

```elixir
Code.require_file("examples/agents/pr-review/host.exs")
reviewed_sha = String.duplicate("a", 40)
revision = PullRequestReview.revision(reviewed_sha, diff)
job = %{id: "job-17", repo: "example/project", number: 12, revision: revision, session_id: id}
decision = %{status: :approved, job: job}
# In production fetch the current head and diff again before publication.
current = PullRequestReview.revision(reviewed_sha, diff)
PullRequestReview.actions(reviewer, store, job, decision, current)
```

Changing the base can change the diff while leaving the head unchanged.
When approval, head and diff still match, the helper reads
the original validated report and returns a comment body and an
`agent-reviewed` label for the job's PR. Run
`mix test test/lemieux/pr_review_handoff_test.exs` to exercise the handoff
offline. Your Phoenix application authenticates webhook deliveries and approvers,
persists jobs and decisions, checks the head and diff with GitHub immediately before
publishing, and sends the actions. It tracks delivery separately for each
job and operation so a retry after posting the comment can finish the label.
An ambiguous response requires reconciliation with GitHub before resending.
