# Agent-selected memory

An `lmx` agent can decide during its ordinary tool loop that a fact is worth
keeping. You choose the longest lifetime it may use. The default is `off`.
The TUI and `lmx run` share the same extension. Try it for one conversation
or headless run:

```sh
lmx --agent-memory session
lmx run --agent-memory project "Remember for future exports in this project under export.format: Use quartz for press exports."
lmx agent-memory list
lmx run --agent-memory project --recall-key export.format "Prepare the press export using the approved format."
```

The model chooses whether to call the tool, the key, the exact passage, and
the lifetime. A model may skip a save or choose a different key. The list
command shows what it actually saved. To enable it for later runs, add
`"agent_memory": "session"` or `"agent_memory": "project"` to your version 1
personal config. `--agent-memory off` disables it for an invocation.
`lmx explain --agent-memory project` shows the extension and its tool without
starting a model. [Configuration](configuration.md)

| Mode | What the loop can save | Where it can be used |
| --- | --- | --- |
| `off` | The agent memory tool is absent. | The usual transcript, resume and curated memory files still work. |
| `session` | A user decision or constraint, or an exact observation from a successful `read` call. | This transcript, including after compaction and resume. A fork has its own memory. |
| `project` | Session records, plus durable user decisions and preferences useful in later work. | Project records are shared by runs with project memory enabled in the same local workspace and personal state directory. |

Choose `session` for a long investigation whose constraints will still matter
after compaction. Choose `project` when independent runs need to share an
agreement, especially when the next job can name the key. For a one-shot
task with all its inputs in the prompt, the default `off` avoids the tool
schema, instructions and any extra model turns.

For example, “Use cart 17 for today's run” belongs to the session. “All press
exports for this repository use quartz” can justify a project record.
The tool tells the model to skip transient chatter, guesses and credentials.
The host checks each quote against the latest dispatched request. A record
can cite the current user message or one of its eight most recent successful
reads. Earlier conversation turns can be cited when the user restates a decision.
A successful file read can supply a **session observation**. It describes
what was read at the time. A later agent should check the file before acting
on an assumption that it still has those contents.

## Getting a memory back

- **After compaction**, the extension can supply up to two current session
  decisions whose sources have fallen out of view. Records carry their
  original session, entry and revision. Read observations are available by
  explicit lookup. `/clear` ends automatic continuity for the cleared
  sources. Saved session records can still be explicitly recalled or forgotten.
- **In a fresh project session**, the model can list keys and recall the
  ones it judges relevant. Listing keys keeps the saved passages out of
  unrelated requests.
- **For a known job**, give the invocation `--recall-key KEY`. Repeat the
  flag when the workflow needs several decisions. The complete requested
  set must resolve in the project grant and fit the input budget. Explicit
  project keys take priority over automatic session continuity. A scheduler
  can start a new `lmx run` this way for each event.

Automatic evidence uses the existing request-preparation hook, which skips
duplicate visible sources and records the selected source IDs, revisions
and canonical bytes. Its default added-input limit is 2,048 bytes. Capture
and lookup call no extraction or embedding model. A model-initiated tool
call and the subsequent turn consume the run's ordinary request budget.

## Inspect, correct and forget

The TUI offers these commands while the extension is mounted:

```text
/agent-memory list session
/agent-memory list project
/agent-memory show project export.format
/agent-memory forget project export.format ENTRY_ID
```

You can also manage the current workspace's durable records from a script
or terminal, including when agent recording is switched off:

```sh
lmx agent-memory list
lmx agent-memory show export.format
lmx agent-memory forget export.format ENTRY_ID
```

These commands run without inference. Use the entry ID printed by `list` or
`show` so a correction made by a concurrent run is protected. A model can
also correct a record by citing a new user decision and naming the previous
entry ID. Forgetting removes the saved excerpt from future memory lookup.
The original conversation, earlier answers, and a fork's copied conversation
history retain their own lifetimes.

Project records live under the personal state directory, in
`agent-memory/<workspace-hash>/`. The root of the current Git worktree
defines a workspace, falling back to the working directory outside Git.
Each worktree therefore gets its own project scope. `-C DIR` chooses the
workspace for both runs and management commands. Session-only records live
with their transcript. Project mode needs a personal state directory on a
POSIX filesystem. On macOS and Linux, including WSL2 with the state directory
in its Linux filesystem, both lifetimes are available. On native Windows,
use `--agent-memory session`. The project backend requires owner-only POSIX
permissions and atomic file replacement.
Memory calls follow the normal tool policy. The default `auto` mode allows
the bounded edits you enabled, `ask` can request approval for writes, and
`read_only` allows inspection. Explicit permission rules still apply.

## Existing memory files and embedding hosts

The TUI's `/memory TEXT` and `/memory --project TEXT` save lines you want
included as instructions at session startup. Agent-selected memory has its
own storage and lifetime controls. Enable both when you want both behaviors.

An Elixir host can mount `Lemieux.Extensions.AgentMemory` with
`mode: :session`, or `mode: :project, directory: private_workspace_directory`.
A host that supplies its own capture or read policy can instead mount
`Lemieux.Extensions.SourceMemory`. The [offline example](https://github.com/houllette/lemieux/blob/main/examples/source_memory.exs)
demonstrates a registered event retrieving a cited setting from an earlier
session with a scripted provider.

The design borrows the distinction between thread state and cross-thread
namespaces from LangGraph. Letta also lets agents decide which durable facts
to save and gives the operator a way to inspect them. In Lemieux, a bounded
tool call inside the current loop makes that decision observable under the
host's existing permissions and request budget. [LangGraph memory overview](https://docs.langchain.com/oss/python/concepts/memory) · [Letta memory](https://docs.letta.com/configuration/memory)
