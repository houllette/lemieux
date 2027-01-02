if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Effects do
    @moduledoc "Performs `Lemieux.Conversation` effects for a `Lemieux.TUI`."

    alias Lemieux.CLI.Feedback
    alias Lemieux.Context
    alias Lemieux.Conversation
    alias Lemieux.Conversation.Columns
    alias Lemieux.Conversation.Command.Help, as: HelpCommand
    alias Lemieux.Conversation.Dispatch
    alias Lemieux.ModelSpec
    alias Lemieux.Session
    alias Lemieux.TUI
    alias Lemieux.TUI.Appearance
    alias Lemieux.TUI.Art
    alias Lemieux.TUI.BrowserPanel
    alias Lemieux.TUI.Choices
    alias Lemieux.TUI.Clipboard
    alias Lemieux.TUI.Composer
    alias Lemieux.TUI.DiffPanel
    alias Lemieux.TUI.Flash
    alias Lemieux.TUI.Keys
    alias Lemieux.TUI.Lifecycle
    alias Lemieux.TUI.MCPInteraction
    alias Lemieux.TUI.PriorityPicker
    alias Lemieux.TUI.PromptDispatch
    alias Lemieux.TUI.PromptPicker
    alias Lemieux.TUI.ResumePicker
    alias Lemieux.TUI.Screen
    alias Lemieux.TUI.SkillLoading
    alias Lemieux.TUI.Submission
    alias Lemieux.TUI.TeamLaunch
    alias Lemieux.TUI.ToolsPanel
    alias Lemieux.TUI.Transcript
    alias Lemieux.TUI.Turn
    alias Lemieux.TUI.Updates

    @typep reply :: {:noreply, TUI.t()} | {:stop, TUI.t()}

    # Effects run in order, and `:quit` ends the app — so this halts rather
    # than running to the end and checking afterwards.
    @doc false
    @spec run(TUI.t(), list()) :: reply()
    def run(state, effects), do: run(state, effects, nil)

    @doc false
    @spec run(
            state :: TUI.t(),
            effects :: list(),
            typed ::
              binary()
              | nil
              | {:queued, binary(), [binary()]}
              | {:direct, binary(), [binary()]}
              | {:workflow, [binary()]}
          ) :: reply()
    def run(state, effects, typed) do
      Enum.reduce_while(effects, {:noreply, state}, fn
        effect, {:noreply, state} -> run_effect(state, effect, typed)
      end)
    end

    # Shell output and undo notes precede the actual submission. Skills and
    # MCP templates arrive as generated effects with no typed source.
    @doc false
    @spec prompt_options(text :: binary(), typed :: binary() | nil) :: keyword()
    def prompt_options(text, text), do: []

    def prompt_options(text, typed) do
      if is_binary(typed) and String.ends_with?(text, "\n\n" <> typed) do
        [authored_ranges: [[byte_size(text) - byte_size(typed), byte_size(typed)]]]
      else
        [authored_ranges: []]
      end
    end

    # Loading a selected skill is a host effect. Keep it out of the core's
    # command-effect contract, which deliberately names no workspace policy.
    defp run_effect(state, {:load_skill, _skill, _arguments} = effect, _typed),
      do: apply_command_decision(state, effect, :allow)

    defp run_effect(state, effect, typed) do
      decision =
        if Conversation.command_action?(state.conversation, effect),
          do: Conversation.command_decision(Choices.command_policy(state), effect),
          else: :allow

      effect =
        case effect do
          {:prompt, text} -> prompt_effect(text, typed)
          other -> other
        end

      apply_command_decision(state, effect, decision)
    end

    # Task titles and diff lines may contain @file references. They are
    # generated instructions, never a request to attach those files.
    defp prompt_effect(text, {:workflow, notes}),
      do: {:prompt, text, [literal: true, authored_ranges: []], {:direct, notes}}

    defp prompt_effect(text, {source, typed, notes}) when source in [:queued, :direct],
      do: {:prompt, text, prompt_options(text, typed), {source, notes}}

    defp prompt_effect(text, typed), do: {:prompt, text, prompt_options(text, typed), nil}

    defp apply_command_decision(state, effect, :allow) do
      case perform(state, effect) do
        {:stop, _state} = stop -> {:halt, stop}
        state -> {:cont, {:noreply, state}}
      end
    end

    defp apply_command_decision(state, action, {:deny, message})
         when action in [:tools_status, :mcp_status, :browser_settings],
         do: {:cont, {:noreply, Flash.show(state, message)}}

    defp apply_command_decision(state, {action, _names}, {:deny, message})
         when action in [:enable_tools, :disable_tools, :mcp_add, :mcp_remove, :mcp_reconnect],
         do: {:cont, {:noreply, Flash.show(state, message)}}

    defp apply_command_decision(state, _effect, {:deny, message}),
      do: {:cont, {:noreply, Transcript.say(state, :lmx, message)}}

    defp perform(state, {:load_skill, skill, arguments}),
      do: SkillLoading.start(state, skill, arguments)

    defp perform(state, :help) do
      help = Conversation.help(state.conversation, Choices.command_policy(state))
      commands = Conversation.commands(state.conversation, Choices.command_policy(state))

      skills =
        state
        |> Composer.command_definitions()
        |> Enum.reject(fn command -> Enum.any?(commands, &(&1.name == command.name)) end)

      skill_help =
        case skills do
          [] -> ""
          skills -> "\n\nSkills\n" <> (skills |> Enum.map(&skill_help/1) |> columns())
        end

      keys = key_help(state.status.keys)

      Transcript.say(
        state,
        :lmx,
        Enum.join([help <> skill_help, keys, HelpCommand.links()], "\n\n")
      )
    end

    defp perform(state, :context_status), do: Transcript.append_rows(state, context_rows(state))
    defp perform(state, :diff), do: DiffPanel.open(state)
    defp perform(state, :mcp_status), do: MCPInteraction.open(state)

    defp perform(state, {verb, _} = effect) when verb in [:mcp_add, :mcp_remove, :mcp_reconnect],
      do: MCPInteraction.command(state, effect)

    defp perform(state, :tools_status), do: ToolsPanel.open(state)
    defp perform(state, :browser_settings), do: BrowserPanel.open(state)

    defp perform(state, {action, names}) when action in [:enable_tools, :disable_tools],
      do: ToolsPanel.change(state, names, action == :enable_tools)

    # Only the TUI's default copy projects visualizations; source copying and
    # non-terminal hosts retain the transcript's original Markdown/JSON.
    defp perform(state, :copy) do
      host = host(state)
      clipboard = host.clipboard
      width = Screen.columns(state)
      theme = Screen.theme(state)

      projected =
        if clipboard,
          do: fn source -> clipboard.(Clipboard.presentation(source, width, theme)) end

      Dispatch.perform(state, %{host | clipboard: projected}, :copy)
    end

    defp perform(state, :model_status) do
      available = length(state.catalog.models)
      current = ModelSpec.model_id(state.conversation.model) || state.conversation.model

      Transcript.say(
        state,
        :lmx,
        "model: #{current} · #{available} available for the current provider · " <>
          "type /model MODEL (Tab completes)"
      )
    end

    defp perform(state, :provider_status) do
      current =
        Map.get(state.conversation, :provider) || ModelSpec.provider(state.conversation.model)

      Transcript.say(
        state,
        :lmx,
        "provider: #{current} · #{length(state.catalog.providers)} available · " <>
          "type /provider PROVIDER (Tab completes)"
      )
    end

    defp perform(state, :reasoning_effort_status) do
      current = Map.get(state.conversation, :reasoning_effort, "default")

      case state.catalog.efforts do
        # Phrased about the levels rather than about the model, because a
        # gateway route is one of the things that can be named here: an empty
        # list then means no level is safe across every candidate the route
        # may pick, which is not a claim about the profile that was typed.
        [] ->
          Transcript.say(
            state,
            :lmx,
            "no reasoning effort levels are offered for #{state.conversation.model}"
          )

        efforts ->
          Transcript.say(
            state,
            :lmx,
            "effort: #{current} · #{length(efforts)} available · " <>
              "type /effort LEVEL (Tab completes)"
          )
      end
    end

    defp perform(state, :name_status), do: Appearance.name_status(state)
    defp perform(state, {:set_name, "default"}), do: Appearance.rename(state, nil)
    defp perform(state, {:set_name, name}), do: Appearance.rename(state, name)
    defp perform(state, :colour_status), do: Appearance.colour_status(state)
    defp perform(state, {:set_colour, colour}), do: Appearance.set_colour(state, colour)
    defp perform(state, :theme_status), do: Appearance.theme_status(state)
    defp perform(state, {:set_theme, name}), do: Appearance.set_theme(state, name)
    defp perform(state, :toggle_elixir_mode), do: Choices.toggle_elixir_mode(state)
    defp perform(state, :habs), do: Lifecycle.start_habs(state)

    defp perform(%{session: session} = state, :mcp_prompts) when not is_nil(session),
      do: PromptPicker.open(state, host(state))

    defp perform(state, :resume_status), do: ResumePicker.open(state, :here)
    defp perform(state, :priority_status), do: PriorityPicker.open(state)
    defp perform(state, {:resume_list, :all}), do: ResumePicker.open(state, :all)

    defp perform(state, :new), do: Lifecycle.new_session(state)

    defp perform(%{resume: %{team_setup: %{}}} = state, {:team, action, arg} = effect)
         when action in [:status, :mode] do
      if TeamLaunch.ordinary?(state),
        do: TeamLaunch.open(state, arg || state.resume.team_setup.mode, ""),
        else: Dispatch.perform(state, host(state), effect)
    end

    defp perform(state, {:resume, id}), do: Lifecycle.resume_session(state, id)
    defp perform(state, :quit), do: Lifecycle.stopping(state)
    defp perform(state, :unsteer), do: Submission.unsteer(state)
    defp perform(state, :update), do: Updates.request(state)

    defp perform(%{history: %{dispatch: %{waiting: {:prepare, _task}}}} = state, :cancel) do
      state = PromptDispatch.cancel(state)
      if state.conversation.busy?, do: Dispatch.perform(state, host(state), :cancel), else: state
    end

    # Everything else — the session calls, `:say`, `:write` — is the table both
    # front ends share, and `Lemieux.Conversation.Dispatch` performs it through
    # the callbacks in `host/1`. What is above is only what a screen does
    # differently: what it draws, and the menus it keeps. `:ready` and `:idle`
    # come back from the dispatcher untouched, which is right: they are a
    # terminal reprinting its prompt, and a screen redrawn after every message
    # has nothing to do with either.
    defp perform(state, {:prompt, text, opts, queued_notes}),
      do: PromptDispatch.start(state, text, opts, queued_notes)

    # These commands can change the session's permissions before returning
    # a prompt. Keep the next queued input behind that handoff.
    defp perform(state, {kind, _} = effect) when kind in [:plan, :review],
      do: Dispatch.perform(state, %{host(state) | run: &PromptDispatch.workflow/2}, effect)

    # A daemon can answer an earlier /provider long after the person has
    # selected another model. Only the current attempt may switch the session.
    defp perform(state, {:set_provider, _provider} = effect) do
      host = host(state)
      ref = make_ref()

      run = fn state, work ->
        state = put_in(state.catalog.discovery_ref, ref)
        host.run.(state, fn -> {:provider_lookup, ref, work.()} end)
      end

      state = put_in(state.catalog.discovery_ref, nil)
      Dispatch.perform(state, %{host | run: run}, effect)
    end

    defp perform(state, effect), do: Dispatch.perform(state, host(state), effect)

    # What this screen is to the shared dispatcher. Built per effect rather
    # than kept in the struct: it closes over `self()` and over this module's
    # own functions, and a closure stored in the state would outlive a hot
    # upgrade of the code it points into — `Lemieux.TUI.Callbacks` holds the
    # functions the state does store, for exactly that reason.
    defp host(state) do
      app = self()

      Dispatch.new(
        session: state.session,
        id: state.id,
        say: fn state, text -> Transcript.say(state, :lmx, text) end,
        write: &Transcript.write/2,
        fold: &fold/2,
        # Off the render loop:
        # `handle_event/2` runs in the process that draws and polls input, so
        # blocking there is a frozen UI with nothing on screen to say why. The
        # answer comes back through `handle_info/2`, which hands it to
        # `answer/2`.
        run: fn state, work ->
          :ok = Lifecycle.start_work(state, answering(app, state.session, work))

          state
        end,
        react: &react/2,
        clipboard: state.terminal.clipboard,
        discovered: state.catalog.discovered,
        discover: state.catalog.discover,
        models_by_provider: state.catalog.models_by_provider,
        preferred_models: Choices.selection_preferences(state),
        preferred_efforts: state.catalog.preferred_efforts,
        feedback: Feedback,
        feedback_opts: state.feedback_opts,
        account_usage: Map.get(state.catalog, :account_usage),
        commands: state.conversation.commands,
        # The session's own environment, so `!command`, `/diff` and `/undo`
        # run under the sandbox and credential policy its tools do.
        environment: state.references.environment,
        cwd: state.references.cwd,
        permissions: Map.get(state.tool_choices, :permissions),
        checkpoints: Map.get(state.tool_choices, :checkpoints),
        export_dir: export_dir(state.feedback_opts)
      )
    end

    # The answer goes to the screen. A session that died under the call —
    # `/new` or `/resume` stopped it, or it was killed — has no answer to
    # give, and the screen hears of the death from its own monitor; so that
    # exit ends the task quietly. It used to crash the task, which logged
    # "[error] Task … terminating" for an answer nobody was waiting for. Any
    # other exit — a timeout on a live session — is still the task's to
    # crash with.
    defp answering(app, session, work) do
      fn ->
        try do
          send(app, work.())
        catch
          :exit, reason ->
            if gone?(session), do: :ok, else: :erlang.raise(:exit, reason, __STACKTRACE__)
        end
      end
    end

    defp gone?(session) when is_pid(session) and node(session) == node(),
      do: not Process.alive?(session)

    defp gone?(_session), do: false

    # Exports go beside the sessions directory, so a host — or a test — that
    # moved one moves the other, as the feedback ledger does.
    defp export_dir(feedback_opts) do
      case Keyword.get(feedback_opts, :sessions_dir) do
        dir when is_binary(dir) -> Path.join(Path.dirname(Path.expand(dir)), "exports")
        _default -> nil
      end
    end

    # What the screen does about what the dispatcher did. Each is the residue
    # the shared clause used to end with: the spinner, a menu that is stale, a
    # pane that is showing what the model can no longer see.
    defp react(state, :turn_started), do: Turn.start_processing(state)

    defp react(state, {:reflecting, mode}),
      do: state |> Transcript.say(:lmx, reflecting(mode)) |> Turn.start_processing()

    # The screen is cleared with the context: a pane still showing the
    # conversation the model can no longer see is the most misleading thing
    # this UI could draw. `lmx log` still has all of it.
    defp react(state, :cleared), do: Lifecycle.cleared(state)

    defp react(state, {:model_set, selected}) do
      state
      |> Choices.selected(selected)
      |> Choices.open_effort_completions()
    end

    defp react(state, {:team_models_set, models}),
      do: put_in(state.session_view.team_models, models)

    defp react(state, {:provider_set, selected}),
      do: state |> Choices.selected(selected) |> Choices.open_model_completions()

    defp react(state, {:fast_mode_set, mode}) do
      %{state | conversation: %{state.conversation | fast_mode: mode, priority: nil}}
    end

    defp react(state, {:priority_set, tier}), do: put_in(state.conversation.priority, tier)

    defp react(state, {:reasoning_effort_set, effort}) do
      state = put_in(state.catalog.discovery_ref, nil)
      put_in(state.conversation.reasoning_effort, effort)
    end

    defp react(state, {:tool_statuses, statuses}), do: Choices.put_tool_statuses(state, statuses)

    defp react(state, :tools_changed),
      do: Choices.put_tool_statuses(state, Session.tool_status(state.session))

    defp react(state, {:mcp_statuses, statuses}) do
      state
      |> Choices.put_mcp_names(statuses)
      |> put_in([Access.key!(:tools), :mcp_flow], MCPInteraction.initial_flow(statuses))
    end

    defp react(state, {:models_discovered, found}), do: Choices.discovered(state, found)
    defp react(state, _reaction), do: state

    # An answer folded through the conversation now, in this process. `:quit`
    # never comes out of an answer, so a `{:stop, _}` here is a state.
    # The TUI shows the live list in a takeover. Other hosts still receive the
    # pure conversation's text response to the same event.
    @doc false
    @spec fold(TUI.t(), term()) :: TUI.t()
    def fold(state, {:mcp_status, _statuses}), do: state
    def fold(state, {:mcp_result, _action, _result}), do: state

    def fold(state, event) do
      {conversation, effects} = Conversation.event(state.conversation, event)

      {_reply, state} = run(%{state | conversation: conversation}, effects)
      state
    end

    @doc false
    @spec answer(TUI.t(), term()) :: TUI.t()
    def answer(state, {:send_prompt, _, _} = message) do
      notes = state.conversation.pending_context
      {conversation, effects} = Conversation.event(state.conversation, message)
      {:noreply, next} = run(%{state | conversation: conversation}, effects, {:workflow, notes})
      next
    end

    def answer(state, message), do: Dispatch.answer(state, host(state), message)

    # A window is a proportion, and a proportion is a picture: the bands are what is
    # in it, drawn to scale. This used to print the status line's numbers stacked
    # vertically, which told a person nothing the footer had not. The footer kept
    # the two numbers that are true at a glance and gave up the per-request split,
    # which lives here now.
    defp context_rows(state) do
      context = state.conversation.context

      case Context.composition(context, transcript_entries(state)) do
        [] ->
          [{:lmx, "context unmeasured · nothing sent yet, or the last thing was a compaction"}]

        segments ->
          [
            {:lmx, "Context window · #{Context.describe(context)}"},
            Art.progress(100 * (1 - free_fraction(segments)), "context"),
            {:context_bar, Enum.map(segments, &{&1.key, &1.fraction})},
            {:context_key, Enum.map(segments, &{&1.key, legend_label(&1)})},
            {:lmx, last_request(context)},
            {:lmx, session_total(state.conversation)}
          ]
      end
    end

    defp free_fraction(segments),
      do:
        Enum.find_value(segments, 0.0, fn segment ->
          if segment.key == :free, do: segment.fraction
        end)

    defp legend_label(%{label: label, tokens: tokens}),
      do: "#{label} #{Context.abbreviate(tokens)}"

    # The three sent bands are one measured number divided by byte share, so
    # the split the provider actually billed — uncached against cache read
    # against cache write — is a different cut of the same tokens and has to
    # be its own line rather than another band.
    defp last_request(%{current: current}) do
      "last request · #{Context.abbreviate(current.input)} uncached in · " <>
        "#{Context.abbreviate(current.cached)} cache read · " <>
        "#{Context.abbreviate(current.cache_write)} cache write · " <>
        "#{Context.abbreviate(current.output)} out"
    end

    defp session_total(%Conversation{context: context} = conversation) do
      delegated = Context.delegated_tokens(context)

      [
        "session · #{Context.abbreviate(Context.cumulative(context))} tok",
        if(delegated > 0, do: "#{Context.abbreviate(delegated)} delegated"),
        requests(Map.get(context.spent, :requests, 0)),
        Conversation.cost(conversation)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" · ")
    end

    defp requests(1), do: "1 request"
    defp requests(count), do: "#{count} requests"

    # A snapshot rather than the struct's own rows: the bands are shares of
    # the bytes the last request carried, and only the transcript knows what
    # those were. A host with no session yet gets the collapsed single band,
    # which is what `Lemieux.Context.composition/2` returns without entries.
    defp transcript_entries(%TUI{session: session}) when is_pid(session),
      do: Session.snapshot(session).entries

    defp transcript_entries(_state), do: []

    defp reflecting(:opportunities),
      do: "Mining opportunities from the transcript; they become feedback, never assets."

    defp reflecting(_assessment), do: "Reflecting on the transcript; recommendations only."

    defp skill_help(skill), do: {"/" <> skill.name, skill.description}

    defp columns(rows), do: rows |> Columns.format() |> Enum.join("\n")

    # The screen's own keys, from the table `Lemieux.TUI.Keys` reads — the
    # configured one, so a remapped key is listed where it now is — followed
    # by what the editor and the prompt do that no table maps.
    @editing [
      {"shift-enter", "new line (where the terminal can tell it from enter)"},
      {"@path", "attach a file to the message (tab completes)"},
      {"!command", "run a shell command and share its output"}
    ]

    defp key_help(module) when is_atom(module) and not is_nil(module),
      do: "Keys\nthis screen's keys are mapped by #{inspect(module)}"

    defp key_help(keys) do
      table = Keys.to_map(keys || Keys.default())

      bound =
        table
        |> Enum.group_by(fn {_key, action} -> action end, fn {key, _action} -> key end)
        |> Enum.sort_by(fn {action, _keys} -> action_rank(action) end)
        |> Enum.map(fn {action, keys} ->
          labels = keys |> Enum.map(&HelpCommand.key_label/1) |> Enum.uniq() |> Enum.sort()
          {Enum.join(labels, ", "), action_words(action)}
        end)

      "Keys\n" <> columns(bound ++ @editing)
    end

    defp action_rank(action) do
      Enum.find_index(Keys.names(), &(&1 == action)) || length(Keys.names())
    end

    @action_words %{
      "interrupt" => "cancel the turn · twice to quit",
      "submit" => "send",
      "previous" => "previous menu item or history entry",
      "next" => "next menu item or history entry",
      "scroll_up" => "scroll the transcript up",
      "scroll_down" => "scroll the transcript down",
      "page_up" => "scroll the transcript a page up",
      "page_down" => "scroll the transcript a page down",
      "cycle_mode" => "cycle permission modes (on with --permission-mode ask)",
      "complete" => "complete · queue a message while the agent works",
      "select_queued" => "pick a queued message",
      "revise_queued" => "edit the picked queued message",
      "unstage_queued" => "drop the picked queued message",
      "dismiss" => "clear the input, menus and notices",
      "tasks" => "open background tasks and live logs"
    }

    defp action_words(action),
      do: Map.get_lazy(@action_words, action, fn -> String.replace(action, "_", " ") end)
  end
end
