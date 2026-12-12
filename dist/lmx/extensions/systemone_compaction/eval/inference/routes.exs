defmodule InferenceTrial.Routes do
  @moduledoc "Opt-in generation and decision providers for the fixture campaigns."
  alias Lemieux.CLI.{CodexModels, CodexProvider, Config, SystemOne}
  alias Lemieux.Providers.ReqLLM

  @spec provider(opts :: keyword()) :: {term(), keyword()}
  def provider([_ | _] = opts) do
    case opts[:model] do
      model when model in ~w(ollama:gemma4:12b ollama:qwen3.8:27b-nvfp4) ->
        Application.put_env(:req_llm, :warn_unverified_models, false)

        {ReqLLM.new(),
         [
           base_url: "http://127.0.0.1:11434/v1",
           reasoning_effort: "none",
           temperature: 0.0,
           max_tokens: 384
         ]}

      "openai_codex:" <> _ = model ->
        unless opts[:codex_requests] in 5..250 and CodexProvider.local_auth?([]),
          do: raise("Codex needs explicit --codex-requests 5..250 and a native sign-in")

        config = %{config: %Config{personal: true}, model: model, base_url: nil}

        with {:ok, connection} <- CodexModels.connection(config),
             {:ok, catalog} <- CodexModels.fetch(connection),
             true <- Enum.all?([model | Keyword.get(opts, :tier_models, [])], &(&1 in catalog)) do
          {CodexProvider.wrap(ReqLLM.new()), []}
        else
          _ -> raise "Codex subscription model unavailable"
        end

      _ ->
        raise "Choose an allowed local model or Codex subscription model"
    end
  end

  @spec scorer(opts :: keyword()) :: keyword()
  def scorer(opts) do
    common = [timeout_ms: 20_000, max_evaluations: 14]

    case opts[:scorer] do
      model when model in ~w(clef-flash nimble) ->
        port = Keyword.get(opts, :port, 11434)
        true = port in 1..65535
        timeout = Keyword.get(opts, :local_timeout_ms, 20_000)
        true = timeout in 1..60_000

        [
          provider: %{
            type: :endpoint,
            name: "local",
            model: model,
            base_url: "http://127.0.0.1:#{port}"
          },
          input_per_million: 0.0,
          output_per_million: 0.0
        ] ++ Keyword.put(common, :timeout_ms, timeout)

      "jev" ->
        false = Keyword.has_key?(opts, :local_timeout_ms)

        unless opts[:jev_requests] in 14..2000,
          do: raise("Jev needs explicit --jev-requests 14..2000")

        entry =
          File.read!(Config.default_path())
          |> JSON.decode!()
          |> get_in(["systemone_providers", "typesafe"])

        config = %Config{
          settings: %{
            "systemone_providers" => %{"typesafe" => Map.take(entry || %{}, ["api_key"])}
          }
        }

        {:ok, provider} = SystemOne.provider(config, "typesafe")
        [provider: provider, max_cost_usd: 0.01, reservation_per_call_usd: 0.001] ++ common

      _ ->
        raise "Choose clef-flash, nimble or jev"
    end
  end
end
