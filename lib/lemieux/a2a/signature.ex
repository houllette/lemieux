defmodule Lemieux.A2A.Signature do
  @moduledoc """
  A2A §8.4 Agent Card signatures. Sign and verify the wire map before
  converting it to a Card. Signed payloads omit implicit protobuf defaults,
  retain explicit optional defaults and use RFC 8785 canonical JSON. Use
  strings for integers outside the interoperable IEEE 754 safe range.

  The host owns key custody, trust and algorithm choice. A signer receives
  JWS signing input and returns raw signature bytes. For verification, pass
  a map from trusted key ID to a pinned algorithm and a two-argument check
  of the input and raw signature. The host must supply current trust data.
  Set `:revoked` or UTC DateTimes for validity limits. No peer-provided URL,
  embedded key or unprotected header participates in key selection.

  Pass `sign_card: {protected_header, signer}` to the host adapter for
  discovery and extended cards, and `verify_card: keys` to the client.
  Verification requires at least one trusted signature, allowing rotation.
  """
  alias Lemieux.A2A.{CanonicalJSON, ProtoJSON}

  @type signer :: (binary() -> binary())
  @type key :: %{
          required(:alg) => String.t(),
          required(:verify) => (binary(), binary() -> boolean()),
          optional(:expires_at) => DateTime.t(),
          optional(:not_before) => DateTime.t(),
          optional(:revoked) => boolean()
        }
  @type keys :: %{String.t() => key()}
  @failed {:error, "could not sign agent card"}
  @untrusted {:error, "agent card has no trusted signature"}

  @doc "The canonical JWS payload, excluding all card signatures."
  @spec canonicalize(card :: map()) :: {:ok, binary()} | {:error, String.t()}
  def canonicalize(card) when is_map(card) do
    with {:ok, payload} <- ProtoJSON.card(Map.delete(card, "signatures"), :sign),
         do: CanonicalJSON.encode(payload)
  end

  def canonicalize(_), do: {:error, "invalid agent card"}

  @doc """
  Appends a signature using a host-controlled key. The protected header
  must specify an algorithm and key ID. The unprotected header is optional.
  """
  @spec sign(card :: map(), protected :: map(), signer :: signer(), header :: map()) ::
          {:ok, map()} | {:error, String.t()}
  def sign(card, protected, signer, header \\ %{}) do
    protected = Map.put_new(protected, "typ", "JOSE")

    with true <- valid_headers?(protected, header),
         {:ok, payload} <- canonicalize(card),
         {:ok, json} <- CanonicalJSON.encode(protected),
         {:ok, _} <- CanonicalJSON.encode(header),
         encoded = encode(json),
         bytes when is_binary(bytes) and bytes != "" <- signer.(encoded <> "." <> encode(payload)) do
      entry = %{"protected" => encoded, "signature" => encode(bytes)}
      entry = if map_size(header) == 0, do: entry, else: Map.put(entry, "header", header)
      {:ok, Map.update(card, "signatures", [entry], &(&1 ++ [entry]))}
    else
      _ -> @failed
    end
  catch
    _, _ -> @failed
  end

  @doc "Checks the canonical wire payload against pinned, current, non-revoked keys."
  @spec verify(card :: map(), keys :: keys()) :: :ok | {:error, String.t()}
  def verify(%{"signatures" => [_ | _] = signatures} = card, keys)
      when is_list(signatures) and is_map(keys) do
    with {:ok, payload} <- canonicalize(card),
         encoded = encode(payload),
         true <- Enum.any?(signatures, &valid?(&1, encoded, keys)),
         do: :ok,
         else: (_ -> @untrusted)
  end

  def verify(_, _), do: @untrusted

  # JWS signs the actual protected segment, including its original JSON key
  # order. Only the payload is reconstructed during verification.
  defp valid?(%{"protected" => encoded, "signature" => text} = signature, payload, keys) do
    with {:ok, raw} <- decode(encoded),
         {:ok, protected} <- ProtoJSON.decode(raw),
         true <- valid_headers?(protected, Map.get(signature, "header", %{})),
         %{"kid" => id, "alg" => alg} = protected,
         %{alg: ^alg, verify: check} = key <- keys[id],
         true <- current?(key, DateTime.utc_now()),
         {:ok, bytes} <- decode(text) do
      check.(encoded <> "." <> payload, bytes) == true
    else
      _ -> false
    end
  catch
    _, _ -> false
  end

  defp valid?(_, _, _), do: false

  defp current?(key, now) do
    Map.get(key, :revoked, false) == false and
      (not Map.has_key?(key, :not_before) or DateTime.compare(now, key.not_before) != :lt) and
      (not Map.has_key?(key, :expires_at) or DateTime.compare(now, key.expires_at) == :lt)
  end

  # No critical extensions or unencoded payloads are implemented. JWS
  # requires protected and unprotected parameter names to be disjoint.
  defp valid_headers?(%{"alg" => alg, "kid" => id} = protected, header)
       when is_binary(alg) and alg != "" and is_binary(id) and id != "" and is_map(header) do
    names = Map.keys(protected)

    String.downcase(alg, :ascii) != "none" and
      Map.drop(header, names) == header and
      Enum.all?(["crit", "b64"], &(&1 not in names and not Map.has_key?(header, &1)))
  end

  defp valid_headers?(_, _), do: false

  defp encode(data), do: Base.url_encode64(data, padding: false)

  defp decode(value) when is_binary(value) and value != "" do
    with {:ok, raw} <- Base.url_decode64(value, padding: false),
         ^value <- encode(raw),
         do: {:ok, raw},
         else: (_ -> :error)
  end

  defp decode(_), do: :error

  @doc false
  @spec publish(card :: map(), opts :: keyword()) :: tuple()
  def publish(card, opts) do
    case Keyword.fetch(opts, :sign_card) do
      :error -> {:ok, card}
      {:ok, {protected, signer}} -> sign(card, protected, signer)
      _ -> @failed
    end
  end

  @doc false
  @spec check(card :: map(), opts :: keyword()) :: :ok | {:error, String.t()}
  def check(card, opts) do
    case Keyword.fetch(opts, :verify_card) do
      :error -> :ok
      {:ok, keys} -> verify(card, keys)
    end
  end
end
