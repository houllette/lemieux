defmodule Lemieux.Checkpoint.Preview do
  @moduledoc """
  Review a particular set of recorded turns before changing files.

  Build reads the same file captures, Git windows and exclusions as undo.
  Committing rechecks the entire selection before the first restore. Each
  restore also checks its own record and file state, newest first. A preview
  never opts into force or substitutes the current working diff for a record.
  As with undo, the host serializes this with turns and other restores.
  """

  alias Lemieux.Checkpoint
  alias Lemieux.Checkpoint.{Store, Undo}
  alias Lemieux.Environment

  @type action :: :undo | :redo | {:rewind, pos_integer()}
  @type t :: %{session: Path.t(), action: action(), reports: [map()]}

  @doc "Recorded turns still eligible for undo, newest first."
  @spec turns(store :: Path.t(), id :: String.t()) :: {:ok, [pos_integer()]} | {:error, term()}
  def turns(store, id) do
    with {:ok, session} <- Store.session_dir(store, id) do
      case Checkpoint.undoable_turns(session) do
        [] -> empty(store, session)
        turns -> {:ok, turns}
      end
    end
  end

  defp empty(store, session) do
    if Store.turns(session) == [] and not Store.writable?(session),
      do: {:error, {:unwritable, Path.expand(store)}},
      else: {:error, :nothing_to_undo}
  end

  @doc "Inspect the selected turns without recording an undo or saving a replacement."
  @spec build(
          store :: Path.t(),
          id :: String.t(),
          action :: action(),
          environment :: Environment.t()
        ) ::
          {:ok, t()} | {:error, term()}
  def build(store, id, action, environment) do
    with {:ok, session} <- Store.session_dir(store, id),
         {:ok, turns} <- selection(store, id, session, action) do
      reports(session, action, turns, environment)
    end
  end

  defp reports(session, action, turns, environment) do
    op = if action == :redo, do: :redo, else: :undo

    turns
    |> Enum.reduce_while({[], MapSet.new()}, fn turn, {reports, later} ->
      case Undo.preview(session, turn, op, environment, later) do
        {:ok, report, changed} -> {:cont, {[report | reports], changed}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> result(session, action)
  end

  defp selection(_, _, session, :redo) do
    case Undo.last_redoable(session) do
      nil -> {:error, :nothing_to_redo}
      turn -> {:ok, [turn]}
    end
  end

  defp selection(store, id, _, action) do
    count =
      case action do
        :undo -> 1
        {:rewind, n} when is_integer(n) and n > 0 -> n
      end

    with {:ok, turns} <- turns(store, id), do: {:ok, Enum.take(turns, count)}
  end

  defp result({:error, _} = error, _, _), do: error

  defp result({reports, _}, session, action),
    do: {:ok, %{session: session, action: action, reports: Enum.reverse(reports)}}

  @doc "Apply the reviewed records and return the ordinary undo, redo or rewind result."
  @spec commit(
          store :: Path.t(),
          id :: String.t(),
          preview :: t(),
          environment :: Environment.t()
        ) ::
          {:ok, Checkpoint.report() | [Checkpoint.report()]} | {:error, term()}
  def commit(store, id, preview, environment) do
    case build(store, id, preview.action, environment) do
      {:ok, ^preview} -> apply_records(preview, environment)
      _ -> {:error, :stale_preview}
    end
  end

  defp apply_records(%{action: :redo, reports: [report], session: session}, env) do
    Undo.redo(session, report.turn, environment: env, reviewed_record: report.record)
  end

  defp apply_records(%{session: session} = preview, env) do
    result =
      Enum.reduce_while(preview.reports, {:ok, []}, fn report, {:ok, completed} ->
        opts = [environment: env, reviewed_record: report.record]

        case Undo.turn(session, report.turn, opts) do
          {:ok, restored} -> {:cont, {:ok, [restored | completed]}}
          {:error, reason} -> {:halt, {:error, reason, completed}}
        end
      end)

    finish(result, session, preview.action)
  end

  defp finish({:ok, [newest | rest]}, session, action) do
    next = List.first(Checkpoint.undoable_turns(session))
    last = Map.put(newest, :next, next)
    if action == :undo, do: {:ok, last}, else: {:ok, Enum.reverse([last | rest])}
  end

  defp finish({:error, reason, []}, _, _), do: {:error, reason}

  defp finish({:error, reason, completed}, _, _),
    do: {:error, {:interrupted, reason, Enum.reverse(completed)}}
end
