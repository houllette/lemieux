defmodule Lemieux.Extensions.SystemOne.ClientTest do
  use ExUnit.Case, async: true

  alias Lemieux.Extensions.SystemOne.Client

  @local %{name: "local", type: :endpoint, base_url: "http://127.0.0.1:11434", model: "nimble"}
  @questions %{"continue" => %{"type" => "boolean", "instructions" => "Is this complete?"}}

  test "refuses unavailable destinations before resolving any implicit credentials" do
    for missing <- [
          nil,
          %{@local | type: :typesafe},
          %{@local | name: "ixway"},
          %{@local | model: " "},
          %{@local | base_url: "file:///tmp/socket"},
          %{@local | base_url: "http://user:pass@localhost"},
          %{@local | base_url: "https://localhost?q=query"},
          %{@local | base_url: "https://localhost#fragment"}
        ] do
      assert Client.new(missing) == nil
    end

    for invalid <- [
          %{},
          "host",
          Map.put(@local, :headers, []),
          Map.put(@local, :api_key_header, 42),
          Map.put(@local, :api_key, 0),
          Map.put(@local, :model, %{})
        ] do
      assert_raise ArgumentError, fn -> Client.new(invalid) end
    end

    assert %Client{default_model: "jev-1.13.0", api_key: "key"} =
             Client.new(%{
               name: "hosted",
               type: :typesafe,
               base_url: "https://example.invalid",
               api_key: " key "
             })
  end

  test "the authenticated route is fixed before dispatch, including custom and keyless endpoints" do
    for {provider, bearer, custom} <- [
          {@local, [], []},
          {Map.put(@local, :api_key, "private"), ["Bearer private"], []},
          {Map.merge(@local, %{api_key: "private", api_key_header: "X-Key"}), [], ["private"]},
          {Map.merge(@local, %{type: :typesafe, api_key: "private", api_key_header: "X-Key"}), [],
           ["private"]},
          {Map.merge(@local, %{type: :typesafe, model: "jev-1.13.0", api_key: "private"}),
           ["Bearer private"], []}
        ] do
      parent = self()
      client = Client.new(Map.put(provider, :headers, %{"x-team" => "test"}))
      refute inspect(client) =~ "private"

      adapter = fn request ->
        send(parent, {:wire, request})

        response = %{
          "model" => provider.model,
          "answers" => %{"continue" => %{"type" => "noul", "noul" => 0.9}},
          "usage" => %{"input_tokens" => 51, "output_tokens" => 3}
        }

        {request, Req.Response.new(status: 200, body: response)}
      end

      assert {:ok, %{object: %{"continue" => %{"probability" => 0.9}}}} =
               Client.evaluate(
                 %{client | adapter: adapter},
                 %{"task" => "classify"},
                 @questions,
                 10_000
               )

      assert_receive {:wire, req}
      assert Req.Request.get_header(req, "authorization") == bearer
      assert Req.Request.get_header(req, "x-key") == custom
      assert Req.Request.get_header(req, "x-team") == ["test"]
      assert req.url == URI.parse(@local.base_url <> "/v1/systemone")
      assert req.options.redirect == false
      assert req.options.max_retries == 0

      assert req.body |> IO.iodata_to_binary() |> JSON.decode!() |> Map.fetch!("model") ==
               provider.model

      refute_received {:wire, _}
    end
  end

  test "cancellation stops the linked request and transport errors do not echo credentials" do
    parent = self()

    slow = fn ->
      send(parent, {:running, self()})
      Process.sleep(:timer.minutes(1))
    end

    pid = spawn(fn -> Client.bounded(60_000, slow) end)
    assert_receive {:running, owner}
    ref = Process.monitor(owner)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^owner, _}

    assert {:error, :timeout} = Client.bounded(100, fn -> Process.sleep(:timer.minutes(1)) end)
    assert {:error, :provider_exception} = Client.bounded(5000, fn -> raise "private" end)
    assert {:error, :provider_exit} = Client.bounded(5000, fn -> throw("private") end)
  end

  test "a differently cased static header cannot duplicate the selected API key" do
    parent = self()

    provider =
      Map.merge(@local, %{
        api_key_header: "X-Account",
        api_key: "selected",
        headers: %{"x-account" => "stale", "X-Tenant" => "demo", "Authorization" => "old"}
      })

    client = Client.new(provider)

    adapter = fn req ->
      send(parent, {:request_headers, req.headers})
      {req, Req.Response.new(status: 403, body: %{})}
    end

    assert {:error, _} = Client.evaluate(%{client | adapter: adapter}, %{}, @questions, 10_000)
    assert_receive {:request_headers, headers}
    assert headers["x-account"] == ["selected"]
    assert headers["x-tenant"] == ["demo"]
    refute Map.has_key?(headers, "authorization")
  end
end
