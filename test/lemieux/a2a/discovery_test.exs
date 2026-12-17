defmodule Lemieux.A2A.DiscoveryTest do
  use ExUnit.Case, async: true
  alias Lemieux.A2A.{Discovery, Error, Signature}
  alias LemieuxTest.HTTPAgent

  @external_resource "test/fixtures/a2a/agent-card.json"
  @card @external_resource |> File.read!() |> JSON.decode!()
  @fresh %{"cache-control" => "public, max-age=300", "etag" => ~s("one")}
  @stale %{@fresh | "cache-control" => "max-age=0"}

  defp serve(reply) do
    owner = self()

    HTTPAgent.start(fn "/.well-known/agent-card.json", _, headers ->
      send(owner, {:fetch, headers})
      reply.(headers)
    end)
  end

  test "fresh cards are scoped to the URL and validated with current trust on each use" do
    {public, secret} = :crypto.generate_key(:eddsa, :ed25519)
    sign = fn input -> :crypto.sign(:eddsa, :none, input, [secret, :ed25519]) end
    check = fn input, sig -> :crypto.verify(:eddsa, :none, input, sig, [public, :ed25519]) end
    keys = %{"key" => %{alg: "EdDSA", verify: check}}
    {:ok, signed} = Signature.sign(@card, %{"alg" => "EdDSA", "kid" => "key"}, sign)
    url = serve(fn _ -> {200, @fresh, signed} end)
    other = serve(fn _ -> {200, @fresh, %{@card | "name" => "Another"}} end)

    assert {:ok, card, %Discovery{} = entry} = Discovery.fetch(url, verify_card: keys)
    assert_receive {:fetch, _}
    refute inspect(entry) =~ @card["name"]
    assert {:ok, ^card, ^entry} = Discovery.fetch(url, previous: entry, verify_card: keys)

    assert {:error, %Error{kind: :invalid_response}} =
             Discovery.fetch(url, previous: entry, verify_card: %{}, error_format: :structured)

    refute_receive {:fetch, _}, 50
    assert {:ok, %{name: "Another"}, _} = Discovery.fetch(other, previous: entry)
    assert_receive {:fetch, headers}
    refute Map.has_key?(headers, "if-none-match")
    assert {:error, _} = Discovery.fetch(url, previous: entry, max_response_bytes: 5)
  end

  test "a stale card revalidates and 304 refreshes the lifetime" do
    url =
      serve(fn
        %{"if-none-match" => ~s("one")} -> {304, @fresh, nil}
        _ -> {200, Map.put(@fresh, "age", "300"), @card}
      end)

    assert {:ok, card, first} = Discovery.fetch(url)
    assert {:ok, ^card, fresh} = Discovery.fetch(url, previous: first)
    assert_receive {:fetch, _}
    assert_receive {:fetch, %{"if-none-match" => ~s("one")}}
    assert {:ok, ^card, ^fresh} = Discovery.fetch(url, previous: fresh)
    refute_receive {:fetch, _}, 50
  end

  test "replaces changed cards after revalidation by date" do
    modified = "Wed, 01 Jan 2025 00:00:00 GMT"
    fields = %{"cache-control" => "no-cache, max-age=60", "last-modified" => modified}

    url =
      serve(fn
        %{"if-modified-since" => ^modified} -> {200, @fresh, %{@card | "version" => "3"}}
        _ -> {200, fields, @card}
      end)

    assert {:ok, _, first} = Discovery.fetch(url)
    assert {:ok, %{version: "3"}, %Discovery{}} = Discovery.fetch(url, previous: first)
  end

  test "no private, varying or credential-bearing responses enter or use the cache" do
    for fields <- [
          %{"cache-control" => "private, max-age=60"},
          %{"cache-control" => "NO-STORE"},
          %{"set-cookie" => "session=secret"},
          %{"vary" => "authorization"}
        ] do
      url = serve(fn _ -> {200, Map.merge(@fresh, fields), @card} end)
      assert {:ok, _, nil} = Discovery.fetch(url)
    end

    url = serve(fn _ -> {200, @fresh, @card} end)
    assert {:ok, _, %Discovery{} = entry} = Discovery.fetch(url)
    assert {:ok, _, nil} = Discovery.fetch(url, previous: entry, auth: {:bearer, "fixture"})
    assert_receive {:fetch, %{"authorization" => "Bearer fixture"}}
  end

  test "uses the origin date and refuses partial representations" do
    date = "Wed, 01 Jan 2025 00:00:00 GMT"

    url =
      serve(fn
        %{"if-none-match" => _} -> {206, @fresh, @card}
        _ -> {200, Map.put(@fresh, "date", date), @card}
      end)

    assert {:ok, _, entry} = Discovery.fetch(url)
    assert {:error, _} = Discovery.fetch(url, previous: entry)
    assert_receive {:fetch, %{"if-none-match" => ~s("one")}}
  end

  test "unsolicited 304 and changed validators never resurrect a stored response" do
    url =
      serve(fn
        %{"if-none-match" => _} -> {304, %{@fresh | "etag" => ~s("other")}, nil}
        _ -> {200, @stale, @card}
      end)

    assert {:ok, _, entry} = Discovery.fetch(url)
    assert {:error, _} = Discovery.fetch(url, previous: entry)
    other = serve(fn _ -> {304, @fresh, nil} end)
    assert {:error, _} = Discovery.fetch(other, previous: entry)
  end
end
