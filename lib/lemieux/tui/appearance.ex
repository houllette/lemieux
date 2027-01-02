if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.Appearance do
    @moduledoc "Performs `/name`, `/color` and `/theme` for a `Lemieux.TUI`, and keeps its title."

    alias Lemieux.ID.Shorthand
    alias Lemieux.TUI
    alias Lemieux.TUI.CommandResult
    alias Lemieux.TUI.Screen
    alias Lemieux.TUI.Theme

    # The named accents accepted by `/color`, in alphabetical order.
    # Atoms rather than a map of strings, so a name typed at the prompt is
    # matched against this list instead of reaching `String.to_atom/1`.
    @accents [
      :blue,
      :cyan,
      :dark_gray,
      :gray,
      :green,
      :light_blue,
      :light_cyan,
      :light_green,
      :light_magenta,
      :light_red,
      :light_yellow,
      :magenta,
      :red,
      :white,
      :yellow
    ]

    @accent_names Enum.map(@accents, &Atom.to_string/1)

    @doc false
    @spec accents() :: [String.t()]
    def accents, do: @accent_names

    @doc "Apply the highlighted choice to this frame only, with no transcript or title change."
    @spec preview(state :: TUI.t(), choice :: map() | nil) :: TUI.t()
    def preview(state, %{preview: :theme, label: name}) do
      case Theme.named(name, Screen.themes(state)) do
        {:ok, theme} -> put_in(state.appearance.theme, theme)
        :error -> state
      end
    end

    def preview(state, %{preview: :accent, label: "default"}),
      do: put_in(state.appearance.colour, nil)

    def preview(state, %{preview: :accent, label: name}) do
      case parse_accent(name) do
        {:ok, colour} -> put_in(state.appearance.colour, colour)
        :error -> state
      end
    end

    def preview(state, _choice), do: state

    @doc false
    @spec name_status(TUI.t()) :: TUI.t()
    def name_status(state) do
      derived = derived_name(state)

      case state.appearance.name do
        nil ->
          CommandResult.put(state, "Name", derived, hint: "/name TEXT relabels this screen")

        name ->
          CommandResult.put(state, "Name", name,
            hint: "#{derived} everywhere else · /name default restores it"
          )
      end
    end

    # Both halves of `/name`, which differ only in what they have to warn
    # about. The caption is this screen's; the handle stays the id's.
    @doc false
    @spec rename(TUI.t(), String.t() | nil) :: TUI.t()
    def rename(state, nil) do
      state = put_in(state.appearance.name, nil)

      CommandResult.put(retitle(state), "Name", derived_name(state))
    end

    def rename(state, name) do
      state = put_in(state.appearance.name, name)

      CommandResult.put(retitle(state), "Name", name,
        hint: "This screen only · --resume still takes #{derived_name(state)}"
      )
    end

    @doc false
    @spec colour_status(TUI.t()) :: TUI.t()
    def colour_status(state) do
      CommandResult.put(state, "Accent", accent_label(Screen.accent(state)),
        hint: "#{length(@accents)} available · /color COLOUR or #rrggbb · Tab completes"
      )
    end

    @doc false
    @spec set_colour(TUI.t(), String.t()) :: TUI.t()
    def set_colour(state, "default"), do: recolour(state, nil)

    def set_colour(state, colour) do
      case parse_accent(colour) do
        {:ok, parsed} ->
          recolour(state, parsed)

        :error ->
          CommandResult.put(state, "Accent", "#{colour} is not a colour I can draw",
            tone: :warning,
            hint: "Use /color with a named colour, #rrggbb or default"
          )
      end
    end

    @doc false
    @spec theme_status(TUI.t()) :: TUI.t()
    def theme_status(state) do
      CommandResult.put(
        state,
        "Theme",
        "#{Screen.theme(state).name}#{no_color_status(state.appearance.no_color)}",
        hint:
          "#{Enum.join(Theme.names(Screen.themes(state)), ", ")} · /theme NAME · Tab completes"
      )
    end

    # `/theme` is where somebody looks when the screen has no colour; the
    # answer says when that is the environment's doing, not the theme's.
    defp no_color_status(nil), do: ""
    defp no_color_status(:mono), do: " (NO_COLOR is set)"
    defp no_color_status(:named), do: " (NO_COLOR is set, so no colour is drawn)"

    # Rows already on screen are drawn in the new palette on the next frame;
    # a fenced block already highlighted keeps its highlighting, which
    # `Lemieux.TUI.Theme` says is the one thing a switch leaves alone.
    @doc false
    @spec set_theme(TUI.t(), String.t()) :: TUI.t()
    def set_theme(state, name) do
      case Theme.named(name, Screen.themes(state)) do
        {:ok, theme} ->
          state
          |> put_in([Access.key!(:appearance), :theme], theme)
          |> CommandResult.put("Theme", theme.name, hint: "This screen only")

        :error ->
          CommandResult.put(state, "Theme", "#{name} is not a theme I know",
            tone: :warning,
            hint: "Choose from #{Enum.join(Theme.names(Screen.themes(state)), ", ")}"
          )
      end
    end

    # Called wherever the displayed name can change — a session mounting, a
    # resume landing, `/name` — rather than from `render/2`, which runs at
    # frame rate and would be asking the terminal to retitle itself sixty
    # times a second to say the same thing.
    @doc false
    @spec retitle(TUI.t()) :: TUI.t()
    def retitle(state) do
      case title(state) do
        nil ->
          state

        title ->
          state.terminal.title.(title)

          if is_pid(state.session) and state.terminal.on_session_title do
            state.terminal.on_session_title.(
              state.appearance.name,
              Screen.name(state),
              state.references.cwd
            )
          end

          state
      end
    end

    @doc """
    The terminal title for this screen: `lmx | NAME | DIRECTORY`, or `nil`
    before a session has a name.

    The directory for the reason the header has it (`Lemieux.TUI.Screen`):
    a tab is often all that is visible of a sitting, and two `lmx` tabs in
    two projects otherwise differed only by a hockey player's name.
    """
    @spec title(state :: TUI.t()) :: String.t() | nil
    def title(state) do
      case Screen.name(state) do
        nil -> nil
        name -> Screen.printable(Enum.join(["lmx", name | List.wrap(Screen.place(state))], " | "))
      end
    end

    # A screen nothing chose a palette for — no `:theme`, no `"theme"` in the
    # harness, no `NO_COLOR` — starts in the light one on a terminal that
    # said its background is light (`Lemieux.TUI.Background`). A registry
    # that replaced `"light"` gets its own; one that somehow lacks it keeps
    # the default.
    @doc false
    @spec detected(state :: TUI.t()) :: TUI.t()
    def detected(%TUI{appearance: %{theme: nil}, terminal: %{background: :light}} = state) do
      case Theme.named("light", Screen.themes(state)) do
        {:ok, theme} -> put_in(state.appearance.theme, theme)
        :error -> state
      end
    end

    def detected(state), do: state

    defp recolour(state, colour) do
      state = put_in(state.appearance.colour, colour)

      CommandResult.put(state, "Accent", accent_label(Screen.accent(state)),
        hint: "This screen only"
      )
    end

    defp derived_name(%TUI{id: id}) when is_binary(id), do: Shorthand.of(id)
    defp derived_name(_state), do: "this session"

    defp parse_accent(colour) do
      normalised = colour |> String.trim() |> String.downcase() |> String.replace("-", "_")

      case Enum.find(@accents, &(Atom.to_string(&1) == normalised)) do
        nil -> Theme.parse_hex(normalised)
        accent -> {:ok, accent}
      end
    end

    defp accent_label({:rgb, red, green, blue}),
      do: "#" <> Base.encode16(<<red, green, blue>>, case: :lower)

    defp accent_label(nil), do: "default"
    defp accent_label(colour) when is_atom(colour), do: Atom.to_string(colour)
  end
end
