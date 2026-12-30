if Code.ensure_loaded?(ExRatatui.CodeBlock) do
  defmodule Lemieux.TUI.Renderer.Team do
    @moduledoc """
    One receipt per team operation. The transcript pager preserves full tool
    results, including private messages, while Tasks follows the live sessions.
    Approval is a separate surface where truncating a path or a reviewed
    digest could hide what the person is authorising.
    """
    @behaviour Lemieux.TUI.Renderer

    alias Lemieux.CLI.Sanitize
    alias Lemieux.TUI.{Renderer, ToolText}

    @impl true
    def call(%{id: id, name: name, arguments: args}, _exploring?) do
      {kind, verb} = if name == "team_write", do: {:write, "Team write"}, else: {:team, "Team"}

      subject =
        [args["action"], target(args), args["profile"], args["task"]]
        |> Enum.filter(&is_binary/1)
        |> Enum.map_join(" · ", &Sanitize.visible/1)
        |> ToolText.one_line()

      [ToolText.heading(id, kind, verb, subject)]
    end

    defp target(%{"action" => "integrate", "digests" => entries}) when is_list(entries) do
      for(%{"name" => name} when is_binary(name) <- entries, do: name)
      |> Enum.join(", ")
    end

    defp target(%{"topic" => topic}) when is_binary(topic), do: "#" <> topic
    defp target(args), do: args["name"] || args["to"] || args["task_id"] || args["mode"]

    @impl true
    def approval(%{id: id, name: "team_write", arguments: args} = call) do
      [heading | answers] = Renderer.approval(call)
      details = Enum.flat_map(scope(args), &ToolText.detail(id, Sanitize.visible(&1)))
      [heading | details ++ answers]
    end

    def approval(call), do: Renderer.approval(call)

    defp scope(%{"action" => "spawn", "paths" => paths}) when is_list(paths),
      do: Enum.filter(paths, &is_binary/1)

    defp scope(%{"action" => "integrate", "digests" => entries}) when is_list(entries) do
      for %{"name" => name, "digest" => digest} when is_binary(name) and is_binary(digest) <-
            entries,
          do: name <> " · " <> digest
    end

    defp scope(_args), do: []

    @impl true
    def result(_call, %{output: output}, _theme) do
      case JSON.decode(output) do
        {:ok, %{"member" => name, "status" => status}}
        when is_binary(name) and is_binary(status) ->
          {:output, Sanitize.visible(name <> " · " <> status)}

        {:ok, %{"members" => members, "tasks" => tasks, "mode" => mode} = team}
        when is_list(members) and is_list(tasks) and is_binary(mode) ->
          {:output, summary(team)}

        {:ok, result} when is_map(result) ->
          :none

        _unknown ->
          {:output, output}
      end
    end

    defp summary(team) do
      running = Enum.count(team["members"], &match?(%{"status" => "running"}, &1))

      [
        if(team["timed_out"], do: "Wait timed out"),
        if(team["status"] in ~w(paused stopped interrupted expired), do: team["status"]),
        team["mode"],
        count(length(team["members"]), "member"),
        "#{running} running",
        count(length(team["tasks"]), "task")
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.map_join(" · ", &Sanitize.visible/1)
    end

    defp count(1, label), do: "1 " <> label
    defp count(n, label), do: "#{n} #{label}s"
  end
end
