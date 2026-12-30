defmodule Lemieux.CLI.DelegatedUsageTest do
  use ExUnit.Case, async: true

  import LemieuxTest.CLI, only: [lmx: 3]

  alias Lemieux.CLI.ProviderMux
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  @direct %{"input_tokens" => 10, "output_tokens" => 2, "cost_usd" => 0.125}
  @worker %{
    "input_tokens" => 7,
    "output_tokens" => 3,
    "cache_read_tokens" => 5,
    "cache_write_tokens" => 1,
    "cost_usd" => 0.25
  }

  setup ctx do
    config = Path.join(ctx.tmp_dir, "config.json")
    profile = %{"model" => "worker:small"}
    File.write!(config, JSON.encode!(%{"teams" => %{"profiles" => %{"researcher" => profile}}}))
    File.chmod!(config, 0o600)
    %{config: config, supervisor: ctx.runtime}
  end

  defp run(ctx, format, provider, flags, opts \\ []) do
    argv =
      ["run", "--config", ctx.config, "--no-sandbox", "--output-format", format] ++
        flags ++ ["Check the source"]

    result =
      lmx(argv, ctx, [provider: provider, terminal?: false, state_dir: ctx.tmp_dir] ++ opts)

    assert result.status == :ok, inspect(result)
    result
  end

  defp team(ctx, format, usage \\ @worker) do
    spawn = %{"action" => "spawn", "task" => "Review sources", "name" => "qa"}

    lead =
      Scripted.new([
        Scripted.tool_call("open", "team", spawn, usage: @direct),
        Scripted.tool_call("wait", "team", %{"action" => "wait"}, usage: @direct),
        Scripted.tool_call("again", "team", %{"action" => "status"}, usage: @direct),
        Scripted.complete("Verified", usage: @direct)
      ])

    peer =
      Scripted.new([
        Scripted.tool_call("check", "team", %{"action" => "status"}, usage: usage),
        Scripted.complete("Sources checked", usage: usage)
      ])

    provider = ProviderMux.new([{"worker", peer}], lead)
    result = run(ctx, format, provider, ~w(--team --model test:lead))
    assert length(Scripted.requests(lead)) == 4
    assert length(Scripted.requests(peer)) == 2
    result
  end

  defp result(run) do
    lines = run.stdout |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
    assert %{"type" => "result", "exit_status" => 0} = result = List.last(lines)
    assert [^result] = Enum.filter(lines, &(&1["type"] == "result"))
    result
  end

  test "a saved profile and --team-model leave a normal run with a single lead", ctx do
    lead = Scripted.new([Scripted.complete("Done", usage: @direct)])
    worker = Scripted.new([])
    provider = ProviderMux.new([{"worker", worker}], lead)

    result =
      run(ctx, "json", provider, ~w(--model test:lead --team-model worker:small)) |> result()

    assert result["text"] == "Done"
    assert [request] = Scripted.requests(lead)
    refute request.system =~ "Lead a team"
    refute Enum.any?(request.tools, &(Lemieux.Tool.name(&1) in ~w(team team_write)))
    assert Scripted.requests(worker) == []
  end

  test "JSON and stream results count each team request once even after repeated status", ctx do
    for format <- ~w(json stream-json) do
      result = team(ctx, format) |> result()
      assert result["text"] == "Verified"

      assert result["usage"] == %{
               "input_tokens" => 40,
               "output_tokens" => 8,
               "cache_read_tokens" => 0,
               "cache_write_tokens" => 0,
               "cost_usd" => 0.5
             }

      assert result["delegated_usage"] == %{
               "input_tokens" => 14,
               "output_tokens" => 6,
               "cache_read_tokens" => 10,
               "cache_write_tokens" => 2,
               "cost_usd" => 0.5
             }

      assert result["total_usage"] == %{
               "input_tokens" => 54,
               "output_tokens" => 14,
               "cache_read_tokens" => 10,
               "cache_write_tokens" => 2,
               "cost_usd" => 1.0
             }
    end
  end

  test "text keeps the answer on stdout and reports lead, delegated and total usage on stderr",
       ctx do
    run = team(ctx, "text")
    assert run.stdout == "Verified\n"
    assert run.stderr =~ "lmx: usage: 40 tokens in · 8 out · $0.5000"

    assert run.stderr =~
             "lmx: delegated usage: 14 tokens in (10 cache read, 2 cache write) · 6 out · $0.5000"

    assert run.stderr =~
             "lmx: total usage: 54 tokens in (10 cache read, 2 cache write) · 14 out · $1.0000"
  end

  test "a resumed prompt only reports the new prompt's usage", ctx do
    first = team(ctx, "json") |> result()
    provider = Scripted.new([Scripted.complete("Follow-up", usage: @direct)])
    second = run(ctx, "json", provider, ["--resume", first["session_id"]]) |> result()

    assert second["session_id"] == first["session_id"]
    assert second["usage"]["input_tokens"] == 10
    refute Map.has_key?(second, "delegated_usage")
    refute Map.has_key?(second, "total_usage")
  end

  test "an incomplete lead answer still accounts for completed child requests", ctx do
    spawn = %{"action" => "spawn", "task" => "Review sources", "name" => "qa"}

    lead =
      Scripted.new([
        Scripted.tool_call("open", "team", spawn, usage: @direct),
        Scripted.tool_call("wait", "team", %{"action" => "wait"}, usage: @direct),
        Scripted.complete("Partial", usage: @direct, finish_reason: :length),
        Scripted.complete("Still partial", usage: @direct, finish_reason: :length)
      ])

    peer = Scripted.new([Scripted.complete("Checked", usage: @worker)])
    provider = ProviderMux.new([{"worker", peer}], lead)

    argv =
      ~w(run --team --model test:lead --no-sandbox --output-format json --config) ++
        [ctx.config, "Go"]

    run = lmx(argv, ctx, provider: provider, terminal?: false, state_dir: ctx.tmp_dir)
    assert run.status == {:error, 1}
    result = JSON.decode!(run.stdout)
    assert result["stop_reason"] == "length"
    assert result["usage"]["input_tokens"] == 40
    assert result["delegated_usage"]["input_tokens"] == 7
    assert result["total_usage"]["input_tokens"] == 47
  end

  test "a scout result and the group receipt charge once and keep unknown costs unknown", ctx do
    task = %{"definition_id" => "repository-scout", "objective" => "Find source files"}

    lead =
      Scripted.new([
        Scripted.tool_call("scout", "subagents", %{"tasks" => [task]}, usage: @direct),
        Scripted.complete("Found", usage: @direct)
      ])

    answer =
      JSON.encode!(%{
        "answer" => "Found",
        "findings" => [],
        "artifacts" => [],
        "uncertainties" => [],
        "coverage" => %{"searched" => ["lib"], "skipped" => []}
      })

    scout = Scripted.new([Scripted.complete(answer, usage: %{@worker | "cost_usd" => nil})])

    result =
      run(ctx, "json", lead, ~w(--model test:lead),
        subagent_options: [providers: %{"repository-scout" => scout}]
      )
      |> result()

    assert [_] = Scripted.requests(scout)
    assert result["usage"]["cost_usd"] == 0.25

    assert %{"input_tokens" => 7, "output_tokens" => 3, "cost_usd" => nil} =
             result["delegated_usage"]

    assert %{"input_tokens" => 27, "output_tokens" => 7, "cost_usd" => nil} =
             result["total_usage"]
  end

  test "an interrupted lead includes the last in-flight member request in its receipt", ctx do
    owner = self()
    spawn = %{"action" => "spawn", "task" => "Review sources", "name" => "qa"}

    lead =
      Scripted.new([
        fn _ ->
          send(owner, :launching)
          Scripted.tool_call("open", "team", spawn, usage: @direct)
        end,
        fn _ ->
          send(owner, {:waiting, self()})

          receive do
            :finish -> Scripted.complete("Partial", usage: @direct, finish_reason: :length)
          after
            60_000 -> raise "lead was not released"
          end
        end,
        Scripted.complete("Still partial", usage: @direct, finish_reason: :length)
      ])

    peer =
      Scripted.new([
        Scripted.tool_call("check", "team", %{"action" => "status"}, usage: @worker),
        fn _ ->
          send(owner, {:in_flight, self()})
          Scripted.delayed(60_000, Scripted.complete("Too late", usage: @worker))
        end
      ])

    provider = ProviderMux.new([{"worker", peer}], lead)

    argv =
      ~w(run --team --model test:lead --no-sandbox --output-format json --config) ++
        [ctx.config, "Go"]

    task =
      Task.async(fn ->
        lmx(argv, ctx, provider: provider, terminal?: false, state_dir: ctx.tmp_dir)
      end)

    # Bound CLI startup and the child launch separately. Both requests
    # have to be in flight before we interrupt the lead.
    assert_receive :launching
    assert_receive {:waiting, lead_task}
    assert_receive {:in_flight, peer_task}
    monitor = Process.monitor(peer_task)
    send(lead_task, :finish)
    run = Task.await(task, :infinity)
    assert_receive {:DOWN, ^monitor, :process, ^peer_task, _}
    assert run.status == {:error, 1}
    result = JSON.decode!(run.stdout)
    assert result["stop_reason"] == "length"
    assert result["usage"]["input_tokens"] == 30

    assert %{
             "input_tokens" => 7,
             "usage_reported" => %{"input" => false, "output" => false},
             "cost_usd" => nil
           } = result["delegated_usage"]

    assert %{"input_tokens" => 37, "cost_usd" => nil} = result["total_usage"]
  end

  test "missing final lead usage cannot turn a measured member report into an exact total", ctx do
    spawn = %{"action" => "spawn", "task" => "Review sources", "name" => "qa"}

    lead =
      Scripted.new([
        Scripted.tool_call("open", "team", spawn, usage: @direct),
        Scripted.tool_call("wait", "team", %{"action" => "wait"}, usage: @direct),
        Scripted.complete("Verified")
      ])

    peer = Scripted.new([Scripted.complete("Checked", usage: @worker)])
    provider = ProviderMux.new([{"worker", peer}], lead)
    result = run(ctx, "json", provider, ~w(--team --model test:lead)) |> result()

    assert result["usage"]["input_tokens"] == 20
    assert result["delegated_usage"]["cost_usd"] == 0.25

    assert %{
             "input_tokens" => 27,
             "usage_reported" => %{"input" => false, "output" => false},
             "cost_usd" => nil
           } = result["total_usage"]
  end

  test "missing token meters and price estimates do not appear as exact charges", ctx do
    estimate = Map.put(@worker, "cost_basis", "api_equivalent")
    run = team(ctx, "text", estimate)
    assert run.stderr =~ "· 6 out · ~$0.5000"
    assert run.stderr =~ "· 14 out · ~$1.0000"

    missing = Map.delete(@worker, "input_tokens") |> Map.delete("cost_usd")
    run = team(ctx, "text", missing)
    assert run.stderr =~ "lmx: delegated usage: tokens unavailable · cost unknown"
    assert run.stderr =~ "lmx: total usage: tokens unavailable · cost unknown"
  end
end
