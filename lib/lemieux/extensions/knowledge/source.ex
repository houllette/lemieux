defmodule Lemieux.Extensions.Knowledge.Source do
  @moduledoc """
  Read-only, scoped retrieval. The state binds one authorized corpus.
  Enforce the scope in both queries, before ranking, embedding or returning
  a passage. No callback receives a model-selected tenant or collection.
  Return at most the requested number of unique matches, in relevance order.
  Abstain with {:ok, []} when no evidence qualifies. Fetch must re-read
  current, published passages by key in request order. Withhold missing,
  replaced, expired and withdrawn content.

  A key locates a passage within the corpus. Use a stable document ID and
  a human-readable locator such as a section name or line range. These three
  fields must each fit in 256 UTF-8 bytes and may be recorded in receipts.
  An excerpt must fit in 4,096 bytes. Split longer passages during ingestion.
  """

  @type passage :: %{
          key: String.t(),
          document_id: String.t(),
          locator: String.t(),
          excerpt: String.t()
        }
  @callback search(state :: term(), query :: String.t(), limit :: pos_integer()) ::
              {:ok, [passage()]} | {:error, term()}
  @callback fetch(state :: term(), keys :: [String.t()]) :: {:ok, [passage()]} | {:error, term()}
end
