defmodule Lemieux.ConversationEventsTest do
  use ExUnit.Case, async: true

  alias Lemieux.Context
  alias Lemieux.Conversation
  alias Lemieux.Entry
  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Providers.Scripted
  alias ReqLLM.Error.API.Request

  defp conversation(fields \\ []) do
    struct!(Conversation.new(model: "test:model"), fields)
  end

  # The effects are the interface, so the tests read them rather than the
  # struct wherever both would do.
  defp effects(conversation, line), do: conversation |> Conversation.input(line) |> elem(1)
  defp said(effects), do: for({:say, text} <- effects, do: text) |> Enum.join("\n")

  describe "recovering from a provider failure" do
    test "/retry is an effect when idle and a refusal when busy" do
      assert [:retry] = effects(conversation(), "/retry")

      busy = %{conversation() | busy?: true}
      assert [{:say, "it is still running"}] = effects(busy, "/retry")
    end

    test "an automatic retry says what failed and how long the wait is" do
      [error: reason] = Scripted.http_error(503, reason: "gateway is restarting")

      retry = %{attempt: 1, max: 2, delay_ms: 2_000, category: :server, reason: reason}

      assert conversation() |> Conversation.event({:provider_retry, retry}) |> elem(1) |> said() ==
               "test returned HTTP 503: gateway is restarting · retrying in 2.0s (1/2)"

      limited = %{retry | category: :rate_limit, delay_ms: 30_000}

      assert conversation() |> Conversation.event({:provider_retry, limited}) |> elem(1) |> said() =~
               "test returned HTTP 503: gateway is restarting · retrying in 30.0s"
    end

    test "an Ixway HTTP error identifies the responding gateway rather than implying a local credential" do
      [error: reason] =
        Scripted.http_error(500, reason: "backend credentials are not configured")

      conversation = conversation(model: "ixway:gpt-6-luna")
      retry = %{attempt: 1, max: 2, delay_ms: 2_000, category: :server, reason: reason}

      assert conversation |> Conversation.event({:provider_retry, retry}) |> elem(1) |> said() ==
               "ixway returned HTTP 500: backend credentials are not configured · retrying in 2.0s (1/2)"

      assert conversation |> Conversation.event({:error, reason}) |> elem(1) |> said() ==
               "error: ixway returned HTTP 500: backend credentials are not configured · /retry to send the request again"
    end

    # The TUI's live row names the same wait, and used to keep its own copy of
    # these phrases. One table, read by both.
    test "the kind of failure is one vocabulary shared with the TUI" do
      assert Conversation.retry_kind(:rate_limit) == "rate limited"
      assert Conversation.retry_kind(:timeout) == "the provider went quiet"
      assert Conversation.retry_kind(:server) == "provider error"
      assert Conversation.retry_kind(nil) == "provider error"
    end

    test "an accepted retry is a turn in progress, and a refused one says why" do
      assert {%{busy?: true}, []} = Conversation.event(conversation(), {:retry_result, :ok})

      assert conversation()
             |> Conversation.event({:retry_result, {:error, :nothing_to_retry}})
             |> elem(1)
             |> said() == "nothing failed, so there is nothing to retry"
    end
  end

  describe "what the model is saying" do
    test "text arrives as a fragment, so it can be streamed rather than buffered" do
      assert {_conversation, effects} = Conversation.event(conversation(), {:text_delta, "hel"})

      assert effects == [{:write, "hel"}]
    end

    test "a tool call is announced with something of its arguments" do
      call = %{name: "read", arguments: %{"path" => "lib/lemieux.ex"}}

      assert conversation() |> Conversation.event({:tool_call, call}) |> elem(1) |> said() =~
               "read"
    end

    test "provider usage updates every current token class before the turn finishes" do
      usage = %{
        "input_tokens" => 110,
        "cache_read_tokens" => 100,
        "cache_write_tokens" => 20,
        "output_tokens" => 7,
        "input_includes_cached" => true
      }

      assert {updated, []} = Conversation.event(conversation(), {:usage, usage})
      assert updated.context.current == %{input: 0, cached: 100, cache_write: 20, output: 7}

      # The per-class split is `/context`'s now; the status line answers
      # where the window stands and what the session has been billed.
      assert Conversation.status(updated) =~ "127 tokens"
    end

    test "delegated usage contributes to total cost without replacing the parent's context" do
      direct = %{
        "input_tokens" => 10,
        "output_tokens" => 2,
        "cache_read_tokens" => 0,
        "cache_write_tokens" => 0,
        "cost_usd" => 0.01
      }

      delegated = %{
        "input_tokens" => 40,
        "output_tokens" => 5,
        "cache_read_tokens" => 3,
        "cache_write_tokens" => 0,
        "cost_usd" => 0.02
      }

      assert {parent, []} = Conversation.event(conversation(), {:usage, direct})

      assert {updated, []} =
               Conversation.event(
                 parent,
                 {:subagent, ["root", "child"], {:usage, delegated}}
               )

      assert updated.context.current.input == 10
      assert_in_delta updated.spent_usd, 0.03, 0.000_001
      assert_in_delta updated.delegated_spent_usd, 0.02, 0.000_001
      assert Conversation.status(updated) =~ "$0.0300 incl. $0.0200 delegated"

      # A fan-out's tokens are the parent's bill and never the parent's
      # window: they climb the session total while the children run, and the
      # position stays the parent's own last request.
      assert updated.context.delegated == %{input: 40, output: 5, cached: 3, cache_write: 0}
      assert updated.context.tokens == 12
      assert Lemieux.Context.cumulative(updated.context) == 48
      assert Conversation.status(updated) =~ "session 48 tok"
    end

    # A child reports usage per request, so several arrive before it finishes.
    # Waiting for the result envelope was the bug: a delegation's whole cost
    # appeared at the end, and a cancelled one never appeared at all.
    test "each delegated usage event adds to the running session total" do
      usage = fn tokens -> %{"input_tokens" => tokens, "output_tokens" => 0} end

      updated =
        Enum.reduce([100, 200, 300], conversation(), fn tokens, conversation ->
          {conversation, []} =
            Conversation.event(conversation, {:subagent, ["root", "a"], {:usage, usage.(tokens)}})

          conversation
        end)

      assert Lemieux.Context.delegated_tokens(updated.context) == 600
      assert Conversation.status(updated) =~ "session 600 tok"
    end

    test "unknown delegated cost still says the total includes delegated work" do
      usage = %{"input_tokens" => 10, "output_tokens" => 2, "cost_usd" => nil}

      assert {updated, []} =
               Conversation.event(
                 conversation(),
                 {:subagent, ["root", "child"], {:usage, usage}}
               )

      assert Conversation.status(updated) =~ "cost unmeasured incl. delegated"
    end

    test "an error is described rather than inspected" do
      event = {:error, {:missing_api_key, :openai, "OPENAI_API_KEY"}}

      said = conversation() |> Conversation.event(event) |> elem(1) |> said()

      assert said =~ "OPENAI_API_KEY"
      refute said =~ "{:missing_api_key"
    end
  end

  describe "configuration events" do
    test "a model change updates the title source and can report a new unknown window once" do
      conversation = conversation(noted_window?: true)

      assert {changed, effects} =
               Conversation.event(
                 conversation,
                 {:model_changed, "test:model", "openai:gpt-5"}
               )

      assert changed.model == "openai:gpt-5"
      refute changed.noted_window?
      assert said(effects) =~ "openai:gpt-5"
    end

    test "a reasoning effort change updates the status source" do
      assert {changed, effects} =
               Conversation.event(
                 conversation(reasoning_effort: "default"),
                 {:reasoning_effort_changed, "default", "high"}
               )

      assert changed.reasoning_effort == "high"
      assert said(effects) =~ "high"
    end

    test "a persisted tool result previews its outcome" do
      entry = %{
        type: :tool_result,
        payload: %{"name" => "bash", "output" => "compiled\nmore", "error" => false}
      }

      assert {_conversation, [{:say, preview}]} =
               Conversation.event(conversation(), {:entry, entry})

      assert preview =~ "✓ bash compiled …"
    end
  end

  describe "a question from the agent" do
    test "is shown, and marks the conversation as waiting for an answer" do
      question = %{call_id: "call-1", question: "teal or red?"}

      assert {asking, effects} = Conversation.event(conversation(), {:question, question})

      assert asking.asking == "call-1"
      assert said(effects) =~ "teal or red?"
      assert {:asked, question} in effects
    end
  end

  describe "the end of a turn" do
    test "reports idle once, and is ready for another line" do
      assert {done, effects} =
               Conversation.event(conversation(busy?: true), {:finished, :stop})

      refute done.busy?
      assert :ready in effects
      assert :idle in effects
    end

    test "a cancelled turn says so" do
      assert conversation(busy?: true)
             |> Conversation.event({:finished, :cancelled})
             |> elem(1)
             |> said() =~ "cancelled"
    end

    test "a turn the session stopped on its own says which bound it hit" do
      entry = %{
        type: :error,
        payload: %{
          "stop_reason" => "max_turns",
          "turns_taken" => 400,
          "max_turns" => 400,
          "follow_up_saved" => true
        }
      }

      {busy, effects} = Conversation.event(conversation(busy?: true), {:entry, entry})
      assert said(effects) =~ "Turn limit reached (400/400 model requests)"
      assert said(effects) =~ "Follow-up results are saved"
      assert said(effects) =~ "--max-turns"
      {done, effects} = Conversation.event(busy, {:finished, :max_turns})
      refute done.busy?
      refute said(effects) =~ "too many turns"

      cycle = %{
        entry
        | payload: %{
            "stop_reason" => "no_progress",
            "turns_taken" => 6,
            "max_turns" => 20,
            "reason" => "most of the last 6 calls repeated an earlier call"
          }
      }

      {_busy, effects} = Conversation.event(conversation(busy?: true), {:entry, cycle})
      assert said(effects) =~ "Progress guard stopped the turn (6/20 model requests)"
      assert said(effects) =~ "most of the last 6 calls repeated"
      refute said(effects) =~ "--max-turns"
    end

    test "an ordinary end of turn says nothing about why" do
      assert conversation(busy?: true)
             |> Conversation.event({:finished, :stop})
             |> elem(1)
             |> said() == ""
    end

    test "forgets a question the turn never got an answer to" do
      conversation = conversation(busy?: true, asking: "call-1")

      assert {done, _effects} = Conversation.event(conversation, {:finished, :stop})
      assert done.asking == nil
    end
  end

  describe "the context window" do
    test "subscription comparisons remain labelled live, delegated and after restoration" do
      usage = %{
        "input_tokens" => 100_000,
        "output_tokens" => 1_000,
        "cache_read_tokens" => 90_000,
        "cost_usd" => 0.01,
        "cost_basis" => "api_equivalent",
        "cost_reference" => "openai_codex:gpt-5.6"
      }

      {live, []} = Conversation.event(conversation(), {:usage, usage})
      assert Conversation.cost(live) == "API-equivalent estimate: $0.0100"
      assert Conversation.context_report(live) =~ "subscription fees and quota are separate"
      assert Conversation.context_report(live) =~ "openai_codex:gpt-5.6"
      {delegated, []} = Conversation.event(live, {:subagent, ["root", "child"], {:usage, usage}})
      assert Conversation.cost(delegated) == "API-equivalent estimate: $0.0200"

      restored =
        Conversation.restore_usage(conversation(), [Entry.new(:assistant, %{}, usage: usage)])

      assert restored.cost_bases == live.cost_bases

      {unknown, []} = Conversation.event(conversation(), {:usage, %{usage | "cost_usd" => nil}})
      assert Conversation.cost(unknown) == "API-equivalent estimate: unknown"
      refute Conversation.cost(unknown) =~ "$0"
      {mixed, []} = Conversation.event(live, {:usage, %{"cost_usd" => 0.02}})
      assert Conversation.cost(mixed) == "cost + API-equivalent estimate: $0.0300"
    end

    defp context(fields), do: struct!(%Context{measured?: true}, fields)

    test "is reported by /context whenever it is asked for" do
      conversation =
        conversation(
          context:
            context(
              tokens: 6_000,
              window: 10_000,
              fraction: 0.6,
              current: %{input: 1_000, cached: 4_000, cache_write: 500, output: 500},
              spent: %{
                input: 2_000,
                output: 500,
                cached: 4_000,
                cache_write: 500,
                requests: 1
              }
            )
        )

      said = conversation |> effects("/context") |> said()

      assert said =~ "6.0k/10.0k tokens (60%)"
      assert said =~ "Context window (last measured request)"
      assert said =~ "Uncached input   1.0k tokens"
      assert said =~ "Cache read       4.0k tokens"
      assert said =~ "Cache write      500 tokens"
      assert said =~ "Model output     500 tokens"
      assert said =~ "Available        4.0k tokens"
      assert said =~ "Session total"
      assert said =~ "Requests         1"
      assert said =~ "Cost             $0.0000"
    end

    test "does not claim free capacity when the current position is unmeasured or unknown" do
      unmeasured =
        conversation(
          context: %Context{
            spent: %{input: 100, output: 20, cached: 0, cache_write: 0, requests: 1}
          }
        )
        |> effects("/context")
        |> said()

      assert unmeasured =~ "Unmeasured — new session or just compacted"
      refute unmeasured =~ "Available"
      assert unmeasured =~ "Session total"

      unknown =
        conversation(
          context: %Context{
            measured?: true,
            tokens: 120,
            current: %{input: 100, output: 20, cached: 0, cache_write: 0}
          }
        )
        |> effects("/context")
        |> said()

      assert unknown =~ "Used             120 tokens"
      refute unknown =~ "Available"
    end

    # A session that will never fill its window should not have a token count
    # printed under every answer it gives, and one that is about to fill it
    # should not have to be asked.
    test "announces itself unasked once half of it is gone" do
      conversation = conversation(busy?: true, context: context(fraction: 0.6, window: 10_000))

      assert conversation |> Conversation.event({:finished, :stop}) |> elem(1) |> said() =~ "60%"
    end

    test "and stays out of the way while there is room" do
      conversation = conversation(busy?: true, context: context(fraction: 0.1, window: 10_000))

      refute conversation |> Conversation.event({:finished, :stop}) |> elem(1) |> said() =~
               "tokens"
    end
  end

  describe "a model nothing has published limits for" do
    # The session says this itself before its first request, and knows what
    # it is planning against; this is the note for a session that did not.
    # It used to claim the session "will not compact on its own", which the
    # fallback window made false.
    test "is called out once, naming the flag that fixes it" do
      unmeasured = %Context{measured?: true, window: nil, tokens: 10}

      assert {noted, effects} = Conversation.event(conversation(), {:context, unmeasured})

      said = said(effects)
      assert said =~ "nothing publishes test:model's context window"
      assert said =~ "--context-window"
      refute said =~ "will not compact"

      # Once, not once a turn.
      assert {_noted, again} = Conversation.event(noted, {:context, unmeasured})
      assert said(again) == ""
    end

    test "and a model with a known window is never mentioned" do
      known = %Context{measured?: true, window: 10_000, tokens: 10, fraction: 0.001}

      refute conversation() |> Conversation.event({:context, known}) |> elem(1) |> said() =~
               "context window"
    end
  end

  describe "provider failures" do
    test "present typed provider errors without leaking their struct representation" do
      [error: reason] = Scripted.http_error(500, reason: "provider unavailable")

      assert Conversation.describe(reason) == "provider unavailable"

      # And says how to undo the stop, because a provider failure is the
      # one kind that a retry can.
      assert conversation()
             |> Conversation.event({:error, reason})
             |> elem(1)
             |> said() ==
               "error: test returned HTTP 500: provider unavailable · /retry to send the request again"
    end
  end

  describe "describe/1 for a refused tool switch" do
    # What a person sees after typing `/elixir` on a host that shares one
    # session between people. Naming the tools was true and left them checking
    # the allowlist, which is the one setting that did not cause either
    # refusal.
    test "names the setting behind each refusal" do
      message =
        Conversation.describe(
          {:tools_disallowed, [{"elixir", :default_off_shared}, {"ask_user", :no_human_channel}]}
        )

      assert message =~ "does not authorize tools: elixir, ask_user"
      assert message =~ "elixir — off by default where one session is shared between people"
      assert message =~ "ask_user — it needs a channel to a person"
    end

    test "an allowlist that omits the tool says so" do
      message = Conversation.describe({:tools_disallowed, [{"write", :not_allowlisted}]})

      assert message =~ "does not authorize tool: write"
      assert message =~ "allowlist does not name it"
    end
  end

  describe "a compaction's sections" do
    test "are counted on the line that reports it, and absent when there were none" do
      sections = %{
        open_work: ["a", "b"],
        dependencies: [],
        decisions: ["c"],
        verification_debt: ["d"]
      }

      {_conversation, effects} =
        Conversation.event(
          conversation(),
          {:compacted, %{entries: [1, 2, 3], sections: sections}}
        )

      assert said(effects) =~ "3 entries"
      assert said(effects) =~ "open 2 · blocked 0 · decided 1 · unverified 1"

      {_conversation, effects} =
        Conversation.event(conversation(), {:compacted, %{entries: [1, 2, 3], sections: nil}})

      assert said(effects) =~ "3 entries"
      refute said(effects) =~ "open"
    end
  end

  describe "what a compaction says it bought" do
    # An entry count measures the transcript; the reason anybody compacts is
    # the window. Before this, the only way to find out what the cut had done
    # to it was to send another request and read the status line.
    test "the last request is labelled and the next request remains unknown" do
      {conversation, effects} =
        Conversation.event(
          conversation(),
          {:compacted,
           %{entries: [1, 2, 3], sections: nil, tokens: %{before: 128_400, after: 38_200}}}
        )

      assert said(effects) =~ "3 entries"
      assert said(effects) =~ "last request 128.4k tok"
      assert Conversation.status(conversation) =~ "context ?"
    end

    test "sections and the window both fit on it" do
      sections = %{open_work: ["a"], dependencies: [], decisions: [], verification_debt: []}

      {_conversation, effects} =
        Conversation.event(
          conversation(),
          {:compacted,
           %{entries: [1], sections: sections, tokens: %{before: 9_000, after: 2_000}}}
        )

      assert said(effects) =~ "last request 9.0k tok · open 1"
    end

    # A second compaction in a row has no measurement to report, and an
    # invented one would be worse than the entry count on its own.
    test "says nothing about the window when nothing measured it" do
      {_conversation, effects} =
        Conversation.event(
          conversation(),
          {:compacted, %{entries: [1, 2, 3], sections: nil, tokens: nil}}
        )

      assert said(effects) =~ "3 entries"
      refute said(effects) =~ "context"
    end
  end

  # A host's own command, and one that takes a built-in's name.
  describe "provider failures, worded by what a person can do" do
    defp failure_line(conversation \\ conversation(), reason),
      do: conversation |> Conversation.event({:error, reason}) |> elem(1) |> said()

    # req_llm's hint names every place a key may come from, in its own
    # vocabulary; the line names the variable, and never offers /retry.
    test "a missing key names the variable to set and offers /provider, not /retry" do
      hint =
        ":api_key option, config :req_llm, zai_coding_plan_api_key, or ZAI_API_KEY env var " <>
          "(.env via dotenvy)"

      line = failure_line({:missing_api_key, "zai_coding_plan", hint})

      assert line == "no API key for zai_coding_plan · set ZAI_API_KEY, or switch with /provider"
      refute line =~ "/retry"
    end

    test "a refused key says retrying will not help" do
      [error: reason] = Scripted.http_error(401, reason: "invalid x-api-key")

      line = failure_line(conversation(model: "anthropic:claude-sonnet-5"), reason)

      assert line =~ "anthropic refused the credentials"
      assert line =~ "retrying will not help"
      refute line =~ "/retry"
    end

    # An exhausted OpenAI quota arrives as a 429, which a rate-limit reading
    # would tell somebody to wait out.
    test "an exhausted quota is a billing problem even when it arrives as a 429" do
      [error: reason] =
        Scripted.http_error(429,
          reason: "You exceeded your current quota",
          provider_code: "insufficient_quota"
        )

      line = failure_line(conversation(model: "openai:gpt-5"), reason)

      assert line =~ "openai refused for billing or quota"
      assert line =~ "retrying will not help"
      refute line =~ "/retry"
    end

    # The session declines to retry exactly the failures
    # `Lemieux.Provider.Error.account?/1` names. The line must say so for the
    # same set, and offer /retry for every other one; a second list of codes
    # kept here once let the two disagree.
    test "retrying will not help is said exactly when the provider error is an account failure" do
      request = &Request.exception/1

      reasons = [
        request.(reason: "invalid x-api-key", status: 401),
        request.(reason: "payment required", status: 402),
        request.(reason: "forbidden", status: 403),
        request.(reason: "quota", status: 429, provider_code: "insufficient_quota"),
        request.(
          reason: "limit",
          status: 400,
          response_body: %{"error" => %{"type" => "billing_hard_limit_reached"}}
        ),
        request.(
          reason: "wrapped",
          status: 400,
          cause: request.(reason: "credit", status: 400, provider_code: "credit_balance_too_low")
        ),
        request.(reason: "slow down", status: 429),
        request.(reason: "overloaded", status: 529),
        request.(reason: "server error", status: 500),
        request.(reason: "too long", status: 400, provider_code: "context_length_exceeded")
      ]

      for reason <- reasons do
        line = failure_line(reason)
        account? = ProviderError.account?(reason)

        assert String.contains?(line, "retrying will not help") == account?,
               "#{inspect(reason.status)} #{inspect(reason.provider_code)}: #{line}"

        assert String.contains?(line, "/retry") == not account?,
               "#{inspect(reason.status)} #{inspect(reason.provider_code)}: #{line}"
      end

      assert Enum.count(reasons, &ProviderError.account?/1) == 6
    end

    # Sent again, a refusal on policy grounds is usually refused again, and
    # each attempt is another flagged request on the account (#32).
    test "a policy refusal says what to change, and does not offer /retry" do
      refusal = %Lemieux.Provider.Interrupted{
        provider: "openai_codex",
        detail: "This request was flagged.",
        code: "cyber_policy"
      }

      line = failure_line(conversation(model: "openai_codex:gpt-6.1-sol"), refusal)

      assert line =~ "openai_codex refused the request"
      assert line =~ "cyber_policy"
      assert line =~ "change the request"
      refute line =~ "/retry"
    end

    test "a rate limit says how long the provider asked for" do
      [error: reason] =
        Scripted.http_error(429, reason: "slow down", headers: [{"retry-after", "30"}])

      line = failure_line(reason)

      assert line =~ "rate limited"
      assert line =~ "/retry after 30.0s"
    end

    test "a conversation that no longer fits is told to compact before retrying" do
      [error: reason] =
        Scripted.http_error(400,
          reason: "maximum context length exceeded",
          provider_code: "context_length_exceeded"
        )

      assert failure_line(reason) =~ "/compact, then /retry"
    end

    test "an automatic retry after the answer started says the partial answer is kept" do
      [error: reason] = Scripted.http_error(529, reason: "overloaded")

      retry = %{
        attempt: 2,
        max: 5,
        delay_ms: 4_000,
        category: :server,
        reason: reason,
        after_output: true
      }

      line = conversation() |> Conversation.event({:provider_retry, retry}) |> elem(1) |> said()

      assert line =~ "retrying in 4.0s (2/5)"
      assert line =~ "the partial answer is kept"
    end

    test "a locked session says where it is open and what to delete if it is not" do
      holder = %{
        host: "laptop",
        os_pid: 4242,
        since: ~U[2026-09-28 20:00:00Z],
        path: "/tmp/sessions/abc.lock"
      }

      text = Conversation.describe({:session_locked, holder})

      assert text =~ "open in another lmx (pid 4242 on laptop since 2026-09-28 20:00 UTC)"
      assert text =~ "delete /tmp/sessions/abc.lock if that process is gone"
    end

    test "an unknown context window is said once, with the size the session assumed" do
      event = {:context_window_unknown, %{model: "local:thing", fallback: 128_000}}

      {noted, effects} = Conversation.event(conversation(), event)

      assert said(effects) =~ "nothing publishes local:thing's context window"
      assert said(effects) =~ "128.0k tokens"
      assert noted.noted_window?
    end
  end
end
