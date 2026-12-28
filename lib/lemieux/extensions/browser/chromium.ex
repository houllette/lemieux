defmodule Lemieux.Extensions.Browser.Chromium do
  @moduledoc false

  alias Lemieux.Extensions.Browser
  alias Lemieux.Extensions.Browser.Local
  alias Lemieux.Extensions.Browser.PublicRoute

  # Chrome speaks NUL-framed DevTools JSON on descriptors 3 and 4. The
  # coordinator owns both via :nouse_stdio, with no debugger port to discover
  # and no separate driver process or version negotiation.
  @doc "Opens a private DevTools pipe and configures the routes, download policy and viewport."
  @spec start(binary :: Path.t(), config :: Browser.t(), context :: map(), addresses :: map()) ::
          {:ok, map(), String.t()} | {:error, term()}
  def start(binary, config, context, addresses) do
    with {:ok, routes} <- routing(config.origins, addresses, context.supervisor) do
      launch(binary, config, context, routes)
    end
  end

  defp launch(binary, config, context, routes) do
    dir = context.profile_dir

    args =
      ~w(--headless --remote-debugging-pipe --disable-gpu --disable-dev-shm-usage --use-mock-keychain --enable-automation --disable-search-engine-choice-screen --no-first-run
              --no-default-browser-check --disable-background-networking --disable-extensions
              --disable-quic --disable-sync --disable-component-update --disable-default-apps
              --disable-breakpad --disable-crash-reporter --password-store=basic
              --force-webrtc-ip-handling-policy=disable_non_proxied_udp)

    port =
      Local.launch(
        binary,
        args ++
          ["--user-data-dir=" <> dir | routes] ++ ["about:blank"],
        context,
        :nouse_stdio
      )

    browser = %{port: port, timeout: config.startup_timeout_ms}
    {width, height} = config.viewport
    metrics = %{width: width, height: height, deviceScaleFactor: 1, mobile: false}

    with {:ok, %{"product" => build}} <- command(browser, "Browser.getVersion"),
         {:ok, _} <- command(browser, "Browser.setDownloadBehavior", %{behavior: "deny"}),
         {:ok, %{"targetId" => id}} <-
           command(browser, "Target.createTarget", %{url: "about:blank"}),
         {:ok, %{"sessionId" => session}} <-
           command(browser, "Target.attachToTarget", %{targetId: id, flatten: true}),
         tab = Map.put(browser, :session, session),
         {:ok, _} <- command(tab, "Emulation.setDeviceMetricsOverride", metrics) do
      {:ok, %{tab | timeout: config.timeout_ms}, build}
    else
      _ -> {:error, :chromium_unavailable}
    end
  end

  defp routing(:public, _addresses, supervisor) do
    with {:ok, port} <- PublicRoute.listen(supervisor) do
      {:ok,
       [
         "--proxy-server=socks5://127.0.0.1:#{port}",
         "--proxy-bypass-list=<-loopback>",
         "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1"
       ]}
    end
  end

  # An unreachable proxy is the default route, including for implicit
  # localhost exceptions. Only exact scheme/host/port triples go direct,
  # and DNS names are mapped to the address checked at launch.
  defp routing(origins, addresses, _supervisor) do
    direct =
      Enum.map_join(origins, ";", fn origin ->
        uri = URI.parse(origin)
        port = uri.port || if(uri.scheme == "ws", do: 80, else: 443)
        "#{uri.scheme}://#{uri.host}:#{port}"
      end)

    pins = for {host, ip} <- addresses, host != ip, do: "MAP #{host} #{ip}"
    rules = Enum.join(pins ++ ["MAP lmx-blocked.invalid ~NOTFOUND"], ", ")

    {:ok,
     [
       "--proxy-server=http://lmx-blocked.invalid:9",
       "--proxy-bypass-list=<-loopback>;" <> direct,
       "--host-resolver-rules=" <> rules
     ]}
  end

  @doc "Navigates the tab and waits for the initial document to become readable."
  @spec navigate(handle :: map(), url :: String.t()) :: :ok | {:error, term()}
  def navigate(handle, url) do
    case command(handle, "Page.navigate", %{url: url}) do
      {:ok, reply} when not is_map_key(reply, "errorText") ->
        ready(handle, now() + handle.timeout)

      _ ->
        {:error, :navigation}
    end
  end

  defp ready(handle, deadline) do
    test = "({ready:location.href !== 'about:blank' && document.readyState !== 'loading'})"

    case evaluate(handle, test) do
      {:ok, %{"ready" => true}} -> :ok
      _ -> retry_ready(handle, deadline - now())
    end
  end

  defp retry_ready(_handle, remaining) when remaining <= 0, do: {:error, :timeout}

  defp retry_ready(handle, remaining) do
    deadline = now() + remaining
    Process.sleep(25)
    ready(handle, deadline)
  end

  @doc "Runs a bundled browser script and accepts only a by-value object result."
  @spec evaluate(handle :: map(), source :: String.t()) :: {:ok, map()} | {:error, term()}
  def evaluate(handle, source) do
    case command(handle, "Runtime.evaluate", %{expression: source, returnByValue: true}) do
      {:ok, %{"result" => %{"value" => value}}} when is_map(value) -> {:ok, value}
      _ -> {:error, :evaluation}
    end
  end

  @doc "Captures the current tab's viewport and decodes the PNG bytes."
  @spec screenshot(handle :: map()) :: {:ok, binary()} | {:error, term()}
  def screenshot(handle) do
    with {:ok, %{"data" => data}} <- command(handle, "Page.captureScreenshot", %{format: "png"}),
         {:ok, png} <- Base.decode64(data) do
      {:ok, png}
    else
      _ -> {:error, :screenshot}
    end
  end

  @doc "Requests a graceful shutdown before the owner reaps any remaining process."
  @spec close(handle :: map()) :: :ok
  def close(%{port: port} = handle) do
    command(Map.delete(handle, :session), "Browser.close")

    receive do
      {^port, {:exit_status, _}} -> :ok
    after
      1_000 -> :ok
    end
  end

  defp command(handle, method, params \\ %{}) do
    id = System.unique_integer([:positive])
    request = %{id: id, method: method, params: params}
    request = if handle[:session], do: Map.put(request, :sessionId, handle.session), else: request

    if Port.command(handle.port, [JSON.encode!(request), 0], [:nosuspend]),
      do: receive_frame(handle.port, id, now() + handle.timeout, [], 0),
      else: {:error, :busy}
  end

  defp receive_frame(port, id, deadline, chunks, bytes) do
    receive do
      {^port, {:data, chunk}} when bytes + byte_size(chunk) <= 8_500_000 ->
        case :binary.split(chunk, <<0>>) do
          [_] ->
            receive_frame(port, id, deadline, [chunk | chunks], bytes + byte_size(chunk))

          [last, rest] ->
            decode(port, id, deadline, [last | chunks], rest, bytes + byte_size(chunk))
        end

      {^port, _} ->
        {:error, :transport}
    after
      max(deadline - now(), 0) -> {:error, :timeout}
    end
  end

  defp decode(port, id, deadline, chunks, rest, bytes) do
    case chunks |> Enum.reverse() |> IO.iodata_to_binary() |> JSON.decode() do
      {:ok, %{"id" => ^id, "result" => reply}} -> {:ok, reply}
      {:ok, %{"id" => ^id}} -> {:error, :command}
      _event -> next(port, id, deadline, rest, bytes)
    end
  end

  defp next(port, id, deadline, rest, bytes) do
    case :binary.split(rest, <<0>>) do
      [_] -> receive_frame(port, id, deadline, [rest], bytes)
      [frame, more] -> decode(port, id, deadline, [frame], more, bytes)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
