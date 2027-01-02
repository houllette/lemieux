if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.TeamSetup do
    @moduledoc """
    Stages a brief and model choices in the same local questionnaire as AskUser.
    The composer and its undo history stay intact. Only the explicit Draft plan
    action asks the host to open a new session and contact the selected lead.
    """

    alias ExRatatui.Event.{Key, Mouse, Paste}
    alias Lemieux.CLI.TeamPlan
    alias Lemieux.Conversation
    alias Lemieux.Conversation.Command
    alias Lemieux.TUI

    alias Lemieux.TUI.{
      Choices,
      Editor,
      Lifecycle,
      Modal,
      ModelPicker,
      PlanPanel,
      Screen,
      TeamLaunch,
      TeamModelChoices,
      Wizard
    }

    alias Lemieux.TUI.TeamSetup.View
    alias Lemieux.TUI.Wizard.Input

    @modes [
      %{id: "orchestrated", label: "Orchestrated", description: "lead assigns work"},
      %{id: "swarm", label: "Swarm", description: "members claim open work"}
    ]
    @brief [
      %{id: :goal, text: "Goal", type: "text"},
      %{id: :success, text: "Done", type: "text"},
      %{id: :constraints, text: "Scope", type: "text"}
    ]
    @steps %{id: :steps, text: "Steps", type: "text"}
    @choices [
      %{id: :mode, text: "Mode", type: "single_choice"},
      %{id: :lead, text: "Lead", type: "single_choice"},
      %{id: :member, text: "Members", type: "single_choice"}
    ]

    @doc "Whether the host allows a new team session from this idle solo chat."
    @spec available?(state :: TUI.t(), mode :: String.t()) :: boolean()
    def available?(state, mode) do
      match?(%{start: start} when is_function(start, 2), state.resume[:team_setup]) and
        idle?(state) and TeamLaunch.ordinary?(state) and
        Command.find(state.conversation.commands, "team") == Command.Team and
        mode in ["orchestrated", "swarm"] and permitted?(state, mode)
    end

    defp idle?(state) do
      pending = [
        state.history[:dispatch],
        state.references[:skill_load],
        state.turn.compacting,
        state.tools.question_flow,
        state.tools.mcp_flow
      ]

      is_pid(state.session) and is_nil(state.resume.down) and
        not state.resume.busy? and not state.conversation.busy? and not state.elixir_mode? and
        Enum.all?(pending, &is_nil/1)
    end

    defp permitted?(state, mode) do
      policy = Choices.command_policy(state)

      actions = [
        :new,
        {:team, :status, nil},
        {:team, :mode, mode},
        {:plan, ""},
        {:plan, "approve"}
      ]

      Enum.all?(actions, fn action ->
        Conversation.command_decision(policy, action) == :allow
      end)
    end

    @doc "Opens the wizard with the requested mode and a copy of the proposed goal."
    @spec open(state :: TUI.t(), mode :: String.t(), goal :: String.t()) :: TUI.t()
    def open(state, mode, goal) do
      if available?(state, mode) do
        values = initial_values(state, goal)
        fields = if Map.has_key?(values, :steps), do: @brief ++ [@steps], else: @brief

        inputs =
          Map.new(fields, fn %{id: id} ->
            editor = ExRatatui.textarea_new()
            :ok = Editor.replace(editor, Map.get(values, id, ""))
            {id, editor}
          end)

        defaults = %{
          mode: mode,
          lead: state.conversation.model,
          member: state.resume.team_setup.member
        }

        flow =
          (fields ++ @choices)
          |> Enum.map(&Map.merge(%{allow_other?: false, options: []}, &1))
          |> Wizard.new()
          |> Map.merge(%{
            kind: :team_setup,
            session: state.session,
            inputs: inputs,
            defaults: defaults,
            efforts: %{},
            query: "",
            notice: nil
          })

        prefill(state, flow, fields, values)
      else
        state
      end
    end

    # A composer draft is an explicit goal. Only an empty launch imports a
    # planning conversation. Nothing is sent until the wizard is confirmed.
    defp initial_values(%{session_view: %{planning: %{} = workflow}} = state, "") do
      draft = PlanPanel.draft(state)
      brief = draft.brief || %{}

      values = %{
        goal: brief["goal"] || workflow["topic"] || "",
        success: brief["success"] || "",
        constraints: brief["constraints"] || ""
      }

      steps =
        for task <- draft.tasks, task["status"] != "completed" do
          if(task["parent_id"], do: "  - ", else: "- ") <> task["title"]
        end

      if steps == [], do: values, else: Map.put(values, :steps, Enum.join(steps, "\n"))
    end

    defp initial_values(_state, goal), do: %{goal: goal}

    defp prefill(state, flow, _fields, values) when map_size(values) == 1,
      do: %{state | modal: flow}

    defp prefill(state, flow, fields, values) do
      # Stop at the first gap so a partial brief never skips a question.
      answered =
        Enum.take_while(fields, fn %{id: id} ->
          String.trim(values[id]) != "" and byte_size(values[id]) <= TeamPlan.limit(id)
        end)

      answers =
        Map.new(answered, fn %{id: id} -> {id, %{"text" => String.trim(values[id])}} end)

      visit(state, Wizard.enter(%{flow | answers: answers}, length(answered)))
    end

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def key(event, state), do: {:noreply, handle_key(Input.action(event, state), event, state)}

    defp handle_key(action, _, state) when action in [:cancel, :interrupt], do: Modal.close(state)
    defp handle_key(:back_tab, _, state), do: back(state)
    defp handle_key(:tab, _, %{modal: %{review?: true}} = state), do: move(state, 1)
    defp handle_key(action, _, state) when action in [:enter, :tab], do: advance(state)
    defp handle_key(:ignore, _, state), do: state
    defp handle_key(:newline, _, %{modal: %{other?: true}} = state), do: insert(state, "\n")

    defp handle_key(_, %Key{code: code, modifiers: mods}, %{modal: %{other?: true}} = state) do
      if Enum.all?(mods, &(&1 in ["shift", "ctrl", "alt"])) do
        :ok = ExRatatui.textarea_handle_key(input(state.modal), code, mods)
      end

      put_in(state.modal.notice, nil)
    end

    defp handle_key(:left, _, state), do: cycle_effort(state, -1)
    defp handle_key(:right, _, state), do: cycle_effort(state, 1)
    defp handle_key(:up, _, state), do: move(state, -1)
    defp handle_key(:down, _, state), do: move(state, 1)
    defp handle_key(:page_up, _, state), do: page(state, -1)
    defp handle_key(:page_down, _, state), do: page(state, 1)

    defp handle_key(:edit, %Key{code: "backspace"}, state),
      do: search(state, String.slice(state.modal.query, 0..-2//1))

    defp handle_key(:edit, %Key{code: code, modifiers: mods}, state) do
      if mods in [[], ["shift"]] and String.length(code) == 1,
        do: insert(state, code),
        else: state
    end

    defp handle_key(_, _, state), do: state

    defp page(%{modal: %{review?: true}} = state, direction), do: move(state, direction)

    defp page(%{modal: flow} = state, direction) do
      count = length(Wizard.current(flow).options)
      size = View.page_size(flow, Screen.panes(state))
      selected = ModelPicker.move(flow.selected, count, direction * size)
      highlight(state, %{flow | selected: selected || -1, notice: nil})
    end

    @doc false
    @spec paste(event :: Paste.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(%Paste{content: text}, state),
      do: {:noreply, insert(state, String.replace(text, ~r/\r\n?/, "\n"))}

    defp input(flow), do: Map.fetch!(flow.inputs, Wizard.current(flow).id)

    defp insert(%{modal: %{other?: true}} = state, text) do
      :ok = ExRatatui.textarea_insert_str(input(state.modal), text)
      put_in(state.modal.notice, nil)
    end

    defp insert(state, text), do: search(state, state.modal.query <> text)

    defp search(state, query) do
      case Wizard.current(state.modal) do
        %{id: id} when id in [:lead, :member] ->
          choices(state, state.modal, id, query)

        _ ->
          state
      end
    end

    defp move(%{modal: %{other?: true}} = state, _), do: state

    defp move(state, by) do
      case Wizard.current(state.modal) do
        %{options: []} -> state
        _ -> highlight(state, Wizard.move(state.modal, by))
      end
    end

    defp back(%{modal: %{index: 0}} = state), do: state

    defp back(%{modal: flow} = state) do
      flow = if flow.other?, do: validate_text(flow), else: flow
      visit(state, Wizard.tab(flow, -1))
    end

    defp validate_text(flow) do
      id = Wizard.current(flow).id
      text = ExRatatui.textarea_get_value(input(flow))
      value = String.trim(text)
      limit = TeamPlan.limit(id)

      result =
        cond do
          byte_size(value) > limit -> {:error, "Use at most #{limit} bytes."}
          value == "" and id == :goal -> {:error, "Enter a goal."}
          true -> {:ok, %{"text" => value}}
        end

      Wizard.validate(flow, text, result)
    end

    defp advance(%{modal: %{other?: true} = flow} = state) do
      flow = validate_text(flow)
      if flow.notice, do: %{state | modal: flow}, else: visit(state, Wizard.tab(flow, 1))
    end

    defp advance(%{modal: %{selected: -1, review?: false}} = state),
      do: put_in(state.modal.notice, "Choose a model.")

    defp advance(%{modal: %{review?: true} = flow} = state) do
      case Wizard.review(flow) do
        {:submit, flow} -> submit(state, flow)
        {_, flow} -> visit(state, flow)
      end
    end

    defp advance(%{modal: flow} = state) do
      option = Enum.at(Wizard.current(flow).options, flow.selected)
      visit(state, Wizard.stage(flow, %{"selected" => [option.id]}))
    end

    defp visit(state, flow) do
      flow = %{flow | query: ""}

      case Wizard.current(flow) do
        %{type: "single_choice", id: id} -> choices(state, flow, id, "")
        _ -> %{state | modal: flow}
      end
    end

    defp choices(state, flow, id, query) do
      current = get_in(flow.answers, [id, "selected", Access.at(0)]) || flow.defaults[id]
      {options, selected, query} = options(state, id, current, query)

      questions = List.update_at(flow.questions, flow.index, &%{&1 | options: options})

      highlight(state, %{
        flow
        | questions: questions,
          query: query,
          selected: selected,
          notice: nil
      })
    end

    # Keyboard, mouse and search can all change the highlighted route. A
    # member following the lead must also reset when the lead model changes.
    defp highlight(state, flow) do
      case Wizard.current(flow) do
        %{id: id, options: options} when id in [:lead, :member] ->
          option = if flow.selected >= 0, do: Enum.at(options, flow.selected)
          effort = effort(state, flow, id, option)
          %{state | modal: put_in(flow.efforts[id], effort)}

        _ ->
          %{state | modal: flow}
      end
    end

    defp effort(_state, _flow, _id, nil), do: nil

    defp effort(state, flow, id, %{id: choice}) do
      lead = get_in(flow.answers, [:lead, "selected", Access.at(0)])
      model = TeamModelChoices.effort_model(choice, lead)
      levels = TeamModelChoices.efforts(state, model)

      value =
        case flow.efforts[id] do
          %{model: ^model, choice: ^choice, value: previous} ->
            if previous in levels, do: previous

          _ ->
            nil
        end

      %{model: model, choice: choice, levels: levels, value: value}
    end

    defp cycle_effort(%{modal: flow} = state, by) do
      with %{id: id, options: [_ | _]} <- Wizard.current(flow),
           %{levels: [_ | _] = levels, value: value} <- flow.efforts[id] do
        choices = [nil | levels]
        index = Enum.find_index(choices, &(&1 == value))
        next = Enum.at(choices, Integer.mod(index + by, length(choices)))
        put_in(state.modal.efforts[id].value, next)
      else
        _ -> state
      end
    end

    defp options(state, :mode, current, _) do
      options = Enum.filter(@modes, &permitted?(state, &1.id))
      {options, Enum.find_index(options, &(&1.id == current)) || -1, ""}
    end

    defp options(state, id, current, query) do
      target = if id == :member, do: :model, else: :lead
      picker = ModelPicker.filter(state, target, current, query, TeamPlan.limit(id))
      {Enum.map(picker.choices, &Map.put(&1, :id, &1.value)), picker.index || -1, picker.query}
    end

    defp submit(state, flow) do
      spec =
        Map.new(flow.answers, fn
          {id, %{"text" => text}} -> {id, text}
          {id, %{"selected" => [value]}} -> {id, value}
        end)

      spec =
        Enum.reduce([lead: :lead_effort, member: :member_effort], spec, fn {id, field}, acc ->
          if level = get_in(flow.efforts, [id, :value]), do: Map.put(acc, field, level), else: acc
        end)

      # TeamLaunch rechecks the session, policy and exact model IDs. Never
      # accept an Enter when a resize has hidden the planning action.
      if View.can_submit?(Screen.panes(state)), do: Lifecycle.start_team(state, spec), else: state
    end

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(%Mouse{kind: "scroll_up"}, state), do: {:noreply, move(state, -1)}
    def mouse(%Mouse{kind: "scroll_down"}, state), do: {:noreply, move(state, 1)}

    def mouse(%Mouse{kind: "down", button: "left"} = event, state) do
      action = View.hit(state, Screen.panes(state), event)
      {:noreply, click(state, action)}
    end

    def mouse(_, state), do: {:noreply, state}

    defp click(state, :cancel), do: Modal.close(state)
    defp click(state, :back), do: back(state)
    defp click(state, :next), do: advance(state)
    defp click(state, :draft), do: click(state, {:review, length(state.modal.questions)})
    defp click(state, {:option, index}), do: highlight(state, %{state.modal | selected: index})
    defp click(state, {:effort, by}), do: cycle_effort(state, by)
    defp click(state, {:review, index}), do: advance(put_in(state.modal.review_index, index))

    defp click(state, {:editor, rect, x, y}) do
      :ok = Editor.place_cursor(input(state.modal), rect.width, rect.height, x, y)
      state
    end

    defp click(state, _), do: state

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: [{term(), ExRatatui.Layout.Rect.t()}]
    defdelegate render(state, panes), to: View
  end
end
