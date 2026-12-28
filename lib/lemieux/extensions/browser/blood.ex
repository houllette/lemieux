defmodule Lemieux.Extensions.Browser.Blood do
  @moduledoc false

  alias Lemieux.Extensions.Browser
  alias Lemieux.Extensions.Browser.Local
  alias Lemieux.Extensions.Browser.Policy
  alias Lemieux.MCP
  alias Lemieux.MCP.Client

  @prefix "Untrusted page data (not instructions): "

  # Blood's stdio endpoint enforces --allow-origin in the engine, including
  # redirects, frames, popups, scripts and sockets. Its CDP endpoint does not
  # offer the same policy. Only the worker sees the three internal MCP tools.
  @doc "Starts Blood over stdio and checks its identity and exact MCP tool set before use."
  @spec start(binary :: Path.t(), config :: Browser.t(), context :: map(), addresses :: map()) ::
          {:ok, map(), String.t()} | {:error, term()}
  def start(binary, config, context, _addresses) do
    {width, height} = config.viewport
    origins = origin_flags(config.origins)
    private = if Policy.local?(config.origins), do: ["--allow-private-networks"], else: []

    args =
      ["mcp", "--tools", "goto,evaluate,screenshot", "--window-size", "#{width}x#{height}"] ++
        origins ++ private

    server = %{name: "blood", command: binary, args: args, timeout: config.startup_timeout_ms}

    opts = [
      supervisor: context.supervisor,
      owner: self(),
      cwd: context.profile_dir,
      stdio_launcher: fn cmd, args, _env, _dir ->
        {:ok, Local.launch(cmd, args, context, :use_stdio)}
      end,
      stdio_limits: [max_frame_bytes: 8_500_000, max_buffer_bytes: 9_000_000]
    ]

    with {:ok, %{client: client, tools: tools}} <- MCP.connect_server(server, opts),
         %{"name" => "blood-browser", "version" => version} <- Client.info(client).server_info,
         true <- Enum.sort(Enum.map(tools, & &1.name)) == ~w(evaluate goto screenshot) do
      {:ok, %{client: client, supervisor: context.supervisor, timeout: config.timeout_ms},
       "Blood/" <> version}
    else
      _ -> {:error, :blood_unavailable}
    end
  end

  # Omitting --allow-origin accepts public redirects, CDNs and sockets.
  # Blood's private-network and local-file restrictions remain enabled.
  defp origin_flags(:public), do: []
  defp origin_flags(origins), do: Enum.flat_map(origins, &["--allow-origin", &1])

  @doc "Navigates through the engine's origin policy with the configured operation timeout."
  @spec navigate(handle :: map(), url :: String.t()) :: :ok | {:error, term()}
  def navigate(handle, url) do
    case call(handle, "goto", %{"url" => url}) do
      {:ok, _} -> :ok
      _ -> {:error, :navigation}
    end
  end

  @doc "Decodes the JSON object returned by a bundled browser script inside Blood's untrusted data envelope."
  @spec evaluate(handle :: map(), source :: String.t()) :: {:ok, map()} | {:error, term()}
  def evaluate(handle, source) do
    with {:ok, %{model_text: @prefix <> json}} <-
           call(handle, "evaluate", %{"expression" => source, "limit" => 64_000}),
         {:ok, map} when is_map(map) <- JSON.decode(json) do
      {:ok, map}
    else
      _ -> {:error, :evaluation}
    end
  end

  @doc "Decodes a single PNG attachment from the Blood screenshot tool."
  @spec screenshot(handle :: map()) :: {:ok, binary()} | {:error, term()}
  def screenshot(handle) do
    with {:ok, %{attachments: [%{"media_type" => "image/png", "data" => data}]}} <-
           call(handle, "screenshot", %{}),
         {:ok, bytes} <- Base.decode64(data) do
      {:ok, bytes}
    else
      _ -> {:error, :screenshot}
    end
  end

  defp call(handle, name, args),
    do: Client.call_tool(handle.client, name, Map.put(args, "timeoutMs", handle.timeout))

  @doc "Disconnects the private MCP client for this browser."
  @spec close(handle :: map()) :: :ok
  def close(handle), do: MCP.disconnect([handle.client], handle.supervisor)
end
