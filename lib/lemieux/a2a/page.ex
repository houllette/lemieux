defmodule Lemieux.A2A.Page do
  @moduledoc false

  # Carry the ordering key, not an offset or a pointer to the last item.
  # The next page still works if that item changed status or expired. The hash
  # breaks timestamp ties without an unbounded user-supplied id in the token.
  @doc "Returns a page in descending key order and an empty token on the last page."
  @spec fetch(items :: list(), params :: map(), key :: (term() -> {integer(), binary()})) ::
          {:ok, list(), String.t()} | {:error, String.t()}
  def fetch(items, params, key) do
    size = Map.get(params, "pageSize", 50)

    with {:ok, before} <- decode(Map.get(params, "pageToken", "")) do
      {page, rest} =
        items
        |> Enum.map(fn item ->
          {time, id} = key.(item)
          {{time, :crypto.hash(:sha256, id)}, item}
        end)
        |> Enum.filter(fn {k, _} -> is_nil(before) or k < before end)
        |> Enum.sort_by(&elem(&1, 0), :desc)
        |> Enum.split(size)

      token = if rest == [], do: "", else: page |> List.last() |> elem(0) |> encode()
      {:ok, Enum.map(page, &elem(&1, 1)), token}
    end
  end

  defp encode({time, digest}),
    do: Base.url_encode64(<<time::signed-80, digest::binary>>, padding: false)

  defp decode(""), do: {:ok, nil}

  defp decode(value) do
    case Base.url_decode64(value, padding: false) do
      {:ok, <<time::signed-80, digest::binary-size(32)>>} -> {:ok, {time, digest}}
      _ -> {:error, "invalid pageToken"}
    end
  end
end
