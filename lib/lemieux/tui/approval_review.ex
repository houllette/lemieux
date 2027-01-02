if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.ApprovalReview do
    @moduledoc """
    A bulk decision is bound to the calls the person reviewed. Re-parsing
    "all" on confirmation could include a tool that arrived in the meantime.
    Never use a second Enter for this decision. Some terminals report a held
    key as a series of fresh presses.
    """
    alias ExRatatui.Event.{Key, Mouse, Paste}
    alias ExRatatui.Widgets.Paragraph
    alias Lemieux.Conversation
    alias Lemieux.TUI
    alias Lemieux.TUI.{Choices, Effects, Flash, Modal, RichText, Screen, Takeover, WizardStyle}
    alias Lemieux.TUI.Wizard.{Input, View}

    @doc "Keep arrival order and expose only individual calls to completion."
    @spec choices(calls :: [map()], name :: String.t(), typed :: String.t()) :: [map()]
    def choices(_, _, "all"), do: []

    def choices(calls, name, typed) do
      exact = Enum.find(calls, &(&1.call_id == typed))

      for call <- if(exact, do: [exact], else: calls),
          call.call_id != "all",
          String.starts_with?(call.call_id, typed) do
        %{
          value: "/#{name} #{call.call_id}",
          label: label(call),
          submit?: typed == call.call_id
        }
      end
    end

    # /deny also accepts free-form prose. If the selected call times out
    # while a reason is being typed, its ID must not become part of a
    # reason for refusing the next call instead.
    @doc false
    @spec track(state :: TUI.t(), line :: String.t()) :: TUI.t()
    def track(%{conversation: %{approvals: []}, tools: %{denial_target: nil}} = state, _),
      do: state

    def track(state, line) do
      id = target(line, "/deny")

      call =
        case state.tools.denial_target do
          %{call_id: ^id} = previous -> previous
          _ -> Enum.find(state.conversation.approvals, &(&1.call_id == id and id != "all"))
        end

      put_in(state.tools.denial_target, call)
    end

    @doc false
    @spec stale?(state :: TUI.t(), line :: String.t()) :: boolean()
    def stale?(%{tools: %{denial_target: %{call_id: id} = call}} = state, line) do
      target(line, "/deny") == id and call not in state.conversation.approvals and
        Conversation.Command.find(state.conversation.commands, "deny") ==
          Conversation.Command.Deny
    end

    def stale?(_, _), do: false

    # Match Conversation.input and the command parser. Both trim Unicode
    # whitespace, while a single ASCII space or a \s separator alone misses
    # valid pasted decisions.
    defp target(line, verb) do
      case String.split(String.trim(line), ~r/\s+/, parts: 2) do
        [^verb, args] -> args |> String.trim() |> String.split(~r/\s+/, parts: 2) |> hd()
        _ -> nil
      end
    end

    # Arbitrary tool arguments may include credentials. Show only a file
    # target alongside the tool and ID. The approval card owns full details.
    defp label(call) do
      path = call.arguments["path"]
      target = if is_binary(path), do: " " <> path, else: ""
      String.replace("#{call.name}#{target} · #{call.call_id}", ~r/[[:cntrl:]]/u, " ")
    end

    @doc false
    @spec bulk?(effects :: list(), typed :: String.t()) :: boolean()
    def bulk?([{:approve, _} | _], line), do: target(line, "/approve") == "all"
    def bulk?([{:deny, _, _} | _], line), do: target(line, "/deny") == "all"
    def bulk?(_, _), do: false

    @doc false
    @spec open(state :: TUI.t(), effects :: list()) :: TUI.t()
    def open(state, effects) do
      calls = state.conversation.approvals
      {verb, reason} = decision(hd(effects))

      modal = %{
        kind: :approval_review,
        session: state.session,
        calls: calls,
        effects: effects,
        title: "#{verb} #{length(calls)} #{if length(calls) == 1, do: "call", else: "calls"}",
        lines: Enum.map(calls, &label/1) ++ reason,
        offset: 0
      }

      %{state | modal: modal}
    end

    defp decision({:approve, _}), do: {"Approve", []}
    defp decision({:deny, _, nil}), do: {"Deny", []}
    defp decision({:deny, _, reason}), do: {"Deny", ["Reason · " <> reason]}

    @doc false
    @spec key(event :: Key.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def key(%Key{code: "y", modifiers: [], kind: "press"}, state), do: confirm(state)

    def key(event, state) do
      case Input.action(event, state) do
        key when key in [:cancel, :interrupt] -> {:noreply, Modal.close(state)}
        key when key in [:down, :page_down] -> move(state, 1)
        key when key in [:up, :page_up] -> move(state, -1)
        _ -> {:noreply, state}
      end
    end

    defp move(state, direction) do
      g = geometry(state, Screen.panes(state))
      offset = min(max(g.start + g.body.height * direction, 0), g.last)
      {:noreply, put_in(state.modal.offset, offset)}
    end

    defp confirm(%{modal: m} = state) do
      cond do
        state.session != m.session or state.conversation.approvals != m.calls ->
          {:noreply, Flash.show(Modal.close(state), "Pending calls changed. Review them again.")}

        geometry(state, Screen.panes(state)).confirm? ->
          authorize(Modal.close(state), m.effects)

        true ->
          {:noreply, state}
      end
    end

    defp authorize(state, effects) do
      policy = Choices.command_policy(state)

      denied =
        Enum.find_value(effects, fn effect ->
          case Conversation.command_decision(policy, effect) do
            :allow -> nil
            {:deny, reason} -> reason
          end
        end)

      if denied, do: {:noreply, Flash.show(state, denied)}, else: Effects.run(state, effects)
    end

    @doc false
    @spec mouse(event :: Mouse.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def mouse(%Mouse{kind: "scroll_up"}, state), do: move(state, -1)
    def mouse(%Mouse{kind: "scroll_down"}, state), do: move(state, 1)

    def mouse(%Mouse{kind: "down", button: "left"} = event, state) do
      g = geometry(state, Screen.panes(state))

      if g.confirm? and Takeover.inside?(event, g.action),
        do: confirm(state),
        else: {:noreply, state}
    end

    def mouse(_, state), do: {:noreply, state}

    @doc false
    @spec paste(event :: Paste.t(), state :: TUI.t()) :: {:noreply, TUI.t()}
    def paste(_, state), do: {:noreply, state}

    defp geometry(state, panes) do
      area = Takeover.area(panes, length(state.modal.lines) + 8)
      inner = Takeover.tray_inner(area)
      look = WizardStyle.for_state(state)

      lines =
        Enum.flat_map(state.modal.lines, &RichText.literal(&1, max(inner.width, 1), look.text))

      body = Takeover.rows(inner, 0, max(inner.height - 1, 0))
      last = max(length(lines) - body.height, 0)
      start = min(last, state.modal.offset)
      footer = Takeover.rows(inner, body.height, 1)

      %{
        area: area,
        body: body,
        look: look,
        start: start,
        last: last,
        lines: Enum.slice(lines, start, body.height),
        footer: footer,
        action: %{footer | width: min(footer.width, 11)},
        confirm?: inner.width >= 26 and body.height >= 1 and start == last
      }
    end

    @doc false
    @spec render(state :: TUI.t(), panes :: map()) :: list()
    def render(state, panes) do
      g = geometry(state, panes)

      hint =
        cond do
          g.confirm? -> "[y Confirm] · Esc cancel"
          g.start < g.last -> "↓ Review more · Esc cancel"
          true -> "Enlarge · Esc cancel"
        end

      View.render(g.area, " #{state.modal.title} ", g.look, [
        {nil, %Paragraph{text: g.lines}, g.body},
        {:confirm, %Paragraph{text: hint, style: g.look.warning}, g.footer}
      ])
    end
  end
end
