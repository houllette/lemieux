defmodule Lemieux.CLI.TimeLimitTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.{Options, Runtime}
  alias Lemieux.Clock.Manual
  alias Lemieux.Conversation.Doctor
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Tool
  alias LemieuxTest.{CLI, SessionFixtures}

  @moduletag :tmp_dir
  @now 1_900_000_000_000
  @base ~w(--config none --no-delegate --no-sandbox)
  @run ["run", "--bare", "--output-format", "json" | @base]

  setup ctx do
    clock = start_supervised!({Manual, now: @now})
    %{runtime: runtime, store: store} = SessionFixtures.runtime(ctx)
    %{clock: clock, supervisor: runtime, store: store}
  end

  defp host(ctx, provider) do
    [
      supervisor: ctx.supervisor,
      store: ctx.store,
      cwd: ctx.tmp_dir,
      provider: provider,
      provider_retry: false,
      clock: ctx.clock
    ]
  end

  defp start(ctx, provider, flags) do
    {:ok, options} = Options.parse(@base ++ flags, command: :tui)
    Runtime.start_session(options, host(ctx, provider))
  end

  defp run(ctx, provider, flags) do
    result = CLI.lmx(@run ++ flags, ctx, host(ctx, provider))
    {result.status, JSON.decode!(result.stdout)}
  end

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  test "time is opt-in, unit-bearing and independent of reasoning effort" do
    for command <- [:tui, :run, :explain] do
      assert {:ok, ordinary} = Options.parse(@base, command: command)
      refute Keyword.has_key?(Options.limits(ordinary), :time_limit_ms)

      for {duration, ms} <- [
            {"500ms", 500},
            {"90s", 90_000},
            {"15m", 900_000},
            {"24h", 86_400_000},
            {"1440h", 5_184_000_000}
          ] do
        assert {:ok, options} =
                 Options.parse(@base ++ ["--time-limit", duration], command: command)

        assert Options.limits(options)[:time_limit_ms] == ms
      end
    end

    for bad <- ["0ms", "45", "90ss", "1.5m", "1d", "999999999999999999h"] do
      assert {:error, reason} = Options.parse(["--time-limit", bad], command: :run)
      assert reason =~ "--time-limit"
    end
  end

  test "ordinary prompts do not expose a clock or a deadline", ctx do
    provider = Scripted.new([Scripted.complete("answer")])
    assert {:ok, session} = start(ctx, provider, ~w(--model test:model))
    assert {:ok, %{text: "answer"}} = Session.await(session, "go")
    assert [request] = Scripted.requests(provider)
    refute Enum.any?(request.tools, &(Tool.name(&1) == "curr_time"))
    refute request.system =~ "Client time limit"
    assert %{time_left_ms: nil} = Session.budget(session)
    refute Doctor.format(%{info: Session.info(session)}) =~ "time limit"
    GenServer.stop(session)
  end

  test "streaming and interactive diagnostics show the same absolute UTC cutoff", ctx do
    provider = Scripted.new([Scripted.complete("done")])

    result =
      CLI.lmx(
        ~w(run --bare --output-format stream-json --model test:model --time-limit 90s inspect) ++
          @base,
        ctx,
        host(ctx, provider)
      )

    assert :ok = result.status
    events = result.stdout |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
    cutoff = iso(@now + 90_000)
    assert [%{"type" => "session", "session_id" => id, "time_limit_at" => ^cutoff} | _] = events
    assert %{"type" => "result", "time_limit_at" => ^cutoff} = List.last(events)
    assert {:ok, session} = start(ctx, provider, ["--resume", id])
    report = Doctor.format(%{info: Session.info(session)})
    assert report =~ "time limit"
    assert report =~ cutoff
    GenServer.stop(session)
  end

  test "disabling budget guidance leaves the hard cutoff in force", ctx do
    config =
      LemieuxTest.Paths.private_file!(
        ctx.tmp_dir,
        "config.json",
        ~s({"disabled_extensions":["budget"]})
      )

    provider = Scripted.new([Scripted.complete("answer")])

    flags =
      ["--config", config] ++ ~w(--no-delegate --no-sandbox --time-limit 90s --model test:model)

    assert {:ok, options} = Options.parse(flags, command: :tui)
    assert {:ok, session} = Runtime.start_session(options, host(ctx, provider))
    assert {:ok, %{text: "answer"}} = Session.await(session, "go")
    assert [request] = Scripted.requests(provider)
    refute Enum.any?(request.tools, &(Tool.name(&1) == "curr_time"))
    refute request.system =~ "Client time limit"
    Manual.advance(ctx.clock, 90_000)
    assert {:error, :deadline_exceeded} = Session.await(session, "again")
    GenServer.stop(session)
  end

  test "the same cutoff survives a failed request, downtime and a headless retry", ctx do
    provider =
      Scripted.new([
        Scripted.tool_call("when", "curr_time", %{}),
        Scripted.error(:provider_unavailable),
        Scripted.complete("recovered")
      ])

    assert {{:error, _}, %{"session_id" => id}} =
             run(ctx, provider, ~w(--model test:model --time-limit 90s --max-requests 3 inspect))

    assert [initial, interrupted] = Scripted.requests(provider)
    assert initial.system =~ iso(@now + 90_000)
    assert interrupted.system =~ iso(@now + 90_000)
    assert Enum.any?(initial.tools, &(Tool.name(&1) == "curr_time"))
    Manual.advance(ctx.clock, 35_000)

    assert {:ok, %{"session_id" => ^id, "text" => "recovered"}} =
             run(ctx, provider, [
               "--resume",
               id,
               "--time-limit",
               "2h",
               "--max-requests",
               "25",
               "--retry"
             ])

    assert [_, _, replay] = Scripted.requests(provider)
    assert replay.system =~ iso(@now + 90_000)
    assert {:ok, entries} = Store.read(ctx.store, id)
    assert [%{payload: %{"text" => "inspect"}}] = Enum.filter(entries, &(&1.type == :user))
    assert [result] = Enum.filter(entries, &(&1.type == :tool_result))
    assert result.payload["output"] =~ iso(@now)
    assert length(Enum.filter(entries, &(&1.type == :request))) == 3

    assert {:ok, session} = start(ctx, provider, ["--resume", id])
    assert %{time_left_ms: 55_000, requests: 3, max_requests: 3} = Session.budget(session)
    assert {:ok, %{stop_reason: {:budget, %{kind: :requests}}}} = Session.await(session, "more")
    GenServer.stop(session)
    assert length(Scripted.requests(provider)) == 3
  end

  test "an expired resume spends nothing and reports a limit even with a new duration", ctx do
    provider = Scripted.new([Scripted.complete("ok"), Scripted.complete("late")])

    assert {:ok, %{"session_id" => id}} =
             run(ctx, provider, ~w(--model test:model --time-limit 90s hello))

    Manual.advance(ctx.clock, 93_000)

    cutoff = iso(@now + 90_000)

    assert {{:error, 4},
            %{
              "error" => %{"message" => message},
              "stop_reason" => "deadline_exceeded",
              "time_limit_at" => ^cutoff
            }} =
             run(ctx, provider, ["--resume", id, "--time-limit", "1h", "second"])

    assert message =~ "time limit"
    assert [_] = Scripted.requests(provider)
  end

  test "an active run ends with a time limit even while a provider is connected", ctx do
    observer = self()

    provider =
      Scripted.new([
        fn _ ->
          send(observer, :streaming)
          Scripted.delayed(:timer.minutes(1), Scripted.complete("late"))
        end
      ])

    run = Task.async(fn -> run(ctx, provider, ~w(--model test:model --time-limit 1m go)) end)
    assert_receive :streaming
    Manual.advance(ctx.clock, 60_000)

    assert {{:error, 4},
            %{"error" => %{"category" => "limit"}, "stop_reason" => "deadline_exceeded"}} =
             Task.await(run)
  end

  test "a failed attempt counts against the job cap even when retry asks for more", ctx do
    provider = Scripted.new([Scripted.error(:closed), Scripted.complete("extra")])

    assert {{:error, _}, %{"session_id" => id}} =
             run(ctx, provider, ~w(--model test:model --time-limit 1m --max-total-requests 1 go))

    assert {{:error, 4}, %{"stop_reason" => "budget"}} =
             run(ctx, provider, ["--resume", id, "--max-total-requests", "5", "--retry"])

    assert [_] = Scripted.requests(provider)
    assert {:ok, entries} = Store.read(ctx.store, id)
    assert [%{}] = Enum.filter(entries, &(&1.type == :request))
  end

  test "retry cannot restore the time spent offline", ctx do
    provider = Scripted.new([Scripted.error(:closed), Scripted.complete("extra")])

    assert {{:error, _}, %{"session_id" => id}} =
             run(ctx, provider, ~w(--model test:model --time-limit 1m go))

    Manual.advance(ctx.clock, 60_000)

    assert {{:error, 4}, %{"stop_reason" => "deadline_exceeded"}} =
             run(ctx, provider, ["--resume", id, "--retry"])

    assert [_] = Scripted.requests(provider)
  end

  test "retry is explicit and cannot add a prompt or repeat a successful response", ctx do
    provider = Scripted.new([Scripted.complete("done")])
    assert {:ok, %{"session_id" => id}} = run(ctx, provider, ~w(--model test:model inspect))

    for flags <- [["--retry"], ["--resume", id, "--retry", "again"], ["--resume", id, "--retry"]] do
      assert {{:error, 2}, %{"error" => %{"message" => message}}} = run(ctx, provider, flags)
      assert message =~ "retry"
    end

    assert [_] = Scripted.requests(provider)
  end
end
