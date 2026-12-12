defmodule Lemieux.Session.ExtensionUsageTest do
  use ExUnit.Case, async: true

  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir

  test "a paid extension checkpoint counts against the session budget after resume", %{
    tmp_dir: dir
  } do
    runtime = :"extension_usage_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    store = JSONL.new(dir)
    provider = Scripted.new([Scripted.complete("done")], estimated_cost_usd: 0.006)

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: provider,
        store: store,
        model: "test:model",
        max_cost_usd: 0.01,
        subscriber: self()
      )

    id = Session.id(session)

    usage = %{
      "model" => "local-scorer-1",
      "input_tokens" => 100,
      "output_tokens" => 2,
      "cost_usd" => 0.005,
      "source" => "systemone_compaction"
    }

    assert {:ok, %{revision: 1}} =
             Session.put_document(session, "systemone_compaction", 0, %{"attempts" => 1},
               usage: usage
             )

    assert_receive {:lemieux, ^id, {:usage, ^usage}}
    assert %{spent_usd: 0.005, max_cost_usd: 0.01} = Session.budget(session)
    assert Session.snapshot(session).usage.direct["input_tokens"] == 100
    refute Session.snapshot(session).context.measured?

    :ok = Session.prompt(session, "work")
    assert_receive {:lemieux, ^id, {:finished, {:budget, %{spent: 0.005}}}}
    assert Scripted.requests(provider) == []

    DynamicSupervisor.terminate_child(
      Lemieux.Supervisor.session_supervisor(runtime),
      session
    )

    {:ok, resumed} =
      Lemieux.resume_session(
        supervisor: runtime,
        provider: Scripted.new([]),
        store: store,
        resume: id,
        max_cost_usd: 0.01
      )

    assert %{spent_usd: 0.005, max_cost_usd: 0.01} = Session.budget(resumed)

    assert {:ok, %{revision: 1, value: %{"attempts" => 1}}} =
             Session.document(resumed, "systemone_compaction")
  end

  test "an interrupted charge blocks the next capped dispatch, including after recovery", %{
    tmp_dir: dir
  } do
    runtime = :"extension_pending_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    scripted = Scripted.new([Scripted.complete("must not run")], estimated_cost_usd: 0.01)

    opts = [
      supervisor: runtime,
      provider: scripted,
      store: JSONL.new(dir),
      model: "test:model",
      max_cost_usd: 0.10,
      subscriber: self()
    ]

    {:ok, session} = Lemieux.start_session(opts)
    id = Session.id(session)

    owner = self()

    {pid, ref} =
      spawn_monitor(fn ->
        send(owner, Session.put_document(session, "meter", 0, %{}, charge: {:reserve, 0.05}))
      end)

    assert_receive {:ok, %{revision: 1}}
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    assert Session.budget(session).spent_usd == nil
    assert {:error, _} = Session.put_document(session, "meter", 1, %{}, charge: :release)
    assert {:error, _} = Session.put_document(session, "other", 0, %{}, charge: {:reserve, 0.01})
    :ok = Session.prompt(session, "continue")
    assert_receive {:lemieux, ^id, {:finished, {:budget, %{spent: nil}}}}

    :ok =
      DynamicSupervisor.terminate_child(Lemieux.Supervisor.session_supervisor(runtime), session)

    {:ok, resumed} = Lemieux.resume_session(Keyword.put(opts, :resume, id))
    assert Session.snapshot(resumed).spent_usd == nil
    :ok = Session.prompt(resumed, "try again")
    assert_receive {:lemieux, ^id, {:finished, {:budget, %{spent: nil}}}}
    assert Scripted.requests(scripted) == []
  end

  test "a declined call releases its reservation and a stale writer settles exactly once", %{
    tmp_dir: dir
  } do
    runtime = :"extension_settle_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

    opts = [
      supervisor: runtime,
      provider: Scripted.new([]),
      store: JSONL.new(dir),
      model: "test:model",
      max_cost_usd: 1
    ]

    {:ok, session} = Lemieux.start_session(opts)
    id = Session.id(session)
    usage = %{"model" => "test", "input_tokens" => 4, "output_tokens" => 1, "cost_usd" => 0.03}

    for invalid <- [nil, -1, 1.01] do
      assert {:error, _} =
               Session.put_document(session, "meter", 0, %{}, charge: {:reserve, invalid})
    end

    assert {:ok, _} = Session.put_document(session, "meter", 0, %{}, charge: {:reserve, 0.2})
    assert {:ok, _} = Session.put_document(session, "meter", 1, %{}, charge: :release)
    assert Session.budget(session).spent_usd == 0
    assert {:ok, _} = Session.put_document(session, "meter", 2, %{}, charge: {:reserve, 0.2})
    assert {:ok, _} = Session.put_document(session, "meter", 3, %{"other" => true})

    assert {:error, {:conflict, 4}} =
             Session.put_document(session, "meter", 3, %{}, charge: :settle, usage: usage)

    assert {:error, :invalid_charge} =
             Session.put_document(session, "meter", 3, %{}, charge: :settle, usage: usage)

    assert Session.snapshot(session).usage.direct["input_tokens"] == 4
    assert Session.budget(session).spent_usd == 0.03

    :ok =
      DynamicSupervisor.terminate_child(Lemieux.Supervisor.session_supervisor(runtime), session)

    {:ok, resumed} = Lemieux.resume_session(Keyword.put(opts, :resume, id))
    assert Session.budget(resumed).spent_usd == 0.03
  end

  test "unknown external cost remains unknown, never zero", %{tmp_dir: dir} do
    runtime = :"extension_unknown_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: Scripted.new([]),
        store: JSONL.new(dir),
        model: "test:model",
        max_cost_usd: 1.0
      )

    usage = %{
      "model" => "local-scorer-1",
      "input_tokens" => 0,
      "output_tokens" => 0,
      "cost_usd" => nil
    }

    assert {:ok, _} = Session.put_document(session, "systemone_compaction", 0, %{}, usage: usage)
    assert Session.budget(session).spent_usd == nil
  end

  test "a stale document writer still records its paid external usage", %{tmp_dir: dir} do
    runtime = :"extension_conflict_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: Scripted.new([]),
        store: JSONL.new(dir),
        model: "test:model"
      )

    assert {:ok, %{revision: 1}} = Session.put_document(session, "judge", 0, %{"winner" => true})

    usage = %{
      "model" => "local-scorer-1",
      "input_tokens" => 12,
      "output_tokens" => 1,
      "cost_usd" => 0.001
    }

    assert {:error, {:conflict, 1}} =
             Session.put_document(session, "judge", 0, %{"winner" => false}, usage: usage)

    assert {:ok, %{revision: 1, value: %{"winner" => true}}} =
             Session.document(session, "judge")

    assert Session.budget(session).spent_usd == 0.001
    assert Session.snapshot(session).usage.direct["input_tokens"] == 12
  end
end
