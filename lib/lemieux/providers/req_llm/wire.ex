defmodule Lemieux.Providers.ReqLLM.Wire do
  @moduledoc false

  alias Lemieux.ModelSpec
  alias ReqLLM.Provider.Options, as: ProviderOptions
  alias ReqLLM.Providers.Ollama, as: OllamaProvider

  # A host may route the `ollama` provider through another wire, in which
  # case what answers is not the daemon this module knows how to ask.
  @doc "Checks whether Ollama requests go directly to the daemon."
  @spec local_daemon?(options :: keyword()) :: boolean()
  def local_daemon?(options) do
    case Keyword.get(options, :transport_routes) do
      routes when is_map(routes) -> not Map.has_key?(routes, "ollama")
      _none -> true
    end
  end

  @doc "Resolves the effective URL for the Ollama daemon."
  @spec daemon_url(model :: LLMDB.Model.t(), options :: keyword()) :: String.t()
  def daemon_url(model, options),
    do: ProviderOptions.effective_base_url(OllamaProvider, model, options)

  @doc "Uses the provider model identifier when it differs from the catalog identifier."
  @spec wire_id(model :: LLMDB.Model.t()) :: String.t()
  def wire_id(model), do: model.provider_model_id || model.id

  @doc "Recognizes persistent reasoning in either the shared or provider-specific options."
  @spec persistent?(params :: keyword()) :: boolean()
  def persistent?(params) do
    params[:reasoning_effort] in ["persistent", :persistent] or
      params[:persistent_reasoning] == true or
      get_in(params, [:provider_options, :persistent_reasoning]) == true
  end

  # Claude, spoken in Anthropic's own wire format: directly, or through a cloud
  # that hosts it. ReqLLM accepts the caching options for exactly these; any
  # other provider would reject them as unknown options.
  @doc "Recognizes native and cloud-hosted Claude message formats."
  @spec claude_wire?(target :: ReqLLM.model_input()) :: boolean()
  def claude_wire?(target) do
    case {wire_provider(target), wire_model_id(target)} do
      {"anthropic", _model_id} ->
        true

      {provider, model_id}
      when provider in ~w(amazon_bedrock google_vertex azure) and is_binary(model_id) ->
        model_id |> String.downcase() |> String.contains?("claude")

      _other ->
        false
    end
  end

  @doc "Extracts the provider name from a target string or resolved model."
  @spec wire_provider(target :: ReqLLM.model_input()) :: String.t() | nil
  def wire_provider(target) when is_binary(target), do: ModelSpec.provider(target)

  def wire_provider(%{provider: provider}) when is_atom(provider) and not is_nil(provider),
    do: Atom.to_string(provider)

  def wire_provider(_target), do: nil

  defp wire_model_id(target) when is_binary(target), do: ModelSpec.model_id(target)
  defp wire_model_id(%{id: id}) when is_binary(id), do: id
  defp wire_model_id(_target), do: nil
end
