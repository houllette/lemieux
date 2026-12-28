defmodule Lemieux.Extensions.SystemOne.RecordsTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Extensions, Harness, Session}
  alias Lemieux.Extensions.SystemOne.Records
  alias Lemieux.Providers.Scripted
  alias Lemieux.Tools.Read

  @moduletag :tmp_dir

  @version %{
    "version" => %{"type" => "text", "instructions" => "The version currently deployed."}
  }
  @quantity %{
    "quantity" => %{"type" => "number", "instructions" => "The final quantity for order Köln."}
  }
  @orders "Köln requested 70 units.\nRiga requested 48 units."
  @update "Riga changed to 70 units.\nKöln changed to 48 units."

  setup {LemieuxTest.SessionFixtures, :runtime}

  defp start(data, steps, opts \\ []) do
    provider = Scripted.new(steps)
    recipe = Extensions.coding("test:fixed", provider, delegate: false, systemone_inference: opts)
    {:ok, harness} = Harness.assemble(Harness.new(tools: [Read]), Keyword.values(recipe))

    {:ok, session} =
      Lemieux.start_session(
        supervisor: data.runtime,
        model: "test:fixed",
        provider: provider,
        harness: harness,
        cwd: data.tmp_dir,
        store: data.store
      )

    {session, provider}
  end

  defp span(text, fragment) do
    [left, _] = String.split(text, fragment, parts: 2)
    i = length(String.codepoints(left))
    [i, i + length(String.codepoints(fragment))]
  end

  defp answer(value, span) do
    %{
      "model" => "local",
      "truncated" => false,
      "usage" => %{"input_tokens" => 84, "output_tokens" => 2},
      "answers" => %{
        "quantity" => %{
          "type" => "number",
          "value" => value,
          "complete" => true,
          "valid" => true,
          "confidence" => 0.99,
          "span" => span,
          "p_null" => if(value, do: 0.01, else: 0.99)
        }
      }
    }
  end

  test "a validated release, rollback and re-release need neither extraction nor generation",
       data do
    {session, provider} = start(data, [])
    text = "released v3\nrolled back to v2\nreleased v4"
    sources = [{"deployments", text}]
    parse = fn [{id, text}], _ -> %{"version" => {id, "v4", span(text, "v4")}} end

    verify = fn [{_, text}], %{"version" => found} ->
      String.ends_with?(text, "released " <> found.value)
    end

    assert {:ok, %{"version" => result}} =
             Records.resolve(session, sources, @version,
               parse: parse,
               verify: verify,
               extractor: [model: "local", extract: fn _, _ -> flunk("local parse") end]
             )

    assert result.value == "v4"
    assert result.source_id == "deployments"
    assert result.sha256 == Base.encode16(:crypto.hash(:sha256, text), case: :lower)
    assert result.span == span(text, "v4")
    assert Scripted.requests(provider) == []
    assert {:ok, %{revision: 0}} = Session.document(session, "systemone_inference.extraction")
  end

  test "only unresolved questions leave the host and offsets refer to the original source",
       data do
    {session, provider} = start(data, [])
    sources = [{"purchase", @orders}, {"amendment", @update}]
    fields = Map.put(@quantity, "order", %{"type" => "text", "instructions" => "Which order?"})
    parse = fn _, _ -> %{"order" => {"purchase", "Köln", [0, 4]}} end
    owner = self()

    extract = fn text, questions ->
      send(owner, {text, questions})
      answer(48, span(text, "48"))
    end

    verify = fn _, %{"order" => order, "quantity" => q} ->
      order.value == "Köln" and q.source_id == "amendment" and q.span == span(@update, "48")
    end

    opts = [parse: parse, verify: verify, extractor: [model: "local", extract: extract]]
    assert :skip = Records.resolve(session, sources, fields, opts)
    assert_receive {text, @quantity}
    assert text == @orders <> "\n\n" <> @update
    assert Scripted.requests(provider) == []

    # A later amendment is a fresh source. The old literal belonged to Riga.
    updated = @update <> "\nKöln confirmed 64 units."
    verify = fn _, record -> record["quantity"].span == span(updated, "64") end
    extract = fn text, _ -> answer(64, span(text, "64")) end

    assert {:ok, %{"quantity" => q}} =
             Records.resolve(session, [{"purchase", @orders}, {"amendment", updated}], fields,
               parse: parse,
               verify: verify,
               extractor: [model: "local", extract: extract]
             )

    assert q.value == 64
    assert q.source_id == "amendment"
    assert q.sha256 == Base.encode16(:crypto.hash(:sha256, updated), case: :lower)
    assert q.span == span(updated, "64")
    assert {:ok, %{value: ledger}} = Session.document(session, "systemone_inference.extraction")
    assert ledger["attempts"] == 2
    refute JSON.encode!(ledger) =~ "Köln"
  end

  test "incomplete, ungrounded and ambiguous records cannot escape as direct answers", data do
    {session, _} = start(data, [])
    sources = [{"units", "1 162 units, 42 remaining"}]
    verify = fn _, _ -> true end

    for bad <- [
          {"units", 162, [2, 5]},
          {"units", 162, [-1, 5]},
          {"other", 42, [13, 15]},
          {"units", "42", [13, 15]}
        ] do
      assert :skip =
               Records.resolve(session, sources, @quantity,
                 verify: verify,
                 parse: fn _, _ -> %{"quantity" => bad} end
               )
    end

    owner = self()

    extract = fn text, _ ->
      send(owner, {:extracted, text})
      answer(nil, nil)
    end

    opts = [model: "local", extract: extract]
    assert :skip = Records.resolve(session, sources, @quantity, extractor: opts)

    assert :skip =
             Records.resolve(session, sources ++ sources, @quantity,
               verify: verify,
               extractor: opts
             )

    assert :skip =
             Records.resolve(session, [{"id", String.duplicate("Δ", 8001)}], @quantity,
               verify: verify,
               extractor: opts
             )

    refute_received {:extracted, _}
    assert {:ok, %{revision: 0}} = Session.document(session, "systemone_inference.extraction")
    assert :skip = Records.resolve(session, sources, @quantity, verify: verify, extractor: opts)
    assert_received {:extracted, "1 162 units, 42 remaining"}
  end

  test "a span cannot cross source boundaries, and a retry cannot buy it again", data do
    {session, _} = start(data, [])
    sources = [{"first", "v2"}, {"last", "v3"}]

    extract = fn state, _ ->
      response = answer(state, [0, 6])
      value = put_in(response["answers"]["quantity"]["type"], "text")
      %{value | "answers" => %{"version" => value["answers"]["quantity"]}}
    end

    opts = [verify: fn _, _ -> true end, extractor: [model: "local", extract: extract]]
    for _ <- 1..2, do: assert(:skip = Records.resolve(session, sources, @version, opts))

    assert {:ok, %{value: %{"attempts" => 1, "outcomes" => %{"supported" => 1}}}} =
             Session.document(session, "systemone_inference.extraction")
  end

  test "real completed reads use verified fields or fall back to the unchanged generator input",
       data do
    File.write!(
      Path.join(data.tmp_dir, "orders.txt"),
      @orders <> "\n" <> String.duplicate("pending information\n", 130)
    )

    File.write!(
      Path.join(data.tmp_dir, "update.txt"),
      @update <> "\n" <> String.duplicate("other orders\n", 100)
    )

    steps = [
      Scripted.tool_calls([
        %{id: "p", name: "read", arguments: %{"path" => "orders.txt"}},
        %{id: "a", name: "read", arguments: %{"path" => "update.txt"}}
      ]),
      Scripted.complete("final answer")
    ]

    owner = self()

    for status <- [:correct, :wrong, :denied, :missing] do
      authorize = fn goal, paths ->
        send(owner, {:policy, goal, paths})

        verify = fn sources, %{"quantity" => candidate} ->
          {path, content} = List.last(sources)
          {candidate.source_id, candidate.span} == {path, span(content, "48")}
        end

        extract = fn text, _ ->
          send(owner, {:called, status})

          case status do
            :missing ->
              answer(nil, nil)

            :wrong ->
              answer(48, span(text, "48"))

            :correct ->
              [_, tail] = String.split(text, "\n\n", parts: 2)
              n = length(String.codepoints(text)) - length(String.codepoints(tail))
              answer(48, Enum.map(span(tail, "48"), &(&1 + n)))
          end
        end

        if status == :denied,
          do: :skip,
          else: {:ok, @quantity, [verify: verify, extractor: [model: "local", extract: extract]]}
      end

      {session, provider} = start(data, steps, records: authorize)
      goal = "What is the final quantity for Köln?"
      assert {:ok, %{text: "final answer"}} = Session.await(session, goal)
      assert_receive {:policy, ^goal, ["orders.txt", "update.txt"]}
      [_, final] = Scripted.requests(provider)
      sent = Enum.filter(final.entries, &(&1.type == :tool_result))
      original = Enum.filter(Session.snapshot(session).entries, &(&1.type == :tool_result))

      assert Enum.find(original, &(&1.payload["call_id"] == "p")).payload["output"] =~
               "pending information"

      if status == :denied do
        assert {:ok, %{revision: 0}} = Session.document(session, "systemone_inference.extraction")
      else
        assert_received {:called, ^status}
      end

      if status == :correct do
        outputs =
          Map.new(sent, fn entry ->
            [_header, json] = String.split(entry.payload["output"], "\n", parts: 2)
            {entry.payload["call_id"], JSON.decode!(json)}
          end)

        update = Enum.find(original, &(&1.payload["call_id"] == "a"))

        assert outputs["a"] == %{
                 "quantity" => %{"value" => 48, "span" => span(update.payload["output"], "48")}
               }

        assert outputs["p"] == %{}
        assert Enum.map(sent, & &1.id) == Enum.map(original, & &1.id)
      else
        assert sent == original
      end
    end
  end
end
