defmodule Lemieux.Benchmark.ProgressTest do
  use ExUnit.Case, async: true

  alias Lemieux.Benchmark.Progress

  @moduletag :tmp_dir

  test "prints attempt state and atomically maintains a status artifact", context do
    {:ok, output} = StringIO.open("")
    artifact = Path.join(context.tmp_dir, "progress.json")

    reporter =
      start_supervised!(
        {Progress,
         total: 2, label: "study", interval_ms: 60_000, output: output, artifact: artifact}
      )

    progress = Progress.callback(reporter)

    assert :ok =
             progress.(%{
               event: :attempt_started,
               id: {"task", "arm", 1},
               task_id: "task",
               runtime: "arm",
               attempt: 1,
               timeout_ms: 10_000
             })

    assert %{
             "active" => [
               %{
                 "task_id" => "task",
                 "timeout_ms" => 10_000,
                 "remaining_ms" => remaining,
                 "overdue" => false
               }
             ],
             "completed" => 0
           } = Progress.snapshot(reporter)

    assert remaining in 1..10_000

    send(reporter, :heartbeat)
    assert %{"active" => [_]} = Progress.snapshot(reporter)

    assert :ok =
             progress.(%{
               event: :attempt_finished,
               id: {"task", "arm", 1},
               task_id: "task",
               runtime: "arm",
               attempt: 1,
               passed: true,
               error: nil,
               finish_reason: ":stop",
               requests: 4,
               wall_time_ms: 2_000
             })

    assert :ok = Progress.finish(reporter)
    {_input, text} = StringIO.contents(output)
    assert text =~ "START study · 2 attempts"
    assert text =~ "[0/2] START arm · task"
    assert text =~ "[0/2] RUNNING arm · task"
    assert text =~ "deadline in"
    assert text =~ "[1/2] PASS arm · task · 00:02 · 4 requests"
    assert text =~ "DONE study · 1/2 attempts"

    persisted = artifact |> File.read!() |> JSON.decode!()
    assert persisted["status"] == "completed"
    assert persisted["completed"] == 1
    assert persisted["active"] == []
  end

  test "a phase without a known attempt count has its own heartbeat and completion" do
    {:ok, output} = StringIO.open("")
    reporter = start_supervised!({Progress, interval_ms: 60_000, output: output})
    progress = Progress.callback(reporter)
    phase = %{phase: :replay, iteration: 2}

    progress.(Map.put(phase, :event, :phase_started))
    progress.(%{event: :unknown})
    send(reporter, :heartbeat)

    assert %{"total" => nil, "active" => [], "phase" => %{"name" => "replay iteration 2"}} =
             Progress.snapshot(reporter)

    progress.(Map.merge(phase, %{event: :phase_finished, status: :ok, wall_time_ms: 3_661_000}))
    assert %{"completed" => 0, "phase" => nil} = Progress.snapshot(reporter)
    progress.(%{event: :phase_started, phase: :summary})
    assert :ok = Progress.finish(reporter, :cancelled)
    send(reporter, :heartbeat)
    assert %{"status" => "cancelled", "phase" => nil} = Progress.snapshot(reporter)

    {_, text} = StringIO.contents(output)
    assert text =~ "unknown attempt count"
    assert text =~ "[0/?] RUNNING replay iteration 2"
    assert text =~ "OK replay iteration 2 · 01:01:01"
    assert text =~ "START summary"
    refute text =~ "RUNNING summary"
  end

  test "a failed status write cannot hide failures and attempts without deadlines",
       %{tmp_dir: dir} do
    {:ok, output} = StringIO.open("")
    blocked = Path.join(dir, "file")
    File.touch!(blocked)

    reporter =
      start_supervised!(
        {Progress, artifact: Path.join(blocked, "status"), output: output, interval_ms: 60_000}
      )

    progress = Progress.callback(reporter)

    for {id, error} <- [{1, nil}, {2, "worker closed"}] do
      event = %{id: id, runtime: "arm", task_id: "build", attempt: id}
      progress.(Map.put(event, :event, :attempt_started))
      send(reporter, :heartbeat)

      assert %{"active" => [%{"overdue" => false, "remaining_ms" => nil}]} =
               Progress.snapshot(reporter)

      progress.(
        Map.merge(event, %{
          event: :attempt_finished,
          passed: false,
          error: error,
          finish_reason: "interrupted",
          requests: nil,
          wall_time_ms: 500
        })
      )
    end

    assert %{"completed" => 2, "active" => []} = Progress.snapshot(reporter)
    {_, text} = StringIO.contents(output)
    assert text =~ "[1/?] FAIL arm · build"
    assert text =~ "· interrupted"
    assert text =~ "· worker closed"
    refute text =~ "deadline"
  end
end
