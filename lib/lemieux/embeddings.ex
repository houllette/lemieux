defmodule Lemieux.Embeddings do
  @moduledoc """
  A host-approved batch encoder. Nothing runs during configuration.

  The callback receives either :query or :document and a list of texts.
  Return one nonzero vector per text, in order, in the same embedding space
  for both intents. The public identifier must change with the model,
  preprocessing or revision. Never include credentials. Bind cached vectors
  to this identifier, the authorized scope and the source revision.

  Hosts own disclosure, cost and provider deadlines. For local inference,
  local/2 uses ReqLLM's OpenAI-compatible embeddings path on IPv4 loopback.
  Install a local embedding model in the trusted server separately.
  """
  @enforce_keys [:id, :encode]
  @derive {Inspect, only: [:id]}
  defstruct [:id, :encode]

  @type vector :: [number()]
  @type intent :: :query | :document
  @type encoder :: (intent(), [String.t()] -> {:ok, [vector()]} | {:error, term()})
  @type t :: %__MODULE__{id: String.t(), encode: encoder()}

  @doc "Builds a named encoder around an explicit host callback."
  @spec new(id :: String.t(), encode :: encoder()) :: t()
  def new(id, encode) when is_binary(id) and byte_size(id) in 1..192 and is_function(encode, 2) do
    if not String.valid?(id) or String.trim(id) == "",
      do: raise(ArgumentError, "invalid encoder id")

    %__MODULE__{id: id, encode: encode}
  end

  @doc "Uses a trusted local server on the given port. No model download or discovery."
  @spec local(model :: String.t(), port :: pos_integer()) :: t()
  def local(model, port \\ 11_434) when port in 1..65_535 do
    unless valid_local_model?(model), do: raise(ArgumentError, "invalid local embedding model")
    url = "http://127.0.0.1:#{port}/v1"

    spec = %LLMDB.Model{
      id: model,
      provider: :openai,
      capabilities: %{embeddings: true},
      base_url: url
    }

    options = [
      base_url: url,
      api_key: "local",
      total_timeout: 10_000,
      req_http_options: [redirect: false, retry: false]
    ]

    new("local:#{port}:#{model}", fn intent, texts ->
      local_batch(spec, inputs(model, intent, texts), options)
    end)
  end

  # The high-level embedding helper enumerates every provider's models on
  # each call, even for an inline model with explicit capabilities. Use
  # ReqLLM's provider preparation and deadline directly for this fixed
  # loopback model. The provider still owns encoding, HTTP and decoding.
  defp local_batch(spec, texts, options) do
    deadline = ReqLLM.TimeoutBudget.deadline(options)

    with {:ok, provider} <- ReqLLM.provider(spec.provider),
         {:ok, request} <- provider.prepare_request(:embedding, spec, texts, options),
         {:ok, %{status: code, body: %{"data" => rows}}}
         when code in 200..299 and is_list(rows) and length(rows) == length(texts) <-
           ReqLLM.TimeoutBudget.request(request, deadline) do
      ordered(rows)
    else
      _ -> {:error, :unavailable}
    end
  end

  # Sorting alone lets a duplicate or missing index bind an unrelated
  # vector to a real source revision.
  defp ordered(rows) do
    pairs = for %{"index" => i, "embedding" => vector} when is_integer(i) <- rows, do: {i, vector}
    {indices, vectors} = pairs |> Enum.sort() |> Enum.unzip()

    if indices == Enum.to_list(0..(length(rows) - 1)),
      do: {:ok, vectors},
      else: {:error, :unavailable}
  end

  # Nomic was trained with different retrieval prefixes for each intent.
  defp inputs(model, intent, texts)
       when model in ["nomic-embed-text", "nomic-embed-text:v1.5", "nomic-embed-text:latest"],
       do: Enum.map(texts, &("search_#{intent}: " <> &1))

  defp inputs(_, _, texts), do: texts

  @doc "Checks a local model name, excluding URLs and Ollama cloud tags."
  @spec valid_local_model?(model :: term()) :: boolean()
  def valid_local_model?(model) do
    is_binary(model) and byte_size(model) in 1..128 and
      Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_.-]*(?::[a-zA-Z0-9_.-]+)?\z/, model) and
      not String.contains?(String.downcase(model), "cloud")
  end

  @doc "Encodes a batch, rejecting incomplete, zero, oversized and inconsistent vectors."
  @spec embed(encoder :: t(), intent :: intent(), texts :: [String.t()]) ::
          {:ok, [vector()]} | {:error, :unavailable}
  def embed(%__MODULE__{encode: encode}, intent, texts)
      when intent in [:query, :document] and length(texts) in 1..128 do
    with {:ok, [first | _] = vectors}
         when length(vectors) == length(texts) and length(first) in 1..4096 <-
           encode.(intent, texts),
         true <- Enum.all?(vectors, &valid?(&1, length(first))) do
      {:ok, vectors}
    else
      _ -> {:error, :unavailable}
    end
  end

  @doc false
  @spec cosine(left :: vector(), right :: vector()) :: float()
  def cosine(left, right), do: dot(left, right) / :math.sqrt(dot(left, left) * dot(right, right))

  defp dot(a, b), do: Enum.zip_reduce(a, b, 0.0, &(&1 * &2 + &3))

  defp valid?(vector, n) when length(vector) == n do
    Enum.all?(vector, &(is_number(&1) and abs(&1) < 1.0e30)) and
      Enum.any?(vector, &(abs(&1) >= 1.0e-30))
  end

  defp valid?(_, _), do: false
end
