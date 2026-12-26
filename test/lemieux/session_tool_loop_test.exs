defmodule Lemieux.SessionToolLoopTest do
  use ExUnit.Case, async: true
  import LemieuxTest.SessionFixtures, only: [start_session: 3]

  alias Lemieux.Entry
  alias Lemieux.Providers.Scripted
  alias Lemieux.Request
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Tool.Descriptor
  alias Lemieux.Tool.Receipt
  alias Lemieux.Tool.Result, as: ToolResult

  @moduletag :tmp_dir
  setup {LemieuxTest.SessionFixtures, :runtime}

  describe "tool receipts" do
    defmodule Remote do
      @moduledoc false
      @behaviour Lemieux.Tool

      @impl Lemieux.Tool
      def name, do: "remote"
      @impl Lemieux.Tool
      def description, do: "Sends something that cannot be unsent."
      @impl Lemieux.Tool
      def schema, do: %{"type" => "object", "properties" => %{"do" => %{"type" => "string"}}}
      @impl Lemieux.Tool
      def metadata, do: %{"effects" => %{"class" => "external"}}

      @impl Lemieux.Tool
      def run(%{"do" => "crash"}, _context), do: raise("the wire dropped")

      def run(%{"do" => "receipt then crash"}, context) do
        :ok = Receipt.record(context, %{"id" => "msg_123"})
        raise("lost after sending")
      end

      def run(%{"do" => "receipt"}, context) do
        :ok = Receipt.record(context, %{"id" => "msg_123"})
        {:ok, "sent"}
      end

      def run(%{"do" => "hang"}, _context), do: receive(do: (:stop -> :ok))
    end

    defp remote(id, action), do: %{id: id, name: "remote", arguments: %{"do" => action}}

    defp remote_result(context, session) do
      assert {:ok, entries} = Store.read(context.store, Session.id(session))
      assert %Entry{payload: payload} = Enum.find(entries, &(&1.type == :tool_result))
      payload
    end

    @tag :capture_log
    test "a crash after an external effect is an unknown outcome, not a failure to repeat",
         context do
      {session, provider} =
        start_session(
          context,
          [[{:tool_call, remote("t1", "crash")}, {:done, :tool_calls}], [{:done, :stop}]],
          tools: [Remote]
        )

      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, _, {:finished, :stop}}

      payload = remote_result(context, session)
      assert payload["outcome"] == "unknown"
      assert payload["error"] == true
      assert payload["output"] =~ "the wire dropped"
      assert payload["output"] =~ "may have happened"
      assert payload["receipt"] == %{"lost" => "crashed"}

      # And that is what the model reads on the next request.
      assert [_first, %Request{entries: entries}] = Scripted.requests(provider)
      assert Enum.any?(entries, &(&1.type == :tool_result and &1.payload["outcome"] == "unknown"))
    end

    test "a receipt the tool recorded is announced and travels with its result", context do
      {session, _provider} =
        start_session(
          context,
          [[{:tool_call, remote("t1", "receipt")}, {:done, :tool_calls}], [{:done, :stop}]],
          tools: [Remote]
        )

      :ok = Session.prompt(session, "go")

      assert_receive {:lemieux, _,
                      {:tool_receipt,
                       %{call_id: "t1", name: "remote", receipt: %{"id" => "msg_123"}}}}

      assert_receive {:lemieux, _, {:finished, :stop}}

      payload = remote_result(context, session)
      assert payload["outcome"] == "success"
      assert payload["output"] == "sent"
      assert payload["receipt"] == %{"reported" => %{"id" => "msg_123"}}
    end

    @tag :capture_log
    test "a receipt survives the crash that followed it", context do
      {session, _provider} =
        start_session(
          context,
          [
            [{:tool_call, remote("t1", "receipt then crash")}, {:done, :tool_calls}],
            [{:done, :stop}]
          ],
          tools: [Remote]
        )

      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, _, {:finished, :stop}}

      payload = remote_result(context, session)
      assert payload["outcome"] == "unknown"
      assert payload["output"] =~ "lost after sending"
      assert payload["output"] =~ ~s({"id":"msg_123"})
      assert payload["receipt"] == %{"reported" => %{"id" => "msg_123"}, "lost" => "crashed"}
    end

    test "cancelling an external tool leaves its outcome unknown", context do
      {session, _provider} =
        start_session(
          context,
          [[{:tool_call, remote("t1", "hang")}, {:done, :tool_calls}]],
          tools: [Remote]
        )

      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, _, {:tool_call, %{id: "t1"}}}
      :ok = Session.cancel(session)
      assert_receive {:lemieux, _, {:finished, :cancelled}}

      payload = remote_result(context, session)
      assert payload["outcome"] == "unknown"
      assert payload["output"] =~ "cancelled before the tool completed"
      assert payload["output"] =~ "may have happened"
      assert payload["receipt"] == %{"lost" => "cancelled"}
    end

    # The transcript a dead process leaves behind: the model asked for a
    # tool and nothing answered. Before this, resuming it produced a request
    # every provider refuses.
    test "a call the session died before answering is answered as unknown on resume",
         context do
      id = Lemieux.ID.generate()

      :ok =
        Store.append(context.store, id, [
          Entry.new(:user, %{"text" => "send it"}),
          Entry.new(:assistant, %{
            "content" => [],
            "tool_calls" => [%{"id" => "t1", "name" => "remote", "arguments" => %{"do" => "x"}}]
          })
        ])

      provider = Scripted.new([[{:done, :stop}]])

      {:ok, resumed} =
        Lemieux.resume_session(
          supervisor: context.runtime,
          provider: provider,
          store: context.store,
          resume: id,
          subscriber: self(),
          tools: [Remote],
          model: "test:model"
        )

      :ok = Session.prompt(resumed, "again")
      assert_receive {:lemieux, ^id, {:finished, :stop}}

      assert [%Request{entries: sent}] = Scripted.requests(provider)
      types = Enum.map(sent, & &1.type)
      assert [:user, :assistant, :tool_result | _rest] = types
      assert %Entry{payload: payload} = Enum.find(sent, &(&1.type == :tool_result))
      assert payload["call_id"] == "t1"
      assert payload["outcome"] == "unknown"
      assert payload["output"] =~ "the session ended before this tool reported a result"
      assert payload["output"] =~ "may have happened"
      assert payload["receipt"] == %{"lost" => "session_ended"}

      # Answered once: a second resume finds nothing left to answer.
      assert {:ok, stored} = Store.read(context.store, id)
      assert Lemieux.Transcript.unanswered_calls(stored) == []
      assert Enum.count(stored, &(&1.type == :tool_result)) == 1
    end
  end

  describe "the tool loop" do
    defmodule Echo do
      @moduledoc false
      @behaviour Lemieux.Tool

      @impl Lemieux.Tool
      def name, do: "echo"
      @impl Lemieux.Tool
      def description, do: "Echoes what it is given."
      @impl Lemieux.Tool
      def schema, do: %{"type" => "object", "properties" => %{"say" => %{"type" => "string"}}}

      @impl Lemieux.Tool
      def run(%{"say" => "boom"}, _context), do: raise("the tool exploded")
      def run(%{"say" => "no"}, _context), do: {:error, "refused to say no"}
      def run(%{"say" => say}, _context), do: {:ok, "echo: #{say}"}
    end

    defmodule Rich do
      @moduledoc false
      @behaviour Lemieux.Tool

      @impl Lemieux.Tool
      def name, do: "rich"
      @impl Lemieux.Tool
      def description, do: "Returns a structured result."
      @impl Lemieux.Tool
      def schema, do: %{"type" => "object"}

      @impl Lemieux.Tool
      def run(_arguments, _context) do
        {:ok,
         ToolResult.new("two records",
           structured_content: %{"records" => [%{"id" => 1}, %{"id" => 2}]},
           content: [%{"type" => "resource_link", "uri" => "record://1"}],
           artifacts: [%{"uri" => "artifact://records.json"}],
           cost: %{"usd" => 0.02}
         )}
      end
    end

    defmodule Slow do
      @moduledoc false
      @behaviour Lemieux.Tool

      @impl Lemieux.Tool
      def name, do: "slow"
      @impl Lemieux.Tool
      def description, do: "Never finishes on its own."
      @impl Lemieux.Tool
      def schema, do: %{"type" => "object"}
      @impl Lemieux.Tool
      def run(_arguments, _context), do: receive(do: (:stop -> :ok))
    end

    defmodule ResourceTool do
      @moduledoc false
      defstruct [:name, :owner]

      def name(%__MODULE__{name: name}), do: name
      def description(%__MODULE__{name: name}), do: "Runs #{name}."
      def schema(%__MODULE__{}), do: %{"type" => "object"}

      def run(%__MODULE__{name: name, owner: owner}, _arguments, _context) do
        send(owner, {:resource_started, name, self()})

        receive do
          :release -> {:ok, "finished #{name}"}
        end
      end
    end

    defp call(id, say), do: %{id: id, name: "echo", arguments: %{"say" => say}}

    test "a tool_call is executed and the next request carries its result", context do
      {session, provider} =
        start_session(
          context,
          [
            [{:tool_call, call("t1", "hello")}, {:done, :tool_calls}],
            [{:text_delta, "it said hello"}, {:done, :stop}]
          ],
          tools: [Echo]
        )

      :ok = Session.prompt(session, "use the tool")
      assert_receive {:lemieux, _, {:finished, :stop}}

      assert [_first, %Request{entries: entries}] = Scripted.requests(provider)

      assert Enum.map(entries, & &1.type) == [
               :session,
               :user,
               :request,
               :assistant,
               :tool_result
             ]

      assert %Entry{type: :tool_result, payload: payload} = List.last(entries)
      assert payload["call_id"] == "t1"
      assert payload["name"] == "echo"
      assert payload["output"] == "echo: hello"
      assert payload["error"] == false
      assert is_integer(payload["duration_ms"])
      assert payload["duration_ms"] >= 0
    end

    test "the assistant entry records the calls it made", context do
      {session, _provider} =
        start_session(
          context,
          [[{:tool_call, call("t1", "hi")}, {:done, :tool_calls}], [{:done, :stop}]],
          tools: [Echo]
        )

      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, _, {:finished, :stop}}

      assert {:ok, entries} = Store.read(context.store, Session.id(session))
      assert %Entry{} = assistant = Enum.find(entries, &(&1.type == :assistant))

      assert assistant.payload["tool_calls"] == [
               %{"id" => "t1", "name" => "echo", "arguments" => %{"say" => "hi"}}
             ]
    end

    test "every call in a wave is answered before the next request", context do
      {session, provider} =
        start_session(
          context,
          [
            [
              {:tool_call, call("t1", "one")},
              {:tool_call, call("t2", "two")},
              {:tool_call, call("t3", "three")},
              {:done, :tool_calls}
            ],
            [{:done, :stop}]
          ],
          tools: [Echo]
        )

      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, _, {:finished, :stop}}

      assert [_first, %Request{entries: entries}] = Scripted.requests(provider)
      results = Enum.filter(entries, &(&1.type == :tool_result))

      # In call order, not completion order: a transcript that reorders them
      # stops matching the assistant turn that asked for them.
      assert Enum.map(results, & &1.payload["call_id"]) == ["t1", "t2", "t3"]

      assert Enum.map(results, & &1.payload["output"]) == [
               "echo: one",
               "echo: two",
               "echo: three"
             ]
    end

    test "a tool that returns an error is a result the model reads", context do
      {session, provider} =
        start_session(
          context,
          [[{:tool_call, call("t1", "no")}, {:done, :tool_calls}], [{:done, :stop}]],
          tools: [Echo]
        )

      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, _, {:finished, :stop}}

      assert [_first, %Request{entries: entries}] = Scripted.requests(provider)
      assert %Entry{payload: payload} = Enum.find(entries, &(&1.type == :tool_result))
      assert payload["output"] == "refused to say no"
      assert payload["error"] == true
    end

    test "a structured result is audited without changing the provider-facing text", context do
      {session, provider} =
        start_session(
          context,
          [
            [{:tool_call, %{id: "t1", name: "rich", arguments: %{}}}, {:done, :tool_calls}],
            [{:done, :stop}]
          ],
          tools: [Rich],
          hooks: [
            before_tool_call: fn _call, hook_context ->
              assert hook_context.tool_descriptor["identity"]["canonical_name"] == "host/rich"
              :allow
            end
          ]
        )

      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, _, {:finished, :stop}}

      assert [_first, %Request{entries: entries}] = Scripted.requests(provider)
      assert %Entry{payload: payload} = Enum.find(entries, &(&1.type == :tool_result))
      assert payload["output"] == "two records"
      assert payload["structured_content"]["records"] == [%{"id" => 1}, %{"id" => 2}]
      assert payload["content"] == [%{"type" => "resource_link", "uri" => "record://1"}]
      assert payload["artifacts"] == [%{"uri" => "artifact://records.json"}]
      assert payload["cost"] == %{"usd" => 0.02}
      assert payload["outcome"] == "success"
      assert byte_size(payload["descriptor_digest"]) == 64
    end

    test "the execution envelope stops a tool at its declared deadline", context do
      slow = Descriptor.new(Slow, runtime: %{"timeout_ms" => 20})

      {session, provider} =
        start_session(
          context,
          [
            [{:tool_call, %{id: "t1", name: "slow", arguments: %{}}}, {:done, :tool_calls}],
            [{:done, :stop}]
          ],
          tools: [slow]
        )

      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, _, {:finished, :stop}}

      assert [_first, %Request{entries: entries}] = Scripted.requests(provider)
      assert %Entry{payload: payload} = Enum.find(entries, &(&1.type == :tool_result))
      assert payload["error"] == true
      assert payload["outcome"] == "timeout"
      assert payload["output"] =~ "20ms deadline"
    end

    test "resource-keyed calls overlap across resources but serialize within one", context do
      resource = fn name, key ->
        Descriptor.new(%ResourceTool{name: name, owner: self()},
          identity: %{"namespace" => "test"},
          runtime: %{
            "timeout_ms" => 1_000,
            "concurrency" => %{"class" => "resource", "resource_key" => key}
          }
        )
      end

      calls = [
        {:tool_call, %{id: "t1", name: "alpha_one", arguments: %{}}},
        {:tool_call, %{id: "t2", name: "beta", arguments: %{}}},
        {:tool_call, %{id: "t3", name: "alpha_two", arguments: %{}}},
        {:done, :tool_calls}
      ]

      {session, _provider} =
        start_session(context, [calls, [{:done, :stop}]],
          tools: [
            resource.("alpha_one", "alpha"),
            resource.("beta", "beta"),
            resource.("alpha_two", "alpha")
          ]
        )

      :ok = Session.prompt(session, "go")
      assert_receive {:resource_started, "alpha_one", alpha_one}
      assert_receive {:resource_started, "beta", beta}
      refute_receive {:resource_started, "alpha_two", _pid}, 30

      send(alpha_one, :release)
      send(beta, :release)
      assert_receive {:resource_started, "alpha_two", alpha_two}
      send(alpha_two, :release)

      assert_receive {:lemieux, _, {:finished, :stop}}
    end

    @tag :capture_log
    test "a crashing tool becomes an error result and the session survives", context do
      {session, provider} =
        start_session(
          context,
          [[{:tool_call, call("t1", "boom")}, {:done, :tool_calls}], [{:done, :stop}]],
          tools: [Echo]
        )

      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, _, {:finished, :stop}}

      assert Process.alive?(session)

      assert [_first, %Request{entries: entries}] = Scripted.requests(provider)
      assert %Entry{payload: payload} = Enum.find(entries, &(&1.type == :tool_result))
      assert payload["error"] == true
      assert payload["output"] =~ "the tool exploded"
    end

    test "an unknown tool name is an error naming what is available", context do
      {session, provider} =
        start_session(
          context,
          [
            [{:tool_call, %{id: "t1", name: "nope", arguments: %{}}}, {:done, :tool_calls}],
            [{:done, :stop}]
          ],
          tools: [Echo]
        )

      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, _, {:finished, :stop}}

      assert [_first, %Request{entries: entries}] = Scripted.requests(provider)
      assert %Entry{payload: payload} = Enum.find(entries, &(&1.type == :tool_result))
      assert payload["output"] =~ "tool \"nope\" is not available in the current tool profile"
      assert payload["output"] =~ "Available tools: echo"
    end

    test "the session stays busy across the whole loop, then finishes once", context do
      {session, _provider} =
        start_session(
          context,
          [[{:tool_call, call("t1", "hi")}, {:done, :tool_calls}], [{:done, :stop}]],
          tools: [Echo]
        )

      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, _, {:finished, :stop}}
      refute_received {:lemieux, _, {:finished, _}}

      assert Session.snapshot(session).status == :idle
    end

    test "tools are offered to the provider on every request", context do
      {session, provider} = start_session(context, [[{:done, :stop}]], tools: [Echo])

      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, _, {:finished, :stop}}

      assert [%Request{tools: [Echo]}] = Scripted.requests(provider)
    end

    @tag :capture_log
    test "an ordinary tool's crash is still a crash, with nothing to reconcile", context do
      {session, _provider} =
        start_session(
          context,
          [[{:tool_call, call("t1", "boom")}, {:done, :tool_calls}], [{:done, :stop}]],
          tools: [Echo]
        )

      :ok = Session.prompt(session, "go")
      assert_receive {:lemieux, _, {:finished, :stop}}

      assert {:ok, entries} = Store.read(context.store, Session.id(session))
      assert %Entry{payload: payload} = Enum.find(entries, &(&1.type == :tool_result))
      assert payload["outcome"] == "crashed"
      refute Map.has_key?(payload, "receipt")
    end

    test "a runaway loop stops at max_turns rather than at the credit limit", context do
      # Asking for something *different* every turn, so this reaches the turn
      # bound rather than tripping the no-progress guard three rounds in. A
      # loop that keeps making new requests is the one max_turns is for; the
      # one that keeps making the same request is caught earlier and cheaper.
      forever = fn request ->
        [{:tool_call, call("t1", "again #{length(request.entries)}")}, {:done, :tool_calls}]
      end

      {session, provider} =
        start_session(context, List.duplicate(forever, 10), tools: [Echo], max_turns: 3)

      :ok = Session.prompt(session, "go")
      # Three requests and transcript writes can exceed ExUnit's one-second
      # mailbox default on a busy CI runner; the terminal reason is the gate.
      assert_receive {:lemieux, _, {:finished, :max_turns}}, 5_000

      assert length(Scripted.requests(provider)) == 3
      assert {:ok, entries} = Store.read(context.store, Session.id(session))

      assert %Entry{payload: %{"reason" => reason, "turns_taken" => 3, "max_turns" => 3}} =
               Enum.find(entries, &(&1.type == :error))

      assert reason =~ "3 turns"

      assert %Entry{type: :run_evidence, payload: %{"stop_reason" => "max_turns"}} =
               List.last(entries)
    end

    @tag :capture_log
    test "stopping at max_turns flushes internal diagnostics and drops queued follow-ups",
         context do
      gate = %ResourceTool{name: "gate", owner: self()}

      wave = [
        {:tool_call, call("t1", "boom")},
        {:tool_call, %{id: "t2", name: "gate", arguments: %{}}},
        {:done, :tool_calls}
      ]

      {session, _provider} =
        start_session(context, [wave], tools: [Echo, gate], max_turns: 1)

      id = Session.id(session)
      :ok = Session.prompt(session, "go")
      assert_receive {:resource_started, "gate", gate_pid}

      assert :ok = Session.follow_up(session, "do not leave queued")
      assert Session.info(session).queued_follow_ups == ["do not leave queued"]

      send(gate_pid, :release)
      assert_receive {:lemieux, ^id, {:finished, :max_turns}}

      assert Session.info(session).queued_follow_ups == []
      assert {:ok, entries} = Store.read(context.store, id)

      assert Enum.any?(entries, fn
               %Entry{
                 type: :extension_state,
                 payload: %{
                   "namespace" => "lemieux.errors",
                   "value" => %{"status" => "turn_summary", "count" => 1}
                 }
               } ->
                 true

               _entry ->
                 false
             end)
    end

    test "a larger explicit allowance lets a progressing assignment finish its edits",
         %{
           tmp_dir: tmp_dir
         } = context do
      steps = 1..16

      writes =
        Enum.map(steps, fn step ->
          Scripted.tool_call("write-#{step}", "write", %{
            "path" => "part-#{step}.txt",
            "content" => "Completed part #{step}\n"
          })
        end)

      {session, provider} =
        start_session(context, writes ++ [Scripted.complete("All parts written.")],
          cwd: tmp_dir,
          tools: [Lemieux.Tools.Write],
          max_turns: 17,
          max_requests: 17
        )

      assert {:ok, %{stop_reason: :stop, text: "All parts written."}} =
               Session.await(session, "Write all 16 parts.")

      assert %{turns_taken: 17, max_turns: 17, requests: 17, max_requests: 17} =
               Session.info(session)

      assert length(Scripted.requests(provider)) == 17

      for step <- steps do
        assert File.read!(Path.join(tmp_dir, "part-#{step}.txt")) == "Completed part #{step}\n"
      end
    end

    test "late required results survive the turn limit for an explicit continuation", context do
      {session, provider} =
        start_session(context, [Scripted.complete("Waiting for the result.")], max_turns: 1)

      assert {:ok, %{stop_reason: :stop}} = Session.await(session, "Start the work")
      id = Session.id(session)
      event = %{"id" => "background-1", "text" => "The job completed, count is 7."}
      opts = [follow_up: true, preserve_turns: true]
      assert :ok = Session.deliver_notification(session, event, opts)

      assert_receive {:lemieux, ^id,
                      {:entry,
                       %Entry{
                         type: :error,
                         payload: %{
                           "stop_reason" => "max_turns",
                           "follow_up_saved" => true,
                           "turns_taken" => 1,
                           "max_turns" => 1
                         }
                       }}}

      assert_receive {:lemieux, ^id, {:finished, :max_turns}}
      assert %{turns_taken: 1, max_turns: 1} = Session.info(session)
      assert :duplicate = Session.deliver_notification(session, event, opts)
      assert length(Scripted.requests(provider)) == 1
      GenServer.stop(session)

      provider =
        Scripted.new([
          Scripted.tool_call("t1", "echo", %{"text" => "verify"}),
          Scripted.complete("The count is 7.")
        ])

      assert {:ok, resumed} =
               Lemieux.resume_session(
                 supervisor: context.runtime,
                 store: context.store,
                 provider: provider,
                 resume: id,
                 tools: [Echo],
                 max_turns: 2
               )

      assert :duplicate = Session.deliver_notification(resumed, event, opts)

      assert {:ok, %{stop_reason: :stop, text: "The count is 7."}} =
               Session.await(resumed, "Finish using the recorded result")

      assert [request, _answer_request] = Scripted.requests(provider)

      assert [%{payload: %{"text" => "The job completed, count is 7."}}] =
               Enum.filter(request.entries, &(&1.payload["notification_id"] == event["id"]))
    end

    test "a new prompt gets a fresh turn budget", context do
      {session, _provider} =
        start_session(
          context,
          [
            [{:tool_call, call("t1", "hi")}, {:done, :tool_calls}],
            [{:done, :stop}],
            [{:tool_call, call("t2", "hi")}, {:done, :tool_calls}],
            [{:done, :stop}]
          ],
          tools: [Echo],
          max_turns: 2
        )

      :ok = Session.prompt(session, "first")
      assert_receive {:lemieux, _, {:finished, :stop}}
      :ok = Session.prompt(session, "second")
      assert_receive {:lemieux, _, {:finished, :stop}}
    end

    test "stops before a request whose estimate exceeds the remaining cost budget", context do
      {session, provider} =
        start_session(context, [[{:done, :stop}]],
          max_cost_usd: 1.0,
          estimated_cost_usd: 1.01
        )

      :ok = Session.prompt(session, "expensive")

      assert_receive {:lemieux, _, {:finished, {:budget, payload}}}
      assert payload == %{spent: 0.0, estimate: 1.01, cap: 1.0, model: "test:model"}

      assert Scripted.requests(provider) == []
      assert {:ok, entries} = Store.read(context.store, Session.id(session))

      assert %Entry{type: :error, payload: %{"reason" => reason}} =
               Enum.find(entries, &(&1.type == :error))

      assert reason =~ "before"

      assert %Entry{type: :run_evidence, payload: %{"outcome" => "budget_stopped"}} =
               List.last(entries)
    end

    test "includes measured earlier turns in the pre-request cost gate", context do
      first = [
        {:tool_call, call("t1", "hi")},
        {:usage, %{"input_tokens" => 10, "output_tokens" => 2, "total_cost" => 0.5}},
        {:done, :tool_calls}
      ]

      {session, provider} =
        start_session(context, [first, [{:done, :stop}]],
          tools: [Echo],
          max_cost_usd: 1.0,
          estimated_cost_usd: 0.6
        )

      :ok = Session.prompt(session, "work")

      assert_receive {:lemieux, _, {:finished, {:budget, %{spent: 0.5, estimate: 0.6, cap: 1.0}}}}

      assert length(Scripted.requests(provider)) == 1
    end

    test "unknown pricing stops instead of being treated as free", context do
      {session, provider} =
        start_session(context, [[{:done, :stop}]], max_cost_usd: 1.0)

      :ok = Session.prompt(session, "unpriced")

      assert_receive {:lemieux, _, {:finished, {:budget, payload}}}
      assert payload == %{spent: 0.0, estimate: nil, cap: 1.0, model: "test:model"}

      assert Scripted.requests(provider) == []

      # The stop names the model, so a person can tell the gate stopped the
      # session and which price is missing, not that the model failed.
      assert {:ok, entries} = Store.read(context.store, Session.id(session))

      assert %Entry{type: :error, payload: %{"reason" => reason}} =
               Enum.find(entries, &(&1.type == :error))

      assert reason =~ "cannot be estimated"
      assert reason =~ "no price is known for test:model"
    end

    test "missing usage makes later spend unknown", context do
      first = [{:tool_call, call("t1", "hi")}, {:done, :tool_calls}]

      {session, provider} =
        start_session(context, [first, [{:done, :stop}]],
          tools: [Echo],
          max_cost_usd: 1.0,
          estimated_cost_usd: 0.1
        )

      :ok = Session.prompt(session, "work")

      assert_receive {:lemieux, _, {:finished, {:budget, payload}}}
      assert payload == %{spent: nil, estimate: 0.1, cap: 1.0, model: "test:model"}
      assert length(Scripted.requests(provider)) == 1
    end
  end
end
