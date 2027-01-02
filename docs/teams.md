# Lemieux Teams

Give the lead a goal. It can split the work, choose specialists, keep them
available for follow-ups and bring their evidence or changes back together.
**Start a team or swarm explicitly.** Plain `lmx` and `lmx run` start
one agent with [read-only scouts](subagents.md). Setting team preferences
keeps that default.

## Start a team

Press **F6** in an idle coding session. Choose **Start team** (**g**) for
direct assignments or **Start swarm** (**u**) to let members claim work.
You can also type `/team` or `/team swarm`. With a draft in the composer,
F6 copies it into the wizard, including the full text of collapsed pastes.
**Esc** keeps the original chat and draft.

If you are [planning together](workflows.md#planning-with-an-approval-boundary),
type `/team` directly from that conversation. The wizard copies **Goal**,
**Done**, **Scope** and any open **Steps** into editable fields. It starts
at the first missing detail, or at **Mode** when the brief is complete.
**Shift+Tab** moves back through the filled fields. The lead gets the brief
you review, including any proposed steps you keep. Your original chat stays
in its own session.

1. **Describe the goal.** Give the lead the result you want and where to
   start. Include any context it needs from the current conversation.
   The lead gets a new session with its own transcript.
2. **Define done.** Name a check, a deliverable or a decision. Leave this
   blank to have the lead propose checks. Add scope limits such as files to
   leave alone. These instructions complement the host's permissions.
3. **Choose how the team works.** Confirm the mode and choose models for
   the lead and for new teammates. Type to search across configured
   providers. **Page Up** and **Page Down** move by the number of models
   on screen and stop at the first or last choice. On **Lead** and
   **Members**, use **←** and **→** or click
   the arrows to cycle through the highlighted model's reasoning efforts.
   **Enter** advances and **Shift+Tab** goes back.
4. **Review the brief.** Select any answer to edit it. **Draft plan** saves
   the previous chat and sends the brief to the lead. This is the first
   request to the lead. The lead can investigate with read-only tools, ask
   questions and record tasks. It cannot delegate, run shell commands
   or edit the workspace while planning.
5. **Review the lead's plan.** Check the proposed assignments, dependencies
   and verification against the goal. Press **r** to request changes.
   **Esc** lets you read the chat and **F5** brings the review back.
   Press **a** and then **Enter** to approve the displayed revision and
   start execution. An empty draft cannot be approved. During this
   review, `/plan` and `/plan approve` reopen the plan for confirmation.
   If planning stops early, **F5** shows any saved assignments and flags
   the interruption. Ask for changes to have the lead finish the plan.

The lead manages staffing, communication and follow-ups. You can
inspect progress whenever you want. A change to the approved obligations
needs a fresh review. `/plan edit TEXT` requests one. `/plan end` suspends
the team workflow. `/new` returns to an ordinary session.

Try a request that has two related questions and one shared decision.

> Trace how the client retries timed-out requests and how the server handles
> duplicate requests. Have the two investigators compare their evidence.
> Get an independent assessment of the failure case. Give me a proposed
> fix with file references and call out disagreements.

You can also open the wizard at startup or run unattended with a shared
request allowance.

```sh
lmx --team --prompt "Investigate retries and duplicate requests"
lmx run --swarm --max-total-requests 80 "Review all importers for inconsistent error handling. Compare evidence and report the exceptions."
```

`--prompt` prefills the wizard's goal. While the terminal starts, you can
edit the goal. Pressing **Enter** during startup leaves it for the wizard.

**`lmx run --team` and `lmx run --swarm` start directly** with your
configured provider.
Include the goal, constraints and required checks in the prompt.
The interactive approval step does not run in this mode.

To try the mechanics without credentials, run
[the scripted example](../examples/teams.exs) from a checkout with
`mix run examples/teams.exs`. A QA specialist claims a boundary check,
subscribes to a topic and wakes a colleague with a direct question. The
script checks that QA received the published evidence and the lead
received both reports.

## Choose how work is divided

| When | What the lead can do |
| --- | --- |
| One file or tightly coupled edits | Work directly |
| A short investigation with one answer | Send a [read-only scout](subagents.md) a bounded question |
| Related work with follow-ups | Assign named specialists in an orchestrated team |
| Several possible owners for independent work | In swarm mode, offer tasks and let members claim them |
| Independent changes with agreed interfaces | Give writers disjoint paths and review their patches together |

`--team` uses the configured mode, normally direct assignments.
`--swarm` selects swarm mode. The lead still owns the final answer.
A flag guides the model. The model chooses whether and when to launch
specialists. For short work, the extra context and coordination can cost
more than they save.

Each member is a real Lemieux session with its own id, transcript,
provider requests, role and tools. A new member sees its assignment and
role instructions. It does not inherit the lead's conversation. The lead
should include the relevant interface, evidence to return and stopping
rule. An assignment to an existing member keeps that member's prior work.
Members cannot create teams or grant themselves new tools.

Tasks can depend on earlier task ids. The coordinator releases a slot
when a member finishes and schedules eligible work. A failed prerequisite
blocks its dependents. A claim has one winner, even if several peers try
at once. The winner finishes its current assignment first. A reported task
means the member returned an answer. The lead still needs to check it.

Before the first assignment, the lead can call `status` to see the mode,
lead model and new member preference. This starts no workers.
For a large team, `status` and `wait` return a compact list of owners
and task states when full details would exceed the tool output limit.
The lead can ask for `status` by `name` or `task_id`. The host also keeps
exact scopes and dependencies if it has to shorten the saved summaries.
The `wait` action parks the caller for up to 25 seconds by default.
Set `timeout_ms` between 0 and 90000 to change that interval. A timeout
returns the current status and leaves the work running. Waiting on active
work counts as progress. Repeated checks of a settled team still trigger
the ordinary loop guard.

## Inspect or direct the work

You can leave management to the lead. For a closer look, open **Tasks**
with **F6**. While the lead is idle, press **m** to choose the lead model
or **n** for new teammates. Type to filter across providers, **Enter** to
apply or **Esc** to go back. Existing members keep their models. Your
draft stays in the composer.

Select a member to see live output. Press **v** for its
full current or queued assignment and session id, **t** to write a message
and **Ctrl+Enter** to send it. **c**, then **y**, stops only that member.
If that leaves work unfinished, the lead gets a reminder to explain the gap
and respect the stop. An idle specialist remains available without a busy
indicator.

| Command | Effect |
| --- | --- |
| `/team` | Open setup in an ordinary chat. In a team, show model settings, mode, members, usage and direct peer delivery counts |
| `/team lead PROVIDER:MODEL` | Switch the lead's session model |
| `/team model PROVIDER:MODEL` | Use a specific model for future members, including writers |
| `/team model lead` | Use the lead's model at the time each member starts |
| `/team model auto` | Restore role defaults, falling back to the lead |
| `/team members` or `/team tasks` | Inspect model choices, status, dependencies and ownership |
| `/team board` | Read recent posts and direct messages as the operator |
| `/team board api after 0` | Read a topic from the beginning. Continue after the last sequence shown |
| `/team board @qa` | Find messages sent or received by QA |
| `/team message qa Check the zero case` | Send guidance. An idle recipient can wake and use its remaining allowance |
| `/team pause` and `/team resume` | Hold or release new dispatches. Running turns can finish. The clock continues |
| `/team swarm` and `/team orchestrate` | Open setup in that mode or switch a live team. Existing ownership stays in place |
| `/team stop` | Cancel outstanding work and retire the team. The last roster and messages remain inspectable |

Inspection consumes no model requests and cannot mark messages read.
During an active assignment, cancelling the lead also cancels its team.
A stopped team can be replaced by a new one on a later assignment.

## Messages and delivery

The team runs on one BEAM node. A temporary supervised coordinator
monitors the lead and members. It serializes claims and posts in its
mailbox and commits events to the lead's transcript. The sender's outbox,
recipients' inboxes and topic history are views of that journal. There is
no separate board service. Waiting on progress parks a monitored caller.

Members can send direct questions and handoffs, share evidence on the
default `team` topic, or subscribe to a narrower topic such as `api`.
A message needs `text` and exactly one of `to` or `topic`. For example,
a specialist might call `team` with

```json
{"action":"message","to":"client","kind":"question","text":"Does this code retry a 409?"}
```

A sender can attach evidence references, a task id, `reply_to` or a
sender-specific `key` to deduplicate a retry. Subscriptions apply at
publication time. Earlier topic posts remain available through `board`.
An ordinary member sees its own direct conversations and public topics.
An independent reviewer can communicate only with the lead. The lead
sees aggregate peer counts. The operator can read all messages in the
lead's journal, including peer conversations.

Before each model turn the runtime adds a bounded page of unread messages
to the request, labelled as untrusted data. Acknowledgement requires the
audited request to include that page and the session to commit a complete
assistant response. An interrupted attempt can see the page again. A
delivery receipt establishes what reached a model. The lead still needs
to check how the recipient used that evidence. Every result goes directly
to the lead.

A direct question, handoff or answer that references a question can wake
an idle recipient. Broadcasts wait for its next request. This limits
unnecessary turns and reply loops. The lead waits for active assignments
before finishing. Late reports and unclaimed work can send it back for
another pass. A blocked or interrupted task should appear in the final
answer if the lead could not resolve it.

## Models and limits

By default, new members follow the current lead unless you assigned their
role a model. For a specific pairing, choose two tool-capable models from
the wizard or use `--model` and `--team-model` at launch.
For example, if your [Codex Pooler](providers.md#use-codex-pooler) serves
both models, this gives the lead Sol and new members Luna.

```sh
lmx --router codex_pooler --model codex_pooler:gpt-6.2-sol \
  --team-model codex_pooler:gpt-6-luna --team
```

The two choices are independent. Lemieux does not rank model names.
Type `/team lead ` or `/team model ` to search the available models.
The lead setting changes the session itself. A member selection only
applies to new sessions. Even after a follow-up, each existing member
keeps its original model, provider and history. Check `/team members` to
see what actually ran. A new member must still support its role's tools
and any fixed reasoning effort.

The wizard lets you set the two reasoning efforts independently. For
example, choose a high effort for the lead, then choose `lead` for members
and use a lower effort on that same model. A model change resets the
picker to its default. Leave it there to keep the configured behavior.
The arrows appear only for models that offer a permitted level.
With `auto`, each role can use a different model, so the wizard keeps role
defaults. A fixed effort in a role profile always takes precedence.

To save a member preference, set `teams.member_model` in your personal
[configuration file](configuration.md#teams). An explicit model or `lead`
overrides all role models. Choose `auto` to let the lead use the role models
again. `--team-model` takes priority over the file. It never starts a
team on its own. The wizard, **F6** and `/team model` change the member
selection only for the live session. The wizard's member effort applies
to that selection on its original model. Supply credentials through
the normal [provider configuration](providers.md).
For separate direct endpoints, set `providers.<name>.base_url` for each
one that needs an override. The [global gateway](providers.md#gateways-and-routes)
set by `--base-url` or `LMX_BASE_URL` takes precedence across direct providers.

```json
{
  "version": 1,
  "teams": {
    "mode": "orchestrated",
    "member_model": "auto",
    "max_active": 2,
    "profiles": {
      "researcher": {"model": "ollama:gemma4:12b", "max_requests": 16},
      "reviewer": {"model": "openai:gpt-5", "reasoning_effort": "high"},
      "docs": {"writer": true, "system": "Keep public examples executable."}
    }
  }
}
```

Use models your installation serves. The lead can select a profile and
request a supported reasoning effort at launch unless the profile or
wizard fixes one. It cannot submit credentials or arbitrary provider URLs. Each
provider can see that member's assignments, applicable workspace rules,
tool results and delivered messages. Choose profiles accordingly.

The built-in `researcher` and independent `reviewer` have `read`, `grep`
and `glob`. A reader profile can narrow `tools` to a subset, including
`[]`. The `writer` has scoped `read`, `write` and `edit`. Each also gets
the team actions appropriate to its role. An isolated writer has no shell.
Read-only operation, approval rules and disabled file tools still apply.
An unattended worker cannot accept an approval for itself. If its own
tool call needs an interactive decision it receives a denial and can
report the blocker. Approving the lead's request to start a writer does
not preapprove that writer's file operations.

| Setting | Default | Scope |
| --- | --- | --- |
| `max_members` | 6 | Named members per team, including retired members, up to 8 |
| `max_active` | 3 | Simultaneously running members, up to 8 |
| `max_tasks` | 128 | Assignments, offers and automatic wake-ups recorded per team, up to 128 |
| `max_turns` | 400 | Model turns per assignment. A profile can lower this |
| `max_requests` | 2000 | Provider requests per member across assignments, including retries and compaction. A profile can lower this |
| `timeout_ms` | 86400000 | Up to 24 hours per live team, bounded by the lead's remaining time |
| `max_wakes` | 12 | Automatic idle wake-ups per member on this live team. Set to 0 to require assignments |
| `writers` | `true` | Permit isolated writers where the host and checkout support them |

Each new assignment gets a fresh turn allowance. The member's request
count, cost and remaining time carry over. You can set `max_turns` and
`max_requests` from 1 to 10000. These defaults allow long investigations
and can consume many tokens. Teams have no implicit dollar cap. A profile
can set `max_cost_usd` for a priced route. For unpriced routes use request
limits. To bound all participants together, use `--max-total-requests`
or `--max-total-cost-usd`. Direct session limits apply to that session's
own work. See [session limits](cli.md#session-limits) for accounting,
unknown usage and resume. `lmx run` reports direct, delegated and combined
usage for a prompt with delegated receipts.

Use `lmx explain --team` to inspect `diagnostics.teams` without starting
a member. Plain `lmx explain` reports Teams disabled in the ordinary catalog.
`--no-team` or `"teams": false` removes Teams. `--no-delegate`,
`LMX_DELEGATE=0` or `"delegate": false` also removes the scout. An explicit
tool catalog, agent definition or restricted profile controls its own tools.
ACP editor sessions with a client filesystem bridge do not mount Teams.

## Writer review

Writers need a local, committed Git root and private storage outside the
checkout. The first writer captures a base including uncommitted work.
Other active writers share that base and work in separate checkouts. The
lead gives each an exact relative file or a directory ending in `/`.
Overlapping scopes are refused. Keep the shared interface and final wiring
with the lead. A later stage can capture a new base after the writers close.

1. The lead calls `team_write` with `spawn`, `task` and `paths`.
2. It waits for reports and calls `team review` for each writer. It follows
   each `next_offset` until the last page returns a digest. A new assignment
   invalidates the previous review.
3. It calls `team_write` with `integrate` and the accepted name/digest pairs.
   The host checks the exact changed paths and current checkout again.
   Drift or a failed check blocks acceptance. Failed application uses the
   [writer rollback and recovery protocol](writers.md#integration-and-recovery).
4. Built-in checks cover text and Elixir/JSON syntax. The lead verifies
   behavior after integration. Normal `lmx` verification and Git checkpoints
   apply when enabled. Review [undo limitations](everyday.md#taking-changes-back)
   before editing the same checkout during integration.

Integration changes files in the main checkout. It does not commit or push.
If the lead tries to finish with an unread patch, it gets a reminder to
review it or explain what remains unapplied. A refused patch stays separate.

On exit `lmx` drains the team before closing the lead's transcript.
After an interruption, use `/team members` to find the team id, preserved
patch digests, unconfirmed workspace cleanup or blocked transactions.
Look for `teams/TEAM_ID/artifacts/DIGEST.manifest.json` in the
[state directory](configuration.md). If there is no state directory or
it lies inside the checkout, look under `TEAM_ID/artifacts` in the system
temporary directory instead. Inspect those files before retrying. A
conflicting edit during rollback stays in place. Use the
[recovery procedure](writers.md#integration-and-recovery) to resolve the
transaction.

## Resume and embedding

Resuming a team session restores its planning requirement. When you
switch modes, later plans use the current assignment mode. A wizard
session remembers that mode across restarts. If review
was pending, check the live lead and member choices before approval.
The current host supplies the member preference again. To change it,
use **Esc**, **F6**, **n**, then return to review with **F5**.
Resuming an ordinary conversation keeps its original scope. Start a
new team from that conversation with **F6**.

In the installed app, `/update` resumes the current session, even if you
started with `--swarm` and later used `/new`. It keeps `--no-team` and
reads member defaults from the updated configuration. Idle readers
permit a restart. Before restarting, resolve open assignments and
integrate any patches you want to keep, or retire the team with `/team stop`.

A restart restores history. No previous queue, credential or write grant
is replayed. The lead can explicitly `reopen` a previously settled reader
with a new task after an interruption. This requires the original lead,
an unchanged reader transcript and checkout directory, a compatible
profile and fresh authorization. A fork cannot reopen the source's team.
It retains historical usage in its own accounting when it mounts a budget.
A stopped, timed-out or interrupted writer needs a fresh assignment in a
new workspace. Inspect any interrupted work before retrying it.

For an embedded host, the `Lemieux.Agent.Team` API is experimental.
Mount `Lemieux.Extensions.Team` on the harness and provide the same
string-keyed `:settings` shown above. Supply live `:providers` by profile
name to use different connections. A host grants writers explicitly
with `workspace: [directory: outside_path]` and can provide a `:checks`
callback there. Use `:authorize` to apply host policy at start, launch,
dispatch, reopening, tool use and integration.

Put host hooks on the harness before applying `Lemieux.Extensions.Team`.
The extension appends the inbox and completion checks. If you pass a
replacement `:hooks` list alongside `:harness` directly to
`Lemieux.start_session/1`, wrap it with `Lemieux.Agent.Team.Delivery.hooks/1`
to retain those checks. Otherwise the journal can contain a report that
the lead never sees. The `lmx` runtime preserves these checks when a host
supplies hooks at preparation or startup.

Call `Lemieux.Agent.Team.detach/1` before closing the lead to finish
cleanup and record any preserved patches. In normal operation a queued
`Lemieux.Session.follow_up/2` can start when the last active worker finishes.
Detaching defers that automatic dispatch during shutdown. Use `stop/1` to
retire the team permanently.

`Lemieux.Agent.Team.roster/1` reads a summary. `snapshot/2` adds a board
page. `inspect_member/3` opens a live session snapshot. `member_view/3` also
includes the full assignment. Pass the session id
when steering or cancelling a selection so a stale screen cannot target a
new member. The [complete offline example](../examples/teams.exs) uses
the same session and extension APIs as `lmx`.
