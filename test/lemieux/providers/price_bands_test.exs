defmodule Lemieux.Providers.PriceBandsTest do
  use ExUnit.Case, async: true

  alias Lemieux.Compaction.Price
  alias Lemieux.Provider
  alias Lemieux.Providers.ReqLLM, as: Direct
  alias Lemieux.Providers.ReqLLM.PriceBands
  alias Lemieux.Request

  @luna "openai:gpt-5.6-luna"

  test "direct routes expose the catalog's full-request thresholds including cache rates" do
    for {model, limit} <- [
          {@luna, 272_000},
          {"openai:gpt-6.1-sol", 272_000},
          {"google:gemini-2.5-pro", 200_000},
          {"google:gemini-3.1-pro-preview", 200_000}
        ] do
      bands = Provider.compaction_price_tiers(Direct.new(), %Request{model: model})
      assert [%{up_to: ^limit} = low, %{up_to: nil} = high] = bands
      assert low.input_per_million < high.input_per_million
      assert low.cached_input_per_million < high.cached_input_per_million
      assert low.output_per_million < high.output_per_million
      refute Price.above_first_band?(%{model => bands}, model, limit)
      assert Price.above_first_band?(%{model => bands}, model, limit + 1)
    end
  end

  test "a scoped endpoint override only disables pricing for that provider" do
    provider = Direct.new(base_urls: %{"google" => "https://example.invalid"})

    assert Provider.compaction_price_tiers(provider, %Request{model: "google:gemini-2.5-pro"}) ==
             []

    assert [%{cache_write_per_million: 0.25}, %{cache_write_per_million: 0.5}] =
             Provider.compaction_price_tiers(provider, %Request{model: @luna})
  end

  test "unknown, flat, routed and nonstandard prices never enable automatic cuts" do
    for model <- [
          "openai:unknown",
          "openai:gpt-5.4",
          "ixway:gpt-6.1-sol",
          "anthropic:claude-haiku-4-5"
        ] do
      assert Provider.compaction_price_tiers(Direct.new(), %Request{model: model}) == []
    end

    for opts <- [
          [base_url: "https://example.invalid"],
          [route: {__MODULE__, nil}],
          [transport_routes: %{"openai" => []}],
          [pricing_context: %{api: "batch"}]
        ] do
      assert Provider.compaction_price_tiers(Direct.new(opts), %Request{model: @luna}) == []
    end

    for params <- [
          [priority: "priority"],
          [fast_mode: "fast"],
          [service_tier: "flex"],
          [base_url: "https://example.invalid"],
          [regional_processing: true],
          [provider_options: [service_tier: "priority"]]
        ] do
      assert Provider.compaction_price_tiers(Direct.new(), %Request{model: @luna, params: params}) ==
               []
    end
  end

  test "rejects partial, duplicated, incompatible and ambiguous components" do
    {:ok, model} = ReqLLM.model(@luna)
    [first | rest] = Enum.filter(model.pricing.components, &(&1.kind == "token"))
    assert PriceBands.from_model(put_in(model.pricing.currency, "EUR")) == []

    for rows <- [
          rest,
          Enum.reject([first | rest], &(&1.meter == "cache_write_tokens")),
          [first, first | rest],
          [%{first | charge_scope: "incremental"} | rest],
          [%{first | rate: -1} | rest],
          [%{first | applies_when: %{input_tokens: %{lte: 12}}} | rest],
          [%{first | applies_when: %{input_tokens: %{lte: 272_000}, api: "batch"}} | rest]
        ] do
      assert PriceBands.from_model(put_in(model.pricing.components, rows)) == []
    end
  end

  test "list-rate fallback and cold reservations include the whole prompt at the upper tariff" do
    usage = %{
      "input_tokens" => 300_000,
      "input_includes_cached" => true,
      "cache_read_tokens" => 100_000,
      "cache_write_tokens" => 50_000,
      "output_tokens" => 1_000
    }

    priced = Direct.price_at_list_rates(usage, @luna)
    assert_in_delta priced["cost_usd"], 0.0908, 1.0e-6
    assert Direct.price_at_list_rates(Map.put(usage, "cost_usd", 42.0), @luna)["cost_usd"] == 42.0

    request = %Request{
      model: @luna,
      system: String.duplicate("a", 1_200_000),
      params: [max_tokens: 100]
    }

    reserved = Provider.reservation(Direct.new(), request)
    assert is_number(reserved) and reserved >= 0.12
  end
end
