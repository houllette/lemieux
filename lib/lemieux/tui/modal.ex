# The panels that take the whole keyboard until they are closed. Guarded as
# `Lemieux.TUI` is: every one of them draws widgets.
if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Modal do
    @moduledoc """
    Routes keys, pastes, mouse input and drawing to whichever panel holds the keyboard.

    `Lemieux.TUI`'s `:modal` field names at most one: the pager, reverse
    history search, native task management, the repository-trust question or
    the first-run provider picker. Each lives in its own module and answers
    the same three questions — what a key does, what a paste does, what to draw
    — so adding one is a clause here and a module there, not another field
    and another branch through the screen.

    Closing goes through `close/1` whichever panel it is, and that is also
    where the notice box gets its time back (`Lemieux.TUI.Notices.resume/1`):
    the box does not close behind a panel, so a notice said while one was
    open is still read once it is gone.
    """

    alias ExRatatui.Layout.Rect
    alias ExRatatui.Style
    alias ExRatatui.Widgets.{Block, Clear, Paragraph}
    alias Lemieux.TUI
    alias Lemieux.TUI.FirstRun
    alias Lemieux.TUI.History
    alias Lemieux.TUI.HistorySearch
    alias Lemieux.TUI.Keys
    alias Lemieux.TUI.Notices
    alias Lemieux.TUI.Pager
    alias Lemieux.TUI.Trust

    @typep reply :: {:noreply, TUI.t()} | {:stop, TUI.t()}

    @doc false
    @spec key(ExRatatui.Event.Key.t(), TUI.t()) :: reply()
    def key(event, %TUI{modal: %{kind: kind}} = state) do
      # A held key must not accept a second decision after the panel changes.
      if event.kind == "repeat" and
           (event.code == "enter" or Keys.action(state.status.keys, event) == :submit),
         do: {:noreply, state},
         else: module(kind).key(event, state)
    end

    @doc "The visible modal has the same priority for mouse, keyboard and paste."
    @spec mouse(event :: ExRatatui.Event.Mouse.t(), state :: TUI.t()) :: reply()
    def mouse(event, %TUI{modal: %{kind: kind}} = state)
        when kind in [
               :tasks,
               :team_setup,
               :team_review,
               :tools,
               :diff,
               :browser,
               :plan,
               :approval_review,
               :checkpoints,
               :feedback,
               :inspector,
               :resume_picker,
               :priority_picker
             ],
        do: module(kind).mouse(event, state)

    def mouse(_, state), do: {:noreply, state}

    @doc false
    @spec paste(ExRatatui.Event.Paste.t(), TUI.t()) :: {:noreply, TUI.t()}
    def paste(event, %TUI{modal: %{kind: kind}} = state), do: module(kind).paste(event, state)

    @doc false
    @spec render(TUI.t(), map()) :: [{term(), ExRatatui.Layout.Rect.t()}]
    def render(%TUI{modal: %{kind: kind}} = state, panes), do: module(kind).render(state, panes)
    def render(_state, _panes), do: []

    @doc false
    @spec frame(
            area :: Rect.t(),
            body :: Paragraph.t(),
            title :: String.t(),
            footer :: Block.Title.t(),
            colour :: TUI.Theme.colour()
          ) :: [{term(), Rect.t()}]
    def frame(area, body, title, footer, colour) do
      block = %Block{
        title: title,
        titles: [footer],
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: colour},
        padding: {1, 1, 0, 0}
      }

      [{%Clear{}, area}, {%{body | block: block}, area}]
    end

    @doc false
    @spec close(TUI.t()) :: TUI.t()
    def close(state) do
      # A history search can own the keyboard when discovery finishes.
      # Let its last edit land before the wizard copies the draft. Trust
      # and provider questions already resume startup through History.
      if state.resume.startup_status == :ready and resumes_queue?(state) and
           not History.held?(state.history),
         do: send(self(), :continue_queued)

      Notices.resume(%{state | modal: nil})
    end

    defp resumes_queue?(state) do
      not is_nil(state.resume.team_request) or
        (state.history.queued != [] and
           match?(
             %{kind: kind} when kind in [:inspector, :approval_review, :checkpoints, :feedback],
             state.modal
           ))
    end

    defp module(:inspector), do: Lemieux.TUI.Inspector
    defp module(:checkpoints), do: Lemieux.TUI.CheckpointPicker
    defp module(:feedback), do: Lemieux.TUI.FeedbackWizard
    defp module(:approval_review), do: Lemieux.TUI.ApprovalReview
    defp module(:plan), do: Lemieux.TUI.PlanInspector
    defp module(:pager), do: Pager
    defp module(:tasks), do: Lemieux.TUI.TaskPanel
    defp module(:team_setup), do: Lemieux.TUI.TeamSetup
    defp module(:team_review), do: Lemieux.TUI.TeamReview
    defp module(:tools), do: Lemieux.TUI.ToolsPanel
    defp module(:browser), do: Lemieux.TUI.BrowserPanel
    defp module(:diff), do: Lemieux.TUI.DiffPanel
    defp module(:history_search), do: HistorySearch
    defp module(:resume_picker), do: Lemieux.TUI.ResumePicker
    defp module(:priority_picker), do: Lemieux.TUI.PriorityPicker
    defp module(:trust), do: Trust
    defp module(:first_run), do: FirstRun
  end
end
