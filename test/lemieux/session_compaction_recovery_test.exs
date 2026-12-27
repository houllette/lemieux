defmodule Lemieux.SessionCompactionRecoveryTest do
  use ExUnit.Case, async: true
  import LemieuxTest.SessionFixtures, except: [start_session: 2, start_session: 3]

  alias Lemieux.Entry
  alias Lemieux.Providers.Scripted
  alias Lemieux.Request
  alias Lemieux.Session

  @moduletag :tmp_dir
  setup {LemieuxTest.SessionFixtures, :runtime}

  defmodule ReasoningProvider do
    @behaviour Lemieux.Provider
    @impl true
    defdelegate run(state, request, emit), to: Scripted
    @impl true
    def reasoning_efforts(_state, _model), do: ~w(none minimal low high)
  end

  defp session_with_summary_error(context, status, code) do
    failure = Scripted.http_error(status, provider_code: code, headers: [{"retry-after", "0"}])

    {session, provider} =
      start_compacting(context, four_roomy_turns() ++ [failure, answer("Retried summary", 100)],
        auto_compaction: false,
        keep: 0.25,
        provider_retry: [max_attempts: 2]
      )

    for n <- 1..4, do: say(session, "prompt #{n}")
    {session, provider}
  end

  describe "when summarising fails" do
    test "repeated recovery shrinks bulky tool output without changing the cut or the transcript",
         %{tmp_dir: dir} = context do
      fixture = String.duplicate("reproducible fixture line\n", 700)
      File.write!(Path.join(dir, "fixture.txt"), fixture)

      phases = ["one", "two"]

      script =
        Enum.flat_map(phases, fn phase ->
          reads =
            Enum.flat_map(1..3, fn index ->
              call = "#{phase}-#{index}"
              [Scripted.tool_call(call, "read", %{"path" => "fixture.txt"}), answer(call, 5_000)]
            end)

          reads ++
            [
              [
                {:text_delta, "truncated #{phase}"},
                {:usage, %{"input_tokens" => 60_000, "output_tokens" => 2_048}},
                {:done, :length}
              ],
              answer("Summary for phase #{phase}", 10_000),
              answer("continued #{phase}", 5_000)
            ]
        end)

      counter = fn request ->
        latest = request.entries |> Enum.reverse() |> Enum.find(&(&1.type == :user))

        cliff? =
          Enum.any?(phases, fn phase ->
            latest.payload["text"] == "continue #{phase}" and
              not String.contains?(request.system, "Summary for phase #{phase}")
          end)

        {:ok, if(cliff?, do: 95_000, else: 5_000)}
      end

      {session, provider} =
        start_compacting(context, script,
          cwd: dir,
          tools: [Lemieux.Tools.Read],
          context_window: 100_000,
          compact_at: 0.8,
          keep: 0.25,
          input_token_counter: counter,
          summary_params: [max_tokens: 2_048]
        )

      for phase <- phases do
        for index <- 1..3 do
          assert {:ok, %{stop_reason: :stop}} = Session.await(session, "read #{phase} #{index}")
        end

        assert {:ok, %{text: "continued " <> ^phase}} =
                 Session.await(session, "continue #{phase}")
      end

      [first, retry, second, second_retry] =
        Enum.filter(Scripted.requests(provider), &(&1.tools == []))

      for {original, recovered} <- [{first, retry}, {second, second_retry}] do
        assert Request.input_bytes(recovered) < Request.input_bytes(original) / 2
        assert Enum.map(recovered.entries, & &1.id) == Enum.map(original.entries, & &1.id)
        assert recovered.params[:max_tokens] == 2_048

        assert Enum.any?(recovered.entries, fn entry ->
                 entry.type == :tool_result and
                   entry.payload["output"] =~ "bytes cut from the middle"
               end)
      end

      assert second_retry.system =~ "Summary for phase one"
      assert List.last(Scripted.requests(provider)).system =~ "Summary for phase two"

      entries = Session.snapshot(session).entries
      assert Enum.count(entries, &(&1.type == :compaction)) == 2
      results = Enum.filter(entries, &(&1.type == :tool_result))
      assert length(results) == 6
      assert Enum.all?(results, &(byte_size(&1.payload["output"]) > 10_000))
    end

    test "a length-limited summary retries once with a smaller writing target", context do
      usage = %{"input_tokens" => 9_000, "output_tokens" => 8_192, "reasoning_tokens" => 8_190}

      truncated = [
        {:thinking_delta, "reasoning used most of the allowance"},
        {:text_delta, "discard this partial summary"},
        {:usage, usage},
        {:done, :length}
      ]

      script =
        four_roomy_turns() ++
          [truncated, answer("Complete compact summary", 6_000), answer("resumed", 1_000)]

      {session, provider} =
        start_compacting(context, script,
          context_window: 10_000,
          compact_at: 0.8,
          scripted_provider: ReasoningProvider,
          params: [reasoning_effort: "high"],
          summary_params: [max_tokens: 8_192]
        )

      for n <- 1..4, do: say(session, "before #{n} " <> String.duplicate("history ", 500))

      assert {:ok, %{text: "resumed", stop_reason: :stop}} =
               Session.await(session, "keep working")

      [first, retry, resumed] = Scripted.requests(provider) |> Enum.drop(4)
      assert first.entries == retry.entries
      assert retry.params[:max_tokens] == first.params[:max_tokens]
      assert first.params[:reasoning_effort] == "low"
      assert retry.params[:reasoning_effort] == "none"
      assert retry.system =~ "Finish within"
      refute first.system =~ "Finish within"
      assert resumed.system =~ "Complete compact summary"
      refute resumed.system =~ "discard this partial summary"
      assert Enum.any?(resumed.entries, &(&1.payload["text"] == "keep working"))

      assert [failure] = Enum.filter(Session.snapshot(session).entries, &(&1.type == :error))

      assert %{"summary_finish_reason" => "length", "recovery" => "shorter_summary"} =
               failure.payload

      measured =
        for %{type: :request, payload: %{"kind" => "compaction"} = payload} <-
              Session.snapshot(session).entries,
            do: payload["input_bytes"]

      assert measured == Enum.map([first, retry], &Request.input_bytes/1)
      assert [failed_size, retry_size] = measured
      assert failed_size > 1_000 and failed_size != retry_size
      assert failure.payload["summary_request"]["input_bytes"] == failed_size
      assert failure.usage["output_tokens"] == 8_192
    end

    test "a second truncated summary stops a prompt forecast above the known window", context do
      script =
        Enum.take(four_roomy_turns(), 3) ++
          [answer("filled window", 10_500)] ++
          List.duplicate([{:text_delta, "partial"}, {:done, :length}], 2) ++
          [answer("manual recovery summary", 1_000), answer("back to work", 1_000)]

      {session, provider} =
        start_compacting(context, script, context_window: 10_000, compact_at: 0.8)

      for n <- 1..4, do: say(session, "prompt #{n}")
      assert {:ok, %{stop_reason: :compaction_failed}} = Session.await(session, "keep working")

      assert {:ok, %{stop_reason: :compaction_failed}} =
               Session.await(session, "try again before compaction")

      assert length(Scripted.requests(provider)) == 6
      entries = Session.snapshot(session).entries
      refute Enum.any?(entries, &(&1.type == :compaction))
      assert Enum.any?(entries, &(&1.type == :user and &1.payload["text"] == "keep working"))
      assert Enum.any?(entries, &(&1.type == :error and &1.payload["recovery"] == "exhausted"))

      assert {:ok, %{summary: "manual recovery summary"}} = Session.compact(session)

      assert {:ok, %{stop_reason: :stop, text: "back to work"}} =
               Session.await(session, "continue after compaction")
    end

    test "a paid failed summary remains in transcript spend", context do
      script =
        four_roomy_turns() ++
          [
            [
              {:text_delta, "partial"},
              {:usage, %{"input_tokens" => 100, "output_tokens" => 5, "cost_usd" => 0.01}},
              {:done, :length}
            ],
            answer("carrying on", 1_000)
          ]

      {session, _provider} =
        start_compacting(context, script,
          context_window: 10_000,
          compact_at: 0.8,
          provider_retry: false
        )

      for n <- 1..4, do: say(session, "prompt #{n}")
      say(session, "prompt 5")

      assert %Entry{usage: %{"cost_usd" => 0.01}, payload: %{"reason" => "compaction failed"}} =
               Session.snapshot(session).entries
               |> Enum.find(&(&1.type == :error and &1.payload["reason"] == "compaction failed"))
    end

    test "a failed summary with unknown usage stays unknown in the transcript", context do
      priced_answer =
        Scripted.complete("ok",
          usage: %{"input_tokens" => 1_000, "output_tokens" => 10, "cost_usd" => 0.01}
        )

      filling_answer =
        Scripted.complete("ok",
          usage: %{"input_tokens" => 9_000, "output_tokens" => 10, "cost_usd" => 0.01}
        )

      script =
        for(_ <- 1..3, do: priced_answer) ++
          [filling_answer] ++
          [[{:text_delta, "partial"}, {:done, :length}], priced_answer]

      {session, _provider} =
        start_compacting(context, script,
          context_window: 10_000,
          compact_at: 0.8,
          provider_retry: false
        )

      for n <- 1..4, do: say(session, "prompt #{n}")
      assert_in_delta Session.snapshot(session).spent_usd, 0.04, 0.000001
      say(session, "prompt 5")

      assert Session.snapshot(session).spent_usd == nil

      assert %Entry{usage: nil} =
               Enum.find(Session.snapshot(session).entries, fn entry ->
                 entry.type == :error and entry.payload["reason"] == "compaction failed"
               end)
    end

    test "length-limited or nonterminal summaries never cut the transcript", context do
      for suffix <- [[{:done, :length}], []] do
        script =
          four_roomy_turns() ++
            List.duplicate([{:text_delta, "partial"} | suffix], if(suffix == [], do: 1, else: 2)) ++
            [answer("carrying on", 1_000)]

        {session, provider} =
          start_compacting(context, script, context_window: 10_000, compact_at: 0.8)

        for n <- 1..4, do: say(session, "prompt #{n}")
        say(session, "prompt 5")

        assert length(Scripted.requests(provider)) == if(suffix == [], do: 6, else: 7)
        refute Enum.any?(Session.snapshot(session).entries, &(&1.type == :compaction))
      end
    end

    test "summary output is bounded and can use a separate model", context do
      script =
        four_roomy_turns() ++
          [[{:text_delta, String.duplicate("x", 30)}, {:done, :stop}], answer("after", 1_000)]

      {session, provider} =
        start_compacting(context, script,
          context_window: 10_000,
          compact_at: 0.8,
          summary_model: "test:cheap",
          summary_params: [temperature: 0.0],
          summary_max_bytes: 20
        )

      for n <- 1..4, do: say(session, "prompt #{n}")
      say(session, "prompt 5")

      summarising = Enum.at(Scripted.requests(provider), 4)
      assert summarising.model == "test:cheap"
      assert summarising.params[:temperature] == 0.0
      # A summary gets room to be written: 4,096 tokens used to go to reasoning.
      assert summarising.params[:max_tokens] == 8_192
      refute Enum.any?(Session.snapshot(session).entries, &(&1.type == :compaction))
    end

    test "the conversation is not lost, and the turn happens anyway", context do
      script =
        four_roomy_turns() ++
          [[{:error, "the summariser is down"}], answer("carrying on", 9_500)]

      {session, provider} =
        start_compacting(context, script, context_window: 10_000, compact_at: 0.8)

      for n <- 1..4, do: say(session, "prompt #{n}")
      say(session, "prompt 5")

      requests = Scripted.requests(provider)
      last = List.last(requests)

      # No compaction entry was written, so nothing was cut...
      refute Enum.any?(Session.snapshot(session).entries, &(&1.type == :compaction))
      # ...and the conversation still went to the model whole.
      assert Enum.any?(last.entries, &(&1.payload["text"] == "prompt 1"))
      assert Enum.any?(last.entries, &(&1.payload["text"] == "prompt 5"))
    end

    test "it is not attempted again on every turn after that", context do
      script =
        four_roomy_turns() ++
          [
            [{:error, "the summariser is down"}],
            answer("carrying on", 9_500),
            answer("still going", 9_500)
          ]

      {session, provider} =
        start_compacting(context, script, context_window: 10_000, compact_at: 0.8)

      for n <- 1..4, do: say(session, "prompt #{n}")
      say(session, "prompt 5")
      say(session, "prompt 6")

      # Seven would mean it tried to summarise again before prompt 6, paying
      # for a doomed request in front of every turn for the rest of the session.
      assert length(Scripted.requests(provider)) == 7
    end
  end

  describe "typed provider context recovery" do
    test "does not recover by compaction when automatic triggers are disabled", context do
      script =
        [answer("one", 100), answer("two", 100), answer("three", 100)] ++
          [Scripted.context_limit()]

      {session, provider} =
        start_compacting(context, script, compact_at: nil, auto_compaction: false)

      for n <- 1..4, do: say(session, "prompt #{n}")

      assert length(Scripted.requests(provider)) == 4
      refute Enum.any?(Session.snapshot(session).entries, &(&1.type == :compaction))
      refute_receive {:lemieux, _id, {:context_recovery, _payload}}
    end

    test "forces one compaction and retries when the provider rejects a pre-output request",
         context do
      script =
        [answer("one", 100), answer("two", 100), answer("three", 100)] ++
          [
            Scripted.context_limit(),
            Scripted.complete("summary"),
            Scripted.complete("recovered")
          ]

      {session, provider} = start_compacting(context, script, compact_at: nil)

      for n <- 1..3, do: say(session, "prompt #{n}")

      id = Session.id(session)
      :ok = Session.prompt(session, "prompt 4")

      assert_receive {:lemieux, ^id,
                      {:context_recovery, %{action: :compact_and_retry, reason: reason}}}

      assert %ReqLLM.Error.API.Request{provider_code: "context_length_exceeded"} = reason
      assert_receive {:lemieux, ^id, {:compacted, _payload}}
      assert_receive {:lemieux, ^id, {:finished, :stop}}

      assert length(Scripted.requests(provider)) == 6
      refute Enum.any?(Session.snapshot(session).entries, &(&1.type == :error))

      retry_request = List.last(Scripted.requests(provider))
      assert retry_request.system =~ "summary"
    end

    test "does not retry after any provider output", context do
      context_error = Scripted.context_limit() |> List.first()

      script =
        [answer("one", 100), answer("two", 100), answer("three", 100)] ++
          [[{:text_delta, "partial"}, context_error]]

      {session, provider} = start_compacting(context, script, compact_at: nil)

      for n <- 1..3, do: say(session, "prompt #{n}")
      say(session, "prompt 4")

      assert length(Scripted.requests(provider)) == 4
      refute Enum.any?(Session.snapshot(session).entries, &(&1.type == :compaction))
      assert Enum.any?(Session.snapshot(session).entries, &(&1.type == :error))
    end

    test "usage metadata alone does not make an otherwise safe retry partial", context do
      context_error = Scripted.context_limit() |> List.first()

      script =
        [answer("one", 100), answer("two", 100), answer("three", 100)] ++
          [
            [
              {:usage, %{"input_tokens" => 400, "output_tokens" => 0}},
              context_error
            ],
            Scripted.complete("summary"),
            Scripted.complete("recovered")
          ]

      {session, provider} = start_compacting(context, script, compact_at: nil)

      for n <- 1..3, do: say(session, "prompt #{n}")
      say(session, "prompt 4")

      assert length(Scripted.requests(provider)) == 6
      assert Enum.any?(Session.snapshot(session).entries, &(&1.type == :compaction))
      refute Enum.any?(Session.snapshot(session).entries, &(&1.type == :error))
    end

    test "does not loop when the retry is still too large", context do
      script =
        [answer("one", 100), answer("two", 100), answer("three", 100)] ++
          [
            Scripted.context_limit("first overflow"),
            Scripted.complete("summary"),
            Scripted.context_limit("still too large")
          ]

      {session, provider} = start_compacting(context, script, compact_at: nil)

      for n <- 1..3, do: say(session, "prompt #{n}")
      say(session, "prompt 4")

      assert length(Scripted.requests(provider)) == 6

      assert length(Enum.filter(Session.snapshot(session).entries, &(&1.type == :compaction))) ==
               1

      assert Enum.any?(Session.snapshot(session).entries, &(&1.type == :error))
    end

    test "surfaces the original overflow when its forced compaction fails", context do
      script =
        [answer("one", 100), answer("two", 100), answer("three", 100)] ++
          [
            Scripted.context_limit("too large"),
            Scripted.error("summariser unavailable")
          ]

      {session, provider} = start_compacting(context, script, compact_at: nil)

      for n <- 1..3, do: say(session, "prompt #{n}")
      say(session, "prompt 4")

      assert length(Scripted.requests(provider)) == 5
      refute Enum.any?(Session.snapshot(session).entries, &(&1.type == :compaction))

      assert %Entry{payload: %{"reason" => reason}} =
               Session.snapshot(session).entries
               |> Enum.filter(&(&1.type == :error))
               |> List.last()

      assert reason == "too large"
    end

    test "cancelling during preflight compaction resets preflight_attempted? for the next prompt",
         context do
      owner = self()

      held_summary = fn _request ->
        send(owner, {:summary_started, self()})
        receive do: (:release -> [{:text_delta, "never"}, {:done, :stop}])
      end

      script =
        four_roomy_turns() ++
          [
            held_summary,
            [{:text_delta, "Summary after cancel"}, {:done, :stop}],
            answer("after recovery", 1_000)
          ]

      {session, provider} =
        start_compacting(context, script, context_window: 10_000, compact_at: 0.8)

      for n <- 1..4, do: say(session, "prompt #{n}")

      id = Session.id(session)
      :ok = Session.prompt(session, "prompt 5")
      assert_receive {:summary_started, _worker}

      :ok = Session.cancel(session)
      assert_receive {:lemieux, ^id, {:finished, :cancelled}}
      refute :sys.get_state(session).compaction.preflight_attempted?

      say(session, "prompt 6")
      assert Enum.any?(Scripted.requests(provider), &(&1.system =~ "Summary after cancel"))
    end

    test "context-overflow recovery closes the failed turn telemetry span before compacting",
         context do
      owner = self()
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach_many(
          handler,
          [
            [:lemieux, :turn, :start],
            [:lemieux, :turn, :stop],
            [:lemieux, :compaction, :start]
          ],
          fn event, _measurements, metadata, _config ->
            send(owner, {:telemetry, event, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      script =
        [answer("one", 100), answer("two", 100), answer("three", 100)] ++
          [
            Scripted.context_limit(),
            Scripted.complete("summary"),
            Scripted.complete("recovered")
          ]

      {session, _provider} = start_compacting(context, script, compact_at: nil)

      for n <- 1..3 do
        say(session, "prompt #{n}")
        assert_receive {:telemetry, [:lemieux, :turn, :start], _}
        assert_receive {:telemetry, [:lemieux, :turn, :stop], _}
      end

      id = Session.id(session)
      :ok = Session.prompt(session, "prompt 4")
      assert_receive {:lemieux, ^id, {:finished, :stop}}

      assert_receive {:telemetry, [:lemieux, :turn, :start], %{session_id: ^id}}
      assert_receive {:telemetry, [:lemieux, :turn, :stop], %{session_id: ^id, outcome: :error}}
      assert_receive {:telemetry, [:lemieux, :compaction, :start], %{session_id: ^id}}
      assert_receive {:telemetry, [:lemieux, :turn, :start], %{session_id: ^id}}
      assert_receive {:telemetry, [:lemieux, :turn, :stop], %{session_id: ^id, outcome: :ok}}
    end
  end

  describe "asking for it explicitly" do
    test "an account failure ends the summary even when it arrives as a 429", context do
      for code <- ~w(insufficient_quota billing_hard_limit_reached quota_exhausted) do
        {session, provider} = session_with_summary_error(context, 429, code)

        assert {:error, _reason} = Session.compact(session)
        assert length(Scripted.requests(provider)) == 5
        refute Enum.any?(Session.snapshot(session).entries, &(&1.type == :compaction))
      end
    end

    test "a temporary rate limit or server failure still gets one summary retry", context do
      for {status, code} <- [{429, "rate_limit_exceeded"}, {503, "server_error"}] do
        {session, provider} = session_with_summary_error(context, status, code)

        assert {:ok, %{summary: "Retried summary"}} = Session.compact(session)
        assert length(Scripted.requests(provider)) == 6
      end
    end

    test "compacts a session that is nowhere near full", context do
      script =
        for(_n <- 1..4, do: answer("ok", 10)) ++
          [[{:text_delta, "a summary"}, {:done, :stop}]]

      {session, _provider} = start_compacting(context, script, context_window: 1_000_000)

      for n <- 1..4, do: say(session, "prompt #{n}")

      assert {:ok, compacted} = Session.compact(session)
      assert compacted.summary == "a summary"

      assert Enum.any?(Session.snapshot(session).entries, &(&1.type == :compaction))
    end

    test "a conversation too short to be worth cutting says so rather than pretending",
         context do
      {session, _provider} = start_compacting(context, [answer("ok", 10)])

      say(session, "hello")

      assert {:error, :nothing_to_do} = Session.compact(session)
    end

    test "is refused while the session is busy", context do
      owner = self()

      {session, _provider} =
        start_compacting(context, [
          fn _request ->
            send(owner, {:provider_waiting, self()})

            receive do
              :release -> [{:text_delta, "thinking"}, {:done, :stop}]
            end
          end
        ])

      :ok = Session.prompt(session, "hello")
      assert_receive {:provider_waiting, provider_task}

      # Hold the request so this actually tests busy refusal, regardless of
      # whether a fast scripted answer could otherwise finish before compact.
      assert {:error, :busy} = Session.compact(session)

      send(provider_task, :release)
      id = Session.id(session)
      assert_receive {:lemieux, ^id, {:finished, :stop}}
    end
  end
end
