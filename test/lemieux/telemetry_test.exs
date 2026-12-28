defmodule Lemieux.TelemetryTest do
  use ExUnit.Case, async: true

  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Telemetry
  alias Lemieux.Testing
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir

  setup {SessionFixtures, :runtime}

  setup do
    handler = {__MODULE__, System.unique_integer([:positive])}

    :ok =
      :telemetry.attach_many(
        handler,
        Telemetry.events(),
        &__MODULE__.handle_event/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    :ok
  end

  def handle_event(event, measurements, metadata, owner) do
    send(owner, {:telemetry, event, measurements, metadata})
  end

  test "inference reports actual savings and skip reasons without paths or input", context do
    File.write!(
      Path.join(context.tmp_dir, "private.txt"),
      String.duplicate("private observation repeated many times\n", 280)
    )

    script = [
      Scripted.tool_call("read-1", "read", %{"path" => "private.txt"}),
      Scripted.complete("done")
    ]

    {:ok, harness} =
      Lemieux.Harness.assemble(
        Lemieux.Harness.new(tools: [Lemieux.Tools.Read]),
        [Lemieux.Extensions.SystemOne.Inference]
      )

    {session, _provider} =
      SessionFixtures.start_session(context, script,
        subscriber: nil,
        cwd: context.tmp_dir,
        harness: harness
      )

    id = Session.id(session)
    assert {:ok, _} = Session.await(session, "Explain the private source.")

    events =
      for {[:lemieux, :inference, :decision], measurements, meta} <-
            drain_telemetry(id),
          do: {measurements, meta}

    assert Enum.any?(events, &match?({_, %{outcome: :no_eligible_read}}, &1))

    assert [{%{source_bytes: source, view_bytes: view}, %{request_id: request}}] =
             Enum.filter(events, &match?({_, %{kind: :view, outcome: :applied}}, &1))

    assert source - view >= 2_000
    assert is_binary(request)
    refute inspect(events) =~ "private"
  end

  test "emits correlated redacted spans across a tool-using prompt", context do
    File.write!(Path.join(context.tmp_dir, "hello.txt"), "hello")

    script = [
      Scripted.tool_call("call-1", "read", %{"path" => "hello.txt"}),
      Scripted.complete("done", fragments: ["do", "ne"])
    ]

    {session, _provider} =
      SessionFixtures.start_session(context, script,
        subscriber: nil,
        cwd: context.tmp_dir,
        tools: [Lemieux.Tools.Read]
      )

    assert {:ok, %{stop_reason: :stop}} = Testing.prompt(session, "read the file")
    telemetry = drain_telemetry(Session.id(session))
    names = Enum.map(telemetry, &elem(&1, 0))
    assert [:lemieux, :session, :prompt, :start] in names
    assert [:lemieux, :session, :prompt, :stop] in names

    turns = for {[:lemieux, :turn, :start], _, meta} <- telemetry, do: meta.request_id
    assert [first, second] = turns
    assert is_binary(first) and is_binary(second) and first != second

    for event <- [
          [:lemieux, :turn, :stop],
          [:lemieux, :provider, :request, :start],
          [:lemieux, :provider, :request, :stop],
          [:lemieux, :provider_limiter, :wait, :start],
          [:lemieux, :provider_limiter, :wait, :stop]
        ] do
      assert for({^event, _, meta} <- telemetry, do: meta.request_id) == turns
    end

    deltas =
      for {[:lemieux, :provider, :first_delta], measurements, meta} <- telemetry do
        assert is_integer(measurements.duration) and measurements.duration >= 0
        assert is_binary(meta.entry_id)
        meta.request_id
      end

    assert deltas == turns

    calls = for {[:lemieux, :tool, :call, phase], _, meta} <- telemetry, do: {phase, meta.call_id}
    assert calls == [start: "call-1", stop: "call-1"]

    allowed = MapSet.new(Telemetry.metadata_keys())

    assert Enum.all?(telemetry, fn {_event, _measurements, metadata} ->
             MapSet.subset?(MapSet.new(Map.keys(metadata)), allowed)
           end)

    inspected = inspect(telemetry, limit: :infinity, printable_limit: :infinity)
    refute inspected =~ "read the file"
    refute inspected =~ "hello"
  end

  test "compaction and cancellation have harness-owned events", context do
    script =
      List.duplicate(Scripted.complete("ok"), 4) ++
        [Scripted.complete("summary"), Scripted.delayed(60_000, Scripted.complete("late"))]

    {session, _provider} =
      SessionFixtures.start_session(context, script,
        subscriber: nil,
        tools: []
      )

    for n <- 1..4 do
      assert {:ok, _result} = Testing.prompt(session, "prompt #{n}")
    end

    assert {:ok, _result} = Session.compact(session)
    id = Session.id(session)
    before_cancel = drain_telemetry(id)
    assert :ok = Session.prompt(session, "cancel this")

    assert_receive {:telemetry, [:lemieux, :provider, :request, :start], _,
                    %{session_id: ^id, kind: :turn}}

    assert :ok = Session.cancel(session)

    telemetry = before_cancel ++ drain_telemetry(id)
    names = Enum.map(telemetry, &elem(&1, 0))

    assert [:lemieux, :compaction, :start] in names
    assert [:lemieux, :compaction, :stop] in names
    assert [:lemieux, :session, :cancel] in names
  end

  # `:telemetry` handlers are global and this suite is `async: true`, so every
  # turn every other test runs arrives at this handler too. Matching on a
  # session id nothing else uses is what makes `assert_receive` wait for *this*
  # test's span instead of comparing somebody else's metadata against ours —
  # which is what it did, at whatever rate the scheduler happened to interleave
  # a `[:lemieux, :turn, :start]` from another file.
  test "the telemetry boundary drops arbitrary content and non-scalar metadata" do
    id = "session-#{System.unique_integer([:positive])}"

    started_at =
      Telemetry.start([:turn], %{
        session_id: id,
        prompt: "secret prompt",
        arguments: %{"token" => "secret"},
        model: "test:model"
      })

    Telemetry.stop([:turn], started_at, %{session_id: id, output: "secret output"})

    assert_receive {:telemetry, [:lemieux, :turn, :start], _, %{session_id: ^id} = metadata}
    assert metadata == %{session_id: id, model: "test:model"}

    assert_receive {:telemetry, [:lemieux, :turn, :stop], _, %{session_id: ^id} = metadata}
    assert metadata == %{session_id: id}
  end

  # The handler sees every concurrent session. Only this test's spans can
  # satisfy its assertions, including the wait before cancellation.
  defp drain_telemetry(id, events \\ []) do
    receive do
      {:telemetry, event, measurements, %{session_id: ^id} = metadata} ->
        drain_telemetry(id, [{event, measurements, metadata} | events])
    after
      0 -> Enum.reverse(events)
    end
  end
end
