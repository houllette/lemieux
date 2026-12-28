defmodule Lemieux.Providers.ReqLLMContextTest do
  use ExUnit.Case, async: true

  alias Lemieux.Entry
  alias Lemieux.Provider
  alias Lemieux.Providers.ReqLLM, as: ReqLLMProvider
  alias Lemieux.Providers.Scripted
  alias Lemieux.Request
  alias Lemieux.Tool.Attachment
  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults

  defp request(entries, opts \\ []) do
    Request.new("anthropic:claude-haiku-4-5", Keyword.put(opts, :entries, entries))
  end

  describe "decode_arguments/1" do
    test "keeps a valid object" do
      assert ReqLLMProvider.decode_arguments(~s({"path":"README.md"})) ==
               {:ok, %{"path" => "README.md"}}
    end

    test "preserves why malformed JSON was invalid" do
      input = ~s({"path":)
      assert {:error, reason} = JSON.decode(input)
      assert {:error, ^reason} = ReqLLMProvider.decode_arguments(input)
    end

    test "rejects valid JSON that is not an object" do
      assert ReqLLMProvider.decode_arguments(~s(["README.md"])) ==
               {:error, {:expected_object, ["README.md"]}}
    end
  end

  describe "context/1" do
    test "without a system prompt the user message stands alone" do
      context = ReqLLMProvider.context(request([Entry.new(:user, %{"text" => "hello"})]))

      assert [%Message{role: :user, content: [%ContentPart{type: :text, text: "hello"}]}] =
               Context.to_list(context)
    end

    test "an attached file rides on the same user message as its own content part" do
      entry =
        Entry.new(:user, %{
          "text" => "explain @a.ex",
          "attachments" => [%{"kind" => "file", "path" => "a.ex", "text" => "1\thello"}]
        })

      assert [%Message{role: :user, content: parts}] =
               Context.to_list(ReqLLMProvider.context(request([entry])))

      assert [
               %ContentPart{type: :text, text: "explain @a.ex"},
               %ContentPart{type: :text, text: "1\thello"}
             ] = parts
    end

    test "an attached image is decoded back to bytes for the provider to encode" do
      png = <<0x89, "PNG", 0, 1, 2>>

      entry =
        Entry.new(:user, %{
          "text" => "what is this",
          "attachments" => [
            %{
              "kind" => "image",
              "path" => "shot.png",
              "media_type" => "image/png",
              "data" => Base.encode64(png)
            }
          ]
        })

      assert [%Message{role: :user, content: [_text, image]}] =
               Context.to_list(ReqLLMProvider.context(request([entry])))

      # Raw, not base64: every provider encoder base64s `:data` itself, so
      # passing it encoded would send a base64 of a base64.
      assert %ContentPart{type: :image, data: ^png, media_type: "image/png"} = image
    end

    test "an attached document keeps its filename, which is what a provider labels it with" do
      entry =
        Entry.new(:user, %{
          "text" => "read it",
          "attachments" => [
            %{
              "kind" => "document",
              "path" => "docs/paper.pdf",
              "media_type" => "application/pdf",
              "data" => Base.encode64("%PDF-1.7")
            }
          ]
        })

      assert [%Message{role: :user, content: [_text, file]}] =
               Context.to_list(ReqLLMProvider.context(request([entry])))

      assert %ContentPart{type: :file, filename: "paper.pdf", media_type: "application/pdf"} =
               file
    end

    test "a blob that will not decode is dropped rather than sent as a hole" do
      entry =
        Entry.new(:user, %{
          "text" => "look",
          "attachments" => [
            %{"kind" => "image", "path" => "x.png", "media_type" => "image/png", "data" => "!!!!"}
          ]
        })

      assert [%Message{role: :user, content: [%ContentPart{type: :text, text: "look"}]}] =
               Context.to_list(ReqLLMProvider.context(request([entry])))
    end

    test "an empty attachment list is the message it was before attachments existed" do
      entry = Entry.new(:user, %{"text" => "hello", "attachments" => []})

      assert [%Message{role: :user, content: [%ContentPart{type: :text, text: "hello"}]}] =
               Context.to_list(ReqLLMProvider.context(request([entry])))
    end

    test "an attachment shape this build does not know is dropped, not sent as nothing" do
      # Payloads may gain fields within a schema version, so a newer lemieux
      # can have written a kind this one has no content part for. Assembling a
      # message with a hole in it is a provider error on a turn whose text was
      # fine.
      entry =
        Entry.new(:user, %{
          "text" => "look",
          "attachments" => [%{"kind" => "hologram", "path" => "a.ex"}]
        })

      assert [%Message{role: :user, content: [%ContentPart{type: :text, text: "look"}]}] =
               Context.to_list(ReqLLMProvider.context(request([entry])))
    end

    test "the system prompt leads the conversation" do
      context =
        ReqLLMProvider.context(request([Entry.new(:user, %{"text" => "hi"})], system: "be terse"))

      assert [%Message{role: :system}, %Message{role: :user}] = Context.to_list(context)
    end

    # Missing capability data on a local model is no reason to discard reasoning.
    # A thinking model on OpenAI's wire keeps both parts too. Claude is covered below.
    for model <- ["openai:gpt-5", "ollama:qwen3.8:27b-mxfp8"] do
      test "#{model} replays unsigned thinking and the assistant's text in order" do
        entry =
          Entry.new(:assistant, %{
            "content" => [
              %{"type" => "thinking", "text" => "let me see"},
              %{"type" => "text", "text" => "hello"}
            ]
          })

        request = Request.new(unquote(model), entries: [entry])

        assert [%Message{role: :assistant, content: content}] =
                 Context.to_list(ReqLLMProvider.context(request))

        assert [
                 %ContentPart{type: :thinking, text: "let me see"},
                 %ContentPart{type: :text, text: "hello"}
               ] = content
      end
    end

    test "reasoning details survive the transcript" do
      # The signature is what lets a thinking model continue a conversation it
      # started. Dropped here, the next request is rejected outright by the
      # provider — so this is the one field in an assistant entry that has to
      # come back exactly as it went in.
      entry =
        Entry.new(:assistant, %{
          "content" => [%{"type" => "text", "text" => "hi"}],
          "reasoning_details" => [
            %{
              "text" => "thought",
              "signature" => "sig-abc",
              "encrypted?" => true,
              "provider" => "anthropic",
              "format" => "anthropic-thinking-v1",
              "index" => 0,
              "provider_data" => %{"type" => "thinking"}
            }
          ]
        })

      assert [%Message{reasoning_details: [detail]}] =
               Context.to_list(ReqLLMProvider.context(request([entry])))

      assert detail.signature == "sig-abc"
      assert detail.encrypted? == true
      assert detail.provider == :anthropic
      assert detail.index == 0
      assert detail.provider_data == %{"type" => "thinking"}
    end

    test "an entry that is not part of the conversation sends no message" do
      entries = [
        Entry.new(:user, %{"text" => "hi"}),
        Entry.new(:error, %{"reason" => ":closed"}),
        Entry.new(:cancelled, %{}),
        # Where a transcript came from, and what the session was configured
        # with, are lemieux's business and not the model's.
        Entry.new(:fork, %{"from" => "other", "at" => "01ABC"}),
        Entry.new(:session, %{"model" => "m", "system" => "s", "tools" => [], "cwd" => "/"})
      ]

      assert [%Message{role: :user}] = Context.to_list(ReqLLMProvider.context(request(entries)))
    end

    test "a failed tool result keeps its provider-visible error status" do
      entry =
        Entry.new(:tool_result, %{
          "call_id" => "call-1",
          "name" => "read",
          "output" => "",
          "error" => true
        })

      assert [
               %Message{
                 role: :tool,
                 metadata: %{is_error: true},
                 content: [%ContentPart{text: output}]
               }
             ] =
               Context.to_list(ReqLLMProvider.context(request([entry])))

      assert output =~ "failed"
    end

    test "a successful tool result is not marked as an error" do
      entry =
        Entry.new(:tool_result, %{
          "call_id" => "call-1",
          "name" => "read",
          "output" => "contents",
          "error" => false
        })

      assert [%Message{role: :tool, metadata: metadata}] =
               Context.to_list(ReqLLMProvider.context(request([entry])))

      refute metadata[:is_error]
    end

    test "failed tool results do not send Anthropic metadata through an OpenAI wire format" do
      entry =
        Entry.new(:tool_result, %{
          "call_id" => "call-denied",
          "name" => "bash",
          "output" => "denied: command is outside the allowed policy",
          "error" => true
        })

      for model <- ["openai:gpt-4o-mini", "zai_coding_plan:glm-5.3"] do
        context = ReqLLMProvider.context(Request.new(model, entries: [entry]))

        %{messages: [message]} =
          Defaults.encode_context_to_openai_format(context, model)

        refute Map.has_key?(message, :metadata)
        assert message.tool_call_id == "call-denied"
        assert message.content =~ "denied:"
      end
    end

    test "tool error metadata follows the transport while reasoning follows the logical model" do
      assistant =
        Entry.new(:assistant, %{
          "content" => [%{"type" => "thinking", "text" => "Inspect the file"}],
          "tool_calls" => [
            %{"id" => "call-1", "name" => "read", "arguments" => %{"path" => "missing"}}
          ]
        })

      result =
        Entry.new(:tool_result, %{
          "call_id" => "call-1",
          "name" => "read",
          "output" => "",
          "error" => true
        })

      request = request([assistant, result])

      assert [%Message{content: [%ContentPart{type: :thinking}]}, tool] =
               Context.to_list(ReqLLMProvider.context(request, "openai:claude-haiku-4-5"))

      assert tool.metadata == %{}
      assert [%ContentPart{text: "[tool failed without an error message]"}] = tool.content

      for target <- [
            "anthropic:claude-haiku-4-5",
            "amazon_bedrock:anthropic.claude-haiku-4-5",
            "google_vertex:claude-haiku-4-5"
          ] do
        assert [_, %Message{metadata: %{is_error: true}}] =
                 Context.to_list(ReqLLMProvider.context(request, target))
      end
    end
  end

  describe "a transcript replayed to a model that cannot think" do
    # The real scenario: `lmx --resume ID --model openai:gpt-4o-mini` on a
    # conversation recorded against Claude. The thinking is in the transcript
    # because it happened; sending it to a model with no such concept is a
    # request that model has no way to accept.
    setup do
      thinking =
        Entry.new(:assistant, %{
          "content" => [
            %{"type" => "thinking", "text" => "let me see"},
            %{"type" => "text", "text" => "hello"}
          ],
          "reasoning_details" => [
            %{"text" => "thought", "signature" => "sig-abc", "provider" => "anthropic"}
          ]
        })

      %{entry: thinking}
    end

    test "keeps the thinking for a model that thinks", %{entry: entry} do
      request = Request.new("anthropic:claude-sonnet-5", entries: [entry])

      assert [%Message{content: content, reasoning_details: [_detail]}] =
               Context.to_list(ReqLLMProvider.context(request))

      assert [%ContentPart{type: :thinking}, %ContentPart{type: :text}] = content
    end

    test "drops it for a model that does not", %{entry: entry} do
      request = Request.new("openai:gpt-4o-mini", entries: [entry])

      assert [%Message{content: content} = message] =
               Context.to_list(ReqLLMProvider.context(request))

      assert [%ContentPart{type: :text, text: "hello"}] = content
      assert message.reasoning_details == nil
    end

    test "an assistant turn that was only thinking still says something", %{entry: _entry} do
      # Dropping the thinking would otherwise leave an assistant message with
      # no content at all, which providers reject as readily as they reject
      # thinking they do not understand.
      entry =
        Entry.new(:assistant, %{"content" => [%{"type" => "thinking", "text" => "hmm"}]})

      request = Request.new("openai:gpt-4o-mini", entries: [entry])

      assert Context.to_list(ReqLLMProvider.context(request)) == []
    end

    test "a model nobody has heard of is given the transcript as recorded", %{entry: entry} do
      # No capability data means no grounds to remove anything. Sending too
      # much is a clear error from the provider; sending too little is a
      # conversation the model answers confidently and wrong.
      request = Request.new("nonsense:model", entries: [entry])

      assert [%Message{content: parts, reasoning_details: [%{signature: "sig-abc"}]}] =
               Context.to_list(ReqLLMProvider.context(request))

      assert [
               %ContentPart{type: :thinking, text: "let me see"},
               %ContentPart{type: :text, text: "hello"}
             ] = parts
    end
  end

  describe "thinking replayed to Claude" do
    # Anthropic refuses a thinking block without its signature, and every
    # later request of the session with it. Signed thinking travels in the
    # reasoning details; thinking *content* — cut off mid-thought, or written by
    # another provider before a model switch — has no signature to send.
    setup do
      unsigned =
        Entry.new(:assistant, %{
          "content" => [
            %{"type" => "thinking", "text" => "half a thought"},
            %{"type" => "text", "text" => "hello"}
          ]
        })

      %{unsigned: unsigned, question: Entry.new(:user, %{"text" => "go on"})}
    end

    test "unsigned thinking is not sent to a Claude wire", %{unsigned: entry, question: question} do
      for target <- [
            "anthropic:claude-haiku-4-5",
            "amazon_bedrock:anthropic.claude-haiku-4-5",
            "google_vertex:claude-haiku-4-5"
          ] do
        request = Request.new("anthropic:claude-haiku-4-5", entries: [entry, question])

        assert [%Message{role: :assistant, content: [%ContentPart{type: :text}]}, _question] =
                 Context.to_list(ReqLLMProvider.context(request, target)),
               target
      end
    end

    test "other thinking models still receive it as their own reasoning", %{
      unsigned: entry,
      question: question
    } do
      request = Request.new("openai:gpt-5", entries: [entry, question])

      assert [%Message{content: [%ContentPart{type: :thinking}, %ContentPart{type: :text}]}, _] =
               Context.to_list(ReqLLMProvider.context(request))
    end

    test "details another provider signed do not count as Claude's", %{question: question} do
      entry =
        Entry.new(:assistant, %{
          "content" => [
            %{"type" => "thinking", "text" => "glm thought"},
            %{"type" => "text", "text" => "hello"}
          ],
          "tool_calls" => [%{"id" => "call-1", "name" => "read", "arguments" => %{}}],
          "reasoning_details" => [
            %{"text" => "glm thought", "provider" => "zai", "signature" => "foreign-sig"}
          ]
        })

      request = Request.new("anthropic:claude-haiku-4-5", entries: [entry, question])

      assert [%Message{content: [%ContentPart{type: :text}], tool_calls: [_call]}, _] =
               Context.to_list(ReqLLMProvider.context(request))
    end

    test "Anthropic's encoder is given no thinking block without a signature", %{
      unsigned: entry,
      question: question
    } do
      request = Request.new("anthropic:claude-haiku-4-5", entries: [entry, question])
      {:ok, model} = ReqLLM.model("anthropic:claude-haiku-4-5")

      %{messages: [assistant, _user]} =
        ReqLLM.Providers.Anthropic.Context.encode_request(ReqLLMProvider.context(request), model)

      refute inspect(assistant) =~ "thinking"
    end

    test "a turn that was only thinking is not sent at all" do
      entry = Entry.new(:assistant, %{"content" => [%{"type" => "thinking", "text" => "hmm"}]})

      for model <- ["openai:gpt-5", "anthropic:claude-haiku-4-5"] do
        request =
          Request.new(model, entries: [entry, Entry.new(:user, %{"text" => "and?"})])

        assert [%Message{role: :user}] = Context.to_list(ReqLLMProvider.context(request)), model
      end
    end
  end

  describe "an abandoned attempt" do
    # A request that dies mid-answer leaves what arrived and a provider error.
    # Sent again, that fragment is the request's last word: a prefill Claude
    # continues instead of answering (and refuses under extended thinking), a
    # final assistant message Mistral rejects outright.
    setup do
      %{
        question: Entry.new(:user, %{"text" => "fix the tests"}),
        fragment:
          Entry.new(:assistant, %{"content" => [%{"type" => "text", "text" => "I'll start by "}]}),
        failure: Entry.new(:error, %{"reason" => "the provider stopped", "category" => "server"}),
        answer: Entry.new(:assistant, %{"content" => [%{"type" => "text", "text" => "Done."}]})
      }
    end

    defp roles(entries) do
      Request.new("openai:gpt-5", entries: entries)
      |> ReqLLMProvider.context()
      |> Context.to_list()
      |> Enum.map(& &1.role)
    end

    test "only direct provider tasks shed request snapshots and retain retry evidence", c do
      snapshot = Entry.new(:request, %{"system" => String.duplicate("a", 4096)})
      entries = [c.question, snapshot, c.fragment, c.failure]
      original = request(entries)
      direct = ReqLLMProvider.new()
      projected = Provider.task_request(direct, original)

      assert projected == %{original | entries: [c.question, c.fragment, c.failure]}
      assert ReqLLMProvider.context(original) == ReqLLMProvider.context(projected)
      assert [%Message{role: :user}] = Context.to_list(ReqLLMProvider.context(projected))
      assert Request.input_bytes(original) == Request.input_bytes(projected)
      assert Provider.estimate_cost(direct, original) == Provider.estimate_cost(direct, projected)

      routed = ReqLLMProvider.new(route: {__MODULE__, :route})
      assert Provider.task_request(routed, original) == original
      assert Provider.task_request({Scripted, self()}, original) == original
    end

    test "is not replayed when a retry resends the conversation", c do
      assert roles([c.question, c.fragment, c.failure]) == [:user]
    end

    test "is not replayed beside the answer that replaced it", c do
      assert roles([c.question, c.fragment, c.failure, c.answer]) == [:user, :assistant]

      assert [_, %Message{content: [%ContentPart{text: "Done."}]}] =
               Request.new("openai:gpt-5", entries: [c.question, c.fragment, c.failure, c.answer])
               |> ReqLLMProvider.context()
               |> Context.to_list()
    end

    test "stays when the person has answered it since", c do
      reply = Entry.new(:user, %{"text" => "no, start with the parser"})

      assert roles([c.question, c.fragment, c.failure, reply]) == [:user, :assistant, :user]
    end

    test "is recognised by the adapter's partial mark without an error entry", c do
      partial =
        Entry.new(:assistant, %{
          "content" => [%{"type" => "text", "text" => "I'll start by "}],
          "partial" => true
        })

      assert roles([c.question, partial]) == [:user]
      assert roles([c.question, partial, c.answer]) == [:user, :assistant]
    end

    test "a finished answer, a turn with tool calls and a budget stop are not attempts", c do
      # A compaction summary is asked about a conversation that may end on an
      # ordinary answer; that answer is conversation.
      assert roles([c.question, c.answer]) == [:user, :assistant]

      calling =
        Entry.new(:assistant, %{
          "content" => [%{"type" => "text", "text" => "Reading."}],
          "tool_calls" => [%{"id" => "call-1", "name" => "read", "arguments" => %{}}]
        })

      assert roles([c.question, calling, c.failure]) == [:user, :assistant]

      budget = Entry.new(:error, %{"reason" => "stopped before the request"})
      assert roles([c.question, c.answer, budget]) == [:user, :assistant]
    end
  end

  describe "images and documents a tool returned" do
    @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, "IHDR", 4::32, 4::32, 8, 6, 0, 0, 0>>

    defp call(id, name \\ "browser") do
      Entry.new(:assistant, %{
        "content" => [],
        "tool_calls" => [%{"id" => id, "name" => name, "arguments" => %{}}]
      })
    end

    defp shot(id, name \\ "browser", data \\ @png) do
      Entry.new(:tool_result, %{
        "call_id" => id,
        "name" => name,
        "output" => "[image: image/png]",
        "attachments" => [Attachment.new(:image, "image/png", data, path: id)]
      })
    end

    # Claude looks for what a call returned inside the call's result.
    test "ride inside the tool result for Claude" do
      context =
        ReqLLMProvider.context(request([call("t1"), shot("t1")]), "anthropic:claude-sonnet-5")

      assert [%Message{role: :assistant}, %Message{role: :tool, content: [text, image]}] =
               Context.to_list(context)

      assert %ContentPart{type: :text, text: "[image: image/png]"} = text
      assert %ContentPart{type: :image, data: @png, media_type: "image/png"} = image
    end

    # A chat wire refuses an image in a tool message, and nothing may come
    # between the results of one assistant turn's calls.
    test "follow the whole run of tool results in one user message on a chat wire" do
      entries = [
        Entry.new(:assistant, %{
          "content" => [],
          "tool_calls" => [
            %{"id" => "t1", "name" => "browser", "arguments" => %{}},
            %{"id" => "t2", "name" => "browser", "arguments" => %{}}
          ]
        }),
        shot("t1"),
        shot("t2", "browser", @png <> "second"),
        Entry.new(:user, %{"text" => "which one is right?"})
      ]

      assert [
               %Message{role: :assistant},
               %Message{role: :tool, tool_call_id: "t1", content: [%ContentPart{type: :text}]},
               %Message{role: :tool, tool_call_id: "t2", content: [%ContentPart{type: :text}]},
               %Message{role: :user, content: follow_up},
               %Message{role: :user, content: [%ContentPart{text: "which one is right?"}]}
             ] = Context.to_list(ReqLLMProvider.context(request(entries), "openai:gpt-5"))

      assert [
               %ContentPart{type: :text, text: "[attached by the browser call above (t1)]"},
               %ContentPart{type: :image, data: @png},
               %ContentPart{type: :text, text: "[attached by the browser call above (t2)]"},
               %ContentPart{type: :image, data: @png <> "second"}
             ] = follow_up
    end

    # After `/model` to a text-only model, the old image would be a refusal of
    # every request that still carried it.
    test "are described to a model known not to view images, wherever they came from" do
      user =
        Entry.new(:user, %{
          "text" => "look",
          "attachments" => [
            Attachment.new(:image, "image/png", @png, path: "me.png")
          ]
        })

      messages =
        [user, call("t1"), shot("t1")]
        |> request()
        |> ReqLLMProvider.context("zai_coding_plan:glm-5.3")
        |> Context.to_list()

      assert [
               %Message{role: :user, content: [_look, %ContentPart{type: :text, text: note}]},
               %Message{role: :assistant},
               %Message{role: :tool, content: [%ContentPart{type: :text, text: output}]}
             ] = messages

      assert note == "[the image me.png is not shown: the current model cannot view images]"
      assert output =~ "[image: image/png]\n[the image t1 is not shown"
    end

    test "input_modalities/2 reads the model catalog, and unknown is its own answer" do
      {module, state} = ReqLLMProvider.new()

      assert :image in module.input_modalities(state, "anthropic:claude-sonnet-5")
      refute :image in module.input_modalities(state, "zai_coding_plan:glm-5.3")
      assert module.input_modalities(state, "nonsense:model") == :unknown
    end
  end

  describe "tool-call-only reasoning details and empty tool_calls" do
    test "preserves reasoning_details on tool-call-only assistant turns with empty content" do
      entry =
        Entry.new(:assistant, %{
          "content" => [],
          "tool_calls" => [%{"id" => "call-1", "name" => "read", "arguments" => %{"path" => "a"}}],
          "reasoning_details" => [
            %{
              "text" => nil,
              "signature" => "sig-encrypted",
              "encrypted?" => true,
              "provider" => "anthropic",
              "format" => "anthropic-thinking-v1",
              "index" => 0,
              "provider_data" => %{"data" => "opaque-blob"}
            }
          ]
        })

      [message] =
        Request.new("anthropic:claude-sonnet-5", entries: [entry])
        |> ReqLLMProvider.context()
        |> Context.to_list()

      assert message.role == :assistant
      assert message.content == []
      assert length(message.tool_calls) == 1
      assert [%{signature: "sig-encrypted", encrypted?: true}] = message.reasoning_details
    end

    test "treats empty tool_calls list as absent so empty assistant turns are dropped" do
      entries = [
        Entry.new(:user, %{"text" => "hello"}),
        Entry.new(:assistant, %{"content" => [], "tool_calls" => []}),
        Entry.new(:assistant, %{
          "content" => [%{"type" => "thinking", "text" => "only thought"}],
          "tool_calls" => []
        })
      ]

      messages =
        Request.new("openai:gpt-5", entries: entries)
        |> ReqLLMProvider.context()
        |> Context.to_list()

      assert [%Message{role: :user}] = messages
    end
  end
end
