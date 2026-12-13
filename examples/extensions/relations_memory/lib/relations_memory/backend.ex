defmodule RelationsMemory.Backend do
  @moduledoc """
  Keyed memory in a dedicated Relations.Stores manager, one graph per
  authorized scope. Keep mutable excerpts out of immutable passages and
  general search so withdrawal takes effect for every keyed reader.
  """
  @behaviour Lemieux.Memory.Backend

  @read "MATCH (m:LemieuxMemory {scope: $scope}) RETURN m.document"
  @write "MERGE (m:LemieuxMemory {scope: $scope}) SET m.document = $document RETURN m.scope"

  @impl true
  def transact(manager, scope, change) do
    with {:ok, graph} <- Relations.Stores.open(manager, scope),
         {:ok, result, _} <- Relatex.transaction(graph, &apply_change(&1, scope, change)) do
      result
    else
      {:error, :capacity} -> {:error, :busy}
      {:error, _} -> {:error, :unavailable}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp apply_change(tx, scope, change) do
    with {:ok, previous} <- load(tx, scope),
         {:ok, bytes, reply} <- change.(previous),
         :ok <- save(tx, scope, previous, bytes) do
      reply
    end
  end

  defp load(tx, scope) do
    case Relatex.query(tx, @read, %{"scope" => scope}) do
      {:ok, %{rows: []}} -> {:ok, nil}
      {:ok, %{rows: [[bytes]]}} when is_binary(bytes) -> {:ok, bytes}
      _ -> {:error, :invalid_document}
    end
  end

  defp save(_, _, same, same), do: :ok

  defp save(tx, scope, _, bytes) do
    case Relatex.query(tx, @write, %{"scope" => scope, "document" => bytes}) do
      {:ok, %{rows: [[^scope]]}} -> :ok
      _ -> Relatex.rollback(tx, :unavailable)
    end
  end
end
