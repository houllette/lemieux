defmodule LemieuxTest.ExtensionRegistry do
  @moduledoc false
  # A complete, offline Hex key hierarchy. Only the HTTP adapter and the
  # public test roots differ from the normal client. The tarball is real.
  @spec new() :: map()
  def new do
    %{
      roots: [key(), key()],
      intermediate: key(),
      signing: key(),
      freshness: key(),
      expires: System.system_time(:second) + 3600
    }
  end

  defp key, do: :public_key.generate_key({:namedCurve, :secp256r1})

  defp public(key) do
    %{
      status: :KEY_ACTIVE,
      public_key: :hex_registry.public_key_der(key),
      algorithm: :KEY_ALGORITHM_ECDSA_P256_SHA256
    }
  end

  defp pem(key) do
    :public_key.pem_encode([
      {:SubjectPublicKeyInfo, :hex_registry.public_key_der(key), :not_encrypted}
    ])
  end

  @spec repository(keys :: map(), name :: String.t(), tar :: binary(), opts :: keyword()) :: map()
  def repository(keys, name, tar, opts \\ []) do
    version = Keyword.get(opts, :sequence, 4)

    intermediate =
      :hex_registry.build_intermediate_keys(
        %{
          version: version,
          expires_at: keys.expires,
          root_keys: Enum.map(keys.roots, &public/1),
          intermediate_keys: [public(keys.intermediate)]
        },
        keys.roots
      )

    signing =
      :hex_registry.build_signing_keys(
        %{
          version: version,
          expires_at: keys.expires,
          signing_keys: [public(keys.signing)],
          freshness_keys: [public(keys.freshness)]
        },
        [keys.intermediate]
      )

    package = metadata(name, tar, opts)
    signature = if opts[:wrong_signer], do: key(), else: keys.signing
    signed = :hex_registry.build_package(package, :none, [signature])
    hash = :crypto.hash(:sha256, :hex_registry.encode_package(package))

    freshness =
      :hex_registry.build_freshness(hash, opts[:expires] || keys.expires, [keys.freshness])

    routes = %{
      "/keys/intermediate" => {%{}, intermediate},
      "/keys/signing" => {%{}, signing},
      "/packages/#{name}" => {%{"x-hex-freshness" => freshness}, signed},
      "/tarballs/#{name}-1.0.0.tar" => {%{}, opts[:bytes] || tar}
    }

    %{repo_root_keys: Enum.map(keys.roots, &pem/1), http_adapter: {__MODULE__, routes}}
  end

  defp metadata(name, tar, opts) do
    {:ok, unpacked} = :hex_tarball.unpack(tar, :none)

    release = %{
      inner_checksum: unpacked.inner_checksum,
      outer_checksum: :crypto.hash(:sha256, tar),
      version: "1.0.0",
      dependencies: []
    }

    retired = Map.merge(release, %{version: "1.1.0", retired: %{reason: :RETIRED_SECURITY}})

    %{
      name: opts[:name] || name,
      repository: opts[:repository] || "hexpm",
      releases: [release, retired, %{release | version: "2.0.0-rc.1"}]
    }
  end

  @spec request(
          method :: atom(),
          url :: binary(),
          headers :: map(),
          body :: term(),
          routes :: map()
        ) ::
          {:ok, {integer(), map(), binary()}}
  def request(:get, "https://repo.hex.pm" <> path, _headers, _body, routes) do
    {headers, bytes} = Map.fetch!(routes, path)
    {:ok, {200, headers, bytes}}
  end
end
