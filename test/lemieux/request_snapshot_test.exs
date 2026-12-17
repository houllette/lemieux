defmodule Lemieux.RequestSnapshotTest do
  use ExUnit.Case, async: true

  alias Lemieux.Context.Forecast
  alias Lemieux.Entry
  alias Lemieux.Harness.Snapshot
  alias Lemieux.Provider.Admission
  alias Lemieux.Providers.Scripted
  alias Lemieux.Request
  alias Lemieux.RequestSnapshot
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.Tool.Descriptor

  @tag :tmp_dir
  test "forecast, snapshot and admission measure the whole dispatch just once", %{tmp_dir: dir} do
    runtime = Module.concat(__MODULE__, "Measure#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})
    provider = Scripted.new([Scripted.complete("done")])

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        store: JSONL.new(dir),
        provider: provider,
        model: "test:model",
        tools: [],
        params: [max_tokens: 123],
        context_window: 1_000_000
      )

    # The session forecasts and snapshots. Its supervised provider task
    # checks out the lease. Trace only arities and scalar values in this
    # runtime, so observing a large prompt never copies it into this process.
    Code.ensure_loaded!(Request)
    Code.ensure_loaded!(Admission)
    trace = :trace.session_create(__MODULE__, self(), [])
    supervisor = Process.whereis(Lemieux.Supervisor.task_supervisor(runtime))
    size = {Request, :input_bytes, 1}
    checkout = {Admission, :checkout, 4}

    try do
      :trace.process(trace, session, true, [:call, :arity])
      :trace.process(trace, supervisor, true, [:call, :arity, :set_on_spawn])
      :trace.function(trace, size, [{:_, [], [{:return_trace}]}], [:local])
      :trace.function(trace, checkout, [{[:_, :_, :_, :"$1"], [], [{:message, :"$1"}]}], [])

      assert {:ok, result} = Lemieux.Session.await(session, String.duplicate("x", 300_000))
      [snapshot] = for entry <- result.entries, entry.type == :request, do: entry.payload
      bytes = snapshot["input_bytes"]
      assert bytes > 300_000
      weight = bytes + 123

      ref = :trace.delivered(trace, :all)
      assert_receive {:trace_delivered, _, ^ref}
      assert_received {:trace, ^session, :return_from, ^size, ^bytes}
      assert_received {:trace, _, :call, ^checkout, ^weight}
      refute_received {:trace, _, :return_from, ^size, ^bytes}
    after
      :trace.session_destroy(trace)
    end
  end

  @tag :tmp_dir
  test "the harness, request and attribution share one descriptor per tool per dispatch", %{
    tmp_dir: dir
  } do
    runtime = Module.concat(__MODULE__, "Tools#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})
    provider = Scripted.new([Scripted.complete("first"), Scripted.complete("second")])
    tools = Lemieux.Tools.default()

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: provider,
        tools: tools,
        model: "test:model",
        store: JSONL.new(dir)
      )

    # Ensure startup work has finished before observing the two dispatches.
    assert Session.info(session).ready?
    trace = :trace.session_create(__MODULE__, self(), [])
    build = {Descriptor, :new, 2}

    try do
      :trace.process(trace, session, true, [:call, :arity])
      :trace.function(trace, build, true, [:local])

      for text <- ["one", "two"] do
        assert {:ok, result} = Session.await(session, text)
        [snapshot] = for %{type: :request, payload: payload} <- result.entries, do: payload

        [harness] =
          for %{type: :harness_snapshot, payload: payload} <- result.entries, do: payload

        assert :ok == RequestSnapshot.verify(snapshot)
        assert :ok == Snapshot.verify(harness)

        assert Enum.map(snapshot["catalog"]["tools"], & &1["descriptor"]) ==
                 Enum.map(harness["tools"]["descriptors"], & &1["descriptor"])

        ref = :trace.delivered(trace, session)
        assert_receive {:trace_delivered, _, ^ref}
        for _ <- tools, do: assert_received({:trace, ^session, :call, ^build})
        refute_received {:trace, ^session, :call, ^build}
      end

      assert Enum.map(Scripted.requests(provider), & &1.tools) == [tools, tools]
    after
      :trace.session_destroy(trace)
    end
  end

  test "a host rewrite with the same tool name keeps the visible schema and the catalog identity" do
    tool = Lemieux.Tools.Read
    replacement = Descriptor.new(tool, interface: %{description: "for one request"})
    request = Request.new("test:model", tools: [replacement])

    owner = %{
      "module" => "extension",
      "tool_ownership" => [%{"name" => "read", "digest" => replacement.digest}]
    }

    snapshot = RequestSnapshot.build(request, catalog: [tool], tool_owners: [owner])
    assert [%{"name" => "read", "description" => "for one request"}] = snapshot["tools"]
    assert [%{"enabled" => true, "descriptor" => descriptor}] = snapshot["catalog"]["tools"]
    assert descriptor["digest"] == Lemieux.Tool.descriptor(tool).digest
    assert descriptor["digest"] != replacement.digest
    assert [%{"name" => "read", "extension" => "extension"}] = snapshot["catalog"]["per_tool"]
  end

  test "a projection from another tool list cannot leak an old descriptor" do
    original = [Lemieux.Tools.Read]
    changed = [Descriptor.new(hd(original), policy: %{approval: "always"})]
    projection = Descriptor.project(original)
    request = Request.new("test:visible", tools: changed)
    opts = [id: "fixed", tool_projection: projection]
    assert RequestSnapshot.build(request, opts) == RequestSnapshot.build(request, id: "fixed")
    assert Snapshot.build(request, opts) == Snapshot.build(request, id: "fixed")
  end

  test "a dispatch measurement is reusable only for the same system, entries and tools" do
    prefix = Entry.new(:tool_result, %{"output" => String.duplicate("long prefix", 30_000)})
    prompt = Entry.new(:user, %{"text" => "task"})
    request = Request.new("test:model", entries: [prefix, prompt])
    measured = Request.measure_input(request)

    for final <- [
          request,
          %{request | system: "changed"},
          %{request | tools: [Lemieux.Tools.Read]},
          %{request | entries: [prefix, %{prompt | payload: %{"text" => "rewritten"}}]}
        ] do
      assert Request.input_bytes(final, measured) == Request.input_bytes(final)

      assert Forecast.input(final, [], measurement: measured) ==
               Forecast.input(final, [])

      assert RequestSnapshot.build(final, id: "dispatch", measurement: measured) ==
               RequestSnapshot.build(final, id: "dispatch")
    end
  end

  test "the dispatch snapshot identifies the final content of marked messages at every evidence level" do
    excerpt = Entry.new(:user, %{"text" => "mounted evidence"})
    transformed = %{excerpt | payload: %{"text" => "withheld by the host"}}
    prompt = Entry.new(:user, %{"text" => "task"})
    request = Request.new("test:model", entries: [prompt, transformed])

    refute Map.has_key?(RequestSnapshot.build(request), "audited_entry_sha256")

    for level <- [:full, :digests, :off] do
      marked = %{request | context: %{audit_entry_ids: [excerpt.id, "removed-message"]}}
      snapshot = RequestSnapshot.build(marked, evidence: level)

      assert snapshot["audited_entry_sha256"] == %{
               excerpt.id => RequestSnapshot.entry_digest(transformed)
             }

      refute snapshot["audited_entry_sha256"][excerpt.id] == RequestSnapshot.entry_digest(excerpt)
      assert :ok = RequestSnapshot.verify(snapshot)
    end
  end

  test "document inputs are auditable inline and omitted at digests level" do
    user = Entry.new(:user, %{"text" => "bounded private excerpt"})
    request = Request.new("test:model", entries: [user])
    full = RequestSnapshot.build(request, auxiliary: true)
    assert full["auxiliary"] == true

    assert [%{"id" => id, "payload" => %{"text" => "bounded private excerpt"}}] =
             full["auxiliary_entries"]

    assert id == user.id
    assert :ok = RequestSnapshot.verify(full)

    minimal = RequestSnapshot.build(request, auxiliary: true, evidence: :digests)
    refute Map.has_key?(minimal, "auxiliary_entries")
    assert minimal["auxiliary"] == true
    assert :ok = RequestSnapshot.verify(minimal)
  end

  test "captures the resolved provider-neutral request and redacts transport secrets" do
    user = Entry.new(:user, %{"text" => "fix it"})

    snapshot =
      RequestSnapshot.build(
        Request.new("test:model",
          system: "be useful",
          entries: [user],
          tools: [Lemieux.Tools.Read],
          params: [temperature: 0.2, api_key: "secret"],
          output_schema: [status: [type: :string, required: true]]
        ),
        id: "r1"
      )

    assert snapshot["id"] == "r1"
    assert snapshot["entry_ids"] == [user.id]
    assert snapshot["params"] == %{"api_key" => "[redacted]", "temperature" => 0.2}

    assert snapshot["output_schema"] == [
             ["status", [["type", "string"], ["required", true]]]
           ]

    assert [%{"name" => "read", "schema" => %{"type" => "object"}}] = snapshot["tools"]
    # The serialized schemas are measured and digested, not stored a third
    # time: they are the `tools` list, encoded.
    serialized = JSON.encode!(snapshot["tools"])
    refute Map.has_key?(snapshot["catalog"], "serialized")
    assert snapshot["catalog"]["bytes"] == byte_size(serialized)

    assert snapshot["catalog"]["sha256"] ==
             :crypto.hash(:sha256, serialized) |> Base.encode16(case: :lower)

    assert snapshot["catalog"]["model"] == "test:model"
    assert snapshot["catalog"]["tokenizer"] == nil
    assert snapshot["catalog"]["token_count"] == nil
    assert byte_size(snapshot["catalog"]["sha256"]) == 64

    assert [catalog_tool] = snapshot["catalog"]["tools"]
    assert catalog_tool["enabled"] == true
    assert catalog_tool["descriptor"]["identity"]["name"] == "read"
    assert byte_size(catalog_tool["descriptor"]["digest"]) == 64
    assert byte_size(snapshot["system_sha256"]) == 64
    assert byte_size(snapshot["sha256"]) == 64
    assert RequestSnapshot.verify(snapshot) == :ok

    assert snapshot |> Map.put("model", "tampered:model") |> RequestSnapshot.verify() ==
             {:error, :digest_mismatch}
  end

  test "the canonical digest stays equal when only the snapshot identity changes" do
    request = Request.new("test:model", entries: [Entry.new(:user, %{"text" => "hi"})])

    first = RequestSnapshot.build(request, id: "one")
    second = RequestSnapshot.build(request, id: "two")

    assert first["sha256"] == second["sha256"]
    assert Map.drop(first, ["id", "sha256"]) == Map.drop(second, ["id", "sha256"])
  end

  test "records enabled and disabled descriptors plus an exact host token measurement" do
    request = Request.new("test:model", tools: [Lemieux.Tools.Read])

    snapshot =
      RequestSnapshot.build(request,
        catalog: [Lemieux.Tools.Read, Lemieux.Tools.Write],
        tool_profile: %{"id" => "shared", "enabled_by" => %{"actor" => "admin"}},
        token_counter: fn "test:model", bytes ->
          assert is_binary(bytes)
          {:ok, "fixture-tokenizer", 123}
        end
      )

    assert snapshot["catalog"]["profile"]["id"] == "shared"
    assert snapshot["catalog"]["tokenizer"] == "fixture-tokenizer"
    assert snapshot["catalog"]["token_count"] == 123

    assert Enum.map(
             snapshot["catalog"]["tools"],
             &{&1["descriptor"]["identity"]["name"], &1["enabled"]}
           ) == [
             {"read", true},
             {"write", false}
           ]
  end
end
