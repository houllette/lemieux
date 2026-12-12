defmodule LemieuxComputerUse.SystemOne do
  @moduledoc """
  System One classifier for the experimental computer-use extension: one
  `POST /v1/systemone` request per browser step, to the provider the host
  chose.

  A System One model answers typed questions about a state with calibrated
  probabilities. Here the state is the current page and the questions are
  the ones `LemieuxComputerUse.Decision` builds: which operation, and which
  offered target for each operation. Any service that speaks the route will
  do — TypeSafe's hosted Jev model, an Ixway gateway, an open model on the
  person's own machine (Ollama serves the route).

  ## Providers

  The classifier is given in one of two forms:

  - `provider:` describes it, in the shape `Lemieux.CLI.SystemOne.provider/3`
    resolves from `"systemone_providers"` in the lmx config file, which is
    how `mix lmx.browser` gets it: `%{name: "local", type: :endpoint,
    base_url: "http://127.0.0.1:11434", api_key: nil, api_key_header: nil,
    headers: %{}, model: "clef-flash"}`. `type: :typesafe` is TypeSafe's
    hosted service, through `ReqLLM.Providers.TypeSafe`, with a key
    required and `jev-1.13.0` as the default model. `type: :endpoint` is any
    other service, through `ReqLLM.Providers.Ollama`, with a model
    required and a key only when one is given. `api_key_header` names the
    header the key travels in when the service takes no bearer token.
  - `client:` is a `%Lemieux.Extensions.SystemOne.Client{}` the host built itself. It wins
    over `provider:` and is never rebuilt.

  `timeout_ms:` bounds the request (default 15 seconds).

  With neither form there is no classifier, and `evaluate/2` says so. This
  module reads no environment variable and never falls back to TypeSafe: a
  person who pointed the browser at a model on their own machine chose
  where page content goes. A host that wants TypeSafe resolves it — the
  automatic choice of `Lemieux.CLI.SystemOne.provider/3` is TypeSafe when
  `JEV_API_KEY` is set. `api_key:` and `model:` are refused rather than
  ignored: they configured the TypeSafe-only client this module used to
  build, and a host still passing them would otherwise run against a
  provider it never chose, or against none, without being told.

  ## The request

  ReqLLM evaluates the named questions once. Each choice has a string
  description and 2 to 26 options so the same questions work across
  providers. Decision.decode/4 checks the original answers against the
  current observation. Neither a redirect nor a transient error may send
  a second request. An answer must name the requested model.

  Errors become fixed strings before entering evidence because request
  errors may contain provider bodies. No string carries a key or a URL.
  """

  alias Lemieux.Extensions.SystemOne.Client

  @default_timeout_ms 15_000
  @options [:provider, :client, :timeout_ms]

  @typedoc """
  A System One provider, as `Lemieux.CLI.SystemOne.provider/3` resolves it.
  `model` may be `nil` only for `type: :typesafe`.
  """
  @type provider :: %{
          required(:name) => String.t(),
          required(:type) => :typesafe | :endpoint,
          required(:base_url) => String.t(),
          optional(:api_key) => String.t() | nil,
          optional(:api_key_header) => String.t() | nil,
          optional(:headers) => %{optional(String.t()) => String.t()},
          optional(:model) => String.t() | nil
        }

  @doc """
  Asks the configured provider `request`'s questions about its state.

  Returns the answers, the model that gave them and its usage, or one of a
  fixed set of sentences. Raises `ArgumentError` for options this module
  does not take; `validate_options/1` reports them without raising.
  """
  @spec evaluate(request :: map(), opts :: keyword()) :: {:ok, map()} | {:error, String.t()}
  def evaluate(request, opts \\ [])

  def evaluate(%{"state" => state, "questions" => questions}, opts)
      when is_map(questions) and is_list(opts) do
    case client(opts) do
      {:ok, client} -> ask(client, state, questions, opts)
      {:error, _sentence} = refused -> refused
    end
  end

  def evaluate(_request, opts) when is_list(opts) do
    validate_options!(opts)
    {:error, "System One request is invalid"}
  end

  # Only this module's own sentences leave it: a provider's error, string or
  # not, may quote its body.
  defp ask(client, state, questions, opts) do
    model = client.default_model

    result =
      Client.evaluate(
        client,
        state,
        questions,
        Keyword.get(opts, :timeout_ms, @default_timeout_ms)
      )

    case result do
      {:ok,
       %ReqLLM.Response{
         model: ^model,
         provider_meta: %{raw_response: %{"answers" => answers} = raw}
       }}
      when map_size(answers) == map_size(questions) ->
        {:ok, Map.take(raw, ~w(answers model usage))}

      {:error, %{status: status}} when status in 300..599 ->
        {:error, "System One returned HTTP #{status}"}

      {:error, %{status: status}} when status in 200..299 ->
        {:error, "System One returned an invalid response"}

      {:error, %ReqLLM.Error.Invalid.Parameter{}} ->
        {:error, "System One request is invalid"}

      {:error, _} ->
        {:error, "System One transport failed"}

      _ ->
        {:error, "System One returned an invalid response"}
    end
  end

  @doc """
  Builds the ReqLLM client for the selected provider without contacting it.

  A provider is usable when a request to it could be built: an http(s) root
  without credentials, query or fragment, a model to name, and a key for
  TypeSafe and for an Ixway gateway (a gateway authenticates its callers,
  so Ixway without its key is not a keyless endpoint). Raises
  `ArgumentError` for options this module does not take, as `evaluate/2`
  does.
  """
  @spec client(opts :: keyword()) :: {:ok, Client.t()} | {:error, String.t()}
  def client(opts) when is_list(opts) do
    validate_options!(opts)

    case {Keyword.fetch(opts, :client), Keyword.get(opts, :provider)} do
      {{:ok, %Client{} = client}, _provider} ->
        {:ok, client}

      {{:ok, _invalid}, _provider} ->
        {:error, "System One client is invalid"}

      {:error, nil} ->
        {:error, "no System One provider is configured"}

      {:error, provider} ->
        case Client.new(provider) do
          nil -> {:error, "System One provider is unusable"}
          client -> {:ok, client}
        end
    end
  end

  @doc """
  The name of the configured provider for reports: the provider's own name,
  `"custom"` for a host's client, `nil` for none. Never a key or a URL.
  """
  @spec provider_name(opts :: keyword()) :: String.t() | nil
  def provider_name(opts) when is_list(opts) do
    case {Keyword.get(opts, :client), Keyword.get(opts, :provider)} do
      {%Client{}, _provider} -> "custom"
      {nil, %{name: name}} when is_binary(name) -> name
      _none -> nil
    end
  end

  @doc """
  Checks `opts` without building anything: `:ok`, or a sentence naming the
  option that is wrong and where its value now goes.
  """
  @spec validate_options(opts :: term()) :: :ok | {:error, String.t()}
  def validate_options(opts) do
    validate_options!(opts)
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  # The options from before `provider:` existed, each named with where its
  # value now goes.
  @removed_options [
    api_key: "the key is provider:'s api_key",
    model: "the model is provider:'s model, or the client's default"
  ]

  defp validate_options!(opts) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "System One options must be a keyword list")

    case Enum.find(@removed_options, fn {key, _where} -> Keyword.has_key?(opts, key) end) do
      nil ->
        :ok

      {key, where} ->
        raise ArgumentError,
              "System One option #{inspect(key)} was removed when the classifier began taking " <>
                "provider: (a System One provider map) or client:; #{where}"
    end

    unless Keyword.keys(opts) -- @options == [],
      do:
        raise(
          ArgumentError,
          "System One options are provider:, client: and timeout_ms:; " <>
            "#{inspect(Keyword.keys(opts) -- @options)} is not one of them"
        )

    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    unless is_integer(timeout) and timeout > 0,
      do: raise(ArgumentError, "System One option :timeout_ms must be a positive integer")

    Client.validate_provider!(Keyword.get(opts, :provider))
  end
end
