defmodule Lemieux.EmbeddingsTest do
  use ExUnit.Case, async: true
  alias Lemieux.Embeddings
  alias Lemieux.RepositoryContext.Worker
  alias LemieuxTest.HTTPFixture

  test "a cold search can use the local endpoint and preserves batch order" do
    parent = self()

    port =
      server(fn path, headers, body, _socket ->
        send(parent, {path, headers["authorization"], JSON.decode!(body)})
        rows = [%{"index" => 1, "embedding" => [0, 1]}, %{"index" => 0, "embedding" => [1, 0]}]
        %{status: 200, headers: [], body: JSON.encode!(%{"data" => rows})}
      end)

    encoder = Embeddings.local("fixture:tiny", port)

    assert {:ok, {:ok, [[1, 0], [0, 1]]}} =
             Worker.run(
               fn -> Embeddings.embed(encoder, :document, ["first", "second"]) end,
               10_000
             )

    assert_receive {"/v1/embeddings", "Bearer local",
                    %{"input" => ["first", "second"], "model" => "fixture:tiny"}}
  end

  test "a local embedding endpoint cannot redirect a request or receive ambient API keys" do
    parent = self()

    other =
      server(fn _, _, _, _ ->
        send(parent, :redirected)
        %{status: 200, headers: [], body: "{}"}
      end)

    port =
      server(fn _, headers, _, _ ->
        send(parent, {:seen, headers["authorization"]})

        %{
          status: 307,
          headers: [{"location", "http://127.0.0.1:#{other}/v1/embeddings"}],
          body: "{}"
        }
      end)

    assert {:error, :unavailable} =
             Embeddings.embed(Embeddings.local("fixture", port), :query, ["question"])

    assert_receive {:seen, "Bearer local"}
    refute_receive :redirected, 30
  end

  test "separates the query and document prompts for Nomic's dual encoder" do
    parent = self()

    for intent <- [:query, :document] do
      port =
        server(fn _, _, body, _ ->
          send(parent, {:input, JSON.decode!(body)["input"]})

          %{
            status: 200,
            headers: [],
            body: JSON.encode!(%{"data" => [%{"index" => 0, "embedding" => [1]}]})
          }
        end)

      assert {:ok, [[1]]} =
               Embeddings.embed(Embeddings.local("nomic-embed-text:v1.5", port), intent, ["text"])

      expected = "search_#{intent}: text"
      assert_receive {:input, [^expected]}
    end
  end

  test "a batch must identify every input once before binding a vector to its revision" do
    for indices <- [[0, 0], [0, 2], [1, nil], ["0", "1"]] do
      port =
        server(fn _, _, _, _ ->
          rows = Enum.map(indices, &%{"index" => &1, "embedding" => [1]})
          %{status: 200, headers: [], body: JSON.encode!(%{"data" => rows})}
        end)

      assert {:error, :unavailable} =
               Embeddings.embed(Embeddings.local("fixture", port), :document, ["one", "two"])
    end
  end

  test "model identity and vector shape are bounded" do
    for model <- ["", "https://example.com", "x:cloud", "some-cloud", "a/b", "a\n", nil] do
      assert_raise ArgumentError, fn -> Embeddings.local(model) end
    end

    assert_raise ArgumentError, fn -> Embeddings.new(" ", fn _, _ -> :unused end) end
    encoder = Embeddings.new("v1", fn _, _ -> {:ok, [List.duplicate(1, 4097)]} end)
    assert {:error, :unavailable} = Embeddings.embed(encoder, :query, ["key"])
  end

  defp server(handler) do
    {base, socket, pid} = HTTPFixture.server(handler)

    on_exit(fn ->
      ref = Process.monitor(pid)
      :gen_tcp.close(socket)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
    end)

    URI.parse(base).port
  end
end
