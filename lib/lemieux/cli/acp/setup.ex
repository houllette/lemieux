defmodule Lemieux.CLI.ACP.Setup do
  @moduledoc """
  Bounded terminal setup for an editor-launched agent.

  Authentication opens a separate terminal invocation, never a prompt on the
  JSON-RPC stream. Saving through the existing private configuration writer
  keeps key storage and file validation identical to the terminal host. No
  model request is made: setup establishes configuration, not entitlement.
  """

  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Models
  alias Lemieux.CLI.Options
  alias Lemieux.ModelSpec

  @doc "Collects and saves a model and credentials in the terminal setup flow."
  @spec run(options :: Options.t(), opts :: keyword()) :: :ok | {:error, integer()}
  def run(options, opts) do
    with path when is_binary(path) <- Config.path(options.config),
         {:ok, model} <- input(opts, "Model (provider:model) [#{options.model}]: "),
         model = if(model == "", do: options.model, else: model),
         {:ok, {provider, _id}} <- model(model),
         {:ok, key} <- key(provider, options.config, opts),
         :ok <- save(path, model, provider, key) do
      IO.puts("Saved Lemieux setup. Return to the editor and start a thread.")
      :ok
    else
      nil -> error("Setup needs a configuration file; remove --config none.")
      {:error, reason} -> error(reason)
    end
  end

  defp input(opts, prompt) do
    opts |> Keyword.get(:setup_input, &IO.gets/1) |> then(& &1.(prompt)) |> text()
  end

  defp model(model) do
    case ModelSpec.split(model) do
      {:ok, parts} -> {:ok, parts}
      :error -> {:error, "Enter a model as provider:model."}
    end
  end

  defp key(provider, config, opts) do
    if Models.credential(provider, config, opts) == :missing do
      prompt = ~c"Provider API key (hidden, leave blank to cancel): "
      read = Keyword.get(opts, :setup_password, &read_password/1)

      with {:ok, key} <- text(read.(prompt)),
           false <- key == "" do
        {:ok, key}
      else
        true -> {:error, "No key supplied; setup was not saved."}
        error -> error
      end
    else
      {:ok, nil}
    end
  end

  defp read_password(prompt) do
    # OTP's password reader takes an IO device and requires raw mode in a
    # noshell VM, including the installed launcher.
    with :ok <- :shell.start_interactive({:noshell, :raw}) do
      try do
        IO.write(prompt)
        :io.get_password()
      after
        :shell.start_interactive({:noshell, :cooked})
      end
    end
  end

  defp text(value) when is_binary(value), do: {:ok, String.trim(value)}
  defp text(value) when is_list(value), do: {:ok, value |> List.to_string() |> String.trim()}
  defp text(_cancelled), do: {:error, "Setup cancelled."}

  defp save(path, model, provider, key) do
    Config.update(path, fn settings ->
      settings = Map.put(settings, "model", model)

      if key do
        providers = Map.get(settings, "providers", %{})
        section = providers |> Map.get(provider, %{}) |> Map.put("api_key", key)
        Map.put(settings, "providers", Map.put(providers, provider, section))
      else
        settings
      end
    end)
  end

  @name "Configure Lemieux"
  @description "Choose a model and configure provider credentials in a terminal."

  @doc "Advertises authentication methods supported by the client and launcher."
  @spec methods(
          version :: 1 | 2,
          argv :: [String.t()],
          capabilities :: map(),
          launcher :: {:release, Path.t()} | nil
        ) :: [map()]
  def methods(version, argv, capabilities, launcher \\ nil) do
    if terminal_auth?(version, capabilities) do
      id = if version == 1, do: "id", else: "methodId"

      # Zed appends these to the configured invocation, including any --config.
      [
        %{
          "type" => "terminal",
          id => "setup",
          "name" => @name,
          "description" => @description,
          "args" => ["setup"]
        }
      ]
    else
      legacy_methods(version, argv, capabilities, launcher)
    end
  end

  # The registry verifier still speaks the earlier v1 extension. It needs a
  # complete terminal task, which only the release host can supply.
  defp legacy_methods(1, argv, %{"_meta" => %{"terminal-auth" => true}}, {:release, command}) do
    task = %{"command" => command, "args" => ["acp", "setup" | argv], "label" => @name}

    [
      %{
        "id" => "setup",
        "name" => @name,
        "description" => @description,
        "_meta" => %{"terminal-auth" => task}
      }
    ]
  end

  defp legacy_methods(_version, _argv, _capabilities, _launcher), do: []

  defp terminal_auth?(2, %{"auth" => %{"terminal" => capability}}) when is_map(capability),
    do: true

  defp terminal_auth?(_version, %{"auth" => %{"terminal" => true}}), do: true
  defp terminal_auth?(_version, _capabilities), do: false

  defp error(reason) do
    IO.puts(:stderr, "lmx: #{reason}")
    {:error, 1}
  end
end
