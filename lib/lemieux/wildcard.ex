defmodule Lemieux.Wildcard do
  @moduledoc false

  @doc "Matches a whole string, treating only `*` as special. Stars span spaces but not newlines."
  @spec compile(pattern :: String.t()) :: Regex.t()
  def compile(pattern) do
    source = pattern |> String.split("*") |> Enum.map_join(".*", &Regex.escape/1)
    Regex.compile!("\\A" <> source <> "\\z")
  end
end
