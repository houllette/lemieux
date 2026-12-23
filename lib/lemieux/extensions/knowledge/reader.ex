defmodule Lemieux.Extensions.Knowledge.Reader do
  @moduledoc false
  alias Lemieux.Contract

  @doc "Checks whether the caller may use the configured knowledge source."
  @spec authorized?(map(), map()) :: boolean()
  def authorized?(config, ctx), do: config.authorize.(ctx) == :allow

  @doc "Finds matching knowledge records in the caller's authorized scope."
  @spec search(map(), term(), map()) :: {:ok, [map()]} | {:error, atom()}
  def search(config, query, ctx) do
    {module, state} = config.source

    with true <- text?(query, 1024),
         :ok <- check(config, ctx),
         {:ok, rows} <- validate(module.search(state, query, config.max_results), config),
         :ok <- check(config, ctx) do
      {:ok, rows}
    else
      false -> {:error, :invalid_query}
      error -> error
    end
  end

  @doc "Fetches the named records after checking access."
  @spec fetch(map(), [String.t()], map()) :: {:ok, [map()]} | {:error, atom()}
  def fetch(config, keys, ctx) do
    {module, state} = config.source

    with :ok <- check(config, ctx),
         {:ok, rows} <- validate(module.fetch(state, keys), config),
         :ok <- check(config, ctx),
         true <- Enum.map(rows, & &1["key"]) == keys do
      {:ok, rows}
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  defp check(config, ctx),
    do: if(authorized?(config, ctx), do: :ok, else: {:error, :unauthorized})

  defp validate({:ok, rows}, config) when length(rows) <= config.max_results do
    if Enum.all?(rows, &valid?/1) and Enum.uniq_by(rows, & &1.key) == rows do
      {:ok, Enum.map(rows, &passage(&1, config.scope))}
    else
      {:error, :unavailable}
    end
  end

  defp validate(_, _), do: {:error, :unavailable}

  defp valid?(%{key: key, document_id: id, locator: locator, excerpt: text}) do
    text?(key, 256) and text?(id, 256) and text?(locator, 256) and text?(text, 4096)
  end

  defp valid?(_), do: false

  @doc "Checks that text meets the specified length bound."
  @spec text?(term(), pos_integer()) :: boolean()
  def text?(s, limit),
    do: is_binary(s) and byte_size(s) in 1..limit and String.valid?(s) and String.trim(s) != ""

  defp passage(row, scope) do
    record = %{
      "key" => row.key,
      "kind" => "passage",
      "document_id" => row.document_id,
      "locator" => row.locator,
      "excerpt" => row.excerpt,
      "scope" => scope
    }

    Map.put(record, "revision", Contract.digest(record))
  end

  @doc "Executes the selected knowledge tool within the supplied context."
  @spec perform(struct(), map(), map()) :: {:ok, map()} | {:error, atom()}
  def perform(%{operation: :search, config: config}, %{"query" => q} = args, ctx)
      when map_size(args) == 1 do
    with {:ok, rows} <- search(config, q, ctx) do
      fit(%{"matches" => Enum.map(rows, &preview/1)}, config.max_bytes)
    end
  end

  def perform(
        %{operation: :fetch, config: config},
        %{"key" => key, "revision" => hash} = args,
        ctx
      )
      when map_size(args) == 2 and is_binary(hash) and byte_size(hash) == 64 do
    with true <- text?(key, 256) and Regex.match?(~r/\A[a-f0-9]{64}\z/, hash),
         {:ok, [row]} <- fetch(config, [key], ctx) do
      if row["revision"] == hash,
        do: fit(%{"passage" => public(row)}, config.max_bytes),
        else: {:error, :stale}
    else
      false -> {:error, :invalid_query}
      error -> error
    end
  end

  def perform(_, _, _), do: {:error, :invalid_query}

  defp preview(row) do
    text = String.slice(row["excerpt"], 0, 320)
    Map.merge(public(row), %{"excerpt" => text, "truncated" => text != row["excerpt"]})
  end

  defp public(row), do: Map.take(row, ~w(key document_id locator revision excerpt))

  defp fit(payload, limit) do
    if byte_size(JSON.encode!(payload)) <= limit, do: {:ok, payload}, else: reduce(payload, limit)
  end

  defp reduce(%{"matches" => [_, _ | _] = rows}, limit),
    do: fit(%{"matches" => Enum.drop(rows, -1), "partial" => true}, limit)

  defp reduce(_, _), do: {:error, :over_budget}
end
