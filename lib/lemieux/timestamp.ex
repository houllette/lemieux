defmodule Lemieux.Timestamp do
  @moduledoc false

  @doc "Reads an optional ISO 8601 timestamp with any UTC offset, preserving its precision."
  @spec parse(text :: String.t() | nil) :: DateTime.t() | nil
  def parse(nil), do: nil

  def parse(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, timestamp, _offset} -> timestamp
      {:error, _reason} -> nil
    end
  end
end
