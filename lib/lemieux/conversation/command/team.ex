defmodule Lemieux.Conversation.Command.Team do
  @moduledoc """
  Inspects the lead's team without consuming messages or starting a turn.
  The lead manages assignments and specialists. Human direction goes through
  the same coordinator, including when the lead is already working.
  """
  @behaviour Lemieux.Conversation.Command

  alias Lemieux.Agent.Team
  alias Lemieux.Agent.Team.Board.Message
  alias Lemieux.CLI.Sanitize
  alias Lemieux.CLI.Tasks.TeamView
  alias Lemieux.CLI.Teams
  alias Lemieux.Conversation.Command
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.ModelSpec

  @usage "/team lead PROVIDER:MODEL · /team model PROVIDER:MODEL|lead|auto\n/team members · /team tasks · /team board [TOPIC|@NAME] [after SEQ]\n/team message NAME TEXT · /team pause · /team resume · /team stop · /team orchestrate · /team swarm"
  @actions [
    {"members", {:team, :members, nil}},
    {"tasks", {:team, :tasks, nil}},
    {"pause", {:team, :pause, nil}},
    {"resume", {:team, :resume, nil}},
    {"stop", {:team, :stop, nil}},
    {"orchestrate", {:team, :mode, "orchestrated"}},
    {"swarm", {:team, :mode, "swarm"}}
  ]

  @simple Map.new([{"start", {:team, :status, nil}} | @actions])

  @impl true
  def spec do
    %{
      guide: %{
        label: "Set up or inspect a team",
        group: "Planning",
        intent: :inspect,
        note:
          "Set up a team or inspect work already in progress. Multiple agents can make model requests.",
        syntax:
          "[orchestrate | swarm | members | tasks | board | message NAME TEXT | pause | resume | stop]",
        example: "members"
      },
      name: "team",
      description: "set up a team or swarm, inspect tasks and messages, or direct the lead",
      accepts_arguments?: true,
      action: {:team, :status, nil},
      subcommands:
        @actions ++
          [
            {"lead [PROVIDER:MODEL]", {:team, :lead, nil}},
            {"model [PROVIDER:MODEL|lead|auto]", {:team, :model, nil}},
            {"board [TOPIC|@NAME] [after SEQ]", {:team, :board, %{}}},
            {"message NAME TEXT", {:team, :message, {"NAME", "TEXT"}}}
          ]
    }
  end

  # Enter accepts a highlighted choice. Keep all mutations explicit.
  @impl true
  def completions(typed, %{busy?: true}),
    do: Enum.filter(~w(members tasks board), &String.starts_with?(&1, typed))

  def completions(typed, _),
    do: Enum.filter(~w(members tasks board lead model), &String.starts_with?(&1, typed))

  @impl true
  def parse(arguments, conversation) do
    case String.split(String.trim(arguments), ~r/\s+/u, parts: 3, trim: true) do
      [] -> [{:team, :status, nil}]
      ["lead"] -> [{:team, :lead, nil}]
      ["model"] -> [{:team, :model, nil}]
      [key, spec] when key in ["lead", "model"] -> select(key, spec, conversation)
      ["message", name, text] -> [{:team, :message, {name, text}}]
      ["board" | _] -> arguments |> String.split() |> Enum.drop(1) |> board(%{})
      [verb] when is_map_key(@simple, verb) -> [@simple[verb]]
      _ -> {:error, @usage}
    end
  end

  defp select(_, _, %{busy?: true}), do: Command.wait()
  defp select("model", choice, _) when choice in ["auto", "lead"], do: [{:team, :model, choice}]

  defp select(key, choice, _) do
    case ModelSpec.split(choice) do
      {:ok, _} when key == "lead" -> [{:set_model, choice}]
      {:ok, _} -> [{:team, :model, choice}]
      :error -> {:error, @usage}
    end
  end

  defp board([], opts), do: [{:team, :board, opts}]

  defp board(["after", cursor], opts) when byte_size(cursor) <= 20 do
    case Integer.parse(cursor) do
      {n, ""} when n >= 0 -> board([], Map.put(opts, "after", n))
      _ -> {:error, @usage}
    end
  end

  defp board([filter | rest], opts) when map_size(opts) == 0 do
    case filter do
      "@" <> name ->
        if Message.participant?(name),
          do: board(rest, %{"member" => name}),
          else: {:error, @usage}

      topic ->
        topic = String.replace_prefix(topic, "#", "")
        if Message.topic?(topic), do: board(rest, %{"topic" => topic}), else: {:error, @usage}
    end
  end

  defp board(_, _), do: {:error, @usage}

  @impl true
  def perform(acc, %{session: nil} = host, _effect),
    do: Dispatch.say(acc, host, "No session is running.")

  def perform(acc, %{session: session} = host, {:team, :model, choice}) when is_binary(choice) do
    discovered = host.discovered

    Dispatch.run(acc, host, fn ->
      case Teams.select_model(session, choice, discovered) do
        :ok ->
          models = Teams.models(session)
          text = model_summary(models) <> "\nExisting members keep their models."
          {:team_result, {session, text, models}}

        error ->
          {:team_result, {session, reply(error)}}
      end
    end)
  end

  def perform(acc, %{session: session} = host, {:team, action, arg}) do
    Dispatch.run(acc, host, fn ->
      result = execute(session, action, arg)
      {:team_result, {session, reply(result)}}
    end)
  end

  defp execute(session, action, nil) when action in [:lead, :model],
    do: model_summary(session) <> "\n" <> @usage

  defp execute(session, :board, opts) do
    with {:ok, team} <- Team.snapshot(session, opts), do: TeamView.format(team, :board, opts)
  end

  defp execute(session, :status, _) do
    case inspect_team(session, :status) do
      text when is_binary(text) -> model_summary(session) <> "\n" <> text
      error -> error
    end
  end

  defp execute(session, view, _) when view in [:members, :tasks], do: inspect_team(session, view)

  defp execute(session, :message, {name, text}) do
    with :ok <- Team.message(session, name, text),
         do: "Message sent to #{Sanitize.visible(name)}."
  end

  defp execute(session, :mode, mode) do
    with :ok <- Team.mode(session, mode), do: "Team mode set to #{mode}."
  end

  defp execute(session, :pause, _) do
    with :ok <- Team.pause(session),
         do: "Team paused. Running turns can finish. /team resume releases queued work."
  end

  defp execute(session, :resume, _) do
    with :ok <- Team.resume(session), do: "Team resumed. Queued work can continue."
  end

  defp execute(session, :stop, _) do
    with :ok <- Team.stop(session), do: "Team stopped."
  end

  defp inspect_team(session, view) do
    case Team.roster(session) do
      {:ok, team} ->
        TeamView.format(team, view, nil)

      {:error, :no_team} ->
        "No team yet. Ask the lead to split the work and manage a team.\n" <> @usage

      error ->
        error
    end
  end

  defp model_summary(%{lead: lead, member: member}) do
    "Lead · #{Sanitize.visible(lead)}\nNew members · #{member_label(member)}"
  end

  defp model_summary(session), do: model_summary(Teams.models(session))

  defp member_label("auto"), do: "role model or lead (auto)"
  defp member_label("lead"), do: "follow lead"
  defp member_label(model), do: Sanitize.visible(model)

  defp reply({:error, :model_unavailable}),
    do: "Choose an available tool-capable provider:model with /team model."

  defp reply({:error, :busy}), do: "Wait for active work to finish before changing models."
  defp reply({:error, :teams_disabled}), do: "Teams are disabled in this session."

  defp reply({:error, :no_team}),
    do: "No live team. Ask the lead to start one or use /team to inspect the last run."

  defp reply({:error, :unknown_member}), do: "Team member not found. Check /team members."
  defp reply({:error, :invalid_message}), do: "Team messages must be 1–4096 UTF-8 bytes."

  defp reply({:error, reason}),
    do: "Team command failed · " <> Sanitize.visible(inspect(reason, limit: 5))

  defp reply(message), do: message
end
