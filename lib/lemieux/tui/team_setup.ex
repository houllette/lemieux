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
      PlanPanel,
      QuestionFlow,
      Screen,
      TeamLaunch,
      TeamModelChoices
    }

    alias Lemieux.TUI.TeamSetup.View

    @modes [
      %{id: "orchestrated", label: "Orchestrated · lead assigns work"},
      %{id: "swarm", label: "Swarm · members claim open work"}
    ]
    @brief [
      %{question_id: :goal, question: "Goal", type: "text"},
      %{question_id: :success, question: "Done", type: "text"},
      %{question_id: :constraints, question: "Scope", type: "text"}
    ]
    @steps %{question_id: :steps, question: "Steps", type: "text"}
    @choices [
      %{question_id: :mode, question: "Mode", allow_other?: false},
      %{question_id: :lead, question: "Lead", allow_other?: false},
      %{question_id: :member, question: "Members", allow_other?: false}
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
          Map.new(fields, fn %{question_id: id} ->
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
          %{questions: fields ++ @choices}
          |> QuestionFlow.new("")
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
        Enum.take_while(fields, fn %{question_id: id} ->
          String.trim(values[id]) != "" and byte_size(values[id]) <= TeamPlan.limit(id)
        end)

      answers =
        Map.new(answered, fn %{question_id: id} -> {id, %{"text" => String.trim(values[id])}} end)

      visit(state, QuestionFlow.tab(%{flow | answers: answers}, length(answered)))
    end

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def key(event, state), do: {:noreply, handle_key(event, state)}

    defp handle_key(%Key{code: "esc"}, state), do: Modal.close(state)
    defp handle_key(%Key{code: "c", modifiers: ["ctrl"]}, state), do: Modal.close(state)
    defp handle_key(%Key{code: "back_tab"}, state), do: back(state)
    defp handle_key(%Key{code: "tab", modifiers: ["shift"]}, state), do: back(state)
    defp handle_key(%Key{code: "tab"}, %{modal: %{review?: true}} = state), do: move(state, 1)

    defp handle_key(%Key{code: code, kind: "press", modifiers: []}, state)
         when code in ["enter", "tab"],
         do: advance(state)

    defp handle_key(%Key{code: "enter", modifiers: ["shift"]}, state), do: insert(state, "\n")
    defp handle_key(%Key{code: "enter"}, state), do: state

    defp handle_key(%Key{code: code, modifiers: mods}, %{modal: %{other?: true}} = state) do
      if Enum.all?(mods, &(&1 in ["shift", "ctrl", "alt"])) do
        :ok = ExRatatui.textarea_handle_key(input(state.modal), code, mods)
      end

      put_in(state.modal.notice, nil)
    end

    defp handle_key(%Key{code: "left", modifiers: []}, state), do: cycle_effort(state, -1)
    defp handle_key(%Key{code: "right", modifiers: []}, state), do: cycle_effort(state, 1)

    defp handle_key(%Key{code: code, modifiers: mods}, state) do
      case code do
        "up" ->
          move(state, -1)

        "down" ->
          move(state, 1)

        "page_up" ->
          move(state, -6)

        "page_down" ->
          move(state, 6)

        "backspace" ->
          search(state, String.slice(state.modal.query, 0..-2//1))

        _ ->
          if mods in [[], ["shift"]] and String.length(code) == 1,
            do: insert(state, code),
            else: state
      end
    end

    @doc false
    @spec paste(event :: Paste.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(%Paste{content: text}, state),
      do: {:noreply, insert(state, String.replace(text, ~r/\r\n?/, "\n"))}

    defp input(flow), do: Map.fetch!(flow.inputs, QuestionFlow.current(flow).id)

    defp insert(%{modal: %{other?: true}} = state, text) do
      :ok = ExRatatui.textarea_insert_str(input(state.modal), text)
      put_in(state.modal.notice, nil)
    end

    defp insert(state, text), do: search(state, state.modal.query <> text)

    defp search(state, query) do
      case QuestionFlow.current(state.modal) do
        %{id: id} when id in [:lead, :member] ->
          query = query |> String.slice(0, 256) |> String.replace(~r/[\p{C}]/u, " ")
          choices(state, state.modal, id, query)

        _ ->
          state
      end
    end

    defp move(%{modal: %{other?: true}} = state, _), do: state
    defp move(state, by), do: highlight(state, QuestionFlow.move(state.modal, by))

    defp back(%{modal: %{index: 0}} = state), do: state
    defp back(state), do: visit(state, QuestionFlow.tab(state.modal, -1))

    defp advance(%{modal: %{other?: true} = flow} = state) do
      id = QuestionFlow.current(flow).id
      value = input(flow) |> ExRatatui.textarea_get_value() |> String.trim()
      limit = TeamPlan.limit(id)

      cond do
        byte_size(value) > limit ->
          put_in(state.modal.notice, "Use at most #{limit} bytes.")

        value == "" and id == :goal ->
          put_in(state.modal.notice, "Enter a goal.")

        true ->
          flow = put_in(flow.answers[id], %{"text" => value})
          visit(state, QuestionFlow.tab(flow, 1))
      end
    end

    defp advance(%{modal: %{selected: -1, review?: false}} = state),
      do: put_in(state.modal.notice, "Choose a model.")

    defp advance(state) do
      case QuestionFlow.choose(state.modal) do
        {:submit, flow} -> submit(state, flow)
        {:staged, flow} -> visit(state, flow)
        {:incomplete, _} -> put_in(state.modal.notice, "Choose a model.")
      end
    end

    defp visit(state, flow) do
      flow = %{flow | notice: nil, query: ""}

      case QuestionFlow.current(flow) do
        %{type: "single_choice", id: id} -> choices(state, flow, id, "")
        _ -> %{state | modal: flow}
      end
    end

    defp choices(state, flow, id, query) do
      options = options(state, id, query)
      current = get_in(flow.answers, [id, "selected", Access.at(0)]) || flow.defaults[id]

      selected =
        if String.trim(query) == "",
          do: Enum.find_index(options, &(&1.id == current)) || -1,
          else: 0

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
      case QuestionFlow.current(flow) do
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
      with %{id: id, options: [_ | _]} <- QuestionFlow.current(flow),
           %{levels: [_ | _] = levels, value: value} <- flow.efforts[id] do
        choices = [nil | levels]
        index = Enum.find_index(choices, &(&1 == value))
        next = Enum.at(choices, Integer.mod(index + by, length(choices)))
        put_in(state.modal.efforts[id].value, next)
      else
        _ -> state
      end
    end

    defp options(state, :mode, _), do: Enum.filter(@modes, &permitted?(state, &1.id))

    defp options(state, id, query) do
      target = if id == :member, do: :model, else: :lead

      state.catalog
      |> TeamModelChoices.matches(target, query, Choices.command_policy(state))
      |> Enum.filter(&(byte_size(&1.value) <= TeamPlan.limit(id)))
      |> Enum.map(&%{id: &1.value, label: &1.label})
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
