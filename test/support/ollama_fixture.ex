defmodule LemieuxTest.OllamaFixture do
  @moduledoc false

  # Discovery rescues callback exceptions, including failed assertions.
  # Record the attempt so the caller can refute it after discovery returns.
  @spec unexpected_request() :: function()
  def unexpected_request do
    owner = self()

    fn url, _opts ->
      send(owner, {:unexpected_ollama_request, url})
      {:error, %Req.TransportError{reason: :econnrefused}}
    end
  end

  # `/api/show` describes each tag as `shown` says, by default as `/api/tags`
  # listed it.
  @spec daemon(tags :: [map()], opts :: keyword()) :: keyword()
  def daemon(tags, opts \\ []) do
    test = self()
    shown = Keyword.get(opts, :shown, Map.new(tags, &{&1["name"], &1["capabilities"]}))

    [
      get: fn url, _request ->
        send(test, {:get, url})
        {:ok, %Req.Response{status: 200, body: %{"models" => tags}}}
      end,
      post: fn _url, request ->
        name = request[:json]["model"]
        send(test, {:show, name})
        {:ok, %Req.Response{status: 200, body: %{"capabilities" => Map.get(shown, name)}}}
      end,
      recent: Keyword.get(opts, :recent, []),
      api_key: nil
    ]
  end
end
