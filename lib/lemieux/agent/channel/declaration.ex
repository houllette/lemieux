defmodule Lemieux.Agent.Channel.Declaration do
  @moduledoc false

  @doc "Validates the versioned channel declaration and returns its bindings."
  @spec parse(data :: term()) :: {:ok, map()} | {:error, :invalid_channels}
  def parse(%{"version" => 1, "channels" => channels} = data)
      when map_size(data) == 2 and map_size(channels) in 1..32 do
    if Enum.all?(channels, &valid?/1), do: {:ok, channels}, else: {:error, :invalid_channels}
  end

  def parse(_data), do: {:error, :invalid_channels}

  defp valid?({name, %{"adapter" => adapter, "start_on" => start, "continue_on" => more} = spec}) do
    map_size(spec) == 3 and name?(name) and name?(adapter) and events?(start) and events?(more)
  end

  defp valid?(_other), do: false

  defp name?(name), do: is_binary(name) and Regex.match?(~r/\A[a-z][a-z0-9_-]{0,63}\z/, name)

  defp events?(events) do
    is_list(events) and length(events) in 1..16 and Enum.uniq(events) == events and
      Enum.all?(events, &name?/1)
  end
end
