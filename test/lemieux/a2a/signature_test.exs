defmodule Lemieux.A2A.SignatureTest do
  use ExUnit.Case, async: true
  alias Lemieux.A2A
  alias Lemieux.A2A.{CanonicalJSON, Card, GRPC, Handler, REST, Server, Signature}
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL
  alias LemieuxTest.HTTPAgent

  @protected %{"alg" => "EdDSA", "kid" => "fixture"}
  @card %{
    "name" => "Example",
    "description" => "",
    "defaultInputModes" => ["text/plain"],
    "defaultOutputModes" => ["text/plain"],
    "version" => "1",
    "supportedInterfaces" => [
      %{"protocolBinding" => "GRPC", "protocolVersion" => "1.0", "url" => "https://example.org"}
    ],
    "capabilities" => %{"pushNotifications" => false, "streaming" => false, "extensions" => []},
    "skills" => [
      %{"id" => "ask", "name" => "Ask", "description" => "", "tags" => ["ask"], "examples" => []}
    ],
    "securitySchemes" => %{},
    "securityRequirements" => []
  }

  setup do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)
    signer = fn data -> :crypto.sign(:eddsa, :none, data, [private, :ed25519]) end

    check = fn data, signature ->
      :crypto.verify(:eddsa, :none, data, signature, [public, :ed25519])
    end

    %{signer: signer, key: %{alg: "EdDSA", verify: check}}
  end

  test "JCS uses UTF-16 property order, ECMAScript exponents, lowercase control escapes and no Unicode normalization" do
    data = %{
      "\uE000" => <<0, 8, 9, 10, 11, 12, 13, 15, 31, ?", ?\\>>,
      "😀" => [true, false, nil],
      "a" => [333_333_333.33333329, -0.0, 1.0e-6, 1.0e-7, 1.0e20, 1.0e21, -4.5, 5.0e-324],
      "b" => "e\u0301/é"
    }

    expected =
      ~S|{"a":[333333333.3333333,0,0.000001,1e-7,100000000000000000000,1e+21,-4.5,5e-324],"b":"é/é","😀":[true,false,null],"":"\u0000\b\t\n\u000b\f\r\u000f\u001f\"\\"}|

    assert {:ok, ^expected} = CanonicalJSON.encode(data)

    for invalid <- [%{not_json: 3}, <<255>>, 9_007_199_254_740_993, {:no}] do
      assert {:error, _} = CanonicalJSON.encode(invalid)
    end
  end

  test "canonicalization obeys explicit presence and retains nested JSON defaults" do
    expected =
      ~S|{"capabilities":{"pushNotifications":false,"streaming":false},"defaultInputModes":["text/plain"],"defaultOutputModes":["text/plain"],"description":"","name":"Example","skills":[{"description":"","id":"ask","name":"Ask","tags":["ask"]}],"supportedInterfaces":[{"protocolBinding":"GRPC","protocolVersion":"1.0","url":"https://example.org"}],"version":"1"}|

    assert {:ok, ^expected} = Signature.canonicalize(@card)

    ext = %{
      "uri" => "urn:test",
      "description" => "",
      "required" => false,
      "params" => %{"required" => false, "items" => [], "description" => ""}
    }

    card = put_in(@card, ["capabilities", "extensions"], [ext]) |> Map.put("documentationUrl", "")
    assert {:ok, bytes} = Signature.canonicalize(card)

    assert %{"documentationUrl" => "", "capabilities" => %{"extensions" => [normalized]}} =
             JSON.decode!(bytes)

    assert normalized == Map.drop(ext, ["required", "description"])
    assert {:error, _} = Signature.canonicalize(Map.delete(@card, "description"))
  end

  test "signed cards retain the required scheme even when it takes no scopes", %{
    signer: signer,
    key: key
  } do
    card = %{
      @card
      | "securitySchemes" => %{"api" => %{"httpAuthSecurityScheme" => %{"scheme" => "Bearer"}}},
        "securityRequirements" => [%{"schemes" => %{"api" => %{"list" => []}}}]
    }

    assert {:ok, signed} = Signature.sign(card, @protected, signer)
    assert {:ok, canonical} = Signature.canonicalize(card)
    assert JSON.decode!(canonical)["securityRequirements"] == [%{"schemes" => %{"api" => %{}}}]
    assert {:ok, bytes} = GRPC.encode(:get_extended_agent_card, :output, signed)
    assert {:ok, decoded} = GRPC.decode(:get_extended_agent_card, :output, bytes)
    assert :ok = Signature.verify(decoded, %{"fixture" => key})

    assert {:error, _} =
             Signature.verify(Map.delete(decoded, "securityRequirements"), %{"fixture" => key})
  end

  test "signatures survive protobuf, cover explicit false, and support rotation with pinned live keys",
       %{signer: signer, key: key} do
    assert {:ok, first} = Signature.sign(@card, %{@protected | "kid" => "old"}, signer)

    assert {:ok, signed} =
             Signature.sign(first, @protected, signer, %{"hint" => "not authenticated"})

    assert Signature.canonicalize(signed) == Signature.canonicalize(@card)
    assert :ok = Signature.verify(signed, %{"fixture" => key})
    assert {:ok, encoded} = GRPC.encode(:get_extended_agent_card, :output, signed)
    assert {:ok, decoded} = GRPC.decode(:get_extended_agent_card, :output, encoded)
    assert :ok = Signature.verify(decoded, %{"fixture" => key})

    for invalid <- [
          Map.put(key, :revoked, true),
          Map.put(key, :expires_at, ~U[2000-01-01 00:00:00Z]),
          Map.put(key, :not_before, ~U[2999-01-01 00:00:00Z]),
          %{key | alg: "RS256"}
        ] do
      assert {:error, _} = Signature.verify(signed, %{"fixture" => invalid})
    end

    for changed <- [
          Map.put(signed, "version", "2"),
          update_in(signed, ["capabilities"], &Map.delete(&1, "streaming")),
          put_in(signed, ["capabilities", "streaming"], true),
          Map.put(signed, "future", 1)
        ] do
      assert {:error, _} = Signature.verify(changed, %{"fixture" => key})
    end
  end

  test "untrusted algorithms, ambiguous headers, unknown critical extensions and callback failures fail closed",
       %{signer: signer, key: key} do
    for protected <- [
          %{},
          Map.delete(@protected, "kid"),
          Map.put(@protected, "crit", ["unknown"]),
          Map.put(@protected, "b64", false),
          %{@protected | "alg" => "none"}
        ] do
      assert {:error, _} = Signature.sign(@card, protected, signer)
    end

    assert {:error, _} = Signature.sign(@card, @protected, signer, %{"kid" => "fake"})
    assert {:error, _} = Signature.sign(@card, @protected, fn _ -> raise "secret" end)
    assert {:error, _} = Signature.verify(@card, %{"fixture" => key})
    assert {:ok, signed} = Signature.sign(@card, @protected, signer)

    assert {:error, _} =
             Signature.verify(signed, %{
               "fixture" => %{key | verify: fn _, _ -> raise "secret" end}
             })

    duplicate =
      Base.url_encode64(~S({"alg":"none","alg":"EdDSA","kid":"fixture"}), padding: false)

    for field <- [
          %{"protected" => duplicate, "signature" => "YQ"},
          %{"protected" => "?", "signature" => "YQ"}
        ] do
      assert {:error, _} =
               Signature.verify(Map.put(signed, "signatures", [field]), %{
                 "fixture" => %{key | verify: fn _, _ -> true end}
               })
    end
  end

  @tag :tmp_dir
  test "public and authenticated discovery check signatures before selecting an interface", %{
    signer: signer,
    key: key,
    tmp_dir: dir
  } do
    runtime = :"card_signature_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

    server =
      start_supervised!(
        {Server,
         [
           supervisor: runtime,
           server_name: nil,
           cwd: dir,
           provider: Scripted.new([]),
           store: JSONL.new(dir),
           model: "test:model",
           interfaces: [{:jsonrpc, "https://example.org"}],
           extended_card: fn "caller", card -> {:ok, %{card | name: "Extended"}} end
         ]}
      )

    opts = [server: server, principal: "caller", sign_card: {@protected, signer}]

    url =
      HTTPAgent.start(fn
        "GET", "/.well-known/agent-card.json", _, headers -> REST.discovery(headers, opts)
        "POST", "/rpc", body, headers -> Handler.http(body, headers, opts)
      end)

    verify = [verify_card: %{"fixture" => key}]
    assert {:ok, %Card{}, "https://example.org", _} = A2A.negotiate(url, verify)
    assert {:ok, %Card{name: "Extended"}} = A2A.extended_card(url <> "/rpc", verify)
    assert {:error, _} = A2A.negotiate(url, verify_card: %{})
    assert {:error, _} = A2A.extended_card(url <> "/rpc", verify_card: %{})
    bad = Keyword.put(opts, :sign_card, {@protected, fn _ -> raise "private" end})
    assert {500, _, %{"error" => error}} = REST.discovery([], bad)
    refute inspect(error) =~ "private"
  end
end
