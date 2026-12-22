defmodule Lemieux.A2A.CanonicalJSON do
  @moduledoc false

  # RFC 8785. Keep the input in the interoperable JSON subset. Rejecting
  # oversized integers avoids signing a rounded value different from the one
  # an application sees after parsing the card with Elixir's JSON decoder.
  @doc "Encodes a value as canonical JSON, rejecting values outside the interoperable domain."
  @spec encode(value :: term()) :: {:ok, binary()} | {:error, String.t()}
  def encode(value) do
    {:ok, value |> serialize() |> IO.iodata_to_binary()}
  catch
    :invalid -> {:error, "value outside the canonical JSON domain"}
  end

  defp serialize(nil), do: "null"
  defp serialize(true), do: "true"
  defp serialize(false), do: "false"

  defp serialize(value) when value in -9_007_199_254_740_991..9_007_199_254_740_991,
    do: Integer.to_string(value)

  defp serialize(value) when is_float(value), do: number(value)
  defp serialize(value) when is_binary(value), do: string(value)

  defp serialize(list) when is_list(list),
    do: ["[", Enum.map_intersperse(list, ",", &serialize/1), "]"]

  defp serialize(map) when is_map(map) and not is_struct(map) do
    pairs =
      map
      |> Enum.sort_by(fn {key, _} -> order(key) end)
      |> Enum.map_intersperse(",", fn {key, value} -> [string(key), ":", serialize(value)] end)

    ["{", pairs, "}"]
  end

  defp serialize(_), do: throw(:invalid)

  # Code point order differs from UTF-16 order above the BMP.
  defp order(key) when is_binary(key),
    do: :unicode.characters_to_binary(key, :utf8, {:utf16, :big})

  defp order(_), do: throw(:invalid)

  defp string(value) do
    unless String.valid?(value), do: throw(:invalid)
    [?", for(<<byte <- value>>, into: "", do: escape(byte)), ?"]
  end

  defp escape(?"), do: "\\\""
  defp escape(?\\), do: "\\\\"
  defp escape(?\b), do: "\\b"
  defp escape(?\t), do: "\\t"
  defp escape(?\n), do: "\\n"
  defp escape(?\f), do: "\\f"
  defp escape(?\r), do: "\\r"
  defp escape(n) when n < 32, do: "\\u00" <> Base.encode16(<<n>>, case: :lower)
  defp escape(n), do: <<n>>

  # OTP supplies the shortest round-tripping decimal digits. ECMAScript
  # chooses fixed vs exponential notation at different thresholds from OTP.
  defp number(value) when value == 0.0, do: "0"
  defp number(value) when value < 0.0, do: ["-", number(-value)]

  defp number(value) do
    [coefficient | exponent] = :erlang.float_to_binary(value, [:short]) |> String.split("e")
    [whole, fraction] = String.split(coefficient, ".")
    raw = whole <> fraction
    digits = String.trim_leading(raw, "0")
    power = exponent |> List.first("0") |> String.to_integer()
    point = byte_size(whole) + power - (byte_size(raw) - byte_size(digits))
    decimal(String.trim_trailing(digits, "0"), point)
  end

  defp decimal(<<first, tail::binary>>, point) when point > 21 or point <= -6 do
    [
      first,
      if(tail == "", do: "", else: [".", tail]),
      "e",
      if(point > 0, do: "+", else: ""),
      Integer.to_string(point - 1)
    ]
  end

  defp decimal(digits, point) when point <= 0, do: ["0.", String.duplicate("0", -point), digits]

  defp decimal(digits, point) when point >= byte_size(digits),
    do: [digits, String.duplicate("0", point - byte_size(digits))]

  defp decimal(digits, point) do
    <<whole::binary-size(^point), fraction::binary>> = digits
    [whole, ".", fraction]
  end
end
