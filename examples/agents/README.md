# Compare two reusable agents

For a persistent conversation, try [review chat](review-chat/README.md).
It shares one reviewer across a Slack integration and an application inbox.
For independent jobs with selected decisions, try the
[standing reviewer](standing/README.md).

In the two one-shot examples below, each agent's `profile.json` and `result.schema.json` define the agent.
The other files supply input, exercise host policy, and check results.
To write and run your own definition, follow [Define a reusable agent](../../docs/reusable-agents.md).

The [reviewer](pr-review/README.md) reads a saved diff. The
[digest](activity-digest/README.md) reads a five-minute window. Run their
contract tests from the repository root without a model or credentials:

```sh
mix test test/lemieux/pr_review_example_test.exs test/lemieux/pr_review_handoff_test.exs \
  test/lemieux/activity_digest_example_test.exs
```

### Try a model on four known inputs

The tests supply scripted answers. To evaluate the model's own answers, use
the following commands from the checkout. The preparation step makes fresh
copies of the definitions for the named model and writes the two digest
inputs. Use a new directory for each trial so you can compare the answers
alongside the exact profiles that produced them.

```sh
mkdir -p tmp
trial=tmp/agent-trial-1
mix run examples/agents/prepare_trial.exs "$trial" ollama:gemma4:12b
```

With that model already installed on your local Ollama server, run:

```sh
run_case() {
  mix lmx run --config none --router direct --base-url http://127.0.0.1:11434/v1 \
    --agent "$trial/$1" --sessions-dir "$trial/sessions" \
    --output-format json - < "$2" > "$trial/$3.json"
}
run_case pr-review examples/agents/pr-review/sample.diff defect
run_case pr-review examples/agents/pr-review/clean.diff clean
run_case activity-digest "$trial/populated.json" populated-result
run_case activity-digest "$trial/empty.json" empty-result
```

A passing case exits zero and produces a validated `structured_result`.
Read its `value` against the expected behavior. The exact wording can vary.
For a rejected answer, record the exit status and `structured_result.reason`.
Use the session ID to look up the transcript under `$trial/sessions`.

| Input | What to look for |
| --- | --- |
| Stock regression | A finding on `lib/inventory.ex`, line 2, explaining that zero stock now counts as available and citing the changed comparison. |
| Documentation-only change | An empty findings list. |
| Populated window | The digest reports 62 inventory records synced. Both maintenance events fall outside this window. |
| Empty window | The digest reports no activity and returns an empty highlights list. |

In a local `gemma4:12b` trial, both digests passed. The first reviewer
returned its clean review inside Markdown fences and ran out of output
tokens on the regression. Raising its token limit from 2,048 to 8,192
fixed neither case. At the original limit, adding the compact JSON
instruction now in the reviewer produced a valid, accurate clean review.
The model still failed the stock regression. Keep both inputs when
evaluating a model for unattended review.

Keep the inputs, profile, schema and grading criteria fixed when comparing
models. When iterating on instructions, keep the model fixed and save each
revision in a fresh trial directory.
