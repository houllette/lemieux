defmodule Lemieux.Conversation do
  @moduledoc """
  What an interactive front end decides, with nothing about how it draws.

  A person talking to a session generates two kinds of input — lines they
  type, and events the session emits — and both need the same set of
  decisions made about them: is this line a prompt, a steer, or the answer to
  a question the agent asked? Has the turn ended, and should the status line
  appear this time? Those decisions are kept here so an embedded host can
  share them with the TUI.

  It is a pure fold, in the same shape as `Lemieux.Turn`: `input/2` and
  `event/2` take a conversation and return a new one plus a list of effects.
  Nothing here writes, reads, sends or calls. That keeps the input decisions
  testable without a terminal or provider.

  ## Why the effects are a list rather than a return value

  A single input often has to do two things — steer the turn *and* say that
  it landed, cancel *and* stop waiting on a question — and an interpreter that
  received one instruction would have to infer the second from the struct.
  The list is ordered, and front ends run it in order.

  ## The effects

  Output, which the front end shows:

    * `{:write, text}` — a fragment of the model's answer, with no line
      ending. Streamed as it arrives, so a terminal appends and a widget
      extends the last line. Kept distinct from `:say` because the model's
      answer is the conversation, and everything else is `lmx` talking about
      it — which is exactly the line a TUI needs in order to style them
      differently.
    * `{:say, text}` — a complete line from `lmx` itself.
    * `{:asked, question}` — the agent asked something; the next line answers
      it rather than starting a turn.
    * `{:approval, call}` — a hook parked a tool call; a short reply (`y`,
      `n reason`) answers it. See "Approvals" below.
    * `:ready` — ready for another line.
    * `:idle` — a turn just ended. Emitted only on the transition, never on a
      redraw: a blank line reprints a prompt without anything having
      finished, and a listener that heard `:idle` for that could not tell it
      from a turn ending.

  Actions, which the front end performs against the session:

    * `{:prompt, text}`, `{:steer, text}`, `{:answer, call_id, text}`
    * `:help`, `:context_status`, `:cancel`, `:compact`, `:new`, `:refresh`,
      `:provider_status`, `{:set_provider, provider}`
    * `{:reflect, :assessment | :opportunities}`, `:mine_opportunities`
    * `:feedback`, `{:feedback, submission}`
    * `:model_status`, `{:set_model, spec}`, `{:set_standard_model, spec}`, `:reasoning_effort_status`,
      `{:set_reasoning_effort, effort}`
    * `:name_status`, `{:set_name, text}`, `:colour_status`,
      `{:set_colour, text}` — what this sitting calls the session and what
      colour it draws its accents in. Parsed here so both front ends read one
      grammar, and performed there because neither answer belongs to the
      session: nothing is written, and a resumed session is relabelled by its
      own id again.
    * `:resume_status`, `{:resume, session_id}`
    * `:toggle_elixir_mode`
    * `:copy`
    * `:habs`
    * `:tools_status`, `{:enable_tools, names}`, `{:disable_tools, names}`
    * `:mcp_status`, `{:mcp_add, path}`, `{:mcp_remove, name}`,
      `{:mcp_reconnect, name_or_all}`, `:quit`
    * `{:approve, call_id}`, `{:deny, call_id, reason}` — the answer to a
      parked tool call, through `Lemieux.Session.resolve_tool/3`.
    * `{:shell, command}` — `!command`: run it in the session's environment
      for the person, show what it printed, and share it with the next
      message. See "A person's own commands" below.
    * `:diff`, `{:export, path | nil}`, `:doctor` — the working tree's
      changes, the conversation as Markdown, and a readable health check.
    * `{:undo, force?}`, `{:rewind, turns, force?}` — put back the files the
      agent changed, from `Lemieux.Checkpoint`; `{:redo, force?}` takes the
      last undo back.
    * `:permissions_status`, `{:set_permission_mode, mode}`,
      `{:remember_permission, rule}`, `{:forget_permission, rule}`
    * `:verify_status`, `{:set_verify, boolean}`, `:delegate_status`,
      `{:set_delegate, boolean}`
    * `:init`, `{:memory, :personal | :project, text}`
    * `:mcp_prompts`, `{:mcp_prompt, command, arguments}` — list the MCP
      servers' prompts, and send one as a message.
    * `{:resume_list, :all}` — `/resume all`, every stored session rather
      than this directory's.

  ## A person's own commands

  `!command` is the person's, not the model's: it runs through the same
  environment the agent's `bash` does — so a sandbox or a credential policy
  holds for it too — and its output is shown and then carried into the next
  message the person sends, marked as theirs. Not a turn of its own: running
  `git status` to show the agent something should not cost a request and an
  answer about `git status`. `/undo` leaves a note the same way, because a
  model that is not told its edits were put back reasons from files that no
  longer exist. `pending_context` holds those notes until a prompt or steer
  carries them.

  `:compact` is the one that answers back: `Lemieux.Session.compact/2` is
  synchronous, so a front end runs it and feeds the result in as
  `event(conversation, {:compaction_result, result})`. Making the pure module
  wait for it would have made it not pure, and making it fire-and-forget would
  have thrown away the only thing worth reporting.

  Performing the effects is `Lemieux.Conversation.Dispatch`'s job for
  everything both front ends do the same way — the session calls, and the
  answers they fold back in. What a front end does differently (where its
  prompt goes, what it draws) stays in the front end.

  ## Commands are modules

  Every slash command is a `Lemieux.Conversation.Command`: one module that
  says what it is called, how the rest of its line is read, and what
  performing it does. `new/1` takes `commands: [module]` and puts them ahead
  of the built-ins `Lemieux.Conversation.Command.Builtin` lists — a host
  module with a built-in's name replaces it — and `input/2` finds the module
  by the name after the slash. `commands/2`, `help/2` and `command_action?/2`
  read the same registry, so `/help`, the completion menu and a host's
  `command_policy` cannot disagree about which commands exist. The
  arity-one forms describe the built-ins alone, for a caller with no
  conversation in hand.

  ## Approvals

  A `before_tool_call` hook that answers `:pending` parks the call, and the
  session says so with an `:approval` entry and a `{:tool_approval, call}`
  event. Both are folded here into `approvals`, oldest first, so a front end
  can show the call and know it is waiting on somebody. While one is parked
  and no question is, a short typed reply answers the oldest — `y`, `yes`,
  `allow` run it; `n`, `no`, `deny`, each with an optional reason after it,
  refuse it — and `/approve` and `/deny` name one when several wait. Any
  other line is a steer, said with a reminder, because a steer lands at the
  next turn boundary and there is no boundary until the call resolves.

  The decision, whoever made it, arrives back as the entry the session
  writes when the call resolves — this host's answer, another host's, or
  the timeout's — and that is what clears the waiting state, so two hosts on
  one session cannot both believe the call is theirs to answer. The tool
  result that follows says what became of it.

  ## Capturing feedback without touching the transcript

  `/feedback` opens a short dialogue owned by `Lemieux.Feedback.Dialogue`:
  which moment, what should have happened, and at most three questions that
  change where the record goes. While it is open every typed line is an
  answer, and the only command it accepts is `/cancel` — a half-answered
  capture that silently became a prompt would put a complaint into the
  conversation it is about.

  It answers back twice, in the `:compact` shape. `:feedback` asks the front
  end for the entries a person can point at (`event(conversation,
  {:feedback_anchors, anchors})`), because only the front end holds the
  session; `{:feedback, submission}` asks it to write the record
  (`event(conversation, {:feedback_result, result})`). Nothing in either
  direction appends to the transcript, which is the whole point: resume and
  replay are byte-for-byte what they would have been.
  """

  alias Lemieux.Context
  alias Lemieux.Conversation.Accounting
  alias Lemieux.Conversation.Columns
  alias Lemieux.Conversation.Command
  alias Lemieux.Conversation.Command.Builtin
  alias Lemieux.Conversation.Estimate
  alias Lemieux.Conversation.Events
  alias Lemieux.Conversation.Messages
  alias Lemieux.Feedback.Dialogue
  alias Lemieux.Tool.Profile

  @type option :: %{
          required(:label) => String.t(),
          optional(:description) => String.t() | nil,
          optional(:diagram) => String.t() | nil,
          optional(:preview) => String.t() | nil
        }

  @typedoc """
  One field an MCP elicitation asks for: its name, its JSON Schema type and
  the server's description of it. `Lemieux.MCP.Elicitation` casts the typed
  answer to the type; this only shows what was asked.
  """
  @type field :: %{
          required(:name) => String.t(),
          optional(:type) => String.t(),
          optional(:description) => String.t() | nil
        }

  @typedoc """
  What the agent asked. `ask_user` carries `options`; an MCP elicitation may
  carry a `title` and the `fields` its schema requested, and both are
  rendered when present.
  """
  @type question :: %{
          required(:call_id) => String.t(),
          required(:question) => String.t(),
          optional(:options) => [option()],
          optional(:title) => String.t() | nil,
          optional(:fields) => [field()],
          optional(:ask_user) => boolean(),
          optional(:questionnaire) => boolean(),
          optional(:questions) => [map()]
        }

  @typedoc "A tool call a hook parked, waiting for somebody to decide."
  @type approval :: %{call_id: String.t(), name: String.t(), arguments: map()}

  @type effect ::
          {:write, String.t()}
          | {:say, String.t()}
          | {:asked, question()}
          | {:approval, approval()}
          | {:approve, String.t()}
          | {:deny, String.t(), String.t() | nil}
          | {:prompt, String.t()}
          | {:steer, String.t()}
          | {:answer, String.t(), String.t() | map()}
          | :ready
          | :idle
          | :help
          | :context_status
          | :cancel
          | :compact
          | :retry
          | :update
          | {:reflect, :assessment | :opportunities}
          | :mine_opportunities
          | :feedback
          | {:feedback, Dialogue.submission()}
          | {:bug_report, String.t(), non_neg_integer() | nil}
          | {:bug_submit, map()}
          | {:account_usage, String.t(), map() | nil}
          | :new
          | :refresh
          | :provider_status
          | {:set_provider, String.t()}
          | :model_status
          | {:set_model, String.t()}
          | {:set_standard_model, String.t()}
          | :reasoning_effort_status
          | {:set_reasoning_effort, String.t()}
          | {:set_fast_mode, String.t()}
          | :priority_status
          | {:set_priority, String.t()}
          | :name_status
          | {:set_name, String.t()}
          | :colour_status
          | {:set_colour, String.t()}
          | :theme_status
          | {:set_theme, String.t()}
          | :resume_status
          | {:resume, String.t()}
          | :toggle_elixir_mode
          | :copy
          | {:copy, :source}
          | :habs
          | :tools_status
          | {:enable_tools, [String.t()]}
          | {:disable_tools, [String.t()]}
          | :mcp_status
          | {:mcp_add, Path.t()}
          | {:mcp_remove, String.t()}
          | {:mcp_reconnect, String.t() | :all}
          | {:attach, String.t() | nil}
          | :detach
          | :quit
          | {:shell, String.t()}
          | :diff
          | {:export, String.t() | nil}
          | :doctor
          | {:undo, boolean()}
          | {:rewind, pos_integer(), boolean()}
          | {:redo, boolean()}
          | :permissions_status
          | {:set_permission_mode, String.t()}
          | {:remember_permission, String.t()}
          | {:forget_permission, String.t()}
          | :verify_status
          | {:set_verify, boolean()}
          | :delegate_status
          | {:set_delegate, boolean()}
          | :init
          | {:memory, :personal | :project, String.t()}
          | :mcp_prompts
          | {:mcp_prompt, String.t(), String.t()}
          | {:resume_list, :all}
          | {:tasks, :open | :add | :link | :cancel | :clear | :stop | :watch | :follow_up}

  @type t :: %__MODULE__{
          model: String.t() | nil,
          model_chosen?: boolean(),
          reasoning_effort: String.t(),
          fast_mode: String.t(),
          priority: String.t() | nil,
          context: Context.t(),
          spent_usd: number() | nil,
          measured_spent_usd: number(),
          unmeasured_requests: non_neg_integer(),
          estimated_usd: Estimate.t() | nil,
          estimated_requests: non_neg_integer(),
          estimate_unknown_reasons: [String.t()],
          estimate_sources: [String.t()],
          estimate_excludes: [String.t()],
          observed_request_ids: MapSet.t(),
          delegated_spent_usd: number() | nil,
          delegated_usage?: boolean(),
          busy?: boolean(),
          asking: String.t() | nil,
          question: question() | nil,
          approvals: [approval()],
          commands: [module()],
          reflecting: :assessment | :opportunities | nil,
          feedback: Dialogue.t() | {:pending, String.t()} | nil,
          bug_report: map() | nil,
          account_usage: map() | nil,
          usage_request_id: String.t() | nil,
          cost_bases: [String.t()],
          cost_references: [String.t()],
          noted_window?: boolean(),
          pending_context: [String.t()]
        }

  # `context: nil` rather than `%Context{}`, filled in by `new/1`: a struct literal
  # in a module body is a compile-time dependency, which `mix xref graph --label
  # compile-connected` fails the build over — an edit to `Lemieux.Context` would
  # otherwise recompile every front end. In a function body it is only an export
  # dependency.
  defstruct model: nil,
            # Whether anybody chose `model` — the person, or a host on their
            # behalf. False for a placeholder a host started on because
            # nothing named a model and no key was found (`unchosen/1`); a
            # model change makes it somebody's choice again.
            model_chosen?: true,
            reasoning_effort: "default",
            fast_mode: "off",
            priority: nil,
            # Where the session stands in its context window, as of the last
            # turn. Kept rather than asked for, because a snapshot copies the
            # whole transcript and a status line wants a number.
            context: nil,
            spent_usd: 0.0,
            measured_spent_usd: 0.0,
            unmeasured_requests: 0,
            estimated_usd: nil,
            estimated_requests: 0,
            estimate_unknown_reasons: [],
            estimate_sources: [],
            estimate_excludes: [],
            observed_request_ids: nil,
            delegated_spent_usd: 0.0,
            delegated_usage?: false,
            busy?: false,
            # The call_id of a question the agent is waiting on, or nil.
            asking: nil,
            # The complete question is separate from `asking` so consumers
            # that already treat that field as a call id keep doing so while
            # richer front ends can render the available choices.
            question: nil,
            # Tool calls a hook parked, oldest first. A short reply answers the
            # head; `/approve` and `/deny` name any of them.
            approvals: [],
            # The slash commands this conversation answers to, host modules
            # ahead of the built-ins. `[]` here and filled in by `new/1`,
            # because the built-in list is a function call and a call in a
            # struct default is a compile-time call this build fails on.
            commands: [],
            # Which kind of reflection is in flight, or nil. The opportunity
            # mode has a second half — parsing the answer into feedback records
            # — and the turn ending is the only signal that the answer exists.
            # Reading it back off the transcript would mean guessing which
            # assistant message was the reflection.
            reflecting: nil,
            # An open `/feedback` capture, or nil. While a
            # `Lemieux.Feedback.Dialogue` is here every typed line is an answer
            # to it. `{:pending, text}` is the gap between asking the front end
            # for anchors and getting them back, holding any prose that came
            # with the command.
            feedback: nil,
            # Whether the "nothing knows this model's window" note has been
            # said. Once per conversation, not once per turn.
            noted_window?: false,
            # What the next prompt or steer carries ahead of what is typed:
            # a `!command`'s output, a note that `/undo` put files back.
            # Newest first; see "A person's own commands".
            pending_context: [],
            bug_report: nil,
            account_usage: nil,
            cost_bases: [],
            cost_references: [],
            usage_request_id: nil

  @doc """
  A conversation with nothing said yet.

  ## Options

    * `:model` — what the session is running as, named in the note about an
      unknown context window.
    * `:model_chosen?` — `false` when nobody chose `:model`: see
      `unchosen/1`. Defaults to `true`, the case for a host that named the
      model it starts on.
    * `:reasoning_effort` — the model's selected effort, or `"default"`.
    * `:fast_mode` — requested faster service, or `"off"`.
    * `:commands` — `Lemieux.Conversation.Command` modules of the host's own,
      put ahead of the built-ins. A module whose name or alias is a
      built-in's replaces that built-in — see that behaviour's documentation
      for why. A module that is not a command raises, because it came from
      code and a conversation that quietly answered without it would hide
      the mistake.
  """
  @spec new(opts :: keyword()) :: t()
  def new(opts \\ []) do
    %__MODULE__{
      model: Keyword.get(opts, :model),
      model_chosen?: Keyword.get(opts, :model_chosen?, true) != false,
      reasoning_effort: Keyword.get(opts, :reasoning_effort, "default"),
      fast_mode: Keyword.get(opts, :fast_mode, "off"),
      priority: Keyword.get(opts, :priority),
      context: %Context{},
      observed_request_ids: MapSet.new(),
      commands: Command.registry!(Keyword.get(opts, :commands) || [])
    }
  end

  @doc """
  Marks the model this conversation runs on as one nobody chose.

  A host that found no key and nothing naming a model still has to start a
  session on something, and `lmx` starts on the first row of its provider
  table. The first prompt's missing-key line then named that row's vendor —
  "no API key for anthropic · set ANTHROPIC_API_KEY" — to somebody who had
  picked no vendor and was being steered to one, as Z.AI's row steered
  every keyless newcomer before it. Marked, the line says no provider key
  was found and every way to get one (`error_line/2`), and names no vendor.

  A model change — `/model`, `/provider`, a provider picked in a host's
  first-run panel — is a choice, and the line names its provider again.
  """
  @spec unchosen(conversation :: t()) :: t()
  def unchosen(%__MODULE__{} = conversation), do: %{conversation | model_chosen?: false}

  @doc "Restores the known-cost subtotal and unknown request count from a transcript."
  @spec restore_usage(conversation :: t(), entries :: [map()]) :: t()
  defdelegate restore_usage(conversation, entries), to: Accounting

  @doc """
  Where the session stands in its context window, in one line.

  Three numbers, each answering a different question: where the window
  stands, what the whole session has been billed for, and what it cost.
  An illustrative estimate leads while one is available so it stays visible
  on narrow terminals. The last request's own split — uncached input against cache reads against cache
  writes — used to be here too, as `cache 9.0k/0`, which said which number
  was which to nobody. It moved to `/context`, where the bands have labels
  and colours and where a reader went looking for it anyway.
  """
  @spec status(conversation :: t() | Context.t()) :: String.t()
  defdelegate status(conversation), to: Accounting

  @doc "Formats the current context and cost for an interactive front end."
  @spec context_report(conversation :: t()) :: String.t()
  defdelegate context_report(conversation), to: Accounting

  @doc """
  What this session has cost, as a status line and `/context` both word it.

  Public because the two of them have to agree: an unmeasured cost is the
  interesting case — one unpriced delegated request makes the whole total
  unknowable rather than merely smaller — and two copies of that rule is one
  copy that eventually says `$0.0000` instead.
  """
  @spec cost(conversation :: t()) :: String.t()
  defdelegate cost(conversation), to: Accounting

  @doc """
  Decides what a typed line means, given where the conversation stands.
  """
  @spec input(conversation :: t(), line :: String.t()) :: {t(), [effect()]}
  def input(conversation, line), do: line |> String.trim() |> typed(conversation)

  # An open capture owns the line before anything else looks at it. Falling
  # through to the command table would let `/help` land as feedback prose, and
  # falling through to the prompt clause would send a half-typed complaint to
  # the model as an instruction.
  defp typed("/cancel", %__MODULE__{feedback: %Dialogue{}} = conversation),
    do: {%{conversation | feedback: nil}, [{:say, "feedback discarded"}, :ready]}

  defp typed("/" <> _rest = command, %__MODULE__{feedback: %Dialogue{}} = conversation),
    do:
      {conversation,
       [{:say, "#{command} has to wait: finish the feedback, or /cancel it"}, :ready]}

  defp typed(line, %__MODULE__{feedback: %Dialogue{} = dialogue} = conversation),
    do: Events.capture(conversation, Dialogue.answer(dialogue, line))

  defp typed("", conversation), do: ready_unless_busy(conversation)

  # Every slash command is a module: the name after the slash finds it in the
  # conversation's registry, and its `parse/2` decides what the rest of the
  # line means — `Lemieux.Conversation.Command` says why. A lookup rather
  # than a clause per command is what lets a host add one, or shadow one,
  # without editing this module.
  defp typed(line, %__MODULE__{asking: id, question: %{questionnaire: true}} = conversation)
       when is_binary(id) and line in ["/decline", "/cancel-question"] do
    status = if line == "/decline", do: "declined", else: "cancelled"
    {%{conversation | asking: nil, question: nil}, [{:answer, id, %{"status" => status}}]}
  end

  defp typed(
         line,
         %__MODULE__{asking: id, question: %{questionnaire: true} = question} = conversation
       )
       when is_binary(id) do
    answers = Map.get(question, :staged_answers, []) ++ [line]
    remaining = Enum.drop(question.questions, length(answers))

    case remaining do
      [next | _] ->
        updated = question |> Map.merge(next) |> Map.put(:staged_answers, answers)
        {%{conversation | question: updated}, [{:say, Events.format_question(updated)}]}

      [] ->
        {%{conversation | asking: nil, question: nil}, [{:answer, id, %{"answers" => answers}}]}
    end
  end

  # A person's own command, ahead of a question or an approval: `!ls` typed
  # under a question is somebody looking at the files before answering it,
  # not the answer.
  defp typed("!" <> command, conversation) do
    case String.trim(command) do
      "" ->
        ready_unless_busy(conversation, [
          {:say, "type a command after ! to run it here · its output goes with your next message"}
        ])

      command ->
        {conversation, [{:shell, command}]}
    end
  end

  defp typed("/" <> rest = line, conversation) do
    {name, arguments} = split_command(rest)

    case Command.find(conversation.commands, name) do
      nil -> unregistered(line, name, arguments, conversation)
      module -> command(module, arguments, conversation)
    end
  end

  # A question in flight owns the next line, ahead of a parked approval: the
  # agent asked it in so many words, and a `y` typed under a question is an
  # answer to the question.
  defp typed(line, %__MODULE__{asking: call_id, question: question} = conversation)
       when is_binary(call_id),
       do:
         {%{conversation | asking: nil, question: nil},
          [{:answer, call_id, selected_answer(question, line)}]}

  # A short reply answers the oldest parked call. Anything else is a steer,
  # said with a reminder that the call is still waiting: a steer lands at the
  # next turn boundary, and there is no boundary until the call resolves.
  defp typed(
         line,
         %__MODULE__{approvals: [%{call_id: call_id, name: name} | _rest]} = conversation
       ) do
    case approval_reply(line) do
      :allow ->
        {conversation, [{:approve, call_id}]}

      {:deny, reason} ->
        {conversation, [{:deny, call_id, reason}]}

      nil ->
        {conversation, text} = Events.carrying_context(conversation, line)

        {conversation,
         [
           {:steer, text},
           {:say,
            "… noted, will pass it on · #{name} is still waiting: y runs it, n [reason] refuses it"}
         ]}
    end
  end

  defp typed(line, %__MODULE__{busy?: true} = conversation) do
    {conversation, text} = Events.carrying_context(conversation, line)
    {conversation, [{:steer, text}, {:say, "… noted, will pass it on"}]}
  end

  defp typed(line, conversation) do
    {conversation, text} = Events.carrying_context(conversation, line)
    {%{conversation | busy?: true}, [{:prompt, text}]}
  end

  # A name no command answers to. The MCP servers' prompts are offered as
  # `/mcp__server__prompt` — named by `Lemieux.MCP.prompt_command/2` — and are
  # not in the registry because they come and go with the servers; one typed
  # by name is looked up when it is performed, where the servers are.
  defp unregistered(_line, "mcp__" <> _rest, _arguments, %__MODULE__{busy?: true} = conversation),
    do: {conversation, Command.wait("wait for this turn before sending an MCP prompt")}

  defp unregistered(_line, "mcp__" <> _rest = name, arguments, conversation),
    do: {conversation, [{:mcp_prompt, name, String.trim(arguments)}]}

  defp unregistered(line, _name, _arguments, conversation),
    do: ready_unless_busy(conversation, [{:say, "#{line} is not a command. /help lists them."}])

  @doc """
  Holds `note` for the next prompt or steer, ahead of what the person types.

  Public for a command module's answer: `!command` and `/undo` fold their
  results back as events, and a host command with something the model
  should hear before the next message can do the same.
  """
  @spec note_for_next(conversation :: t(), note :: String.t()) :: t()
  def note_for_next(%__MODULE__{} = conversation, note) when is_binary(note),
    do: %{conversation | pending_context: [note | conversation.pending_context]}

  defp split_command(rest) do
    case String.split(rest, ~r/\s+/, parts: 2) do
      [name, arguments] -> {name, arguments}
      [name] -> {name, ""}
    end
  end

  # An argument to a command that takes none is refused before the module is
  # asked, so no module has to remember to; the module's own parse decides
  # everything else, and answers in one of the three shapes
  # `Lemieux.Conversation.Command` names. Anything else is a bug in the
  # module, and raising names it rather than sending the line to the model.
  defp command(module, arguments, conversation) do
    spec = Command.spec!(module)

    if arguments != "" and not spec.accepts_arguments?,
      do: ready_unless_busy(conversation, [{:say, "/#{spec.name} takes no argument"}]),
      else: parsed(module, module.parse(arguments, conversation), conversation)
  end

  defp parsed(_module, effects, conversation) when is_list(effects), do: {conversation, effects}

  defp parsed(_module, {%__MODULE__{} = changed, effects}, _conversation) when is_list(effects),
    do: {changed, effects}

  defp parsed(_module, {:error, line}, conversation) when is_binary(line),
    do: ready_unless_busy(conversation, [{:say, line}])

  defp parsed(module, other, _conversation) do
    raise ArgumentError,
          "#{inspect(module)}.parse/2 must return effects, {conversation, effects} or " <>
            "{:error, line}; got #{inspect(other)}"
  end

  # The words that answer a parked call. Exact for yes — `yes please` is a
  # sentence to the model, not a decision — and open-ended for no, because
  # what follows `no` is the reason the model will read.
  @approving ~w(y yes allow approve ok)
  @refusing ~w(n no deny refuse)

  defp approval_reply(line) do
    [word | rest] = String.split(line, ~r/\s+/, parts: 2)
    word = word |> String.downcase() |> String.replace(~r/[[:punct:]]+$/u, "")

    cond do
      word in @approving and rest == [] -> :allow
      word in @refusing -> {:deny, reason(rest)}
      true -> nil
    end
  end

  defp reason([]), do: nil

  defp reason([text]) do
    case String.trim(text) do
      "" -> nil
      reason -> reason
    end
  end

  @doc """
  Whether a tool catalog is Elixir mode: `elixir` present, the file tools gone.

  Asked of the names, and by what is *missing* rather than by an exact list,
  because the catalog can legitimately hold more than the mode's own tool —
  `ask_user` in a session with somebody attached, `delegate` wherever the host
  supplies subagents. Three places had the exact list, and the first tool to
  arrive beside `elixir` made the front ends stop recognising the mode:
  re-entered it on every toggle, and turning it on announced that it was off.
  """
  @spec elixir_mode?(tool_names :: [String.t()]) :: boolean()
  def elixir_mode?(tools) when is_list(tools),
    do: "elixir" in tools and Enum.all?(~w(read write edit bash), &(&1 not in tools))

  @doc """
  Folds one of the session's events into the conversation.

  Unrecognised events are ignored rather than crashing the front end: the
  session's event vocabulary grows, and a host that died on an event it had
  not been taught about would be the most fragile part of the system.
  """
  @spec event(conversation :: t(), event :: term()) :: {t(), [effect()]}
  defdelegate event(conversation, event), to: Events

  @doc "Describes a stop by the progress guard or turn limit using the recorded counts."
  @spec loop_stop_message(limit :: map()) :: String.t()
  defdelegate loop_stop_message(limit), to: Events

  @doc false
  @spec turn_limit_hint(limit :: map()) :: String.t()
  defdelegate turn_limit_hint(limit), to: Events

  @doc """
  What a front end says when the session reports a context window too small
  to work in (`{:context_window_small, small}`), without the transcript's
  leading mark: the window, what this session's own instructions and tools
  take of it, and the fix where the window comes from.

  Public so `lmx run` (`Lemieux.CLI.Run.activity/1`) says the sentence the
  terminal UI does: the fix for a local model is the server's setting, and
  a second copy of it is the one that would go on saying `--context-window`.
  """
  @spec small_window(small :: map()) :: String.t()
  defdelegate small_window(small), to: Events

  @doc """
  What a front end says when a summary made no room
  (`{:compaction_ineffective, info}`): how big the next request still is,
  over which threshold, and for how many requests the session leaves
  summarising alone. A front end with a way to summarise by hand says so
  after it; `lmx run` has none.
  """
  @spec ineffective_compaction(info :: map()) :: String.t()
  defdelegate ineffective_compaction(info), to: Events

  defp selected_answer(%{options: options}, line) when is_list(options) do
    with {number, ""} when number > 0 <- Integer.parse(String.trim(line)),
         option when is_map(option) <- Enum.at(options, number - 1),
         label when is_binary(label) <- Map.get(option, :label) || Map.get(option, "label") do
      label
    else
      _not_a_choice -> line
    end
  end

  defp selected_answer(_question, line), do: line

  @typedoc "A host-owned decision over an already parsed command action."
  @type command_policy :: (effect() -> :allow | {:deny, String.t()}) | nil

  @doc """
  The commands, as `/help` lists them.

  `help/0` and `help/1` list the built-ins, for a caller with no conversation
  in hand; `help/2` lists what `conversation` answers to, host commands
  included. A policy filters the list the way it filters the completion
  menu, and filters the subcommand lines under `/tools` and `/mcp` the
  same way — a denied `add` is not offered and not explained.
  """
  @spec help() :: String.t()
  def help, do: help(nil)

  @doc "Renders command help for a conversation or a host command policy."
  @spec help(conversation_or_policy :: t() | command_policy()) :: String.t()
  def help(%__MODULE__{} = conversation), do: help(conversation, nil)
  def help(command_policy), do: help_for(Builtin.all(), command_policy)

  @doc "Renders this conversation's command help under the supplied policy."
  @spec help(conversation :: t(), command_policy :: command_policy()) :: String.t()
  def help(%__MODULE__{commands: commands}, command_policy),
    do: help_for(commands, command_policy)

  defp help_for(commands, command_policy) do
    specs = Command.listed(commands, command_policy)
    listed = specs |> Enum.map(&command_help/1) |> Columns.format() |> Enum.join("\n")
    details = specs |> Enum.map(&subcommand_help(&1, command_policy)) |> Enum.reject(&is_nil/1)

    Enum.join(
      [listed | details] ++
        [
          "anything else is sent to the model. type while it works to steer it.\n" <>
            "!command runs a shell command here and shares its output with your next message."
        ],
      "\n\n"
    )
  end

  defp command_help(command), do: {"/" <> command.name, command.description}

  defp subcommand_help(%{subcommands: []}, _command_policy), do: nil

  defp subcommand_help(%{name: name, subcommands: subcommands}, command_policy) do
    case for {label, action} <- subcommands,
             command_decision(command_policy, action) == :allow,
             do: label do
      [] -> nil
      labels -> "/#{name} " <> Enum.join(labels, " | ")
    end
  end

  @doc """
  Command specs shared by help and TUI autocomplete: every command that is
  not hidden and that the policy allows, in the order help lists them.

  `commands/0` and `commands/1` describe the built-ins; `commands/2` — or
  `commands/1` given a conversation — describes what that conversation
  answers to, host commands included. Each is a
  `t:Lemieux.Conversation.Command.spec/0`, which carries the `name`,
  `aliases`, `description` and `accepts_arguments?` a menu reads. Kept free
  of widget structs so the core stays independent of the optional terminal
  dependency.
  """
  @spec commands() :: [Command.spec()]
  def commands, do: commands(nil)

  @doc "Lists the commands available for a conversation or host policy."
  @spec commands(conversation_or_policy :: t() | command_policy()) :: [Command.spec()]
  def commands(%__MODULE__{} = conversation), do: commands(conversation, nil)
  def commands(command_policy), do: Command.listed(Builtin.all(), command_policy)

  @doc "Lists this conversation's commands after applying the host policy."
  @spec commands(conversation :: t(), command_policy :: command_policy()) :: [Command.spec()]
  def commands(%__MODULE__{commands: commands}, command_policy),
    do: Command.listed(commands, command_policy)

  @doc "Applies a TUI host's command policy, failing closed on invalid decisions."
  @spec command_decision(command_policy(), effect()) :: :allow | {:deny, String.t()}
  # Source copying is the same clipboard permission as the bare command.
  def command_decision(command_policy, {:copy, :source}),
    do: command_decision(command_policy, :copy)

  def command_decision(nil, _action), do: :allow

  def command_decision(command_policy, action) when is_function(command_policy, 1) do
    case command_policy.(action) do
      :allow -> :allow
      {:deny, message} when is_binary(message) and message != "" -> {:deny, message}
      _invalid -> {:deny, "the host denied this command"}
    end
  rescue
    _error -> {:deny, "the host denied this command"}
  catch
    _kind, _reason -> {:deny, "the host denied this command"}
  end

  def command_decision(_invalid_policy, _action), do: {:deny, "the host denied this command"}

  @doc """
  Whether an effect is a parsed slash command rather than ordinary
  conversation IO — the effects a host policy is asked about.

  Decided by the commands' own `actions` lists, so a command added to the
  registry is policy-checked without a table here learning its name. The
  arity-one form asks the built-ins; the arity-two form asks the
  conversation's registry, host commands included, and is the one a front
  end dispatching effects should use.
  """
  @spec command_action?(effect()) :: boolean()
  def command_action?(effect), do: Command.action?(Builtin.all(), effect)

  @doc "Checks an effect against the commands registered for this conversation."
  @spec command_action?(conversation :: t(), effect()) :: boolean()
  def command_action?(%__MODULE__{commands: commands}, effect),
    do: Command.action?(commands, effect)

  @doc """
  Turns a failure into something worth reading.

  Public because both front ends report the same failures, and because the
  two that matter — no key, no such model — are the ones a person can act on
  and `inspect/1` renders as a tuple.
  """
  @spec describe(reason :: term()) :: String.t()
  defdelegate describe(reason), to: Messages

  @doc """
  Why a host profile refused a tool, as a sentence.

  Shared with front ends, which have the same thing to explain in a different
  shape: `describe/1` renders a refusal that already happened, while a menu
  deciding not to offer a command has to say why before anybody runs it.
  """
  @spec denial(reason :: Profile.denial()) :: String.t()
  defdelegate denial(reason), to: Messages

  @doc """
  What kind of provider failure a retry is waiting out, as a phrase.

  Public because the TUI's live row says it too — `provider error, retrying
  in 6s (2/2)` — and it had its own copy of these three phrases, which is
  one copy that eventually says something different.
  """
  @spec retry_kind(category :: atom() | nil) :: String.t()
  defdelegate retry_kind(category), to: Messages

  @doc """
  A provider failure as the line a person reads, worded by what they can do
  about it.

    * No key: which variable to set, or `/provider` to switch. On a model
      nobody chose (`unchosen/1`), no vendor: that no provider key was
      found, and the ways to one — a key, or a model run locally.
    * The provider refused the key, or the account has no credit or quota:
      what to fix, and that retrying will not help — the session does not
      retry these either.
    * Refused on policy grounds: that sending it again is usually refused
      again, and what to change instead. No `/retry`: the session does not
      retry it, and each attempt is another flagged request on the account.
    * Rate limited: how long the provider asked for, then `/retry`.
    * The conversation no longer fits: `/compact`, then `/retry`.
    * A model specification that does not resolve: how to write one, and
      `/model` or `/provider` to pick another — never `/retry`.
    * Anything else: the error and `/retry`.

  Public because every front end reports the same failures, and a front end
  with its own copy of these sentences is the one that eventually tells
  somebody to retry a missing key.
  """
  @spec error_line(conversation :: t(), reason :: term()) :: String.t()
  defdelegate error_line(conversation, reason), to: Messages

  @doc """
  Adds `:ready` to `said` unless a turn is running.

  A prompt is only worth reprinting when the conversation is actually
  waiting for a line. Mid-turn it is not, and printing one would put a
  prompt in the middle of the model's answer. Public because a command
  module's parse ends the same way — `/help` says its piece and hands the
  prompt back.
  """
  @spec ready_unless_busy(conversation :: t(), said :: [effect()]) :: {t(), [effect()]}
  def ready_unless_busy(conversation, said \\ [])

  def ready_unless_busy(%__MODULE__{busy?: true} = conversation, said),
    do: {conversation, said}

  def ready_unless_busy(conversation, said), do: {conversation, said ++ [:ready]}
end
