defmodule Lemieux.RequestTest do
  use ExUnit.Case, async: true

  alias Lemieux.Compaction
  alias Lemieux.Entry
  alias Lemieux.Providers.ReqLLM
  alias Lemieux.Request
  alias Lemieux.RequestSnapshot

  defp request(entries), do: Request.new("test:model", entries: entries)

  defp attached(bytes) do
    Entry.new(:user, %{
      "text" => "what is this",
      "attachments" => [
        %{
          "kind" => "image",
          "path" => "shot.png",
          "media_type" => "image/png",
          "data" => Base.encode64(String.duplicate("x", bytes))
        }
      ]
    })
  end

  test "tool evidence does not change the messages, forecast or retention weight" do
    payload = %{"name" => "read", "call_id" => "a", "output" => "result", "error" => false}
    result = Entry.new(:tool_result, payload)

    evidence = %{
      "arguments" => %{"path" => "README"},
      "structured_content" => %{"text" => String.duplicate("x", 50_000)},
      "metadata" => %{"status" => "ok"},
      "duration_ms" => 200
    }

    recorded = %{result | payload: Map.merge(payload, evidence)}
    bare = request([result])
    full = request([recorded])

    assert ReqLLM.context(bare) == ReqLLM.context(full)
    assert Request.input_bytes(bare) == Request.input_bytes(full)

    assert Compaction.estimated_tokens([result]) ==
             Compaction.estimated_tokens([recorded])

    assert Request.input_bytes(full) > Request.input_bytes(request([]))

    refute RequestSnapshot.entry_digest(result) ==
             RequestSnapshot.entry_digest(recorded)
  end

  test "input sizing counts the exact JSON bytes of escaped strings and large tool output" do
    entries = [
      Entry.new(:user, %{"text" => "escaped \"title\"\n\t 🎵"}),
      Entry.new(:request, %{"catalog" => String.duplicate("x", 4096)}),
      Entry.new(:tool_result, %{
        "output" => String.duplicate("λ\n", 120_000),
        "name" => "read",
        "error" => false
      })
    ]

    request = Request.new("test:model", entries: entries, tools: Lemieux.Tools.default())
    assert Request.input_bytes(request) == byte_size(JSON.encode!(Request.input(request)))
  end

  describe "estimated_tokens/1" do
    test "grows with the conversation it is weighing" do
      short = request([Entry.new(:user, %{"text" => "hi"})])
      long = request([Entry.new(:user, %{"text" => String.duplicate("hi ", 500)})])

      assert Request.estimated_tokens(long) > Request.estimated_tokens(short)
    end

    test "is never zero, so admission always asks for something" do
      tokens = Request.estimated_tokens(request([]))
      assert is_integer(tokens) and tokens > 0
    end

    test "adds the output the request has asked room for" do
      entries = [Entry.new(:user, %{"text" => "hi"})]
      bounded = Request.new("test:model", entries: entries, params: [max_tokens: 4_000])

      assert Request.estimated_tokens(bounded) - Request.estimated_tokens(request(entries)) ==
               4_000
    end

    test "weighs an image as what it costs, not as the base64 it is stored in" do
      # One byte per encoded byte is pessimistic-but-adequate for prose and
      # catastrophic for base64: a one-megabyte screenshot would read as a
      # million tokens, and the session would refuse — on budget or on the
      # rate limiter — to send a request it could comfortably afford.
      assert Request.estimated_tokens(request([attached(1_000_000)])) ==
               Request.estimated_tokens(request([attached(100)]))
    end

    test "still counts an attached file's text, which the model really does read" do
      bare = Entry.new(:user, %{"text" => "explain @a.ex"})

      attached =
        Entry.new(:user, %{
          "text" => "explain @a.ex",
          "attachments" => [
            %{"kind" => "file", "path" => "a.ex", "text" => String.duplicate("line\n", 400)}
          ]
        })

      assert Request.estimated_tokens(request([attached])) >
               Request.estimated_tokens(request([bare])) + 1_000
    end
  end
end
