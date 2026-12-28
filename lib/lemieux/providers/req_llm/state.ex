defmodule Lemieux.Providers.ReqLLM.State do
  @moduledoc false

  alias Lemieux.Provider.Route

  # Leave room for a long file and reasoning. See Lemieux.Providers.ReqLLM for the Ollama policy.
  @doc "Returns the default output limit for a local model with no published limit."
  @spec default_local_max_tokens() :: pos_integer()
  def default_local_max_tokens, do: 16_384

  # Provider options can contain credentials, authenticated gateway URLs and
  # headers. A provider lives inside Session state, which OTP may include in
  # a crash report, so none of it is safe to inspect.
  @derive {Inspect, only: []}
  defstruct options: [],
            prompt_caching: :auto,
            api_keys: nil,
            api_key_defaults: nil,
            api_key_provider: nil,
            base_urls: %{},
            route: nil,
            response_metadata: %{headers: [], model_header: nil},
            local_max_tokens: nil,
            local_idle_timeout: nil,
            ollama_window: true,
            discover_context_window: %{},
            configured_models: []

  @type t :: %__MODULE__{
          route: Route.t() | nil,
          response_metadata: map(),
          options: keyword(),
          prompt_caching: :auto | :provider_default | :off,
          api_keys: %{String.t() => String.t()} | nil,
          api_key_defaults: %{String.t() => String.t()} | nil,
          api_key_provider: String.t() | nil,
          base_urls: %{String.t() => String.t()},
          local_max_tokens: pos_integer() | nil,
          local_idle_timeout: pos_integer() | nil,
          ollama_window: boolean(),
          discover_context_window: %{optional(String.t()) => boolean()},
          configured_models: [String.t()]
        }
end
