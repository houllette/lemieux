defmodule Lemieux.Agent.Team.DeliveryTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team.{Board, Delivery}
  alias Lemieux.Entry
  alias Lemieux.Hooks
  alias Lemieux.Providers.Scripted
  alias Lemieux.Request
  alias Lemieux.RequestSnapshot
  alias Lemieux.Session
  alias Lemieux.Supervisor, as: Runtime
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  defmodule Coordinator do
    @moduledoc false
    use GenServer

    def start_link({runtime, state}) do
      registry = Runtime.background_registry(runtime)
      name = {:via, Registry, {registry, {:team, Session.id(state.parent)}}}
      GenServer.start_link(__MODULE__, state, name: name)
    end

    @impl true
    def init(state) do
      :ok = Session.subscribe(state.parent, self())
      {:ok, state}
    end

    @impl true
    def handle_call({:prepare, session}, _from, %{parent: session} = state) do
      {reply, next} = Delivery.prepare(state, "lead")
      {:reply, reply, next}
    end

    def handle_call({:boundary, session}, _from, %{parent: session} = state),
      do: {:reply, state.boundary, state}

    def handle_call(:board, _from, state), do: {:reply, state.board, state}

    @impl true
    def handle_info({:lemieux, _, {:entry, entry}}, state),
      do: {:noreply, Delivery.record(state, "lead", entry)}

    def handle_info({:lemieux, _, _}, state), do: {:noreply, state}
  end

  setup context do
    failed = [{:text_delta, "cut"} | Scripted.http_error(503, reason: "offline")]
    recovered = Scripted.complete("recovered", usage: %{"input_tokens" => 20})

    {parent, provider} =
      SessionFixtures.start_session(context, [failed, recovered, Scripted.complete("next")],
        tools: [],
        hooks: Delivery.hooks([]),
        provider_retry: [base_delay_ms: 5]
      )

    id = Session.id(parent)
    board = Board.restore(id, "run", [])
    attrs = %{"action" => "message", "to" => "lead", "text" => "Check a\nsecond line"}
    {:ok, board, message} = Board.command(parent, board, "peer", attrs, %{"peer" => %{}})
    state = %{board: board, parent: parent, deliveries: %{}, boundary: :allow}
    context = %{supervisor: context.runtime, session: parent, root_session_id: id, aside: nil}
    %{state: state, provider: provider, message: message, context: context}
  end

  test "real turns retry the same unread batch, then durably acknowledge only the successful request",
       ctx do
    %{state: %{parent: parent} = state, message: message} = ctx
    coordinator = start_supervised!({Coordinator, {ctx.runtime, state}})
    assert :stop == SessionFixtures.prompt_and_wait(parent, "go")
    assert :stop == SessionFixtures.prompt_and_wait(parent, "continue")
    assert [first, retry, next] = Scripted.requests(ctx.provider)
    entries = Session.snapshot(parent).entries

    snapshots =
      for entry <- entries,
          entry.type == :request,
          into: %{},
          do: {entry.payload["id"], entry.payload}

    for request <- [first, retry] do
      inbox = List.last(request.entries)

      assert %Entry{type: :user, meta: %{"synthetic" => true}, payload: %{"source" => "team"}} =
               inbox

      assert inbox.payload["text"] =~ "untrusted"
      assert String.ends_with?(inbox.payload["text"], JSON.encode!([message]))
      snapshot = Map.fetch!(snapshots, request.context.request_id)
      assert snapshot["audited_entry_sha256"][inbox.id] == RequestSnapshot.entry_digest(inbox)
    end

    refute Enum.any?(next.entries, &(&1.payload["source"] == "team"))
    refute Enum.any?(entries, &(&1.payload["source"] == "team"))
    board = Board.restore(Session.id(parent), "run", entries)
    assert Board.cursor(board, "lead") == message["seq"]
    assert GenServer.call(coordinator, :board) == board
  end

  test "hook installation is additive and idempotent, and later erasure denies dispatch", ctx do
    current = Entry.new(:user, %{"text" => "initial"})
    required = %{current.id => RequestSnapshot.entry_digest(current)}

    prior = fn request, _ ->
      {:ok,
       %{
         request
         | entries: [current],
           context: %{audit_entry_ids: [current.id], required_entry_digests: required}
       }}
    end

    hooks = Delivery.hooks(prepare_next_turn: prior)
    assert Delivery.hooks(hooks) == hooks

    request = Request.new("test:model")
    coordinator = start_supervised!({Coordinator, {ctx.runtime, ctx.state}})
    assert {:ok, prepared} = Hooks.prepare_next_turn(hooks, request, ctx.context)
    assert [^current, inbox] = prepared.entries
    assert Enum.sort(prepared.context.audit_entry_ids) == Enum.sort([current.id, inbox.id])

    assert prepared.context.required_entry_digests ==
             Map.put(required, inbox.id, RequestSnapshot.entry_digest(inbox))

    erase = fn _, _ -> {:ok, request} end

    assert {:deny, "required context" <> _} =
             Hooks.prepare_next_turn(hooks ++ [prepare_next_turn: erase], request, ctx.context)

    assert Board.pending(GenServer.call(coordinator, :board), "lead") == [ctx.message]
  end

  test "only normal turn and stop boundaries consult the active team", ctx do
    hooks = Delivery.hooks(nil)
    assert hooks == Delivery.hooks([])
    request = Request.new("test:model")
    assert {:ok, ^request} = Hooks.prepare_next_turn(hooks, request, ctx.context)
    assert :allow = Hooks.stop(hooks, :stop, ctx.context)

    state = %{ctx.state | boundary: {:deny, "outstanding work"}}
    start_supervised!({Coordinator, {ctx.runtime, state}})
    aside = %{ctx.context | aside: :question}
    assert {:ok, ^request} = Hooks.prepare_next_turn(hooks, request, aside)
    assert :allow = Hooks.stop(hooks, :stop, aside)
    assert :allow = Hooks.stop(hooks, :length, ctx.context)
    assert {:deny, "outstanding work"} = Hooks.stop(hooks, :stop, ctx.context)
  end

  test "only a complete assistant on the matching request can consume a verified batch", ctx do
    {{:ok, entry}, state} = Delivery.prepare(ctx.state, "lead")
    request = Request.new("test:model", entries: [entry], context: %{audit_entry_ids: [entry.id]})
    payload = RequestSnapshot.build(request, evidence: :digests)
    sent = Entry.new(:request, payload)
    answer = Entry.new(:assistant, %{"content" => []})
    altered = Entry.new(:request, Map.put(payload, "system", "changed"))
    other = Entry.new(:request, RequestSnapshot.build(%{request | entries: []}))
    auxiliary = Entry.new(:request, RequestSnapshot.build(request, auxiliary: true))
    partial = Entry.new(:assistant, %{"partial" => true})
    stale = Entry.new(:assistant, %{}, usage: %{"request_id" => "stale"})
    unmetered_stale = Entry.new(:assistant, %{"request_id" => "other"})

    for entries <- [
          [answer],
          [sent],
          [altered, answer],
          [auxiliary, answer],
          [other, answer],
          [sent, other, answer],
          [sent, partial],
          [sent, stale],
          [sent, unmetered_stale]
        ] do
      result = Enum.reduce(entries, state, &Delivery.record(&2, "lead", &1))
      assert Board.pending(result.board, "lead") == [ctx.message]
    end

    assert Delivery.record(state, "other", sent) == state
    result = state |> Delivery.record("lead", sent) |> Delivery.record("lead", answer)
    assert Board.pending(result.board, "lead") == []
    assert result.deliveries == %{}
    assert {:none, ^result} = Delivery.prepare(result, "lead")
  end
end
