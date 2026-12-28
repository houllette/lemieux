if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.BrowserForm do
    @moduledoc false

    alias Lemieux.CLI.Browser.{Install, Settings}
    alias Lemieux.Extensions.Browser.Policy

    @limits [
      {"viewport", "Viewport", [1280, 900],
       "Width x height in pixels, from 320x240 to 1920x1200."},
      {"max_steps", "Step limit", 40, "1–200 operations across page opens."},
      {"timeout_ms", "Timeout (ms)", nil, "1–60000 ms. Clear for 45 s on launch and 15 s after."},
      {"lifetime_ms", "Lifetime (ms)", 300_000, "1–1800000 ms per browser, including idle time."}
    ]

    @doc "Rows shared by navigation, pointer hit testing and rendering."
    @spec rows(modal :: map()) :: [tuple()]
    def rows(%{draft: choice} = modal) do
      settings = choice.settings
      origins = settings["origins"]
      engine = settings["engine"]
      custom? = modal.custom_engine == engine
      title = engine_title(engine, custom?)

      engine_hint =
        if custom?,
          do: "Uses the launch path. The executable path stays out of saved settings.",
          else: "Switch between the pinned Blood build and local Chromium."

      [
        {:enabled, "Browser", toggle(choice.enabled), enabled_hint(modal)},
        {:engine, "Engine", title, engine_hint},
        {:origins, "Access", scope(origins), "Enter exact origins separated by spaces or commas."}
      ] ++
        public_option(origins) ++
        [
          {"input", "Input", toggle(settings["input"]),
           "Offer scroll, click, fill and select. Approval rules still apply."},
          {"render", "Render fetch", toggle(settings["render"]),
           "Render public JavaScript pages when web_fetch is enabled."}
        ] ++
        install(engine, custom?, settings) ++
        [
          {:advanced, "Limits", if(modal.advanced?, do: "Hide ▴", else: "Show ▾"),
           "Change viewport size, steps, action timeout and lifetime."}
        ] ++
        limits(modal.advanced?, settings)
    end

    defp engine_title(engine, true), do: String.capitalize(engine) <> " · custom"
    defp engine_title("blood", false), do: "Blood " <> Install.version()
    defp engine_title("chromium", false), do: "Chromium"

    defp enabled_hint(%{original: %{choice: %{enabled: true}}}),
      do: "Changes close the current tab. Session permissions still apply."

    defp enabled_hint(%{draft: %{enabled: false}}),
      do: "Press Enter to enable browsing. Review the settings before applying."

    defp enabled_hint(_modal), do: "Ready to enable. Session permissions still apply."

    defp scope(nil), do: "Public web"
    defp scope(origins), do: "Allowlist · " <> Enum.join(origins, ", ")

    defp public_option(nil), do: []

    defp public_option(_origins),
      do: [
        {:public, "Remove list", "Use public web",
         "Allow public HTTP(S) sites. Loopback will be blocked."}
      ]

    defp install("blood", false, settings),
      do: [
        {"auto_install", "Auto-install", toggle(settings["auto_install"]),
         "Download and verify Blood on first authorized use."}
      ]

    defp install(_, _, _), do: []

    defp limits(false, _settings), do: []

    defp limits(true, settings) do
      for {id, label, default, hint} <- @limits do
        value = Map.get(settings, id, default)
        {id, label, if(value, do: format(value), else: "Automatic"), hint}
      end
    end

    defp toggle(true), do: "On"
    defp toggle(false), do: "Off"
    defp format([w, h]), do: "#{w}x#{h}"
    defp format(value), do: to_string(value)

    @doc "Stages a toggle or starts a single-line edit. No grant changes before Apply."
    @spec choose(modal :: map(), key :: atom() | String.t()) :: map()
    def choose(modal, :enabled), do: update_in(modal.draft.enabled, &(!&1))

    def choose(modal, :engine) do
      update_in(modal.draft.settings["engine"], &if(&1 == "blood", do: "chromium", else: "blood"))
    end

    def choose(modal, :public) do
      modal = put_in(modal.draft.settings, Map.delete(modal.draft.settings, "origins"))

      %{
        modal
        | index: 2,
          notice: "Public web selected. Review input and rendering before applying."
      }
    end

    def choose(modal, :advanced), do: %{modal | advanced?: not modal.advanced?}

    def choose(modal, "render") do
      if Policy.local?(Map.get(modal.draft.settings, "origins", :public)),
        do: %{modal | notice: "Rendering requires public origins."},
        else: flip(modal, "render")
    end

    def choose(modal, id) when id in ["input", "auto_install"], do: flip(modal, id)

    def choose(modal, key) do
      text = initial(key, modal.draft.settings)
      input = ExRatatui.text_input_new()
      :ok = ExRatatui.text_input_set_value(input, text)
      %{modal | edit: %{key: key, input: input}}
    end

    defp initial(:origins, settings), do: Enum.join(settings["origins"] || [], " ")
    defp initial(key, settings), do: format(settings[key])
    defp flip(modal, id), do: update_in(modal.draft.settings[id], &(!&1))

    @doc "Validates a field with the same constraints as flags and personal configuration."
    @spec accept(modal :: map()) :: map()
    def accept(%{edit: %{key: key, input: input}} = modal) do
      text = input |> ExRatatui.text_input_get_value() |> String.trim()

      with {:ok, settings} <- parse(key, text, modal.draft.settings),
           true <- Settings.valid?(settings) do
        reset? = key == :origins and settings["origins"] != modal.draft.settings["origins"]
        notice = if reset?, do: "New list · input and rendering off."
        %{modal | edit: nil, draft: %{modal.draft | settings: settings}, notice: notice}
      else
        {:error, message} -> %{modal | notice: message}
        _ -> %{modal | notice: "Invalid value. " <> elem(Enum.at(rows(modal), modal.index), 3)}
      end
    end

    defp parse(:origins, text, settings) do
      values = String.split(text, ~r/[\s,]+/, trim: true)

      with {:ok, origins} <- Policy.origins(values) do
        if origins == settings["origins"],
          do: {:ok, settings},
          else:
            {:ok,
             Map.merge(settings, %{"origins" => origins, "input" => false, "render" => false})}
      end
    end

    defp parse(key, "", settings), do: {:ok, Map.delete(settings, key)}

    defp parse("viewport", text, settings) do
      case Regex.run(~r/\A(\d{3,4})\s*[xX×]\s*(\d{3,4})\z/, text, capture: :all_but_first) do
        [w, h] ->
          {:ok, Map.put(settings, "viewport", [String.to_integer(w), String.to_integer(h)])}

        _ ->
          :invalid
      end
    end

    defp parse(key, text, settings) when byte_size(text) <= 7 do
      case Integer.parse(text) do
        {n, ""} -> {:ok, Map.put(settings, key, n)}
        _ -> :invalid
      end
    end

    defp parse(_, _, _), do: :invalid
  end
end
