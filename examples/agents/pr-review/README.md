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
Code.require_file(Path.join(dir, "host.exs"))
{:ok, reviewer} = Definition.load(dir)
diff = File.read!(Path.join(dir, "sample.diff"))
store = Lemieux.Store.JSONL.new("tmp/review-sessions")

{:ok, _} = Lemieux.Supervisor.start_link(name: MyApp.Reviewers)
alias Lemieux.Providers.Scripted
provider = Scripted.new([Scripted.complete(~s({"summary":"Example response","findings":[]}))])

reviewed_sha = String.duplicate("a", 40)
request = %{id: "job-17", repo: "example/project", number: 12, head: reviewed_sha}
{:ok, job} =
  PullRequestReview.run(reviewer, request, diff,
    supervisor: MyApp.Reviewers,
    provider: provider,
    store: store
  )

{:ok, review} = PullRequestReview.review(reviewer, store, job)
{job.session_id, review}
```

An application mounts the supervisor once and supplies its provider and store.
`Definition.load/1` reads the two files once. A host can reuse the resulting
definition for independent sessions. The helper calls `Definition.run/3`
with a digest of the job ID, repository, PR number, head and submitted diff.
It saves that identifier in the session even when a hook redacts the input.
An invalid answer returns an error with the validation reason and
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
findings themselves are model judgments. The CLI example runs a standalone
review. Use the embedded example for the checked approval flow below.

## Approve a comment and label

Persist the returned `job` as one immutable record. Give each new submission
a fresh job ID. The [host example](host.exs) checks the saved identifier
before showing the review and again before preparing actions. A session
from another job or a standalone run fails with `{:error, :no_validated_result}`.
Continue the IEx example above to simulate approval for an unchanged PR.

```elixir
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
