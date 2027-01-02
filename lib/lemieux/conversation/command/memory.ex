defmodule Lemieux.Conversation.Command.Memory do
  @moduledoc """
  `/memory [--project] TEXT`: remember something for every later session.

  Appends one dated line to a `MEMORY.md` through
  `Lemieux.Extensions.Workspace.Memory`: the person's own
  (`~/.lmx/MEMORY.md`) by default, the repository's with `--project`.
  Workspace discovery reads both into every session's prompt, so the entry
  takes effect from the next session; this one is told now, ahead of the
  next message, so that "remember we use tabs" is not ignored for the rest
  of the sitting. Bare, it says where the two files are.

  Memory is the person's line, not a task for the model: the agent's file
  tools cannot reach `~/.lmx`, and asking it to edit a file it may never have
  read is a slower, less reliable way to append a sentence.
  """

  @behaviour Lemieux.Conversation.Command

  alias Lemieux.Conversation.Command.Init
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Extensions.Workspace.Memory

  @impl Lemieux.Conversation.Command
  def spec do
    %{
      guide: %{
        label: "Save startup instructions",
        group: "Memory",
        intent: :inspect,
        note: "See where instructions live. New entries inform this session and future sessions.",
        syntax: "[--project] [TEXT]",
        example: "--project Run the focused tests first"
      },
      name: "memory",
      description: "remember something for later sessions ([--project] TEXT)",
      accepts_arguments?: true,
      action: {:memory, :personal, "TEXT"}
    }
  end

  @impl Lemieux.Conversation.Command
  def parse(arguments, _conversation) do
    arguments = String.trim(arguments)

    case String.split(arguments, ~r/\s+/, parts: 2) do
      [flag] when flag in ["--project", "project"] -> [{:memory, :project, ""}]
      [flag, text] when flag in ["--project", "project"] -> [{:memory, :project, text}]
      _personal -> [{:memory, :personal, arguments}]
    end
  end

  @impl Lemieux.Conversation.Command
  def perform(acc, %{personal_dir: :disabled} = host, {:memory, :personal, _}) do
    Dispatch.say(acc, host, unavailable())
  end

  def perform(acc, host, {:memory, scope, ""}) do
    Dispatch.say(
      acc,
      host,
      "#{scope} memory: #{path(host, scope)} · /memory TEXT adds to yours, " <>
        "/memory --project TEXT to this repository's"
    )
  end

  def perform(acc, host, {:memory, scope, text}) do
    path = path(host, scope)

    case Memory.append(path, text) do
      :ok -> Dispatch.fold(acc, host, {:memory_saved, path, text})
      {:error, reason} -> Dispatch.say(acc, host, "could not remember that: #{reason}")
    end
  end

  defp unavailable,
    do:
      "Personal instructions are unavailable. This session skips personal files. " <>
        "Use /memory --project TEXT only for instructions that belong in this repository."

  @doc "Resolve the same destination for a host preview and an explicit append."
  @spec path(host :: Dispatch.t(), scope :: Memory.scope()) :: Path.t() | nil
  def path(%{personal_dir: :disabled}, :personal), do: nil

  def path(host, :personal) do
    opts = if host.personal_dir, do: [personal_dir: host.personal_dir], else: []
    Memory.path(:personal, opts)
  end

  def path(host, :project),
    do: Memory.path(:project, root: host |> Dispatch.cwd() |> Init.project_root())
end
