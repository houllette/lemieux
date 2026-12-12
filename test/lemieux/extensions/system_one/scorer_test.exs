defmodule Lemieux.Extensions.SystemOne.ScorerTest do
  use ExUnit.Case, async: true

  alias Lemieux.Extensions.SystemOne.Scorer

  @question %{"safe" => %{"type" => "noul", "instructions" => "Is it safe?"}}
  @body %{
    "model" => "jev-1.13.0",
    "usage" => %{"input_tokens" => 20, "output_tokens" => 2},
    "answers" => %{"safe" => %{"type" => "noul", "noul" => 0.99}}
  }
  @opts [
    provider: %{
      name: "typesafe",
      type: :typesafe,
      base_url: "https://api.typesafe.ai",
      api_key: "private-fixture-key"
    }
  ]

  defp ask(status, body, opts \\ @opts) do
    parent = self()

    adapter = fn request ->
      send(parent, {:wire, request})

      {request,
       Req.Response.new(
         status: status,
         body: body,
         headers: [{"location", "https://example.invalid"}]
       )}
    end

    client = %{Scorer.client(opts) | adapter: adapter}
    refute inspect(client) =~ "private-fixture-key"
    Scorer.ask(client, %{"goal" => "status"}, @question, "test", opts)
  end

  test "ReqLLM owns the TypeSafe request and exposes only validated answers and usage" do
    assert {:ok, {:ok, %{"safe" => 0.99}}, usage, _} = ask(200, @body)
    assert_receive {:wire, request}
    assert request.url == URI.parse("https://api.typesafe.ai/v1/systemone")
    assert Req.Request.get_header(request, "authorization") == ["Bearer private-fixture-key"]
    assert request.options.max_retries == 0
    assert request.options.redirect == false

    assert %{"model" => "jev-1.13.0", "questions" => @question} =
             request.body |> IO.iodata_to_binary() |> JSON.decode!()

    assert usage["input_tokens"] == 20
    assert_in_delta usage["cost_usd"], 0.00000084, 1.0e-12
    refute_received {:wire, _}
  end

  test "a redirect or transient failure cannot send a second request" do
    for status <- [307, 429, 503] do
      assert {:ok, :error, %{"cost_usd" => nil}, _} = ask(status, %{})
      assert_receive {:wire, _}
      refute_received {:wire, _}
    end
  end

  test "wrong models, extra or missing answers and invalid probabilities have no authority" do
    for invalid <- [
          Map.put(@body, "model", "surprise"),
          Map.delete(@body, "model"),
          put_in(@body, ["answers", "extra"], @body["answers"]["safe"]),
          Map.put(@body, "answers", %{}),
          put_in(@body, ["answers", "safe", "noul"], -0.01),
          put_in(@body, ["answers", "safe", "noul"], "0.9"),
          put_in(@body, ["usage", "input_tokens"], -1),
          Map.delete(@body, "usage")
        ] do
      assert {:ok, :error, _, _} = ask(200, invalid)
      assert_receive {:wire, _}
      refute_received {:wire, _}
    end
  end

  test "untrusted provider model names cannot copy reply text into usage or grant a price" do
    leaked = Map.put(@body, "model", "content copied from the request")
    assert {:ok, :error, usage, _} = ask(200, leaked)
    assert usage["cost_usd"] == nil
    assert usage["input_tokens"] == 20
    refute JSON.encode!(usage) =~ "content copied"
    assert_receive {:wire, _}
  end

  test "an endpoint with no key never inherits a TypeSafe bearer" do
    provider = %{
      name: "self",
      type: :endpoint,
      base_url: "http://127.0.0.1:11434",
      model: "clef-flash"
    }

    assert {:ok, {:ok, _}, %{"cost_usd" => nil}, _} =
             ask(200, Map.put(@body, "model", "clef-flash"), provider: provider)

    assert_receive {:wire, request}
    assert Req.Request.get_header(request, "authorization") == []
    assert request.url == URI.parse("http://127.0.0.1:11434/v1/systemone")
  end

  test "the protocol alone cannot give a private gateway TypeSafe's price" do
    gateway = %{@opts[:provider] | base_url: "https://gateway.invalid/proxy"}
    assert {:ok, {:ok, _}, usage, _} = ask(200, @body, provider: gateway)
    assert usage["cost_usd"] == nil
    assert usage["cost_basis"] == "unknown"
    assert_receive {:wire, request}
    assert request.url == URI.parse("https://gateway.invalid/proxy/v1/systemone")

    assert {:ok, {:ok, _}, priced, _} =
             ask(200, @body, provider: gateway, input_per_million: 1, output_per_million: 2)

    assert priced["cost_basis"] == "declared_rate"
    assert_in_delta priced["cost_usd"], 0.000024, 1.0e-12
  end
end
