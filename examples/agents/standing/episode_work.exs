defmodule Standing.EpisodeWork do
  @moduledoc """
  A single host-authorized encoding or extraction for the offline comparison.
  Keep these handles inside the trusted host. Only pin identities are queued
  for documents. A query must have independent consent before it can enter
  the queue. No derived value can be written back to an episode or decision.
  """
  alias Lemieux.{Contract, Embeddings, Memory}
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.Evidence

  defstruct [:access, :engine, :kind, :target, :binding, :key]
  @type t :: %__MODULE__{}

  @spec new(access :: map(), engine :: tuple(), target :: tuple()) ::
          {:ok, t()} | {:error, :denied}
  def new(access, engine, target) do
    with {:ok, kind, version} <- version(engine),
         {:ok, identity} <- identity(target, kind),
         {:ok, grant} <- reader(access),
         binding = Episodes.binding_digest(grant),
         job = %__MODULE__{
           access: access,
           engine: engine,
           kind: kind,
           target: private_target(target),
           binding: binding,
           key: {binding, kind, version, identity}
         },
         {:ok, _} <- input(job) do
      {:ok, job}
    else
      _ -> {:error, :denied}
    end
  end

  defp version({:ranking, %Embeddings{id: id}}), do: {:ok, :ranking, id}

  defp version({:extraction, id, fun})
       when is_binary(id) and byte_size(id) in 1..192 and
              is_function(fun, 1),
       do: {:ok, :extraction, id}

  defp version(_), do: :error

  defp identity({:document, pin}, _) do
    if Evidence.valid_ref?(pin),
      do: {:ok, {:document, pin["key"], pin["revision"], pin["source_revision"]}}
  end

  defp identity({:query, text}, :ranking) when is_binary(text) and byte_size(text) in 1..1024,
    do: {:ok, {:query, Contract.sha256(text)}}

  defp identity(_, _), do: :error

  defp private_target({:query, text}), do: {:query, fn -> text end}
  defp private_target(target), do: target

  # Reopen the grant even after an epoch change in the same workspace.
  # A host should give these callbacks local, bounded read access only.
  @spec input(job :: t()) :: {:ok, String.t()} | :stale
  def input(job) do
    with {:ok, grant} <- reader(job.access),
         true <- Episodes.binding_digest(grant) == job.binding,
         :allow <- job.access.consent.(job.kind, job.binding, elem(job.key, 3)),
         {:ok, text} <- permitted(grant, job.target) do
      {:ok, text}
    else
      _ -> :stale
    end
  rescue
    _ -> :stale
  catch
    _, _ -> :stale
  end

  defp reader(access) do
    case access.reader.() do
      {:ok, %Episodes{}} = ok -> ok
      _ -> :stale
    end
  rescue
    _ -> :stale
  catch
    _, _ -> :stale
  end

  defp permitted(grant, {:document, pin}) do
    with {:ok, [row]} <- Episodes.fetch(grant, [pin]), do: {:ok, row["excerpt"]}
  end

  defp permitted(grant, {:query, read}) do
    with :allow <- grant.authorize.(:search, nil),
         true <- is_nil(grant.ready) or grant.ready.() == true,
         do: {:ok, read.()}
  end

  @spec perform(engine :: tuple(), intent :: atom(), text :: String.t()) ::
          {:ok, list()} | :malformed | :failed
  def perform({:ranking, encoder}, intent, text) do
    case Embeddings.embed(encoder, intent, [text]) do
      {:ok, [vector]} -> {:ok, vector}
      _ -> :malformed
    end
  rescue
    _ -> :failed
  end

  def perform({:extraction, _, extract}, :document, text) do
    case extract.(text) do
      {:ok, terms} when length(terms) in 1..8 ->
        vocabulary = Memory.search_terms(text)
        if Enum.all?(terms, &(&1 in vocabulary)), do: {:ok, Enum.uniq(terms)}, else: :malformed

      {:error, _} ->
        :failed

      _ ->
        :malformed
    end
  rescue
    _ -> :failed
  end
end
