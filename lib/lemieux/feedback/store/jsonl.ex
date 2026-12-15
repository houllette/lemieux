defmodule Lemieux.Feedback.Store.JSONL do
  @moduledoc """
  **Experimental.** Not part of the stable public API.
  Local append-only JSONL feedback storage, one file per feedback id.

  Each line is a complete `Lemieux.Feedback` revision. A history is valid only
  when, read in file order, revisions are numbered `1..n` with no gaps or
  duplicates, every record carries the file's feedback id, and the original
  `created_at`, `actor`, `raw_text` and `provenance` are identical across the
  whole chain. The same linear check runs before `read` returns history and
  before `append` extends it, so a corrupt file is never counted by a later
  cohort check or silently extended. The implementation has no process.
  Standalone capture has one writer, while database hosts provide their own
  transactional implementation.
  """

  @behaviour Lemieux.Feedback.Store

  alias Lemieux.Feedback

  @extension ".jsonl"
  @valid_id ~r/\Afb_[A-Za-z0-9_-]+\z/

  @doc "Builds a feedback store rooted at `dir`."
  @spec new(dir :: Path.t()) :: Lemieux.Feedback.Store.t()
  def new(dir) when is_binary(dir), do: {__MODULE__, %{dir: dir}}

  @impl Lemieux.Feedback.Store
  def append(state, %Feedback{} = feedback) do
    with {:ok, path} <- path(state, feedback.id),
         :ok <- regular_or_missing(path),
         {:ok, latest, separator} <- existing(path, feedback.id),
         :ok <- validate_revision(latest, feedback),
         :ok <- File.mkdir_p(Path.dirname(path)) do
      File.write(path, [separator, Feedback.encode!(feedback), ?\n], [:append])
    end
  rescue
    error -> {:error, {:unreadable, feedback.id, Exception.message(error)}}
  end

  @impl Lemieux.Feedback.Store
  def read(state, id) do
    with {:ok, path} <- path(state, id),
         :ok <- regular_or_missing(path),
         {:ok, contents} <- File.read(path) do
      decode(contents, id)
    else
      {:error, :enoent} -> {:error, :not_found}
      error -> error
    end
  rescue
    error -> {:error, {:unreadable, id, Exception.message(error)}}
  end

  @impl Lemieux.Feedback.Store
  def list_feedback(%{dir: dir}) do
    # A glob would count a different source for paths such as source[1]
    # and could hide a directory read error behind an empty cohort.
    case File.ls(dir) do
      {:ok, entries} ->
        ids =
          for "fb_" <> _ = name <- entries,
              String.ends_with?(name, @extension),
              do: Path.basename(name, @extension)

        {:ok, Enum.sort(ids)}

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A link could import another source. A pipe could block the whole review.
  # As with appends, the host must keep the directory under one owner.
  defp regular_or_missing(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} -> :ok
      {:ok, _other} -> {:error, :non_regular_feedback_file}
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp existing(path, id) do
    case File.read(path) do
      {:ok, contents} ->
        with {:ok, revisions} <- decode(contents, id) do
          # A complete last JSON value is readable without a trailing newline.
          # Separate it from the next record so the append stays readable too.
          separator = if String.ends_with?(contents, "\n"), do: "", else: "\n"
          {:ok, List.last(revisions), separator}
        end

      {:error, :enoent} ->
        {:ok, nil, ""}

      error ->
        error
    end
  end

  defp decode(contents, id) do
    contents
    |> String.split("\n", trim: true)
    |> Enum.reduce_while([], fn line, acc ->
      with %Feedback{id: ^id} = next <- Feedback.decode!(line),
           :ok <- validate_revision(List.first(acc), next) do
        {:cont, [next | acc]}
      else
        %Feedback{} -> {:halt, {:error, :foreign_revision}}
        error -> {:halt, error}
      end
    end)
    |> case do
      [] -> {:error, :empty_history}
      [_ | _] = revisions -> {:ok, Enum.reverse(revisions)}
      error -> error
    end
  end

  defp validate_revision(nil, %Feedback{revision: 1}), do: :ok
  defp validate_revision(nil, %Feedback{}), do: {:error, :first_revision_must_be_one}

  defp validate_revision(previous, next) do
    cond do
      next.revision !== previous.revision + 1 -> {:error, :non_sequential_revision}
      next.created_at !== previous.created_at -> {:error, :created_at_changed}
      next.actor !== previous.actor -> {:error, :actor_changed}
      next.raw_text !== previous.raw_text -> {:error, :raw_text_changed}
      next.provenance !== previous.provenance -> {:error, :provenance_changed}
      true -> :ok
    end
  end

  defp path(%{dir: dir}, id) when is_binary(id) do
    if Regex.match?(@valid_id, id),
      do: {:ok, Path.join(dir, id <> @extension)},
      else: {:error, {:invalid_feedback_id, id}}
  end
end
