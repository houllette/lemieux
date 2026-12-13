defmodule RelationsMemory.Vectors do
  @moduledoc false
  alias Lemieux.Embeddings
  alias Relations.Recall

  @read "MATCH (e:LemieuxEncoder {id: 'recall'}) RETURN e.model"
  @bind "MERGE (e:LemieuxEncoder {id: 'recall'}) ON CREATE SET e.model = $model RETURN e.model"
  @any "MATCH (p:RelationsPassage) RETURN p.key LIMIT 1"

  @spec install(Relations.db(), Embeddings.t(), pos_integer()) :: :ok | {:error, term()}
  def install(graph, %Embeddings{id: id}, dimensions) do
    with {:ok, result, _} <-
           Relatex.transaction(graph, fn tx ->
             with :ok <- Recall.install(tx, dimensions: dimensions),
                  :ok <- bind(tx, id) do
               :ok
             else
               {:error, reason} -> Relatex.rollback(tx, reason)
             end
           end),
         do: result
  end

  # Existing passages are immutable and their vector space is unknown.
  # Reproject them into a fresh store rather than relabelling an old index.
  defp bind(tx, id) do
    case Relatex.query(tx, @read) do
      {:ok, %{rows: []}} ->
        with {:ok, %{rows: []}} <- Relatex.query(tx, @any),
             {:ok, %{rows: [[^id]]}} <- Relatex.query(tx, @bind, %{"model" => id}) do
          :ok
        else
          _ -> {:error, :rebuild_required}
        end

      {:ok, %{rows: [[^id]]}} ->
        :ok

      _ ->
        {:error, :model_mismatch}
    end
  end

  @spec check(Relations.db(), Embeddings.t() | nil) :: :ok | {:error, term()}
  def check(graph, nil) do
    case Relatex.query(graph, @read) do
      {:ok, %{rows: []}} -> :ok
      _ -> {:error, :model_mismatch}
    end
  end

  def check(graph, %Embeddings{id: id}) do
    case Relatex.query(graph, @read) do
      {:ok, %{rows: [[^id]]}} -> :ok
      _ -> {:error, :model_mismatch}
    end
  end

  @spec encode(Embeddings.t() | nil, Embeddings.intent(), String.t()) ::
          {:ok, Embeddings.vector() | nil} | {:error, term()}
  def encode(nil, _, _), do: {:ok, nil}

  def encode(encoder, intent, text) do
    with {:ok, [vector]} <- Embeddings.embed(encoder, intent, [text]), do: {:ok, vector}
  end
end
