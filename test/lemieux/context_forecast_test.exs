defmodule Lemieux.ContextForecastTest do
  use ExUnit.Case, async: true

  alias Lemieux.Context.Forecast
  alias Lemieux.{Entry, Request}

  test "a verified prefix keeps its measured size and only new messages pay the byte floor" do
    user = Entry.new(:user, %{"text" => String.duplicate("abcde", 10_000)})
    previous = Request.new("test:model", system: "system", entries: [user])
    {snapshot, reply} = measured(previous)
    audit = Entry.new(:request, %{"id" => "aux"})
    prompt = Entry.new(:user, %{"text" => String.duplicate("a", 4_000)})
    pending = %{previous | entries: [user, snapshot, reply, audit, prompt]}
    entries = [user, snapshot, reply]
    delta = Request.input_bytes(pending) - Request.input_bytes(previous)
    assert Forecast.input(pending, entries).input_tokens == 10_000 + div(delta + 3, 4)
    assert Forecast.input(pending, entries, counter: fn _ -> {:ok, 17} end).input_tokens == 17

    edited = %{user | payload: %{"text" => String.duplicate("edcba", 10_000)}}

    for changed <- [
          %{pending | model: "test:other"},
          %{pending | system: "edited"},
          %{pending | entries: [edited, reply, prompt]},
          %{pending | entries: [user, prompt]}
        ] do
      assert Forecast.input(changed, entries).input_tokens >=
               div(Request.input_bytes(changed) + 3, 4)
    end
  end

  test "forecasting directly over newest-first session history agrees after a reply or a cut" do
    user = Entry.new(:user, %{"text" => String.duplicate("hi!", 20_000)})
    previous = Request.new("test:model", entries: [user])
    {snapshot, reply} = measured(previous)
    pending = %{previous | entries: [user, reply, Entry.new(:user, %{"text" => "again"})]}
    history = [user, snapshot, reply, Entry.new(:run_evidence, %{})]

    for entries <- [
          [],
          history,
          history ++ [Entry.new(:assistant, %{})],
          history ++ [Entry.new(:compaction, %{})]
        ] do
      reversed = {:newest_first, Enum.reverse(entries)}
      assert Forecast.input(pending, reversed) == Forecast.input(pending, entries)

      assert Forecast.reusable_tokens(pending, reversed) ==
               Forecast.reusable_tokens(pending, entries)
    end
  end

  test "a moving reminder does not invalidate the durable prefix or hide the new reminder" do
    user = Entry.new(:user, %{"text" => String.duplicate("abcde", 10_000)})

    previous =
      Request.new("test:model",
        entries: [user, Entry.new(:user, %{"text" => "old"})],
        context: %{request_local_tail: 1}
      )

    {snapshot, reply} = measured(previous)
    reminder = Entry.new(:user, %{"text" => String.duplicate("new ", 1_000)})
    pending = %{previous | entries: [user, reply, reminder]}
    assert Forecast.input(pending, [snapshot, reply]).input_tokens in 11_000..11_100
  end

  test "only a recent matching measurement can inform optional compaction prices" do
    user = Entry.new(:user, %{"text" => "task"})

    previous =
      Request.new("test:model",
        entries: [user],
        tools: [Lemieux.Tools.Read, Lemieux.Tools.Write],
        context: %{"compaction_scope" => "region-a"}
      )

    {snapshot, reply} = measured(previous)
    pending = %{previous | entries: [user, reply]}
    assert Forecast.reusable_tokens(pending, [snapshot, reply]) == 9_000

    for changed <- [
          %{pending | tools: Enum.reverse(previous.tools)},
          %{pending | context: %{"compaction_scope" => "region-b"}},
          %{pending | context: Map.put(pending.context, :single_use, true)},
          %{pending | output_schema: [ready: [type: :boolean]]},
          %{pending | system: "new rules"},
          %{pending | params: [reasoning_effort: "high"]},
          %{pending | entries: [reply]}
        ] do
      assert Forecast.reusable_tokens(changed, [snapshot, reply]) == 0
    end

    for entries <- [
          [snapshot, %{reply | at: DateTime.add(reply.at, -301)}],
          [snapshot, %{reply | payload: %{"partial" => true}}],
          [snapshot, %{reply | usage: Map.put(reply.usage, "usage_reported", false)}],
          [snapshot, %{reply | usage: Map.put(reply.usage, "prompt_cache", %{"mode" => "off"})}],
          [
            snapshot,
            %{reply | usage: Map.put(reply.usage, "prompt_cache", %{"single_use" => true})}
          ],
          [snapshot, reply, Entry.new(:compaction, %{})],
          [snapshot, reply, Entry.new(:assistant, %{})],
          [%{snapshot | payload: Map.delete(snapshot.payload, "prefix_sha256")}, reply]
        ] do
      assert Forecast.reusable_tokens(pending, entries) == 0
    end
  end

  test "a flat or shrinking meter cannot lower the floor for growing history" do
    user = Entry.new(:user, %{"text" => String.duplicate("alpha", 10_000)})

    for earlier <- [10_000, 11_000] do
      first = Entry.new(:assistant, %{"content" => []}, usage: %{"input_tokens" => earlier})

      previous =
        Request.new("test:model", entries: [user, first, Entry.new(:user, %{"text" => "next"})])

      {snapshot, reply} = measured(previous)
      pending = %{previous | entries: previous.entries ++ [reply]}
      entries = previous.entries ++ [snapshot, reply]

      assert Forecast.input(pending, entries).input_tokens ==
               div(Request.input_bytes(pending) + 3, 4)

      assert Forecast.reusable_tokens(pending, entries) == 0
    end
  end

  test "inclusive input meters count cache reads and writes exactly once" do
    user = Entry.new(:user, %{"text" => String.duplicate("alpha", 10_000)})
    previous = Request.new("test:model", entries: [user])
    {snapshot, reply} = measured(previous)

    inclusive = %{
      reply
      | usage:
          Map.merge(reply.usage, %{"input_includes_cached" => true, "input_tokens" => 10_000})
    }

    pending = %{previous | entries: [user, inclusive]}

    assert Forecast.input(pending, [snapshot, inclusive]) ==
             Forecast.input(pending, [snapshot, reply])

    assert Forecast.reusable_tokens(pending, [snapshot, inclusive]) == 9_000
  end

  defp measured(request) do
    snapshot =
      Entry.new(:request, Lemieux.RequestSnapshot.build(request, id: "turn", evidence: :digests))

    reply =
      Entry.new(:assistant, %{"content" => []},
        usage: %{
          "request_id" => "turn",
          "input_tokens" => 1_000,
          "cache_read_tokens" => 2_000,
          "cache_write_tokens" => 7_000,
          "output_tokens" => 0
        }
      )

    {snapshot, reply}
  end

  test "auxiliary title and guidance requests cannot calibrate conversation input" do
    request = %Request{model: "test:model", system: String.duplicate("x", 100_000)}
    bytes = Request.input_bytes(request)

    entries = [
      Entry.new(:request, %{"id" => "turn", "input_bytes" => bytes}),
      Entry.new(:assistant, %{}, usage: %{"request_id" => "turn", "input_tokens" => 20_000})
    ]

    assert %{input_tokens: expected, source: :measured_delta} = Forecast.input(request, entries)

    for type <- [:extension_state, :guidance] do
      auxiliary = [
        Entry.new(:request, %{"id" => "title", "input_bytes" => 3600}),
        %{
          Entry.new(:extension_state, %{})
          | type: type,
            usage: %{"request_id" => "title", "input_tokens" => 800}
        }
      ]

      assert Forecast.input(request, entries ++ auxiliary) == %{
               input_tokens: expected,
               source: :measured_delta
             }
    end
  end
end
