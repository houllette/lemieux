defmodule Lemieux.Options do
  @moduledoc false

  @doc "Uses the default only for an absent key. An explicit nil is invalid."
  @spec positive!(opts :: keyword(), key :: atom(), default :: pos_integer()) :: pos_integer()
  def positive!(opts, key, default), do: check_positive!(Keyword.get(opts, key, default), key)

  @doc "Allows nil for an optional limit and checks any supplied number."
  @spec optional_positive!(opts :: keyword(), key :: atom()) :: pos_integer() | nil
  def optional_positive!(opts, key) do
    case Keyword.get(opts, key) do
      nil -> nil
      value -> check_positive!(value, key)
    end
  end

  defp check_positive!(value, _key) when is_integer(value) and value > 0, do: value

  defp check_positive!(value, key),
    do: raise(ArgumentError, ":#{key} must be a positive integer, got: #{inspect(value)}")
end
