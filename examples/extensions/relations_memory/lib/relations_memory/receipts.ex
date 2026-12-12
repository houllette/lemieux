defmodule RelationsMemory.Receipts do
  @moduledoc """
  Evidence bytes reside in a separate host-owned store. Keeping them out of
  conversation transcripts also keeps them out of compaction requests and
  requests made after a host unmounts the extension.
  """
  alias Lemieux.{Contract, Entry, Store}

  @doc "Writes a private selection once and returns its address and content digest."
  @spec write(store :: Store.t(), selected :: list(), text :: String.t()) ::
          {:ok, map()} | {:error, term()}
  def write(store, selected, text) do
    evidence = %{"selected" => selected, "context_text" => text}
    entry = Entry.new(:extension_state, evidence)

    with :ok <- Store.append(store, entry.id, [entry]) do
      {:ok, %{"id" => entry.id, "sha256" => Contract.digest(evidence)}}
    end
  end

  @doc "Resolves the private evidence referenced by a prepared receipt."
  @spec read(store :: Store.t(), receipt :: map()) :: {:ok, map()} | {:error, term()}
  def read(store, %{"evidence" => %{"id" => id, "sha256" => digest}}) do
    with {:ok, [%Entry{id: ^id, payload: evidence}]} <- Store.read(store, id),
         true <- Contract.digest(evidence) == digest do
      {:ok, evidence}
    else
      _ -> {:error, :missing_or_changed_evidence}
    end
  end

  def read(_store, %{"evidence" => nil}), do: {:ok, %{"selected" => [], "context_text" => nil}}

  def read(_store, _invalid), do: {:error, :invalid_receipt}

  @doc "Whether this dispatch retained the exact role and payload of the proposed excerpt."
  @spec delivered?(receipt :: map(), snapshot :: map()) :: boolean()
  def delivered?(
        %{"request_id" => request, "context_entry_id" => id, "context_entry_sha256" => digest},
        %{"id" => request} = snapshot
      )
      when is_binary(request) and is_binary(id) and is_binary(digest),
      do: get_in(snapshot, ["audited_entry_sha256", id]) == digest

  def delivered?(_receipt, _snapshot), do: false
end
