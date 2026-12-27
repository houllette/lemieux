defmodule Lemieux.OpenTelemetryTest do
  use ExUnit.Case, async: false

  alias Lemieux.OpenTelemetry
  alias Lemieux.Providers.Scripted
  alias Lemieux.Request
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.Subagent
  alias Lemieux.Subagent.Definition
  alias Lemieux.Subagent.Task, as: SubagentTask
  alias Lemieux.Telemetry
  alias Lemieux.Testing

  @moduletag :tmp_dir

  defmodule FakeAdapter do
    @behaviour Lemieux.OpenTelemetry.Adapter

    @impl true
    def available?, do: true

    @impl true
    def current_context(config) do
      maybe_fail(config, :current_context)
      Process.get({__MODULE__, Keyword.fetch!(config, :handler_id)})
    end

    @impl true
    def start_span(name, kind, attributes, parent, config) do
      span = {:span, make_ref()}
      send(Keyword.fetch!(config, :owner), {:otel, :start, span, name, kind, attributes, parent})
      span
    end

    @impl true
    def activate_context(context, config) do
      maybe_fail(config, :activate_context)
      token = {:token, make_ref()}
      send(Keyword.fetch!(config, :owner), {:otel, :activate, context, token, self()})
      token
    end

    @impl true
    def detach_context(token, config) do
      maybe_fail(config, :detach_context)
      send(Keyword.fetch!(config, :owner), {:otel, :detach, token, self()})
      :ok
    end

    @impl true
    def set_attributes(span, attributes, config) do
      send(Keyword.fetch!(config, :owner), {:otel, :attributes, span, attributes})
      :ok
    end

    @impl true
    def add_event(span, name, attributes, config) do
      send(Keyword.fetch!(config, :owner), {:otel, :event, span, name, attributes})
      :ok
    end

    @impl true
    def set_status(span, status, config) do
      send(Keyword.fetch!(config, :owner), {:otel, :status, span, status})
      :ok
    end

    @impl true
    def end_span(span, config) do
      maybe_fail(config, :end_span)
      send(Keyword.fetch!(config, :owner), {:otel, :end, span})
      :ok
    end

    defp maybe_fail(config, operation) do
      if operation in Keyword.get(config, :fail, []), do: raise("exporter unavailable")
    end
  end

  defmodule UnavailableAdapter do
    @behaviour Lemieux.OpenTelemetry.Adapter

    @impl true
    def available?, do: false

    @impl true
    def current_context(_config), do: nil

    @impl true
    def start_span(_name, _kind, _attributes, _parent, _config), do: :unreachable

    @impl true
    def activate_context(_context, _config), do: :unreachable

    @impl true
    def detach_context(_token, _config), do: :ok

    @impl true
    def set_attributes(_span, _attributes, _config), do: :ok

    @impl true
    def add_event(_span, _name, _attributes, _config), do: :ok

    @impl true
    def set_status(_span, _status, _config), do: :ok

    @impl true
    def end_span(_span, _config), do: :ok
  end

  setup %{tmp_dir: tmp_dir} do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})

    handler = {__MODULE__, System.unique_integer([:positive])}
    on_exit(fn -> OpenTelemetry.detach(handler) end)

    %{handler: handler, runtime: runtime, store: JSONL.new(tmp_dir)}
  end

  test "standalone spans preserve the harness topology without content", context do
    :ok = attach(context)
    session_id = "session-standalone"
    request_id = "request-1"
    call_id = "call-1"
    bind_parent(context.handler, session_id, :host_workflow)

    prompt_started =
      Telemetry.start([:session, :prompt], %{
        session_id: session_id,
        root_session_id: session_id,
        provider: "anthropic",
        model: "anthropic:claude-sonnet-5",
        prompt: "do not export me"
      })

    assert_receive {:otel, :start, agent, "invoke_agent lemieux", :internal, agent_attrs,
                    :host_workflow}

    assert agent_attrs["ixway.span.kind"] == "agent"
    assert agent_attrs["gen_ai.operation.name"] == "invoke_agent"
    assert agent_attrs["gen_ai.conversation.id"] == session_id
    refute inspect(agent_attrs) =~ "do not export me"

    turn_started =
      Telemetry.start([:turn], %{
        session_id: session_id,
        root_session_id: session_id,
        request_id: request_id,
        provider: "anthropic",
        model: "anthropic:claude-sonnet-5"
      })

    assert_receive {:otel, :start, turn, "lemieux turn", :internal, turn_attrs, ^agent}
    assert turn_attrs["lemieux.request.id"] == request_id
    assert turn_attrs["ixway.span.kind"] == "custom"

    _tool_started =
      Telemetry.start([:tool, :call], %{
        session_id: session_id,
        root_session_id: session_id,
        tool_name: "read",
        call_id: call_id,
        arguments: %{"path" => "/secret/file"}
      })

    assert_receive {:otel, :start, tool, "execute_tool read", :internal, tool_attrs, ^agent}
    assert tool_attrs["ixway.span.kind"] == "tool"
    assert tool_attrs["gen_ai.tool.call.id"] == call_id
    refute inspect(tool_attrs) =~ "/secret/file"

    Telemetry.event(
      [:provider, :first_delta],
      %{duration: System.convert_time_unit(25, :millisecond, :native)},
      %{session_id: session_id, request_id: request_id}
    )

    assert_receive {:otel, :event, ^turn, "lemieux.provider.first_delta", first_delta}
    assert first_delta["lemieux.duration_ms"] == 25

    Telemetry.stop_ms(
      [:tool, :call],
      3,
      %{session_id: session_id, tool_name: "read", call_id: call_id, outcome: :ok}
    )

    assert_receive {:otel, :status, ^tool, :ok}
    assert_receive {:otel, :end, ^tool}

    Telemetry.stop([:turn], turn_started, %{
      session_id: session_id,
      request_id: request_id,
      outcome: :ok,
      stop_reason: :stop
    })

    assert_receive {:otel, :status, ^turn, :ok}
    assert_receive {:otel, :end, ^turn}

    Telemetry.stop([:session, :prompt], prompt_started, %{
      session_id: session_id,
      root_session_id: session_id,
      outcome: :ok,
      stop_reason: :stop
    })

    assert_receive {:otel, :status, ^agent, :ok}
    assert_receive {:otel, :end, ^agent}
  end

  test "embedded mode borrows the host agent span and only adds subagent spans", context do
    :ok = attach(context, agent_spans: :subagents, require_parent: true)
    root_id = "root-session"
    child_id = "child-session"
    bind_parent(context.handler, root_id, :host_agent)

    root_started =
      Telemetry.start([:session, :prompt], %{
        session_id: root_id,
        root_session_id: root_id,
        model: "test:model"
      })

    refute_receive {:otel, :start, _span, "invoke_agent lemieux", _kind, _attrs, _parent}

    bind_parent(context.handler, child_id, :delegate_tool)

    child_started =
      Telemetry.start([:session, :prompt], %{
        session_id: child_id,
        root_session_id: root_id,
        model: "test:model"
      })

    assert_receive {:otel, :start, child, "invoke_agent lemieux", :internal, child_attrs,
                    :delegate_tool}

    assert child_attrs["lemieux.agent.role"] == "subagent"

    root_tool_started =
      Telemetry.start([:tool, :call], %{
        session_id: root_id,
        root_session_id: root_id,
        tool_name: "read",
        call_id: "root-call"
      })

    assert_receive {:otel, :start, root_tool, "execute_tool read", :internal, _attrs, :host_agent}

    child_tool_started =
      Telemetry.start([:tool, :call], %{
        session_id: child_id,
        root_session_id: root_id,
        tool_name: "bash",
        call_id: "child-call"
      })

    assert_receive {:otel, :start, child_tool, "execute_tool bash", :internal, _attrs, ^child}

    stop_tool(root_id, "root-call", root_tool_started)
    stop_tool(child_id, "child-call", child_tool_started)

    Telemetry.stop([:session, :prompt], child_started, %{
      session_id: child_id,
      root_session_id: root_id,
      outcome: :ok
    })

    assert_receive {:otel, :end, ^child}

    Telemetry.stop([:session, :prompt], root_started, %{
      session_id: root_id,
      root_session_id: root_id,
      outcome: :ok
    })

    refute_receive {:otel, :end, :host_agent}
    assert_receive {:otel, :end, ^root_tool}
    assert_receive {:otel, :end, ^child_tool}
  end

  test "a session prompt captures and inherits the host process context", context do
    :ok = attach(context, agent_spans: :subagents, require_parent: true)
    Process.put({FakeAdapter, context.handler}, :host_agent)

    {:ok, session} =
      Lemieux.start_session(
        supervisor: context.runtime,
        provider: Scripted.new([Scripted.complete("done")]),
        store: context.store,
        model: "test:model",
        tools: []
      )

    assert {:ok, %{stop_reason: :stop}} = Testing.prompt(session, "secret prompt")

    refute_receive {:otel, :start, _span, "invoke_agent lemieux", _kind, _attrs, _parent}

    assert_receive {:otel, :start, turn, "lemieux turn", :internal, attributes, :host_agent}

    assert attributes["lemieux.model"] == "test:model"
    refute inspect(attributes) =~ "secret prompt"

    assert_receive {:otel, :activate, ^turn, token, provider_pid}
    assert provider_pid != self()
    assert_receive {:otel, :detach, ^token, ^provider_pid}
  end

  test "delegation carries the active tool context through its coordinator process", context do
    :ok = attach(context, agent_spans: :subagents, require_parent: true)
    Process.put({FakeAdapter, context.handler}, :delegate_tool)

    {:ok, parent} =
      Lemieux.start_session(
        supervisor: context.runtime,
        provider: Scripted.new([]),
        store: context.store,
        model: "test:parent",
        tools: []
      )

    definition =
      Definition.new(
        id: "scout",
        description: "Reads one subsystem",
        system_prompt: "Return evidence",
        model: "test:child",
        tools: [],
        max_cost_usd: 0.1
      )

    task = SubagentTask.new(objective: "Inspect telemetry propagation", snapshot: %{"v" => 1})
    child_provider = Scripted.new([Scripted.complete("no structured result")])

    assert {:ok, child_ref} =
             Subagent.spawn(parent, definition, task,
               max_cost_usd: 0.5,
               providers: %{"scout" => child_provider}
             )

    assert_receive {:otel, :start, child, "invoke_agent lemieux", :internal, attributes,
                    :delegate_tool}

    assert attributes["lemieux.agent.role"] == "subagent"
    assert attributes["lemieux.session.id"] == child_ref.id
    assert {:ok, _result} = Subagent.await(child_ref, 5_000)
    assert_receive {:otel, :end, ^child}
  end

  test "require_parent drops standalone traces instead of creating accidental roots", context do
    :ok = attach(context, require_parent: true)

    started =
      Telemetry.start([:session, :prompt], %{
        session_id: "unparented",
        root_session_id: "unparented",
        model: "test:model"
      })

    turn_started =
      Telemetry.start([:turn], %{
        session_id: "unparented",
        root_session_id: "unparented",
        request_id: "request",
        model: "test:model"
      })

    Telemetry.stop([:turn], turn_started, %{
      session_id: "unparented",
      request_id: "request",
      outcome: :ok
    })

    Telemetry.stop([:session, :prompt], started, %{
      session_id: "unparented",
      root_session_id: "unparented",
      outcome: :ok
    })

    refute_receive {:otel, _operation, _rest1, _rest2, _rest3, _rest4, _rest5}
    refute_receive {:otel, _operation, _rest1, _rest2, _rest3, _rest4}
    refute_receive {:otel, _operation, _rest1, _rest2, _rest3}
    refute_receive {:otel, _operation, _rest1, _rest2}
    refute_receive {:otel, _operation, _rest1}
  end

  test "provider trace propagation merges W3C headers without overriding host policy" do
    options = [
      propagate_trace_context: true,
      req_http_options: [
        receive_timeout: 1_000,
        headers: [{"TraceParent", "host-parent"}, {"x-ixway-key", "secret"}]
      ]
    ]

    injector = fn headers ->
      [{"traceparent", "generated-parent"}, {"tracestate", "ixway=value"} | headers]
    end

    propagated = OpenTelemetry.inject_req_options(options, injector)
    http_options = Keyword.fetch!(propagated, :req_http_options)

    assert http_options[:receive_timeout] == 1_000
    assert {"TraceParent", "host-parent"} in http_options[:headers]
    refute {"traceparent", "generated-parent"} in http_options[:headers]
    assert {"tracestate", "ixway=value"} in http_options[:headers]
    assert {"x-ixway-key", "secret"} in http_options[:headers]
    refute Keyword.has_key?(propagated, :propagate_trace_context)
  end

  test "trace propagation is inert by default and the private option never reaches ReqLLM" do
    options = [propagate_trace_context: false, max_tokens: 100]

    assert OpenTelemetry.inject_req_options(options, fn _headers ->
             flunk("the injector must not run")
           end) == [max_tokens: 100]
  end

  test "attachment fails locally when the host has no OpenTelemetry API", context do
    assert OpenTelemetry.attach(context.handler, adapter: UnavailableAdapter) ==
             {:error, :opentelemetry_unavailable}
  end

  test "an unavailable provider bridge rolls back attachment and a retry detaches both",
       context do
    assert [:lemieux, :session, :cancel] in OpenTelemetry.events()
    assert OpenTelemetry.available?(adapter: FakeAdapter)
    refute OpenTelemetry.available?(adapter: UnavailableAdapter)

    assert {:error, :opentelemetry_unavailable} =
             attach(context, req_llm: true, req_llm_options: [adapter: UnavailableAdapter])

    assert :ok = attach(context, req_llm: true, req_llm_options: [adapter: FakeAdapter])
    assert {:error, :already_exists} = attach(context)
    assert :ok = OpenTelemetry.detach(context.handler)
    assert :ok = attach(context, req_llm: true, req_llm_options: [adapter: FakeAdapter])
    assert :ok = OpenTelemetry.detach(context.handler)
  end

  test "invalid policy never installs a partial handler", context do
    for option <- [[agent_spans: :some], [require_parent: nil], [req_llm: :on]] do
      assert_raise ArgumentError, fn -> attach(context, option) end
    end

    assert :ok = attach(context)

    assert_raise ArgumentError, ~r/propagate_trace_context/, fn ->
      OpenTelemetry.inject_req_options(propagate_trace_context: :sometimes)
    end
  end

  test "map HTTP options keep existing trace headers and unrelated request settings" do
    options = [
      propagate_trace_context: true,
      req_http_options: %{
        headers: %{"TRACEPARENT" => "host"},
        receive_timeout: 50
      }
    ]

    result =
      OpenTelemetry.inject_req_options(options, fn [] ->
        %{"traceparent" => "provider", "tracestate" => "a=b"}
      end)

    assert [req_http_options: %{receive_timeout: 50, headers: headers}] = result
    assert Enum.sort(headers) == [{"TRACEPARENT", "host"}, {"tracestate", "a=b"}]
  end

  test "a cancelled prompt records the failed compaction and closes only its own spans",
       context do
    :ok = attach(context)
    meta = %{session_id: "a", root_session_id: "a", request_id: "r", kind: :compaction}
    Telemetry.start([:session, :prompt], meta)
    assert_receive {:otel, :start, prompt, "invoke_agent lemieux", _, _, nil}
    started = Telemetry.start([:compaction], meta)
    assert_receive {:otel, :start, compaction, "lemieux compaction", _, attrs, ^prompt}
    assert attrs["lemieux.compaction.kind"] == "compaction"
    Telemetry.event([:provider, :first_delta], %{}, meta)
    assert_receive {:otel, :event, ^compaction, "lemieux.provider.first_delta", %{}}
    Telemetry.stop([:compaction], started, Map.put(meta, :outcome, :error))
    assert_receive {:otel, :status, ^compaction, :error}
    assert_receive {:otel, :end, ^compaction}
    Telemetry.event([:session, :cancel], %{}, Map.put(meta, :stop_reason, :cancelled))

    assert_receive {:otel, :event, ^prompt, "lemieux.session.cancel",
                    %{"lemieux.stop_reason" => "cancelled"}}

    assert :ok = OpenTelemetry.drop_session("a")
    assert_receive {:otel, :end, ^prompt}
    Telemetry.event([:session, :cancel], %{}, meta)
    refute_received {:otel, :event, ^prompt, _, _}
    refute_received {:otel, :end, _}
  end

  test "session cleanup, expiry and detach never end borrowed context", context do
    :ok = attach(context)
    meta = %{session_id: "a", root_session_id: "a", request_id: "r"}
    Telemetry.start([:session, :prompt], meta)
    Telemetry.start([:turn], meta)
    assert_receive {:otel, :start, prompt, _, _, _, nil}
    assert_receive {:otel, :start, turn, _, _, _, ^prompt}
    :ok = OpenTelemetry.bind_prompt_parent("b", [{context.handler, :host}])
    assert 0 == OpenTelemetry.prune_stale_spans(context.handler, 60_000)
    assert :ok = OpenTelemetry.drop_session("a")
    assert_receive {:otel, :end, ^prompt}
    assert_receive {:otel, :end, ^turn}

    Telemetry.start([:session, :prompt], meta)
    assert_receive {:otel, :start, expired, _, _, _, nil}
    assert 2 == OpenTelemetry.prune_stale_spans(context.handler, 0)
    assert_receive {:otel, :end, ^expired}
    assert 0 == OpenTelemetry.prune_stale_spans(context.handler, 0)
    Telemetry.start([:session, :prompt], meta)
    assert_receive {:otel, :start, last, _, _, _, nil}
    assert :ok = OpenTelemetry.detach(context.handler)
    assert_receive {:otel, :end, ^last}
    refute_received {:otel, :end, _}
  end

  test "a failing exporter cannot suppress a host operation or retain stale spans", context do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        :ok = attach(context, fail: [:current_context, :activate_context, :end_span])
        assert OpenTelemetry.capture_contexts() == []
        meta = %{session_id: "broken", root_session_id: "broken", request_id: "r"}
        Telemetry.start([:session, :prompt], meta)
        Telemetry.start([:turn], meta)
        assert :called == OpenTelemetry.with_context("broken", :turn, "r", fn -> :called end)
        assert 2 == OpenTelemetry.prune_stale_spans(context.handler, 0)
        assert 0 == OpenTelemetry.prune_stale_spans(context.handler, 0)
      end)

    for operation <- ~w(current_context activate_context end_span) do
      assert log =~ "adapter #{operation} failed"
    end
  end

  test "a failed detach preserves the original exception", context do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        :ok = attach(context, fail: [:detach_context])
        meta = %{session_id: "broken", root_session_id: "broken", request_id: "r"}
        Telemetry.start([:session, :prompt], meta)
        Telemetry.start([:turn], meta)

        assert_raise RuntimeError, "host failure", fn ->
          OpenTelemetry.with_context("broken", :turn, "r", fn -> raise "host failure" end)
        end

        assert :ok = OpenTelemetry.detach(context.handler)
      end)

    assert log =~ "adapter detach_context failed"
  end

  test "attaching from a short-lived task preserves configs, span tracking and detach", context do
    owner = self()

    task =
      Task.async(fn ->
        OpenTelemetry.attach(context.handler,
          adapter: FakeAdapter,
          owner: owner,
          agent_spans: :subagents,
          require_parent: true
        )
      end)

    monitor = Process.monitor(task.pid)
    assert :ok = Task.await(task)
    assert_receive {:DOWN, ^monitor, :process, _, reason} when reason in [:normal, :noproc]

    Process.put({FakeAdapter, context.handler}, :host_agent)
    assert {context.handler, :host_agent} in OpenTelemetry.capture_contexts()

    {:ok, session} =
      Lemieux.start_session(
        supervisor: context.runtime,
        provider: Scripted.new([Scripted.complete("done")]),
        store: context.store,
        model: "test:model",
        tools: []
      )

    assert {:ok, %{stop_reason: :stop}} = Testing.prompt(session, "after task exit")
    assert_receive {:otel, :start, turn, "lemieux turn", :internal, _attrs, :host_agent}
    assert_receive {:otel, :activate, ^turn, token, provider_pid}
    assert_receive {:otel, :detach, ^token, ^provider_pid}
    assert :ok = OpenTelemetry.detach(context.handler)
    refute {context.handler, :host_agent} in OpenTelemetry.capture_contexts()
  end

  test "drop_session closes only the named session's spans without affecting other sessions",
       context do
    :ok = attach(context)
    meta_a = %{session_id: "sess-a", root_session_id: "sess-a", request_id: "req-a"}
    meta_b = %{session_id: "sess-b", root_session_id: "sess-b", request_id: "req-b"}

    Telemetry.start([:session, :prompt], meta_a)
    Telemetry.start([:turn], meta_a)
    Telemetry.start([:session, :prompt], meta_b)
    Telemetry.start([:turn], meta_b)

    assert_receive {:otel, :start, prompt_a, "invoke_agent lemieux", _, _, nil}
    assert_receive {:otel, :start, turn_a, "lemieux turn", _, _, ^prompt_a}
    assert_receive {:otel, :start, prompt_b, "invoke_agent lemieux", _, _, nil}
    assert_receive {:otel, :start, turn_b, "lemieux turn", _, _, ^prompt_b}

    assert :ok = OpenTelemetry.drop_session("sess-a")
    assert_receive {:otel, :end, ^prompt_a}
    assert_receive {:otel, :end, ^turn_a}
    refute_received {:otel, :end, ^prompt_b}
    refute_received {:otel, :end, ^turn_b}

    assert :ok == OpenTelemetry.with_context("sess-b", :turn, "req-b", fn -> :ok end)
    assert_receive {:otel, :activate, ^turn_b, token, _pid}
    assert_receive {:otel, :detach, ^token, _pid}
  end

  test "document requests inherit caller OTel context and active prompt context", context do
    :ok = attach(context, agent_spans: :subagents, require_parent: true)
    Process.put({FakeAdapter, context.handler}, :host_doc)

    {:ok, session} =
      Lemieux.start_session(
        supervisor: context.runtime,
        provider: Scripted.new([Scripted.complete("label text")]),
        store: context.store,
        model: "test:model",
        tools: []
      )

    assert {:ok, %{value: %{"text" => "label text"}}} =
             Session.generate_document(
               session,
               "label",
               0,
               Request.new("test:model"),
               fn {:ok, text} -> %{"text" => text} end
             )

    assert_receive {:otel, :activate, :host_doc, token, provider_pid}
    assert provider_pid != self()
    assert_receive {:otel, :detach, ^token, ^provider_pid}
    assert_receive {:otel, :event, :host_doc, "lemieux.provider.request", _attrs}
    refute_receive {:otel, :end, :host_doc}, 50

    # Active prompt fallback (used by CycleReview and stop-hook document requests).
    bind_parent(context.handler, "doc-prompt-session", :host_prompt)

    Telemetry.start([:session, :prompt], %{
      session_id: "doc-prompt-session",
      root_session_id: "doc-prompt-session",
      model: "test:model"
    })

    assert :ok ==
             OpenTelemetry.with_context("doc-prompt-session", :document, "doc-req-1", fn ->
               :ok
             end)

    assert_receive {:otel, :activate, :host_prompt, fallback_token, _pid}
    assert_receive {:otel, :detach, ^fallback_token, _pid}

    Telemetry.stop([:provider, :request], System.monotonic_time(), %{
      session_id: "doc-prompt-session",
      request_id: "doc-req-1",
      kind: :document,
      outcome: :ok
    })

    assert_receive {:otel, :event, :host_prompt, "lemieux.provider.request", _attrs}
  end

  defp attach(context, options \\ []) do
    OpenTelemetry.attach(
      context.handler,
      Keyword.merge([adapter: FakeAdapter, owner: self()], options)
    )
  end

  defp bind_parent(handler, session_id, parent) do
    Process.put({FakeAdapter, handler}, parent)
    OpenTelemetry.bind_prompt_parent(session_id, OpenTelemetry.capture_contexts())
  end

  defp stop_tool(session_id, call_id, started_at) do
    Telemetry.stop([:tool, :call], started_at, %{
      session_id: session_id,
      call_id: call_id,
      outcome: :ok
    })
  end
end
