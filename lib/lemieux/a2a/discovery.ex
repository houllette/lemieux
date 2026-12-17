defmodule Lemieux.A2A.Discovery do
  @moduledoc """
  Conditional discovery for a public Agent Card. Retain the returned entry
  locally in the calling VM and pass it as `previous:` on the next fetch.
  Discard it on an error or a change of trust policy. Each reuse, including
  a 304, checks the original signed map against the current trust keys.

  Only simple public requests are eligible. Authenticated calls, custom
  headers or connection settings, and private or varying responses bypass
  storage. A stale entry must be validated before use. The caller controls
  eviction and must never accept a cache entry from a peer.
  """
  alias Lemieux.A2A.{Card, Error, Signature}
  alias Lemieux.A2A.Transport.{Exchange, HTTP}

  @derive {Inspect, only: [:expires]}
  defstruct [:key, :json, :expires, :headers]
  @opaque t :: %__MODULE__{}
  @simple [:timeout, :verify_card, :error_format, :max_response_bytes]
  @fields ~w(cache-control etag last-modified)

  @doc "Fetches or revalidates a public card. The third element is nil for uncached replies."
  @spec fetch(url :: String.t(), opts :: keyword()) ::
          {:ok, Card.t(), t() | nil} | {:error, String.t() | Error.t()}
  def fetch(url, opts \\ []) do
    {previous, opts} = Keyword.pop(opts, :previous)
    key = {url, opts[:max_response_bytes]}

    if Keyword.drop(opts, @simple) == [] do
      entry = if match?(%__MODULE__{key: ^key}, previous), do: previous
      fetch_public(key, entry, opts, System.monotonic_time(:millisecond))
    else
      with {:ok, card} <- HTTP.card(url, opts), do: {:ok, card, nil}
    end
  end

  defp fetch_public(_, %{expires: expires} = entry, opts, now) when expires > now,
    do: checked(entry.json, entry, opts)

  defp fetch_public({url, _} = key, entry, opts, now) do
    headers = validators(entry)

    case Exchange.discovery(url, Keyword.put(opts, :headers, headers)) do
      {:ok, :unchanged, fields} ->
        revalidate(entry, headers, fields, opts, now)

      {:ok, json, fields} ->
        checked(json, store(key, json, fields, now), opts)

      error ->
        error
    end
  end

  defp checked(json, entry, opts) do
    with :ok <- Error.check(Signature.check(json, opts), opts),
         {:ok, card} <- Error.check(Card.from_json(json), opts),
         do: {:ok, card, entry}
  end

  defp validators(%{headers: %{"etag" => [tag]}}), do: [{"if-none-match", tag}]

  defp validators(%{headers: %{"last-modified" => [date]}}),
    do: [{"if-modified-since", date}]

  defp validators(_), do: []

  defp revalidate(entry, headers, fields, opts, now) do
    if headers != [] and Map.get(fields, "etag", entry.headers["etag"]) == entry.headers["etag"] do
      updated = store(entry.key, entry.json, Map.merge(entry.headers, fields), now)
      checked(entry.json, updated, opts)
    else
      Error.fail(opts, :invalid_response, "unexpected discovery validation response")
    end
  end

  defp store(key, json, fields, now) do
    controls = Map.get(fields, "cache-control", [])

    directives =
      controls
      |> Enum.flat_map(&String.split(&1, ","))
      |> Enum.map(&directive/1)

    # A quoted field list or extension may contain commas. Decline to
    # store it rather than treating a quoted substring as a directive.
    unless Map.has_key?(fields, "vary") or Map.has_key?(fields, "set-cookie") or
             Enum.any?(controls, &String.contains?(&1, "\"")) or
             Enum.any?(directives, &(hd(&1) in ["no-store", "private"])) do
      ttl = lifetime(directives) - age(fields)

      entry = %__MODULE__{
        key: key,
        json: json,
        headers: Map.take(fields, @fields),
        expires: now + ttl * 1000
      }

      if ttl > 0 or validators(entry) != [], do: entry
    end
  end

  defp directive(text) do
    text
    |> String.downcase(:ascii)
    |> String.split("=", parts: 2)
    |> Enum.map(&String.trim/1)
  end

  defp lifetime(directives) do
    with false <- Enum.any?(directives, &(hd(&1) == "no-cache")),
         [value] <- for(["max-age", value] <- directives, do: value),
         do: seconds(value, 0),
         else: (_ -> 0)
  end

  # Charge network delay by counting the lifetime from request start.
  defp age(fields) do
    apparent =
      with [date] <- fields["date"],
           {:ok, at} <- Req.Utils.parse_http_date(date),
           do: DateTime.diff(DateTime.utc_now(), at),
           else: (_ -> 0)

    case fields["age"] do
      nil -> max(apparent, 0)
      [value] -> max(apparent, seconds(value, 2_147_483_648))
      _ -> 2_147_483_648
    end
  end

  defp seconds(text, default) do
    if text =~ ~r/^[0-9]{1,10}$/, do: min(String.to_integer(text), 2_147_483_648), else: default
  end
end
