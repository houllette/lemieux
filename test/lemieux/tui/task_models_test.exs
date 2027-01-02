defmodule Lemieux.TUI.TaskModelsTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport
  import Lemieux.TUI.TestSupport.TaskResults, only: [loaded: 1, updated: 1]

  alias ExRatatui.Event.{Mouse, Paste}
  alias ExRatatui.Frame
  alias Lemieux.Agent.Team
  alias Lemieux.CLI.Teams
  alias Lemieux.Conversation.Command.Team, as: Command
  alias Lemieux.Extensions.Team, as: Extension
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.TUI
  alias Lemieux.TUI.TaskPanel
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @other "local:expert:7b"
  setup {SessionFixtures, :runtime}

  defmodule Catalog do
    @behaviour Lemieux.Provider

    @impl true
    defdelegate run(owner, request, emit), to: Scripted

    @impl true
    # A daemon's tags come from host discovery, outside the provider catalog.
    def available_models(_owner, _opts), do: ["test:model"]
  end

  setup ctx do
    {:ok, harness} = Harness.assemble(Harness.new(tools: []), [{Extension, commands: [Command]}])

    {session, provider} =
      SessionFixtures.start_session(ctx, [],
        cwd: ctx.tmp_dir,
        harness: harness,
        scripted_provider: Catalog
      )

    state =
      tui(
        session: session,
        id: Session.id(session),
        commands: [Command],
        tool_statuses: Session.tool_status(session),
        cwd: ctx.tmp_dir,
        models: ["test:model"],
        discovered_models: [@other]
      )
      |> type("keep this draft")
      |> press("f6")
      |> loaded()

    %{session: session, provider: provider, state: state}
  end

  test "both model selectors are available before a team is created", ctx do
    screen = screen_at(ctx.state, %Frame{width: 64, height: 20})
    assert screen =~ "[m Lead model]"
    assert screen =~ "[n New teammates]"

    state = press(ctx.state, "m")
    assert screen_at(state, %Frame{width: 64, height: 20}) =~ "Lead model"
    assert screen(state) =~ "test:model"
    assert screen(state) =~ @other
    assert screen_at(state, %Frame{width: 38, height: 12}) =~ "› test:model"
    cells = painted_cells(state)
    assert label_cell(cells, "Search ·").fg == :yellow
    assert label_cell(cells, "test:model").fg == :green
    assert label_cell(cells, "› test:model").fg == :cyan
    state = state |> type("expert") |> press("enter") |> updated()
    assert Session.info(ctx.session).model == @other
    id = state.id
    assert_receive {:lemieux, ^id, {:model_changed, "test:model", @other}} = event
    assert {:noreply, state} = TUI.handle_info(event, state)
    assert state.conversation.model == @other
    assert screen_at(state, %Frame{width: 64, height: 20}) =~ "Lead model · " <> @other
    assert typed(state) == "keep this draft"
    assert {:error, :no_team} = Team.roster(ctx.session)
    assert Scripted.requests(ctx.provider) == []
  end

  test "a teammate selection is distinct from the lead, with an explicit reset", ctx do
    state = ctx.state |> press("n")
    assert screen_at(state, %Frame{width: 64, height: 20}) =~ "New teammates"
    assert screen(state) =~ "auto"
    assert screen(state) =~ "lead"

    assert {:noreply, state} = TUI.handle_event(%Paste{content: @other}, state)
    assert state.modal.operation == nil
    state = state |> press("enter") |> updated()
    assert state.session_view.team_models.member == @other
    assert Session.info(ctx.session).model == "test:model"
    assert screen_at(state, %Frame{width: 64, height: 20}) =~ "New teammates · " <> @other

    state =
      state |> press("n") |> press("page_up") |> press("down") |> press("enter") |> updated()

    assert state.session_view.team_models.member == "lead"
    state = state |> press("n") |> type("auto") |> press("enter") |> updated()
    assert state.session_view.team_models.member == "auto"
    assert typed(press(state, "esc")) == "keep this draft"
    assert Scripted.requests(ctx.provider) == []
  end

  test "mouse highlights, Escape goes back and an unmatched search cannot change models", ctx do
    state = click(ctx.state, "[m Lead model]")
    state = click(state, @other)
    assert state.modal.operation == nil
    assert screen(state) =~ "› " <> @other
    state = state |> type("missing") |> press("enter")
    assert screen(state) =~ "No matching models"
    assert state.modal.operation == nil
    state = state |> press("esc")
    assert state.modal.form == nil
    assert typed(state) == "keep this draft"
    assert Session.info(ctx.session).model == "test:model"
  end

  test "clearing search restores the original selection without accepting another provider",
       ctx do
    state = ctx.state |> press("m") |> type("7") |> press("backspace")
    assert screen(state) =~ "› test:model"
    state = press(state, "enter")
    assert state.modal.operation == nil
    assert Session.info(ctx.session).model == "test:model"
  end

  test "a late first snapshot preserves the search and binds it to this session", ctx do
    state =
      tui(
        session: ctx.session,
        commands: [Command],
        tool_statuses: Session.tool_status(ctx.session),
        discovered_models: [@other]
      )

    pending = state |> press("f6") |> press("n") |> type("expert") |> press("enter")
    assert pending.modal.operation == nil
    ready = loaded(pending)
    assert ready.modal.form.query == "expert"
    assert ready.modal.form.current == "auto"
    changed = ready |> press("enter") |> updated()
    assert changed.session_view.team_models.member == @other
  end

  test "a preference changed elsewhere wins over the already-open picker", ctx do
    state = ctx.state |> press("n") |> type("expert")
    assert :ok = Teams.select_model(ctx.session, "lead")
    pending = press(state, "enter")
    session = ctx.session
    token = pending.modal.operation

    assert_receive {:tasks_result, ^session, ^token, :action, {:error, {:model, :stale_model}}} =
                     reply

    assert {:noreply, next} = TUI.handle_info(reply, pending)
    refreshed = loaded(next)
    assert screen(refreshed) =~ "Reopen the picker"
    assert refreshed.session_view.team_models.member == "lead"
    assert typed(refreshed) == "keep this draft"
  end

  test "neither a typed lead switch nor F6 can override a provider lock", ctx do
    policy = fn
      {:set_provider, "local"} -> {:deny, "Provider is locked"}
      _ -> :allow
    end

    state = ctx.state
    locked = put_in(state.tool_choices.command_policy, policy)
    refute screen(press(locked, "m")) =~ @other

    state =
      tui(
        session: ctx.session,
        id: Session.id(ctx.session),
        commands: [Command],
        tool_statuses: Session.tool_status(ctx.session),
        command_policy: policy,
        discovered_models: [@other]
      )

    state = put_in(state.conversation.model, "test:model")
    state = command(state, "/team lead " <> @other)
    assert screen(state) =~ "Provider is locked"
    assert [{:command, %{tone: :warning}} | _] = state.lines
    assert Session.info(ctx.session).model == "test:model"
  end

  test "busy, stale and policy-denied selections do not launch work", ctx do
    picker = ctx.state |> press("m") |> type("expert")

    deny = fn
      {:set_model, _} -> {:deny, "No lead changes"}
      _ -> :allow
    end

    state = ctx.state
    blocked = put_in(state.tool_choices.command_policy, deny)
    refute screen(blocked) =~ "[m Lead model]"
    assert press(blocked, "m").modal.form == nil
    assert screen(blocked) =~ "[n New teammates]"

    restricted = fn
      {:set_model, @other} -> {:deny, "Unavailable route"}
      _ -> :allow
    end

    for stale <- [
          put_in(picker.conversation.busy?, true),
          put_in(picker.tool_choices.command_policy, deny),
          put_in(picker.tool_choices.command_policy, restricted),
          put_in(picker.tool_choices.statuses, [%{name: "team", enabled?: false}]),
          put_in(picker.catalog.team_model_choices, []),
          %{picker | session: self()},
          TaskPanel.disconnected(put_in(picker.resume.down, :lost))
        ] do
      assert press(stale, "enter").modal.operation == nil
    end

    assert Session.info(ctx.session).model == "test:model"
    assert Scripted.requests(ctx.provider) == []
  end

  test "a session without the mounted Team command has no model controls", ctx do
    state = tui(session: ctx.session, models: ["test:model"]) |> press("f6") |> loaded()
    refute screen(state) =~ "[m Lead model]"
    refute screen(state) =~ "[n New teammates]"
    assert press(state, "m").modal.form == nil
    assert press(state, "n").modal.form == nil
  end

  defp click(state, label) do
    {_, rect} =
      Enum.find(TaskPanel.render(state, TUI.Screen.panes(state)), fn
        {%ExRatatui.Widgets.Paragraph{text: text}, _} -> rendered_text(text) =~ label
        _ -> false
      end)

    assert {:noreply, state} =
             TUI.handle_event(%Mouse{kind: "down", button: "left", x: rect.x, y: rect.y}, state)

    state
  end
end
