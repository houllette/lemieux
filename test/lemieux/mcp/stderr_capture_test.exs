defmodule Lemieux.MCP.StderrCaptureTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Lemieux.MCP.Transport.Stdio
  @moduletag :tmp_dir

  test "default stderr is separate, sanitized, redacted and continuously bounded", %{tmp_dir: dir} do
    file = Path.join(dir, "server with spaces.py")

    File.write!(file, """
    import json, os, sys
    os.write(2, b'\\x1b[31mstartup warning\\x1b[0m\\n')
    os.write(2, b'Bearer bearer-example-542\\n')
    os.write(2, b'https://example.test/callback?code=private-code\\n')
    os.write(2, os.environ['TEST_TOKEN'].encode() + b'\\n')
    os.write(2, sys.argv[1].encode() + b'\\n')
    os.write(2, b'x' * 10000000 + b'\\n')
    for line in sys.stdin:
        request = json.loads(line)
        os.write(2, b'later warning\\n')
        print(json.dumps({'id': request['id'], 'result': 'ok'}), flush=True)
    """)

    {:ok, config} =
      Stdio.configure(
        %{
          "name" => "fixture",
          "command" => "python3",
          "args" => [file, "argv-example-381"],
          "env" => %{"TEST_TOKEN" => "env-example-739"}
        },
        cwd: dir
      )

    log =
      capture_log([level: :debug], fn ->
        {:ok, state} = Stdio.connect(config)
        capture = state.diagnostics

        assert {:ok, %{"result" => "ok"}, state} =
                 Stdio.call(state, %{"id" => 1, "method" => "test"}, 5_000)

        info = :sys.get_state(capture)
        assert byte_size(info.buffer) <= 2_048
        assert info.remaining == 0
        refute inspect(info) =~ "env-example-739"
        refute inspect(info) =~ "argv-example-381"
        refute inspect(info) =~ "bearer-example-542"

        # A wrapper can exit before close. Its vanished port must not
        # prevent the independent diagnostics reader from being stopped.
        reader = Process.monitor(info.reader)
        assert Port.close(state.port)
        assert :ok = Stdio.close(state)
        refute Process.alive?(capture)
        assert_receive {:DOWN, ^reader, :process, _, _}
        assert :ok = Stdio.close(state)
      end)

    assert log =~ "MCP fixture stderr: startup warning"
    assert log =~ "diagnostic withheld"
    refute log =~ "env-example-739"
    refute log =~ "bearer-example-542"
    refute log =~ "private-code"
    refute log =~ "argv-example-381"
    refute log =~ "\e"
  end

  test "capture follows an abruptly killed client", %{tmp_dir: dir} do
    parent = self()

    owner =
      spawn(fn ->
        {:ok, config} = Stdio.configure(%{"command" => "cat"}, cwd: dir)
        {:ok, state} = Stdio.connect(config)
        send(parent, {:capture, state.diagnostics})

        receive do
          :hold -> :ok
        end
      end)

    assert_receive {:capture, capture}
    reader = Process.monitor(:sys.get_state(capture).reader)
    ref = Process.monitor(capture)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^capture, :normal}
    assert_receive {:DOWN, ^reader, :process, _, _}
  end
end
