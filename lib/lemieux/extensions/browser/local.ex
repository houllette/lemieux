defmodule Lemieux.Extensions.Browser.Local do
  @moduledoc false

  @behaviour Lemieux.Extensions.Browser.Driver
  alias Lemieux.Extensions.Browser.Blood
  alias Lemieux.Extensions.Browser.Chromium
  alias Lemieux.Extensions.Browser.Policy

  @impl true
  def start(_state, config, context) do
    engine = if config.engine == :blood, do: Blood, else: Chromium

    with {:ok, addresses} <- Policy.resolve(config.origins),
         {:ok, binary} <- ready(config),
         {:ok, handle, version} <- engine.start(binary, config, context, addresses) do
      {:ok, {engine, handle}, version}
    end
  end

  # Only the authorized worker may install. Status and tool discovery only
  # resolve, and an existing executable with a digest mismatch is never replaced.
  defp ready(%{engine: engine, executable: path, sha256: digest, provision: provision}) do
    case resolve(engine, path, digest) do
      {:error, :missing_executable} when is_function(provision, 0) ->
        case provision.() do
          {:ok, ^path} -> resolve(engine, path, digest)
          _ -> {:error, :install_failed}
        end

      result ->
        result
    end
  end

  @doc "Finds the requested engine and checks a supplied executable digest without launching it."
  @spec resolve(
          engine :: atom(),
          path :: Path.t() | :unavailable | nil,
          digest :: String.t() | nil
        ) ::
          {:ok, Path.t()} | {:error, atom()}
  def resolve(engine, path, digest) do
    with {:ok, binary} <- executable(engine, path),
         :ok <- verify(binary, digest),
         do: {:ok, binary}
  end

  defp verify(_binary, nil), do: :ok

  defp verify(binary, expected) do
    with {:ok, %{type: :regular, size: size}} when size < 40_000_000 <- File.lstat(binary),
         {:ok, bytes} <- File.read(binary),
         true <- Lemieux.Contract.sha256(bytes) == expected do
      :ok
    else
      _ -> {:error, :unexpected_build}
    end
  end

  defp executable(_engine, :unavailable), do: {:error, :missing_executable}

  defp executable(engine, nil) do
    engine
    |> candidates()
    |> Enum.find_value({:error, :missing_executable}, fn path ->
      case System.find_executable(path) do
        nil -> nil
        file -> {:ok, file}
      end
    end)
  end

  defp executable(_engine, path) do
    if System.find_executable(path), do: {:ok, path}, else: {:error, :missing_executable}
  end

  defp candidates(:blood), do: ["blood-browser"]

  defp candidates(:chromium),
    do: [
      "chromium",
      "chromium-browser",
      "google-chrome",
      "chrome-headless-shell",
      "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
      "/Applications/Chromium.app/Contents/MacOS/Chromium"
    ]

  # Both transports use pipes. The shell only redirects diagnostic file
  # descriptors, never parses a path or a browser argument as source.
  @doc "Asks the session owner to start the engine with a disposable home and isolated environment."
  @spec launch(binary :: Path.t(), args :: [String.t()], context :: map(), mode :: atom()) ::
          port()
  def launch(binary, args, context, mode) do
    dir = context.profile_dir
    env = Map.new(System.get_env(), fn {name, _} -> {name, false} end)

    private = %{
      "HOME" => dir,
      "TMPDIR" => dir,
      "XDG_CONFIG_HOME" => dir,
      "XDG_CACHE_HOME" => dir,
      "LANG" => "en_US.UTF-8",
      "PATH" => "/usr/bin:/bin"
    }

    overrides =
      for {name, value} <- Map.merge(env, private),
          do: {String.to_charlist(name), if(value, do: String.to_charlist(value), else: false)}

    script =
      if mode == :nouse_stdio,
        do: ~S(exec "$@" </dev/null >/dev/null 2>&1),
        else: ~S(exec "$@" 2>/dev/null)

    opts = [
      :binary,
      :exit_status,
      mode,
      cd: dir,
      env: overrides,
      args: ["-c", script, "lmx-browser", binary | args]
    ]

    {:ok, port} = GenServer.call(context.browser_owner, {:launch, dir, opts})
    port
  end

  @impl true
  def navigate({engine, handle}, url), do: engine.navigate(handle, url)

  @impl true
  def snapshot(browser, nonce), do: evaluate(browser, "browser.js", ["snapshot", nonce])

  @impl true
  def act(browser, args) do
    case evaluate(browser, "browser.js", ["act", args]) do
      {:ok, %{"dispatched" => true}} -> :ok
      {:ok, %{"scrolled" => true}} -> :ok
      {:ok, %{"stale" => true}} -> :stale
      _ -> {:error, :unknown}
    end
  end

  @impl true
  def document(browser), do: evaluate(browser, "fetch.js", [24_000])

  defp evaluate({engine, handle}, file, args) do
    source = File.read!(Application.app_dir(:lemieux, "priv/browser/" <> file))

    engine.evaluate(
      handle,
      "(function(){\n" <> source <> "\n}).apply(null," <> JSON.encode!(args) <> ")"
    )
  end

  @impl true
  def screenshot({engine, handle}), do: engine.screenshot(handle)

  @impl true
  def close({engine, handle}), do: engine.close(handle)
end
