defmodule Lemieux.Extensions.Browser.Policy do
  @moduledoc false

  alias Lemieux.WebFetch.Address

  # Private-network permission is process-wide in Blood. Keep a loopback
  # application in its own process, never alongside an arbitrary DNS name.
  @loopback ~w(localhost 127.0.0.1)
  @schemes ~w(http https ws wss)
  @invalid "expected exact HTTP(S) origins, optionally with matching WS(S) origins"
  @denied "URL is outside the configured browser origins"
  @host ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*\z/

  @type scope :: :public | [String.t()]

  @doc "Distinguishes public browsing from a nonempty list of exact application origins."
  @spec origins(values :: term()) :: {:ok, scope()} | {:error, String.t()}
  def origins(:public), do: {:ok, :public}

  def origins(values) when is_list(values) and length(values) in 1..16 do
    parsed = Enum.map(values, &parse/1)

    with true <- Enum.all?(parsed, &origin?/1),
         origins = parsed |> Enum.map(&canonical/1) |> Enum.uniq(),
         true <- Enum.all?(origins, &(String.replace_prefix(&1, "ws", "http") in origins)),
         true <-
           Enum.all?(parsed, &(&1.host in @loopback)) or
             Enum.all?(parsed, &(&1.host not in @loopback)) do
      {:ok, origins}
    else
      _ -> {:error, @invalid <> " (keep loopback separate from public sites)"}
    end
  end

  def origins(_values), do: {:error, @invalid}

  @doc "Checks that an HTTP or HTTPS URL belongs to an allowed origin."
  @spec allow(origins :: scope(), url :: term()) :: :ok | {:error, String.t()}
  def allow(origins, url) do
    with %URI{scheme: scheme} = uri when scheme in ["http", "https"] <- parse(url),
         true <- permitted?(origins, uri) do
      :ok
    else
      _ -> {:error, @denied}
    end
  end

  # Syntax checks bound the tool argument and the final page URL. Only the
  # engine can enforce a network decision on every redirect and subresource.
  defp permitted?(:public, uri), do: uri.host not in @loopback
  defp permitted?(origins, uri), do: canonical(uri) in origins

  @doc "Returns the public scope name or the exact origins for receipts and status."
  @spec describe(origins :: scope()) :: String.t() | [String.t()]
  def describe(:public), do: "public"
  def describe(origins), do: origins

  @doc "Formats the network scope for the operator and tool descriptions."
  @spec label(origins :: scope() | String.t()) :: String.t()
  def label(scope) when scope in [:public, "public"], do: "public web (HTTP and HTTPS)"
  def label(origins), do: Enum.join(origins, ", ")

  @doc "Reports whether the validated origins are exclusively loopback."
  @spec local?(origins :: scope()) :: boolean()
  def local?(:public), do: false
  def local?([first | _]), do: URI.parse(first).host in @loopback

  @doc "Checks all resolved addresses for each host and selects one address for route pinning."
  @spec resolve(origins :: scope()) :: {:ok, map()} | {:error, String.t()}
  def resolve(:public), do: {:ok, %{}}

  def resolve(origins) do
    origins
    |> Enum.map(&URI.parse(&1).host)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, %{}}, fn host, {:ok, acc} ->
      with {:ok, [address | _] = addresses} <- Address.resolve(host),
           :ok <- Address.check(addresses, allow_loopback: host in @loopback) do
        {:cont, {:ok, Map.put(acc, host, Address.to_host(address))}}
      else
        _ -> {:halt, {:error, "browser origin did not resolve to an allowed network"}}
      end
    end)
  end

  defp origin?(%URI{path: path, query: nil, fragment: nil}) when path in [nil, "/", ""], do: true
  defp origin?(_other), do: false

  defp parse(value) when is_binary(value) and byte_size(value) in 1..2048 do
    with false <- Regex.match?(~r/[\x00-\x20\x7f\\]/, value),
         {:ok, %URI{scheme: scheme, host: host, userinfo: nil} = uri}
         when scheme in @schemes and is_binary(host) <- URI.new(value),
         port = uri.port || default_port(scheme),
         true <- port in 1..65_535,
         host = String.downcase(host),
         true <- valid_host?(host) do
      %{uri | host: host, port: port}
    else
      _ -> nil
    end
  end

  defp parse(_value), do: nil

  defp valid_host?(host), do: host in @loopback or public_host?(host)

  @doc "Checks the public host spelling before resolving it and verifying every address."
  @spec public_host?(host :: String.t()) :: boolean()
  def public_host?(host) do
    String.valid?(host) and host not in @loopback and public_name?(host)
  end

  defp public_name?(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, ip} ->
        tuple_size(ip) == 4 and Address.classify(ip) == :public

      _ ->
        byte_size(host) <= 253 and
          not String.ends_with?(host, [".localhost", ".local", ".internal", ".home.arpa"]) and
          Regex.match?(@host, host) and
          Regex.match?(~r/\.[a-z][a-z0-9-]*\z/, host)
    end
  end

  defp canonical(%URI{scheme: scheme, host: host, port: port}) do
    base = scheme <> "://" <> host
    if port == default_port(scheme), do: base, else: base <> ":" <> Integer.to_string(port)
  end

  defp default_port(scheme) when scheme in ["https", "wss"], do: 443
  defp default_port(_scheme), do: 80
end
