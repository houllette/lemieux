defmodule LemieuxTest.IxwayFixture do
  @moduledoc false
  alias Lemieux.Ixway

  @spec connection(entry_overrides :: map()) :: Ixway.t()
  def connection(entry_overrides \\ %{}) do
    %{
      Ixway.new(endpoint: "https://gateway.example", api_key: "gateway-key")
      | models: [Map.merge(catalogue_entry(), entry_overrides)],
        client_policy: %{"default_profile" => %{"id" => "team/coding", "status" => "available"}}
    }
  end

  @spec catalogue_entry() :: map()
  def catalogue_entry do
    %{
      "id" => "team/coding",
      "ixway_ingress_dialects" => ["openai_chat"],
      "ixway_default_for" => ["openai_chat"],
      "max_input_tokens" => 32_000
    }
  end
end
