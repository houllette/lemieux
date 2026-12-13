defmodule RelationsMemory.Route do
  @moduledoc """
  A host-owned directory of public routing terms for a small, fixed set
  of provisioned graphs. Only an unambiguous match inside the authorized
  project may consume an open slot. A phrase never grants access.
  """
  @type route :: {String.t(), String.t(), [String.t()]}

  @spec open(
          manager :: atom(),
          routes :: [route()],
          grant :: {String.t(), String.t()},
          trigger :: Lemieux.Entry.t() | nil
        ) ::
          {:ok, String.t(), String.t(), pid()} | {:error, term()}
  def open(manager, routes, {project, epoch}, %{type: :user, payload: %{"text" => text}}) do
    words = text |> String.slice(0, 512) |> String.downcase() |> String.split() |> MapSet.new()

    matches =
      for {^project, store, [_ | _] = terms} <- routes,
          Enum.all?(terms, &MapSet.member?(words, &1)),
          do: store

    case Enum.uniq(matches) do
      [store] ->
        with {:ok, graph} <- Relations.Stores.open(manager, store),
             do: {:ok, store, epoch, graph}

      _ ->
        {:error, :no_match}
    end
  end

  def open(_, _, _, _), do: {:error, :no_match}
end
