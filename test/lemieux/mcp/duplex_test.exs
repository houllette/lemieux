defmodule Lemieux.MCP.DuplexTest do
  @moduledoc """
  What a client does once its handshake is over, against a stdio fixture that
  answers requests concurrently: several calls in flight, calls withdrawn when
  their caller goes away, deadlines that count silence rather than time, and
  what a server says without being asked.
  """

  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias Lemieux.MCP
  alias Lemieux.MCP.Client
  alias Lemieux.MCP.RemoteTool
  alias Lemieux.MCP.Transport.Stdio
  alias Lemieux.Tool.Result
  alias LemieuxTest.CommandGate

  @fixture Path.expand("../../fixtures/mcp_server.py", __DIR__)

  defp start(mode \\ "duplex", opts \\ []) do
    start_supervised!(
      {Client,
       [
         server: "fixture",
         transport: {Stdio, %{command: "python3", args: [@fixture, mode]}},
         timeout: :timer.seconds(10)
       ] ++ opts},
      id: {:duplex_client, System.unique_integer([:positive])}
    )
  end

  defp text({:ok, %Result{model_text: text}}), do: text

  # Waits for the fixture to have recorded a cancellation: it arrives as a
  # notification the server handles on its own schedule.
  defp cancelled(client),
    do: client |> Client.call_tool("cancelled", %{"wait" => true}) |> text() |> JSON.decode!()

  defp held_call(client, gate) do
    {:ok, port} = :inet.port(gate.listener)
    Client.call_tool(client, "slow", %{"control_port" => port})
  end

  defp after_progress(client) do
    LemieuxTest.Sync.state(client, fn state ->
      Enum.any?(state.pending, fn {_id, entry} -> entry.progress_count == 1 end)
    end)

    [request] = Map.to_list(:sys.get_state(client).pending)
    request
  end

  test "a stdio client is duplex once the handshake is over" do
    assert Client.info(start()).mode == :duplex
  end

  test "a fast call is answered while a slow one on the same server is still running" do
    client = start()
    gate = CommandGate.new()
    slow = Task.async(fn -> held_call(client, gate) end)
    socket = CommandGate.ready(gate)
    fast = Task.async(fn -> Client.call_tool(client, "fast", %{"text" => "hi"}) end)

    assert text(Task.await(fast)) == "fast: hi"
    assert Task.yield(slow, 0) == nil
    assert :ok = CommandGate.release(socket)
    assert text(Task.await(slow)) == "released"
  end

  test "a call whose caller goes away is withdrawn, and the server hears about it" do
    client = start()

    gate = CommandGate.new()
    caller = spawn(fn -> held_call(client, gate) end)
    on_exit(fn -> Process.exit(caller, :kill) end)
    socket = CommandGate.ready(gate)
    Process.exit(caller, :kill)

    assert [_withdrawn] = cancelled(client)
    assert :ok = CommandGate.closed(socket)
    # And the server is free for the next call rather than waiting it out.
    assert text(Client.call_tool(client, "fast", %{"text" => "next"})) == "fast: next"
  end

  test "a deadline counts silence: progress keeps a long call alive" do
    client = start("duplex", tool_timeout: :timer.minutes(1))
    gate = CommandGate.new()
    call = Task.async(fn -> held_call(client, gate) end)
    socket = CommandGate.ready(gate)
    [{id, first}] = Map.to_list(:sys.get_state(client).pending)
    assert Process.read_timer(first.timer) in 1..60_000

    assert :ok = :gen_tcp.send(socket, "p")
    {^id, next} = after_progress(client)
    assert Process.read_timer(first.timer) == false
    assert Process.read_timer(next.timer) in 1..60_000

    # A cancelled timer may already have queued its message. The next
    # synchronous call observes the client after it processes that message.
    send(client, {:mcp_deadline, id, first.token})
    assert [%{request_id: ^id, progress_count: 1}] = Client.info(client).stdio.pending
    assert :ok = CommandGate.release(socket)
    assert text(Task.await(call)) == "released"
    assert Process.read_timer(next.timer) == false
  end

  test "completed work and an unmatched response leave the call pending until its matching frame" do
    log =
      capture_log([level: :debug], fn ->
        client = start()
        gate = CommandGate.new()
        {:ok, port} = :inet.port(gate.listener)

        call =
          Task.async(fn ->
            Client.call_tool(client, "slow", %{"control_port" => port, "split_reply" => true})
          end)

        socket = CommandGate.ready(gate)
        assert text(Client.call_tool(client, "fast", %{"text" => "probe"})) == "fast: probe"

        assert %{
                 stdio: %{
                   pending_count: 1,
                   pending: [%{request_id: id, progress_count: 1, timeout_ms: 10_000}],
                   unmatched_responses: 1
                 }
               } = Client.info(client)

        assert Task.yield(call, 0) == nil
        assert :ok = CommandGate.release(socket)
        assert text(Task.await(call)) == "completed " <> String.duplicate("x", 100_000)
        assert Client.info(client).stdio.pending_count == 0
        send(self(), {:request, id})
      end)

    assert_received {:request, id}
    assert log =~ "request #{id} sent"
    assert log =~ "request #{id} progress"
    assert log =~ "request #{id} response"
    refute log =~ "unmatched-private"
    refute log =~ "completed xxxx"
  end

  test "a silent call past its deadline fails, and is cancelled on the server" do
    client = start("duplex", tool_timeout: 300)

    assert {:error, message} = Client.call_tool(client, "slow", %{"seconds" => 60})
    assert message =~ "did not answer within 300ms of silence (request "
    assert [_withdrawn] = cancelled(client)
    assert Client.info(client).stdio.pending_count == 0
  end

  test "a completed remote operation can time out and its late reply is tracked without replay" do
    log =
      capture_log([level: :debug], fn ->
        client = start("duplex", tool_timeout: :timer.minutes(1))
        # The late frame must update only its own record. A later probe
        # could complete on either side of the frame, leaving no peer record.
        assert text(Client.call_tool(client, "fast", %{"text" => "prior"})) == "fast: prior"

        [%{phase: :response, late_response?: false} = prior | _] =
          Client.info(client).stdio.recent

        gate = CommandGate.new()
        {:ok, port} = :inet.port(gate.listener)

        call =
          Task.async(fn ->
            Client.call_tool(client, "slow", %{
              "control_port" => port,
              "reply_after_cancellation" => true
            })
          end)

        socket = CommandGate.ready(gate)
        {id, pending} = after_progress(client)
        send(client, {:mcp_deadline, id, pending.token})
        assert {:error, message} = Task.await(call)
        assert message =~ "Progress notifications received: 1"
        assert message =~ "Check the remote state before retrying"
        assert :ok = CommandGate.closed(socket)
        assert [^id] = cancelled(client)
        assert text(Client.call_tool(client, "fast", %{"text" => "next"})) == "fast: next"

        assert :ok =
                 LemieuxTest.Sync.state(client, fn state -> state.unmatched_responses == 1 end)

        assert %{
                 pending_count: 0,
                 recent: recent,
                 unmatched_responses: 1
               } = Client.info(client).stdio

        assert prior in recent

        assert %{phase: :timed_out, late_response?: true, progress_count: 1, timeout_ms: 60_000} =
                 Enum.find(recent, &(&1.request_id == id))
      end)

    assert log =~ "late_response"
    refute log =~ "late-private-payload"
  end

  test "a changed tool list is listed again and announced" do
    client = start("duplex", notify: self())
    assert {:ok, tools} = Client.list_tools(client)
    refute Enum.any?(tools, &(&1.name == "added"))

    assert text(Client.call_tool(client, "change", %{})) == "changed"

    assert_receive {:mcp_tools_changed, %{server: "fixture", client: ^client, tools: changed}}

    assert %RemoteTool{client: ^client} = Enum.find(changed, &(&1.name == "added"))
  end

  test "a ping from the server is answered" do
    assert text(start() |> Client.call_tool("ping_me", %{})) == "pong received"
  end

  test "a legacy server works the same way after its handshake" do
    client = start("legacy_duplex")
    assert Client.info(client).era == :legacy

    gate = CommandGate.new()
    slow = Task.async(fn -> held_call(client, gate) end)
    socket = CommandGate.ready(gate)
    fast = Task.async(fn -> Client.call_tool(client, "fast", %{"text" => "old"}) end)
    assert text(Task.await(fast)) == "fast: old"
    assert Task.yield(slow, 0) == nil
    assert :ok = CommandGate.release(socket)
    assert text(Task.await(slow)) == "released"
  end

  describe "tools whose names no provider accepts" do
    test "are offered under a valid name, still route by their own, and are reported" do
      client = start()
      assert {:ok, tools} = Client.list_tools(client)

      dotted = Enum.find(tools, &(&1.name == "files.read"))
      offered = RemoteTool.qualified_name(dotted)
      assert ReqLLM.Tool.valid_name?(offered)
      assert offered =~ ~r/\Afixture__files_read_[0-9a-f]{6}\z/

      # The schema had no "type"; it is read as the object it must be.
      assert dotted.schema["type"] == "object"

      assert {:ok, %Result{model_text: "files.read ran"}} = MCP.call_tool(dotted, %{}, %{})
      assert Enum.any?(Client.info(client).notices, &(&1 =~ "files.read"))
    end
  end

  describe "prompts and resources" do
    test "are listed and read from a server that declares them" do
      client = start()

      assert {:ok, [%{"name" => "review"}]} = Client.list_prompts(client)
      assert {:ok, text} = MCP.prompt(client, "review", %{"path" => "lib/a.ex"})
      assert text =~ "Please review lib/a.ex"

      assert {:ok, resources} = MCP.list_resources(client)
      assert Enum.map(resources, & &1["uri"]) == ["fixture://notes", "fixture://logo"]
      assert {:ok, "remember the milk"} = MCP.resource(client, "fixture://notes")
      assert {:ok, logo} = MCP.resource(client, "fixture://logo")
      assert logo =~ "image/png"
    end

    test "a server that did not declare prompts has none, and is not asked" do
      assert {:ok, []} = start("modern") |> Client.list_prompts()
    end

    test "a prompt command name is valid for any server name" do
      assert MCP.prompt_command("github", "review") == "mcp__github__review"
      assert MCP.prompt_command("my docs", "summarise.all") =~ ~r/\Amcp__my_docs__summarise_all_/
    end
  end

  describe "a server that goes away" do
    test "fails every call in flight at once, rather than leaving them waiting" do
      client = start()
      gate = CommandGate.new()
      slow = Task.async(fn -> held_call(client, gate) end)
      socket = CommandGate.ready(gate)

      %{transport: %{port: port}} = :sys.get_state(client)
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      System.cmd("kill", ["-9", to_string(os_pid)])
      assert :ok = CommandGate.closed(socket)

      assert {:error, message} = Task.await(slow, 5_000)
      assert message =~ "python3"
      assert {:error, _} = Client.call_tool(client, "fast", %{})
      assert Process.alive?(client)
    end
  end
end
