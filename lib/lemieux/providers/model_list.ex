defmodule Lemieux.Providers.ModelList do
  @moduledoc false

  alias Lemieux.RepositoryContext.Worker

  @timeout 350

  @doc "Fetches the model list for the given endpoint and credential."
  @spec entries(base_url :: String.t(), key :: String.t() | nil, opts :: keyword()) :: [term()]
  def entries(base_url, key, opts \\ []) do
    # A receive timeout bounds one idle interval. A queued request or a
    # response trickling in chunks could still block session boot. Give the
    # whole optional lookup one deadline and reap it on cancellation.
    case Worker.run(fn -> fetch(base_url, key, opts) end, @timeout) do
      {:ok, entries} when is_list(entries) -> entries
      _unavailable -> []
    end
  end

  defp fetch(base_url, key, opts) do
    get = Keyword.get(opts, :get, &Req.get/2)
    headers = if key, do: [{"authorization", "Bearer " <> key}], else: []

    case get.(String.trim_trailing(base_url, "/") <> "/models",
           headers: headers,
           retry: false,
           redirect: false,
           connect_options: [timeout: @timeout],
           receive_timeout: @timeout
         ) do
      {:ok, %{status: 200, body: %{"data" => entries}}} when is_list(entries) -> entries
      _unavailable -> []
    end
  end

  @doc "Finds the published context window for one model in the response."
  @spec context_window(entries :: [term()], model_id :: String.t()) :: pos_integer() | nil
  def context_window(entries, model_id) do
    Enum.find_value(entries, fn
      %{"id" => ^model_id} = entry -> window(entry)
      _other -> nil
    end)
  end

  # mlx-serve advertises the served limit in these fields. Its
  # meta.model_max_tokens is the model's ceiling before memory limits.
  defp window(entry) do
    meta_window =
      case entry["meta"] do
        %{"context_length" => window} -> window
        _other -> nil
      end

    Enum.find([entry["context_length"], entry["max_model_len"], meta_window], fn value ->
      is_integer(value) and value > 0
    end)
  end
end
