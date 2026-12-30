defmodule Lemieux.TutorialTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO

  alias Lemieux.Agent.Definition
  alias Lemieux.Store.JSONL

  test "the published first-session script runs without a key or network" do
    assert capture_io(fn -> Code.eval_file("examples/first_session.exs") end) ==
             "Hello from Lemieux\n"
  end

  test "the source memory example selects only the registered export" do
    assert capture_io(fn -> Code.eval_file("examples/source_memory.exs") end) ==
             "Chat added zero bytes. The export received its approved setting.\n"
  end

  test "the offline team claims an assignment and follows up in the same session" do
    assert capture_io(fn -> Code.eval_file("examples/teams.exs") end) == """
           QA claimed the boundary task.
           Docs received the follow-up in its original session.
           QA received the evidence on its subscribed topic.
           500 ms passes. 501 ms fails.
           """
  end

  @tag :capture_log
  test "the episode example verifies real dispatches and stops the host and its providers" do
    {:links, before} = Process.info(self(), :links)

    assert capture_io(fn -> Code.eval_file("examples/episodic_memory.exs") end) == """
           Session A captured the approved span without a memory tool.
           Session B confirmed the original citation. Pending correction added zero bytes.
           After recovery only the correction reached B. Explicit expansion matched.
           Unrelated, other-project and memory-disabled requests received no evidence.
           After withdrawal neither value reached the next summarizer.
           Withdrawal survived restart. Required lookup stopped before dispatch.
           """

    {:links, remaining} = Process.info(self(), :links)
    # A completed stop can leave an exit signal in transit. A leaked
    # Scripted agent or host supervisor would stay alive until this test exits.
    for pid <- remaining -- before, is_pid(pid) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
    end
  end

  test "the copyable tutorial runs the same complete program" do
    source = File.read!("docs/first-embedded-agent.md")
    [_, code] = Regex.run(~r/<!-- executable-tutorial -->\n```elixir\n(.*?)```/s, source)
    assert capture_io(fn -> Code.eval_string(code) end) == "Hello from Lemieux\n"
  end

  @tag :tmp_dir
  test "the reusable agent guide saves the result its script prints", %{tmp_dir: dir} do
    source = File.read!("docs/reusable-agents.md")
    File.mkdir!(Path.join(dir, "issue-triage"))

    for path <- ~w(issue-triage/profile.json issue-triage/result.schema.json try.exs) do
      block = ~r/<!-- tutorial-file: #{Regex.escape(path)} -->\n```(?:json|elixir)\n(.*?)^```$/ms
      [_, code] = Regex.run(block, source)
      File.write!(Path.join(dir, path), code)
    end

    output = capture_io(fn -> Code.eval_file(Path.join(dir, "try.exs")) end)
    assert [line] = String.split(output, "\n", trim: true)
    assert %{"session_id" => id, "value" => value} = JSON.decode!(line)
    assert value == %{"kind" => "bug", "summary" => "CSV exports drop leading zeros."}

    assert {:ok, definition} = Definition.load(Path.join(dir, "issue-triage"))
    store = JSONL.new(Path.join(dir, "sessions"))

    assert {:ok, %{structured_result: %{"status" => "validated", "value" => ^value}}} =
             Definition.read_result(definition, store, id)
  end
end
