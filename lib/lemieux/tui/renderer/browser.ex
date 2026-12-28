if Code.ensure_loaded?(ExRatatui.CodeBlock) do
  defmodule Lemieux.TUI.Renderer.Browser do
    @moduledoc false
    @behaviour Lemieux.TUI.Renderer

    alias Lemieux.TUI.ToolText

    @titles %{
      "browser_open" => "Open and run page scripts",
      "browser_snapshot" => "Inspect browser",
      "browser_act" => "Send browser input",
      "browser_wait" => "Wait for browser",
      "browser_verify" => "Check page and save private evidence",
      "browser_screenshot" => "Share viewport with the model",
      "browser_close" => "Discard browser profile",
      "web_fetch_render" => "Run page scripts for web_fetch"
    }

    @impl true
    def call(%{id: id, name: name, arguments: args}, _exploring?) do
      [ToolText.heading(id, :other, Map.fetch!(@titles, name), ToolText.one_line(subject(args)))]
    end

    @impl true
    def approval(%{id: id, name: name, arguments: args}) do
      # The ordinary summary can reduce an input to an opaque ref. Show
      # both the label that the worker will recheck and the complete value.
      [
        ToolText.heading(id, :approval, "Approve", Map.fetch!(@titles, name) <> "?")
        | ToolText.detail(id, subject(args)) ++
            ToolText.detail(id, "y runs it · n [reason] refuses it · /approve · /deny [reason]")
      ]
    end

    defp subject(args) do
      ~w(operation label text control url ref)
      |> Enum.filter(&Map.has_key?(args, &1))
      |> Enum.map_join(" · ", fn key -> key <> " " <> quoted(ToolText.argument(args, key)) end)
    end

    defp quoted(value) do
      value
      |> JSON.encode!()
      |> String.replace(~r/[\x{202a}-\x{202e}\x{2066}-\x{2069}]/u, "�")
    end

    @impl true
    def result(%{id: id} = call, %{payload: %{"structured_content" => data} = payload}, _theme)
        when is_map(data) do
      paths =
        for %{"locator" => path} <- List.wrap(payload["artifacts"]),
            is_binary(path),
            do: {:tool_detail, id, :ordinary, quoted(path)}

      {:replace, call(call, false) ++ ToolText.detail(id, outcome(data)) ++ paths}
    end

    def result(_call, %{output: output}, _theme), do: {:output, output}

    defp outcome(%{"status" => status, "build" => build} = data)
         when is_binary(status) and is_binary(build) do
      details = for reason <- List.wrap(data["failures"]), is_binary(reason), do: reason
      ToolText.one_line(Enum.join([status, build | details], " · "))
    end

    defp outcome(%{"title" => title, "actions" => actions})
         when is_binary(title) and is_list(actions),
         do: "#{length(actions)} actions · " <> ToolText.one_line(quoted(title))

    defp outcome(_), do: ""
  end
end
