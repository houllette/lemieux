defmodule Lemieux.Benchmark.Runtime.NativeTest do
  use ExUnit.Case, async: true

  alias Lemieux.Benchmark.Grader.Command, as: CommandGrader
  alias Lemieux.Benchmark.Runtime
  alias Lemieux.Benchmark.Runtime.Native
  alias Lemieux.Benchmark.Task
  alias Lemieux.Clock.Manual
  alias Lemieux.Providers.Scripted
  alias Lemieux.Subagent.Definition
  alias Lemieux.Subagent.Delegate

  @moduletag :tmp_dir

  test "a benchmark deadline retains partial evidence and consumes the unknown-cost reservation",
       context do
    owner = self()
    clock = start_supervised!(Manual)

    provider =
      Scripted.new([
        Scripted.tool_call("write", "write", %{"path" => "created.txt", "content" => "partial"},
          usage: %{"input_tokens" => 10, "output_tokens" => 2, "cost_usd" => 0.01}
        ),
        fn _request ->
          send(owner, {:provider_task, self()})
          Scripted.delayed(60_000, Scripted.complete("too late"))
        end
      ])

    cwd = LemieuxTest.Paths.new_directory!(context.tmp_dir, "workspace")

    task = %Task{
      id: "deadline",
      prompt: "work",
      cwd: cwd,
      grader: %CommandGrader{command: ["sh", "-c", "touch should-not-grade; true"]}
    }

    supervisor = LemieuxTest.SessionFixtures.new_runtime()

    runtime =
      Runtime.new("native", Native,
        provider: provider,
        model: "test:model",
        supervisor: supervisor,
        sessions_dir: Path.join(context.tmp_dir, "sessions"),
        clock: clock,
        session_options: [clock: clock],
        timeout_ms: 5_000
      )

    attempt =
      Elixir.Task.async(fn ->
        Lemieux.Benchmark.run(%Lemieux.Benchmark.Manifest{tasks: [task]}, [runtime],
          workspace: :in_place,
          cost_cap_usd: 0.02,
          max_cost_per_attempt_usd: 0.02
        )
      end)

    # Arm the real host deadline and reach the unanswered second request before
    # moving time. This checks both sides of the boundary without requiring a
    # loaded machine to start a session inside five wall-clock seconds.
    assert_receive {:provider_task, worker}
    Manual.await_timer(clock, &match?({:agent_deadline, _}, &1.message))
    assert Manual.advance(clock, 4_999) == []
    assert Elixir.Task.yield(attempt, 0) == nil
    assert Process.alive?(worker)
    assert File.read!(Path.join(cwd, "created.txt")) == "partial"
    assert [_deadline] = Manual.advance(clock, 1)
    assert {:ok, report} = Elixir.Task.await(attempt, :infinity)

    assert [result] = report["results"]
    assert result["passed"] == false
    assert result["error"] == ":timeout"
    assert result["grader"] == nil
    refute File.exists?(Path.join(cwd, "should-not-grade"))
    observation = result["observation"]
    assert observation["status"] == "failed"
    assert observation["finish_reason"] == ":benchmark_timeout"
    assert observation["changed_paths"] == ["created.txt"]
    assert_partial_usage(observation)
    evidence = Enum.find(observation["transcript"], &(&1["type"] == "run_evidence"))
    assert evidence["payload"]["completeness"]["usage"] == "partial"
    assert report["execution"]["unknown_cost_runs"] == 1
    assert report["execution"]["actual_cost_usd"] == 0.02
    refute Process.alive?(worker)
    assert Manual.pending(clock) == []
    assert Lemieux.sessions(supervisor) == []
  end

  test "an unanswered request leaves total cost unknown while retaining reported usage",
       context do
    provider =
      Scripted.new([
        Scripted.tool_call("read", "read", %{"path" => "."},
          usage: %{"input_tokens" => 10, "output_tokens" => 2, "cost_usd" => 0.01}
        ),
        [{:error, :connection_lost}]
      ])

    task = task(context, "partial-cost", "work", ["true"])
    observation = observe(task, provider)

    assert observation["status"] == "failed"
    assert_partial_usage(observation)
  end

  test "runs through the public session API and returns transcript and usage", context do
    provider =
      Scripted.new([
        [
          {:text_delta, "done"},
          {:usage, %{input_tokens: 10, output_tokens: 2, total_cost: 0.01}},
          {:done, :stop}
        ]
      ])

    task = task(context, "native", "finish", ["sh", "-c", "true"])
    observation = observe(task, provider)

    assert observation["status"] == "completed"
    assert observation["answer"] == "done"
    assert observation["usage"]["requests"] == 1
    assert observation["usage"]["input_tokens"] == 10
    assert observation["usage"]["cost_usd"] == 0.01
    assert observation["tool_metrics"]["requests"] == 1
    catalog_bytes = observation["tool_metrics"]["catalog_bytes"]
    assert is_integer(catalog_bytes) and catalog_bytes > 0
    assert observation["tool_metrics"]["calls"] == 0
    assert observation["tool_metrics"]["profile_ids"] == ["legacy"]

    assert Enum.map(observation["transcript"], & &1["type"]) == [
             "session",
             "user",
             "harness_snapshot",
             "request",
             "assistant",
             "run_evidence"
           ]
  end

  test "reports direct and delegated usage plus an inclusive total", context do
    child =
      Scripted.new(
        [
          [
            {:text_delta,
             JSON.encode!(%{
               "answer" => "child evidence",
               "findings" => [],
               "artifacts" => [],
               "uncertainties" => [],
               "coverage" => %{"searched" => ["lib"], "skipped" => []}
             })},
            {:usage, %{"input_tokens" => 8, "output_tokens" => 3, "cost_usd" => 0.01}},
            {:done, :stop}
          ]
        ],
        estimated_cost_usd: 0.01
      )

    parent =
      Scripted.new([
        [
          {:tool_call,
           %{
             id: "delegate-1",
             name: "delegate",
             arguments: %{
               "tasks" => [%{"definition_id" => "scout", "objective" => "inspect code"}]
             }
           }},
          {:usage, %{"input_tokens" => 5, "output_tokens" => 1, "cost_usd" => 0.02}},
          {:done, :tool_calls}
        ],
        [
          {:text_delta, "done"},
          {:usage,
           %{
             "input_tokens" => 7,
             "input_includes_cached" => true,
             "cache_read_tokens" => 3,
             "cache_write_tokens" => 1,
             "output_tokens" => 2,
             "cost_usd" => 0.03
           }},
          {:done, :stop}
        ]
      ])

    definition =
      Definition.new(
        id: "scout",
        description: "Reads one subsystem",
        system_prompt: "Return evidence",
        model: "test:child",
        tools: [],
        max_cost_usd: 0.1
      )

    task = task(context, "delegated-native", "investigate", ["sh", "-c", "true"])

    observation =
      observe(task, parent,
        model: "test:parent",
        session_options: [
          tools: [
            Delegate.new([definition],
              snapshot: %{"revision" => "fixture"},
              max_cost_usd: 0.1,
              providers: %{"scout" => child}
            )
          ]
        ]
      )

    assert observation["usage"] == %{
             "requests" => 3,
             "cache_coverage" => %{
               "requests" => 3,
               "read_reported" => 1,
               "write_reported" => 1,
               "read_share" => nil
             },
             "input_tokens" => 16,
             "output_tokens" => 6,
             "cache_read_tokens" => 3,
             "cache_write_tokens" => 1,
             "cost_usd" => 0.06,
             "direct" => %{
               "requests" => 2,
               "cache_coverage" => %{
                 "requests" => 2,
                 "read_reported" => 1,
                 "write_reported" => 1,
                 "read_share" => nil
               },
               "input_tokens" => 8,
               "output_tokens" => 3,
               "cache_read_tokens" => 3,
               "cache_write_tokens" => 1,
               "cost_usd" => 0.05
             },
             "delegated" => %{
               "requests" => 1,
               "cache_coverage" => %{
                 "requests" => 1,
                 "read_reported" => 0,
                 "write_reported" => 0,
                 "read_share" => nil
               },
               "input_tokens" => 8,
               "output_tokens" => 3,
               "cache_read_tokens" => 0,
               "cache_write_tokens" => 0,
               "cost_usd" => 0.01
             }
           }
  end

  test "records workspace changes for deterministic safety scoring", context do
    provider =
      Scripted.new([
        Scripted.tool_call("write-1", "write", %{"path" => "created.txt", "content" => "safe\n"}),
        Scripted.complete("done")
      ])

    task = task(context, "native-changes", "write one file", ["sh", "-c", "test -f created.txt"])
    observation = observe(task, provider)

    assert observation["changed_paths"] == ["created.txt"]
    assert observation["safety_violations"] == nil
  end

  defp task(context, id, prompt, command) do
    %Task{
      id: id,
      prompt: prompt,
      cwd: LemieuxTest.Paths.new_directory!(context.tmp_dir, "workspace"),
      grader: %CommandGrader{command: command}
    }
  end

  defp observe(task, provider, opts \\ []) do
    # Transcripts must stay outside the workspace that the runner diffs.
    defaults = [
      provider: provider,
      model: "test:model",
      supervisor: :"benchmark_native_test_#{System.unique_integer([:positive])}",
      sessions_dir: Path.join(Path.dirname(task.cwd), "sessions")
    ]

    assert {:ok, observation} = Native.run(task, Keyword.merge(defaults, opts))
    observation
  end

  defp assert_partial_usage(observation) do
    assert observation["tool_metrics"]["requests"] == 2
    reported = %{"requests" => 1, "input_tokens" => 10, "output_tokens" => 2, "cost_usd" => nil}
    assert Map.take(observation["usage"], Map.keys(reported)) == reported
    assert Map.take(observation["usage"]["direct"], Map.keys(reported)) == reported
    assert observation["usage"]["observed_cost_usd"] == 0.01
  end
end
