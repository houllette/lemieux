defmodule Lemieux.CLI.Browser.Install do
  @moduledoc false
  alias Lemieux.Contract
  alias Lemieux.Extensions.Browser.Evidence

  # Reviewed release asset and uncompressed executable SHA-256 digests.
  # The GitHub checksum file fetched alongside a binary cannot be the pin.
  @version "0.1.12"
  @base "https://github.com/context-dot-dev/blood-browser/releases/download/v" <> @version
  @notices "2ef435368d05f715096a22e47b72403b9463c4f77eb0a943deffbf5bb77ee3f6"
  @assets %{
    "macos-arm64" =>
      {"e8fdd3185fa9eb95e19add2e6353cba49a078b5eebcf002f58f352f638d185bd",
       "99c524a7a932ea9b488ee0bec560ad8a389326d085e4774e954b72915f71bd84"},
    "linux-x64" =>
      {"8671c280575f8b568869f02c2dc51c84338bcbe4a8cd6ff359641ea9d3a6fd2c",
       "d524402e482037fadcc42c19e8c83285f8bb3b5443ee7105deafb7d771e08c08"},
    "linux-arm64" =>
      {"8280d911ca4b123d770bdae730066028b949377da358ce9e8a40d217397af449",
       "c9cc5b4592619fdae0e86c491b42a54c2c709225437895a748654344f5b60020"}
  }

  @doc "Returns the Blood release pinned by this CLI."
  @spec version() :: String.t()
  def version, do: @version

  @doc "Returns the native asset name for this OS and architecture, or nil on unsupported platforms."
  @spec target() :: String.t() | nil
  def target do
    case {:os.type(), to_string(:erlang.system_info(:system_architecture))} do
      {{:unix, :darwin}, "aarch64" <> _} -> "macos-arm64"
      {{:unix, :linux}, "aarch64" <> _} -> "linux-arm64"
      {{:unix, :linux}, "x86_64" <> _} -> "linux-x64"
      _ -> nil
    end
  end

  @doc "Locates the expected executable and its pinned digests without touching the filesystem."
  @spec asset(home :: Path.t() | nil, platform :: String.t() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def asset(home, platform \\ target())
  def asset(nil, _), do: {:error, "set LMX_HOME to a private directory for browser installation"}

  def asset(home, platform) when is_map_key(@assets, platform) do
    {compressed, binary} = Map.fetch!(@assets, platform)
    root = Path.join([home, "browsers", "blood", @version, platform])

    {:ok,
     %{
       url: @base <> "/blood-browser-" <> platform <> ".gz",
       sha256: binary,
       compressed: compressed,
       executable: Path.join(root, "blood-browser")
     }}
  end

  def asset(_, _), do: {:error, "no supported Blood MCP build for this platform, use Chromium"}

  @doc "Installs the pinned executable and notices after checking CPU support and all file digests."
  @spec install(home :: Path.t() | nil, get :: function()) ::
          {:ok, Path.t()} | {:error, String.t()}
  def install(home, get \\ &download/1) do
    with {:ok, asset} <- asset(home),
         :ok <- cpu(target()) do
      case File.lstat(asset.executable) do
        {:ok, %{type: :regular}} -> existing(asset)
        {:error, :enoent} -> fetch(asset, get)
        _ -> {:error, "cannot install over an existing browser path"}
      end
    end
  end

  defp cpu("macos-arm64"), do: :ok

  defp cpu(platform) do
    feature = if platform == "linux-x64", do: "avx2", else: "asimddp"

    with {:ok, info} <- File.read("/proc/cpuinfo"),
         true <- feature in String.split(info) do
      :ok
    else
      _ -> {:error, "Blood requires #{feature} CPU support on #{platform}"}
    end
  end

  defp existing(asset) do
    with :ok <- check_file(asset.executable, asset.sha256),
         :ok <- check_file(Path.join(Path.dirname(asset.executable), "NOTICES.txt"), @notices),
         path when is_binary(path) <- System.find_executable(asset.executable) do
      {:ok, path}
    else
      _ -> {:error, "existing Blood installation differs from the pin. Refusing to overwrite it"}
    end
  end

  defp check_file(path, digest) do
    with {:ok, %{type: :regular, size: size}} when size < 40_000_000 <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         true <- Contract.sha256(bytes) == digest,
         do: :ok
  end

  defp fetch(asset, get) do
    with {:ok, compressed} <- get.(asset.url),
         true <- Contract.sha256(compressed) == asset.compressed,
         binary = :zlib.gunzip(compressed),
         true <- Contract.sha256(binary) == asset.sha256,
         {:ok, notices} <- get.(@base <> "/NOTICES.txt"),
         true <- Contract.sha256(notices) == @notices do
      publish(asset, binary, notices)
    else
      false -> {:error, "Blood download did not match its pinned SHA-256"}
      {:error, _} -> {:error, "Blood download failed. Check access to GitHub release assets"}
    end
  end

  defp publish(asset, binary, notices) do
    root = Path.dirname(asset.executable)

    with {:ok, dir} <- Evidence.directory(Path.dirname(root), "install") do
      try do
        file = Path.join(dir, "blood-browser")

        with :ok <- File.write(file, binary, [:exclusive]),
             :ok <- File.chmod(file, 0o700),
             :ok <- File.write(Path.join(dir, "NOTICES.txt"), notices, [:exclusive]),
             :ok <- File.rename(dir, root) do
          {:ok, asset.executable}
        else
          # Another first launch may have published the same version while we
          # were downloading. Accept it only after verifying both files.
          {:error, reason} when reason in [:eexist, :enotempty] -> existing(asset)
          _ -> {:error, "could not publish a private Blood installation"}
        end
      after
        File.rm_rf(dir)
      end
    end
  end

  defp download(url) do
    case Req.get(url,
           raw: true,
           redirect_log_level: false,
           compressed: false,
           retry: false,
           redirect: true,
           max_redirects: 3,
           connect_options: [timeout: 10_000],
           receive_timeout: 30_000,
           into: &chunk/2
         ) do
      {:ok, %{status: 200, body: bytes}} when is_binary(bytes) -> {:ok, bytes}
      _ -> {:error, :download}
    end
  end

  defp chunk({:data, data}, {request, response}) do
    if byte_size(response.body) + byte_size(data) <= 16_000_000 do
      {:cont, {request, %{response | body: response.body <> data}}}
    else
      {:halt, {request, %{response | body: :too_large}}}
    end
  end
end
