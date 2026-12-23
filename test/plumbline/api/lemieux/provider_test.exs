defmodule Lemieux.ProviderHostContractTest do
  use ExUnit.Case, async: true

  test "a host only needs the supported required callbacks" do
    module = Lemieux.Provider
    callbacks = module.behaviour_info(:callbacks) -- module.behaviour_info(:optional_callbacks)
    assert Enum.sort(callbacks) == [run: 3]
  end
end

if Version.match?(System.version(), "~> 1.20") do
  defmodule Plumbline.Api.Lemieux.ProviderTest do
    use Plumbline.APICase, async: true

    public_api Lemieux.Provider do
      @type emit() :: (event() -> any())
      @type event() ::
              {:text_delta, String.t()}
              | {:thinking_delta, String.t()}
              | {:tool_call_delta, tool_call_delta()}
              | {:tool_call, tool_call()}
              | {:message, map()}
              | {:usage, map()}
              | {:response_metadata, response_metadata()}
              | {:context_window, pos_integer()}
              | {:done, atom()}
              | {:error, term()}
      @type response_metadata() :: %{
              request_id: String.t() | nil,
              requested_model: String.t(),
              resolved_model: String.t() | nil,
              status: non_neg_integer() | nil,
              headers: %{required(String.t()) => [String.t()]}
            }
      @type t() :: {module(), state :: term()}
      @type tool_call() :: %{
              optional(:argument_error) => term(),
              id: String.t(),
              name: String.t(),
              arguments: map()
            }
      @type tool_call_delta() :: %{
              optional(:index) => non_neg_integer(),
              optional(:name) => String.t(),
              optional(:fragment) => String.t()
            }
      @function available_models: 1
      @spec available_models(provider :: t(), opts :: keyword()) :: [String.t()]
      @spec compaction_price_tiers(provider :: t(), request :: Lemieux.Request.t()) :: [
              Lemieux.Compaction.Price.band()
            ]
      @spec context_window(provider :: t(), model :: String.t()) :: pos_integer() | nil
      @spec estimate_cost(provider :: t(), request :: Lemieux.Request.t()) :: number() | nil
      @spec fallback_context_window() :: pos_integer()
      @spec fast_modes(provider :: t(), model :: String.t()) :: [String.t()]
      @spec input_modalities(provider :: t(), model :: String.t()) :: [atom()] | :unknown
      @spec model_metadata(provider :: t()) :: %{optional(String.t()) => map()}
      @spec planning_window(provider :: t(), model :: String.t()) ::
              {pos_integer(), :provider | :fallback}
      @spec priority_tiers(provider :: t(), model :: String.t()) :: [
              Lemieux.Provider.Priority.choice()
            ]
      @spec reasoning_efforts(provider :: t(), model :: String.t()) :: [String.t()]
      @spec reservation(provider :: t(), request :: Lemieux.Request.t()) :: number() | nil
      @spec run(provider :: t(), request :: Lemieux.Request.t(), emit :: emit()) ::
              :ok | {:error, term()}
      @spec standard_access?(provider :: t(), model :: String.t()) :: boolean()
      @spec validate_model(provider :: t(), model :: String.t(), tools :: [term()]) ::
              :ok | {:error, term()}
      @callback available_models(state :: term(), opts :: keyword()) :: [String.t()]
      @optional_callbacks available_models: 2
      @callback compaction_price_tiers(state :: term(), request :: Lemieux.Request.t()) :: [
                  Lemieux.Compaction.Price.band()
                ]
      @optional_callbacks compaction_price_tiers: 2
      @callback context_window(state :: term(), model :: String.t()) :: pos_integer() | nil
      @optional_callbacks context_window: 2
      @callback estimate_cost(state :: term(), request :: Lemieux.Request.t()) :: number() | nil
      @optional_callbacks estimate_cost: 2
      @callback fast_modes(state :: term(), model :: String.t()) :: [String.t()]
      @optional_callbacks fast_modes: 2
      @callback input_modalities(state :: term(), model :: String.t()) :: [atom()] | :unknown
      @optional_callbacks input_modalities: 2
      @callback model_metadata(state :: term()) :: %{optional(String.t()) => map()}
      @optional_callbacks model_metadata: 1
      @callback priority_tiers(state :: term(), model :: String.t()) :: [
                  Lemieux.Provider.Priority.choice()
                ]
      @optional_callbacks priority_tiers: 2
      @callback reasoning_efforts(state :: term(), model :: String.t()) :: [String.t()]
      @optional_callbacks reasoning_efforts: 2
      @callback run(state :: term(), request :: Lemieux.Request.t(), emit :: emit()) ::
                  :ok | {:error, term()}
      @callback validate_model(state :: term(), model :: String.t(), tools :: [term()]) ::
                  :ok | {:error, term()}
      @optional_callbacks validate_model: 3
    end
  end
end
