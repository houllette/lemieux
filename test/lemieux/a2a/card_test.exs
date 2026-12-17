defmodule Lemieux.A2A.CardTest do
  use ExUnit.Case, async: true

  alias Lemieux.A2A.{Card, Message}

  @extension "https://example.org/a2a/citation/v1"
  @interface %{
    "protocolVersion" => "1.0",
    "protocolBinding" => "HTTP+JSON",
    "tenant" => "a/b",
    "url" => "https://example.org/v1"
  }
  @card %{
    "name" => "Example",
    "description" => "Example service",
    "version" => "2.1",
    "supportedInterfaces" => [
      %{@interface | "protocolBinding" => "GRPC", "url" => "https://example.org/grpc"},
      %{@interface | "protocolVersion" => "9.1"},
      @interface,
      %{
        "protocolVersion" => "1.0.1",
        "protocolBinding" => "JSONRPC",
        "url" => "https://example.org/rpc"
      }
    ],
    "provider" => %{"organization" => "example", "url" => "https://example.org"},
    "iconUrl" => "https://example.org/icon.png",
    "documentationUrl" => "https://example.org/help",
    "defaultInputModes" => ["text/plain"],
    "defaultOutputModes" => ["text/plain"],
    "capabilities" => %{
      "extendedAgentCard" => true,
      "streaming" => false,
      "pushNotifications" => true,
      "extensions" => [
        %{"uri" => @extension, "required" => true, "params" => %{"format" => "short"}}
      ]
    },
    "securitySchemes" => %{"auth" => %{"httpAuthSecurityScheme" => %{"scheme" => "Bearer"}}},
    "securityRequirements" => [%{"schemes" => %{"auth" => %{"list" => []}}}],
    "skills" => [
      %{
        "id" => "ask",
        "name" => "Ask",
        "description" => "Ask",
        "tags" => ["research"],
        "examples" => ["why"],
        "inputModes" => ["text/plain"],
        "outputModes" => ["text/plain"],
        "securityRequirements" => []
      }
    ]
  }

  test "preserves card metadata and chooses the first supported version and binding with its own tenant" do
    assert {:ok, card} = Card.from_json(@card)
    assert Card.to_json(card) == @card
    assert {:error, reason} = Card.select(card)
    assert reason =~ "extension"

    assert {:ok, "https://example.org/v1", opts} =
             Card.select(card,
               extensions: [@extension, "urn:unknown"],
               bindings: [:jsonrpc, :http_json]
             )

    assert opts[:binding] == :http_json
    assert opts[:tenant] == "a/b"
    assert opts[:extensions] == [@extension]

    assert {:ok, "https://example.org/grpc", _} =
             Card.select(card, extensions: [@extension], bindings: [:jsonrpc, :grpc])

    assert {:ok, "https://example.org/rpc", opts} =
             Card.select(card, extensions: [@extension], bindings: [:jsonrpc])

    refute Keyword.has_key?(opts, :tenant)
    assert {:error, _} = Card.select(card, extensions: [@extension], bindings: [:distribution])
  end

  test "selection skips unusable interfaces without carrying credentials from the card" do
    unusable = %{@interface | "url" => "https://secret@example.org"}
    usable = %{@interface | "url" => "https://example.org/next"}
    assert {:ok, parsed} = Card.from_json(%{@card | "supportedInterfaces" => [unusable, usable]})
    assert {:ok, "https://example.org/next", _} = Card.select(parsed, extensions: [@extension])
  end

  test "rejects malformed nested declarations without accepting partial capabilities" do
    for invalid <- [
          Map.delete(@card, "capabilities"),
          put_in(@card, ["capabilities", "extendedAgentCard"], "false"),
          put_in(@card, ["capabilities", "extensions"], [%{"required" => true}]),
          put_in(@card, ["skills", Access.at(0), "examples"], [123]),
          Map.put(@card, "provider", %{}),
          Map.put(@card, "signatures", [%{"header" => %{}}]),
          Map.put(@card, "supportedInterfaces", [%{@interface | "tenant" => 4}]),
          Map.put(@card, "defaultOutputModes", [])
        ] do
      assert {:error, _} = Card.from_json(invalid)
    end
  end

  test "validates proto oneofs, file encoding, extension and reference lists" do
    for part <- [
          %{"data" => nil},
          %{"data" => false},
          %{"data" => [1, 2]},
          %{"raw" => "AQ=="},
          %{"raw" => "-_8"},
          %{"url" => "https://example.org"},
          %{"text" => "ok"}
        ] do
      assert Message.part?(part)
    end

    for part <- [
          %{"raw" => "not valid base64"},
          %{"url" => ""},
          %{"text" => "hi", "filename" => 2},
          %{"raw" => "AA==", "mediaType" => false},
          %{"data" => false, "text" => "hi"}
        ] do
      refute Message.part?(part)
    end

    for field <- ["extensions", "referenceTaskIds"] do
      assert {:error, _} = Message.validate(Map.put(Message.new("hello"), field, [1]))
    end

    assert Message.nanoseconds("2024-01-01T00:00:00.123456789Z") -
             Message.nanoseconds("2024-01-01T00:00:00.123456Z") == 789
  end
end
