defmodule Lemieux.Memory.Backend do
  @moduledoc """
  Transaction boundary for a host's durable `Lemieux.Memory` store.

  Pass `backend: {module, state}` in place of `:directory`. The host owns
  connection lifetime, access to the physical store, timeouts and retention.
  Each opaque scope has one private bounded document. Serialize operations
  on that scope, including across writers. Call the supplied function with
  the exact stored bytes or nil for a missing document. On success publish
  the returned bytes atomically and return the reply after commit. Equal
  bytes (including nil) require no write. Abort on error or caller loss.
  Return an error on contention or connection loss. Never interpret a failed
  read as an empty document.

  Keeping revision history and the prune cutoff in the same transaction
  prevents a delayed capture from resurrecting withdrawn text. Documents
  contain sensitive excerpts. The checksum detects accidental corruption
  and misplaced scopes. Only trusted hosts may write this store.
  """
  alias Lemieux.Contract

  @type t :: {module(), term()}
  @type change :: (binary() | nil -> {:ok, binary() | nil, term()} | {:error, term()})
  @callback transact(state :: term(), scope :: String.t(), change :: change()) ::
              :ok | {:ok, term()} | {:error, term()}

  @doc false
  @spec run(target :: {:backend, t(), String.t()}, operation :: function()) :: term()
  def run({:backend, {module, state}, scope}, operation) do
    module.transact(state, scope, &change(&1, scope, operation))
  end

  defp change(bytes, scope, operation) do
    with {:ok, doc} <- decode(bytes, scope),
         {:ok, updated, reply} <- operation.(doc) do
      {:ok, if(doc == updated, do: bytes, else: encode(updated)), reply}
    end
  end

  defp encode(doc), do: JSON.encode!(Map.put(doc, "sha256", Contract.digest(doc)))

  defp decode(nil, scope),
    do: {:ok, %{"version" => 1, "scope" => scope, "slots" => %{}, "floor" => 0}}

  defp decode(bytes, scope) when is_binary(bytes) and byte_size(bytes) <= 4_194_304 do
    with {:ok, %{"version" => 1, "scope" => ^scope, "slots" => slots, "floor" => floor} = doc}
         when is_map(slots) and map_size(slots) <= 128 and is_integer(floor) and floor >= 0 <-
           Contract.decode(bytes),
         :ok <- Contract.verify_digest(doc, "sha256") do
      {:ok, Map.delete(doc, "sha256")}
    else
      _ -> {:error, :invalid_document}
    end
  end

  defp decode(_, _), do: {:error, :invalid_document}
end
