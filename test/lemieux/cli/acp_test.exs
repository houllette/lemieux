defmodule Lemieux.CLI.ACPTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.ACP
  alias Lemieux.CLI.ACP.Server
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.CLI.Watches
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store

  @moduletag :tmp_dir

  defp connect(dir, script, version \\ 1, flags \\ [], questions? \\ true, capabilities \\ %{}) do
    %{runtime: runtime, store: store} =
      LemieuxTest.SessionFixtures.runtime(Path.join(dir, "sessions"))

    provider = Scripted.new(script)

    assert {:ok, options} =
             Options.parse(["--config", "none", "--no-sandbox", "--no-delegate"] ++ flags,
               command: :acp
             )

    owner = self()

    server =
      start_supervised!(
        {Server,
         options: options,
         host: [provider: provider, store: store, supervisor: runtime],
         emit: &send(owner, {:wire, &1})}
      )

    request(server, 1, "initialize", %{
      "protocolVersion" => version,
      "clientCapabilities" =>
        Map.put(capabilities, "_meta", %{"lemieux" => %{"question" => questions?}})
    })

    assert_receive {:wire, %{"id" => 1, "result" => %{"protocolVersion" => ^version}}}
    {server, provider, store}
  end

  defp request(server, id, method, params),
    do:
      Server.receive_message(server, %{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => method,
        "params" => params
      })

  defp open(server, dir) do
    request(server, 2, "session/new", %{"cwd" => dir, "mcpServers" => []})
    assert_receive {:wire, %{"id" => 2, "result" => %{"sessionId" => id}}}
    id
  end

  defp open_and_prompt(server, dir) do
    id = open(server, dir)
    prompt(server, id)
    id
  end

  defp prompt(server, id, rpc_id \\ 3, text \\ "hello") do
    request(server, rpc_id, "session/prompt", %{
      "sessionId" => id,
      "prompt" => [%{"type" => "text", "text" => text}]
    })
  end

  defp allow(server, id) do
    Server.receive_message(server, %{
      "jsonrpc" => "2.0",
      "id" => id,
      "result" => %{"outcome" => %{"outcome" => "selected", "optionId" => "allow"}}
    })
  end

  test "v1 streams text, finishes once, and lists the durable session", %{tmp_dir: dir} do
    {server, provider, store} =
      connect(dir, [Scripted.complete("hello world", fragments: ["hello ", "world"])])

    id = open_and_prompt(server, dir)

    for text <- ["hello ", "world"] do
      assert_receive {:wire,
                      %{
                        "method" => "session/update",
                        "params" => %{
                          "sessionId" => ^id,
                          "update" => %{
                            "sessionUpdate" => "agent_message_chunk",
                            "content" => %{"text" => ^text}
                          }
                        }
                      }}
    end

    assert_receive {:wire, %{"id" => 3, "result" => %{"stopReason" => "end_turn"}}}
    assert length(Scripted.requests(provider)) == 1
    assert {:ok, entries} = Store.read(store, id)

    assert Enum.any?(
             entries,
             &(&1.type == :assistant and
                 &1.payload["content"] == [%{"type" => "text", "text" => "hello world"}])
           )

    request(server, 4, "session/list", %{})

    assert_receive {:wire,
                    %{
                      "id" => 4,
                      "result" => %{"sessions" => [%{"sessionId" => ^id, "cwd" => ^dir}]}
                    }}

    request(server, 5, "session/close", %{"sessionId" => id})
    assert_receive {:wire, %{"id" => 5, "result" => %{}}}
    refute_received {:wire, %{"id" => 3}}

    refute_received {:wire,
                     %{"params" => %{"update" => %{"content" => %{"text" => "hello world"}}}}}

    request(server, 6, "session/load", %{"sessionId" => id, "cwd" => dir, "mcpServers" => []})

    assert_receive {:wire,
                    %{
                      "method" => "session/update",
                      "params" => %{
                        "sessionId" => ^id,
                        "update" => %{"content" => %{"text" => "hello world"}}
                      }
                    }}

    assert_receive {:wire, %{"id" => 6, "result" => %{"sessionId" => ^id}}}
    assert length(Scripted.requests(provider)) == 1
  end

  test "v2 accepts the persisted message id before completing work", %{tmp_dir: dir} do
    {server, _provider, store} = connect(dir, [[{:delay, 60_000}]], 2)
    id = open_and_prompt(server, dir)
    assert_receive {:wire, %{"id" => 3, "result" => %{"messageId" => message_id}}}

    assert_receive {:wire,
                    %{
                      "params" => %{
                        "update" => %{
                          "sessionUpdate" => "user_message",
                          "messageId" => ^message_id
                        }
                      }
                    }}

    assert {:ok, entries} = Store.read(store, id)
    assert Enum.any?(entries, &(&1.id == message_id and &1.type == :user))
    request(server, 4, "session/cancel", %{"sessionId" => id})
    assert_receive {:wire, %{"id" => 4, "result" => %{}}}

    assert_receive {:wire,
                    %{
                      "params" => %{
                        "update" => %{
                          "sessionUpdate" => "state_update",
                          "state" => "idle",
                          "stopReason" => "cancelled"
                        }
                      }
                    }}
  end

  test "only a correlated approval can authorize a real command", %{tmp_dir: dir} do
    {server, _provider, _store} =
      connect(dir, [
        Scripted.tool_call("command", "bash", %{"command" => "printf approved > marker"}),
        Scripted.complete("done")
      ])

    open_and_prompt(server, dir)

    assert_receive {:wire,
                    %{
                      "id" => permission_id,
                      "method" => "session/request_permission",
                      "params" => %{
                        "toolCall" => %{
                          "toolCallId" => "command",
                          "title" => "printf approved > marker"
                        }
                      }
                    }}

    refute File.exists?(Path.join(dir, "marker"))

    allow(server, "wrong")

    assert :sys.get_state(server).pending[permission_id]
    refute File.exists?(Path.join(dir, "marker"))

    allow(server, permission_id)

    assert_receive {:wire, %{"id" => 3, "result" => %{"stopReason" => "end_turn"}}}
    assert File.read!(Path.join(dir, "marker")) == "approved"
    assert :sys.get_state(server).pending == %{}
  end

  test "cancellation releases parked approvals and late replies cannot execute", %{tmp_dir: dir} do
    {server, _provider, _store} =
      connect(dir, [Scripted.tool_call("command", "bash", %{"command" => "touch marker"})])

    id = open_and_prompt(server, dir)
    assert_receive {:wire, %{"id" => permission_id, "method" => "session/request_permission"}}
    request(server, 4, "session/cancel", %{"sessionId" => id})
    assert_receive {:wire, %{"id" => 3, "result" => %{"stopReason" => "cancelled"}}}
    assert :sys.get_state(server).pending == %{}

    allow(server, permission_id)

    assert :sys.get_state(server).pending == %{}
    refute File.exists?(Path.join(dir, "marker"))
  end

  test "connection closure cancels work and releases its transcript lock", %{tmp_dir: dir} do
    {server, _provider, store} = connect(dir, [[{:delay, 60_000}]])
    id = open_and_prompt(server, dir)

    assert_receive {:wire,
                    %{"params" => %{"update" => %{"sessionUpdate" => "user_message_chunk"}}}}

    pid = :sys.get_state(server).sessions[id].pid
    ref = Process.monitor(pid)
    GenServer.stop(server)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    assert {:ok, entries} = Store.read(store, id)
    assert Enum.any?(entries, &(&1.type == :cancelled))
    assert {:ok, lock} = Store.lock(store, id)
    assert :ok = Store.unlock(store, id, lock)
  end

  test "questions travel through a correlated client request", %{tmp_dir: dir} do
    {server, provider, _store} =
      connect(dir, [
        Scripted.tool_call("question", "ask_user", %{
          "question" => "Which?",
          "options" => [%{"label" => "A"}, %{"label" => "B"}]
        }),
        Scripted.complete("answered")
      ])

    open_and_prompt(server, dir)

    assert_receive {:wire,
                    %{
                      "id" => question_id,
                      "method" => "_lemieux/question",
                      "params" => %{"question" => %{"question" => "Which?"}}
                    }}

    Server.receive_message(server, %{
      "jsonrpc" => "2.0",
      "id" => question_id,
      "result" => %{"answer" => "B"}
    })

    assert_receive {:wire, %{"id" => 3, "result" => %{"stopReason" => "end_turn"}}}

    assert %{"call_id" => "question", "output" => "B"} =
             LemieuxTest.SessionFixtures.tool_result(provider)

    assert :sys.get_state(server).pending == %{}
  end

  test "stdio contains only complete JSON-RPC frames", %{tmp_dir: dir} do
    input =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{"protocolVersion" => 2}
      }) <> "\n"

    output =
      ExUnit.CaptureIO.capture_io(input, fn ->
        assert :ok = Lemieux.CLI.run(["acp", "--config", "none", "--sessions-dir", dir])
      end)

    assert [%{"id" => 1, "result" => %{"protocolVersion" => 2}}] =
             output |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
  end

  for {questions?, expected} <- [{false, "unavailable"}, {true, "cancelled"}] do
    test "questionnaire records #{expected} without inventing an answer", %{tmp_dir: dir} do
      {server, provider, store} =
        connect(
          dir,
          [
            Scripted.tool_call("question", "ask_user", %{
              "questions" => [%{"id" => "decision", "question" => "Proceed?", "type" => "text"}]
            }),
            Scripted.complete("continued")
          ],
          1,
          [],
          unquote(questions?)
        )

      id = open_and_prompt(server, dir)

      if unquote(questions?) do
        assert_receive {:wire, %{"id" => question_id, "method" => "_lemieux/question"}}

        Server.receive_message(server, %{
          "jsonrpc" => "2.0",
          "id" => question_id,
          "error" => %{"code" => -32_600, "message" => "cancelled"}
        })
      end

      assert_receive {:wire, %{"id" => 3, "result" => %{"stopReason" => "end_turn"}}}
      assert length(Scripted.requests(provider)) == 2
      assert {:ok, entries} = Store.read(store, id)
      result = Enum.find(entries, &(&1.type == :tool_result))

      assert result.payload["structured_content"] == %{
               "version" => 1,
               "status" => "incomplete",
               "answers" => [%{"question_id" => "decision", "status" => unquote(expected)}]
             }

      refute_receive {:wire, %{"method" => "_lemieux/question"}}, 20
    end
  end

  test "initialization validates versions and notifications never create sessions", %{
    tmp_dir: dir
  } do
    assert {:ok, options} = Options.parse(["--config", "none"], command: :acp)
    owner = self()

    server =
      start_supervised!({Server, options: options, host: [], emit: &send(owner, {:wire, &1})})

    request(server, 0, "session/new", %{"cwd" => dir})

    assert_receive {:wire,
                    %{"id" => 0, "error" => %{"code" => -32_600, "message" => "Initialize first"}}}

    request(server, "old", "initialize", %{"protocolVersion" => 0})

    assert_receive {:wire,
                    %{
                      "id" => "old",
                      "error" => %{
                        "code" => -32_022,
                        "data" => %{"requested" => 0, "supported" => [1, 2]}
                      }
                    }}

    request(server, 1, "initialize", %{})
    assert_receive {:wire, %{"id" => 1, "error" => %{"code" => -32_602}}}
    request(server, 2, "initialize", %{"protocolVersion" => 42})
    assert_receive {:wire, %{"id" => 2, "result" => %{"protocolVersion" => 2}}}

    Server.receive_message(server, %{
      "jsonrpc" => "2.0",
      "method" => "session/new",
      "params" => %{"cwd" => dir}
    })

    assert :sys.get_state(server).sessions == %{}
    refute_receive {:wire, _unexpected}, 20
  end

  test "fork and configuration controls use native boundaries", %{tmp_dir: dir} do
    {server, provider, store} = connect(dir, [Scripted.complete("original")])
    id = open_and_prompt(server, dir)
    assert_receive {:wire, %{"id" => 3, "result" => %{"stopReason" => "end_turn"}}}
    request(server, 8, "_lemieux/fork", %{"sessionId" => id})
    assert_receive {:wire, %{"id" => 8, "result" => %{"sessionId" => forked}}}
    assert forked != id
    assert {:ok, entries} = Store.read(store, forked)
    assert Enum.any?(entries, &(&1.type == :fork))

    request(server, 9, "_lemieux/configure", %{
      "sessionId" => forked,
      "model" => "test:replacement"
    })

    assert_receive {:wire, %{"id" => 9, "result" => %{"model" => "test:replacement"}}}

    request(server, 10, "_lemieux/configure", %{
      "sessionId" => forked,
      "permissionMode" => "full_auto"
    })

    assert_receive {:wire, %{"id" => 10, "error" => %{"code" => -32_602}}}
    assert length(Scripted.requests(provider)) == 1
  end

  test "provider failure is a protocol failure and never a successful turn", %{tmp_dir: dir} do
    {server, provider, store} = connect(dir, [[{:error, :fixture_failure}]])
    id = open_and_prompt(server, dir)
    assert_receive {:wire, %{"id" => 3, "error" => %{"code" => -32_603}}}
    assert {:ok, entries} = Store.read(store, id)
    assert Enum.any?(entries, &(&1.type == :error))
    assert length(Scripted.requests(provider)) == 1
    refute_receive {:wire, %{"id" => 3, "result" => _success}}, 20
  end

  test "v1 names a credential rejection and clears it before the next turn", %{tmp_dir: dir} do
    {server, _provider, _store} =
      connect(dir, [
        [{:error, %{status: 401, body: "private provider response"}}],
        [{:error, :offline}]
      ])

    id = open_and_prompt(server, dir)

    assert_receive {:wire, %{"id" => 3, "error" => %{"code" => -32_603, "message" => message}}}
    assert message =~ "Provider rejected authentication"
    refute message =~ "private provider response"

    prompt(server, id, 4, "try again")

    assert_receive {:wire, %{"id" => 4, "error" => %{"code" => -32_603, "message" => message}}}
    assert message =~ "inspect the local transcript or log"
  end

  test "malformed and unsupported requests do not start a provider", %{tmp_dir: dir} do
    {server, provider, _store} = connect(dir, [])
    Server.receive_line(server, "broken")
    assert_receive {:wire, %{"error" => %{"code" => -32_700}}}
    request(server, 2, "session/new", %{"cwd" => "relative"})
    assert_receive {:wire, %{"id" => 2, "error" => %{"code" => -32_602}}}
    request(server, 7, "unknown", %{})
    assert_receive {:wire, %{"id" => 7, "error" => %{"code" => -32_601}}}
    id = open(server, dir)

    request(server, 8, "session/prompt", %{
      "sessionId" => id,
      "prompt" => [%{"type" => "image", "data" => "x"}]
    })

    assert_receive {:wire, %{"id" => 8, "error" => %{"code" => -32_602}}}
    assert Scripted.requests(provider) == []
  end

  for version <- [1, 2] do
    test "v#{version} exposes and validates standard configuration options", %{tmp_dir: dir} do
      version = unquote(version)
      {server, provider, _store} = connect(dir, [[{:delay, 60_000}]], version)
      request(server, 2, "session/new", %{"cwd" => dir, "mcpServers" => []})

      assert_receive {:wire,
                      %{"id" => 2, "result" => %{"sessionId" => id, "configOptions" => options}}}

      key = if version == 1, do: "id", else: "configId"
      model = Enum.find(options, &(&1[key] == "model"))
      assert model["category"] == "model"
      assert Enum.any?(model["options"], &(&1["value"] == model["currentValue"]))

      params = %{"sessionId" => id, "configId" => "model", "value" => model["currentValue"]}
      params = if version == 2, do: Map.put(params, "type", "id"), else: params
      request(server, 7, "session/set_config_option", params)
      assert_receive {:wire, %{"id" => 7, "result" => %{"configOptions" => ^options}}}

      request(server, 8, "session/set_config_option", %{params | "value" => "test:not-offered"})
      assert_receive {:wire, %{"id" => 8, "error" => %{"code" => -32_602}}}
      assert Scripted.requests(provider) == []

      prompt(server, id)

      assert_receive {:wire, %{"params" => %{"update" => %{"sessionUpdate" => update}}}}
                     when update in ["user_message_chunk", "state_update"]

      request(server, 9, "session/set_config_option", params)
      assert_receive {:wire, %{"id" => 9, "error" => %{"code" => -32_602}}}
      request(server, 10, "session/cancel", %{"sessionId" => id})
      assert_receive {:wire, %{"id" => 10, "result" => %{}}}
    end
  end

  test "editor reads and writes carry real tool ids and preserve unsaved text", %{tmp_dir: dir} do
    path = LemieuxTest.Paths.file!(dir, "file.txt", "disk")

    {server, _provider, store} =
      connect(
        dir,
        [
          Scripted.tool_call("r-17", "read", %{"path" => "file.txt"}),
          Scripted.tool_call("w-18", "write", %{"path" => "file.txt", "content" => "changed"}),
          Scripted.complete("done")
        ],
        1,
        ["--permission-mode", "full_auto"],
        false,
        %{"fs" => %{"readTextFile" => true, "writeTextFile" => true}}
      )

    id = open_and_prompt(server, dir)

    assert_receive {:wire,
                    %{
                      "params" => %{
                        "update" => %{
                          "toolCallId" => "r-17",
                          "kind" => "read",
                          "locations" => [%{"path" => ^path}]
                        }
                      }
                    }}

    for _read <- 1..3 do
      assert_receive {:wire,
                      %{
                        "id" => rpc_id,
                        "method" => "fs/read_text_file",
                        "params" => %{"sessionId" => ^id, "path" => ^path}
                      }}

      Server.receive_message(server, %{
        "jsonrpc" => "2.0",
        "id" => rpc_id,
        "result" => %{"content" => "unsaved"}
      })
    end

    assert_receive {:wire,
                    %{
                      "id" => rpc_id,
                      "method" => "fs/write_text_file",
                      "params" => %{"path" => ^path, "content" => "changed"}
                    }}

    Server.receive_message(server, %{"jsonrpc" => "2.0", "id" => rpc_id, "result" => %{}})

    assert_receive {:wire,
                    %{
                      "params" => %{
                        "update" => %{
                          "toolCallId" => "w-18",
                          "content" => [
                            %{"type" => "diff", "oldText" => "unsaved", "newText" => "changed"}
                          ]
                        }
                      }
                    }}

    assert_receive {:wire, %{"id" => 3, "result" => %{"stopReason" => "end_turn"}}}
    assert File.read!(path) == "disk"

    assert_receive {:wire,
                    %{
                      "params" => %{
                        "update" => %{
                          "toolCallId" => "w-18",
                          "status" => "completed",
                          "content" => [
                            %{"type" => "diff", "oldText" => "unsaved", "newText" => "changed"},
                            %{"type" => "content"}
                          ]
                        }
                      }
                    }}

    assert {:ok, entries} = Store.read(store, id)
    assert Enum.any?(entries, &(&1.type == :tool_result and &1.payload["output"] =~ "unsaved"))
    assert :sys.get_state(server).pending == %{}
  end

  test "an editor returning empty buffers permits creation but protects unread files", %{
    tmp_dir: dir
  } do
    existing = LemieuxTest.Paths.file!(dir, "empty.txt", "")
    new = Path.join(dir, "new.txt")

    write = fn name ->
      Scripted.tool_call(name, "write", %{"path" => name, "content" => "new"})
    end

    {server, _provider, store} =
      connect(
        dir,
        [write.("empty.txt"), write.("new.txt"), Scripted.complete("done")],
        1,
        ["--permission-mode", "full_auto"],
        false,
        %{"fs" => %{"readTextFile" => true, "writeTextFile" => true}}
      )

    id = open_and_prompt(server, dir)

    for path <- [existing, new, new] do
      assert_receive {:wire,
                      %{
                        "method" => "fs/read_text_file",
                        "id" => rpc,
                        "params" => %{"path" => ^path}
                      }}

      Server.receive_message(server, %{
        "jsonrpc" => "2.0",
        "id" => rpc,
        "result" => %{"content" => ""}
      })
    end

    assert_receive {:wire,
                    %{
                      "id" => write_id,
                      "method" => "fs/write_text_file",
                      "params" => %{"path" => ^new, "content" => "new"}
                    }}

    Server.receive_message(server, %{"jsonrpc" => "2.0", "id" => write_id, "result" => %{}})
    assert_receive {:wire, %{"id" => 3, "result" => %{"stopReason" => "end_turn"}}}
    assert {:ok, entries} = Store.read(store, id)
    assert [denied, created] = Enum.filter(entries, &(&1.type == :tool_result))
    assert denied.payload["output"] =~ "has not been read"
    assert created.payload["output"] =~ "wrote new.txt"
    assert File.read!(existing) == ""
    refute File.exists?(new)
  end

  test "cancelling a pending editor read discards late replies", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "file.txt"), "original")

    {server, provider, _store} =
      connect(dir, [Scripted.tool_call("read", "read", %{"path" => "file.txt"})], 1, [], false, %{
        "fs" => %{"readTextFile" => true}
      })

    id = open_and_prompt(server, dir)
    assert_receive {:wire, %{"id" => rpc_id, "method" => "fs/read_text_file"}}
    request(server, 4, "session/cancel", %{"sessionId" => id})
    assert_receive {:wire, %{"id" => 3, "result" => %{"stopReason" => "cancelled"}}}

    Server.receive_message(server, %{
      "jsonrpc" => "2.0",
      "id" => rpc_id,
      "result" => %{"content" => "late"}
    })

    assert :sys.get_state(server).pending == %{}
    assert length(Scripted.requests(provider)) == 1
  end

  test "standard form elicitation answers a native questionnaire", %{tmp_dir: dir} do
    {server, _provider, store} =
      connect(
        dir,
        [
          Scripted.tool_call("question", "ask_user", %{
            "questions" => [
              %{
                "id" => "choice",
                "question" => "Which?",
                "type" => "single_choice",
                "options" => [%{"id" => "a", "label" => "A"}, %{"id" => "b", "label" => "B"}]
              }
            ]
          }),
          Scripted.complete("answered")
        ],
        1,
        [],
        false,
        %{"elicitation" => %{"form" => %{}}}
      )

    id = open_and_prompt(server, dir)

    assert_receive {:wire,
                    %{
                      "id" => rpc_id,
                      "method" => "elicitation/create",
                      "params" => %{
                        "sessionId" => ^id,
                        "mode" => "form",
                        "requestedSchema" => %{"required" => ["choice"]}
                      }
                    }}

    Server.receive_message(server, %{
      "jsonrpc" => "2.0",
      "id" => rpc_id,
      "result" => %{"action" => "accept", "content" => %{"choice" => "2"}}
    })

    assert_receive {:wire, %{"id" => 3, "result" => %{"stopReason" => "end_turn"}}}
    assert {:ok, entries} = Store.read(store, id)
    result = Enum.find(entries, &(&1.type == :tool_result))

    assert result.payload["structured_content"]["answers"] == [
             %{
               "question_id" => "choice",
               "status" => "answered",
               "kind" => "selection",
               "selected" => ["b"]
             }
           ]
  end

  test "load and resume reuse an idle session and close is idempotent", %{tmp_dir: dir} do
    {server, provider, _store} = connect(dir, [Scripted.complete("retained")])
    id = open_and_prompt(server, dir)
    assert_receive {:wire, %{"id" => 3, "result" => %{}}}
    pid = :sys.get_state(server).sessions[id].pid

    for {method, rpc_id} <- [{"session/load", 4}, {"session/resume", 5}] do
      request(server, rpc_id, method, %{"sessionId" => id, "cwd" => dir, "mcpServers" => []})
      assert_receive {:wire, %{"id" => ^rpc_id, "result" => %{"sessionId" => ^id}}}
      assert :sys.get_state(server).sessions[id].pid == pid
    end

    for rpc_id <- 6..7 do
      request(server, rpc_id, "session/close", %{"sessionId" => id})
      assert_receive {:wire, %{"id" => ^rpc_id, "result" => %{}}}
    end

    prompt(server, id, 8)

    assert_receive {:wire,
                    %{"id" => 8, "error" => %{"code" => -32_002, "data" => %{"sessionId" => ^id}}}}

    assert length(Scripted.requests(provider)) == 1
  end

  test "v2 holds busy prompts and cancels them without inserting another message", %{tmp_dir: dir} do
    owner = self()

    {server, provider, store} =
      connect(
        dir,
        [
          fn _request ->
            send(owner, :acp_provider_started)
            [{:delay, 60_000}]
          end
        ],
        2
      )

    id = open_and_prompt(server, dir)
    assert_receive {:wire, %{"id" => 3, "result" => %{"messageId" => _}}}
    assert_receive :acp_provider_started

    prompt(server, id, 4, "queued")

    assert [{4, "queued"}] = :sys.get_state(server).sessions[id].queued
    refute_received {:wire, %{"id" => 4}}
    request(server, 5, "session/cancel", %{"sessionId" => id})
    assert_receive {:wire, %{"id" => 4, "error" => %{"code" => -32_800}}}
    assert {:ok, entries} = Store.read(store, id)
    assert Enum.count(entries, &(&1.type == :user)) == 1
    assert length(Scripted.requests(provider)) == 1
  end

  test "invalid workspace filters and duplicate MCP names fail before execution", %{tmp_dir: dir} do
    {server, provider, _store} = connect(dir, [])
    request(server, 4, "session/list", %{"cwd" => "relative"})
    assert_receive {:wire, %{"id" => 4, "error" => %{"code" => -32_602}}}
    mcp = %{"name" => "duplicate", "command" => "must-not-start", "args" => [], "env" => []}
    request(server, 5, "session/new", %{"cwd" => dir, "mcpServers" => [mcp, mcp]})
    assert_receive {:wire, %{"id" => 5, "error" => %{"code" => -32_602}}}
    assert :sys.get_state(server).sessions == %{}
    assert Scripted.requests(provider) == []
  end

  test "v2 inserts a held prompt only after the current turn completes", %{tmp_dir: dir} do
    owner = self()

    first = fn _request ->
      send(owner, {:held_acp_request, self()})

      receive do
        :release -> Scripted.complete("first")
      after
        60_000 -> Scripted.error(:fixture_expired)
      end
    end

    # The interactive host also makes its one session-label request after
    # two exchanges. Give that auxiliary request its own scripted response.
    {server, provider, store} =
      connect(
        dir,
        [first, Scripted.complete("second"), Scripted.complete("Queued ACP session")],
        2
      )

    id = open_and_prompt(server, dir)
    assert_receive {:held_acp_request, worker}
    assert_receive {:wire, %{"id" => 3, "result" => %{"messageId" => first_id}}}

    prompt(server, id, 4, "next")

    assert [{4, "next"}] = :sys.get_state(server).sessions[id].queued
    refute_received {:wire, %{"id" => 4}}
    send(worker, :release)
    assert_receive {:wire, %{"params" => %{"update" => %{"state" => "idle"}}}}
    assert_receive {:wire, %{"id" => 4, "result" => %{"messageId" => second_id}}}
    assert first_id != second_id

    assert_receive {:wire,
                    %{
                      "params" => %{
                        "update" => %{
                          "sessionUpdate" => "agent_message",
                          "content" => [%{"text" => "second"}]
                        }
                      }
                    }}

    assert_receive {:wire, %{"params" => %{"update" => %{"state" => "idle"}}}}
    assert {:ok, entries} = Store.read(store, id)
    assert Enum.map(Enum.filter(entries, &(&1.type == :user)), & &1.id) == [first_id, second_id]
    assert [_, _, summary] = Scripted.requests(provider)
    assert summary.tools == []
  end

  test "closed session reconstruction retains its native tool catalog", %{tmp_dir: dir} do
    {server, provider, _store} = connect(dir, [])
    id = open(server, dir)
    before = Lemieux.Session.info(:sys.get_state(server).sessions[id].pid).tools
    assert "read" in before
    assert "write" in before
    request(server, 4, "session/close", %{"sessionId" => id})
    assert_receive {:wire, %{"id" => 4, "result" => %{}}}
    request(server, 5, "session/load", %{"sessionId" => id, "cwd" => dir, "mcpServers" => []})
    assert_receive {:wire, %{"id" => 5, "result" => %{"sessionId" => ^id}}}
    assert Lemieux.Session.info(:sys.get_state(server).sessions[id].pid).tools == before
    assert Scripted.requests(provider) == []
  end

  test "closing one configured session releases its watch journal to another runtime",
       %{tmp_dir: dir} do
    {first, runtime} = durable_connection(dir)
    {second, _runtime} = durable_connection(dir)
    id = open(first, dir)
    sibling = open(first, dir)
    assert {:ok, manager} = watch_manager(runtime, id)
    assert {:ok, other} = watch_manager(runtime, sibling)
    ref = Process.monitor(manager)

    request(first, 3, "session/close", %{"sessionId" => id})
    assert_receive {:wire, %{"id" => 3, "result" => %{}}}
    request(second, 4, "session/load", %{"sessionId" => id, "cwd" => dir, "mcpServers" => []})
    assert_receive {:wire, %{"id" => 4} = reply}
    assert %{"result" => %{"sessionId" => ^id}} = reply
    assert_receive {:DOWN, ^ref, :process, ^manager, :normal}
    assert {:ok, ^other} = watch_manager(runtime, sibling)
  end

  test "an editor disconnect releases the watch journal while its supervisor stays up",
       %{tmp_dir: dir} do
    {server, runtime} = durable_connection(dir)
    id = open(server, dir)
    assert {:ok, manager} = watch_manager(runtime, id)
    ref = Process.monitor(manager)
    GenServer.stop(server)
    assert_receive {:DOWN, ^ref, :process, ^manager, :normal}
    assert Process.whereis(runtime)
  end

  test "an unexpected session exit releases the durable watcher", %{tmp_dir: dir} do
    {server, runtime} = durable_connection(dir)
    id = open(server, dir)
    assert {:ok, manager} = watch_manager(runtime, id)
    ref = Process.monitor(manager)
    GenServer.stop(:sys.get_state(server).sessions[id].pid)
    assert_receive {:DOWN, ^ref, :process, ^manager, :normal}
    assert Process.alive?(server)
  end

  test "a late close can still clean up after the runtime exits", %{tmp_dir: dir} do
    {server, runtime} = durable_connection(dir)
    id = open(server, dir)
    :ok = :sys.suspend(server)
    :ok = stop_supervised!(runtime)
    :ok = :sys.resume(server)
    assert {:error, :watches_unavailable} = watch_manager(runtime, id)
    assert :sys.get_state(server).sessions == %{}
  end

  defp durable_connection(dir) do
    runtime = :"lemieux_acp_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime}, id: runtime)
    store = Store.JSONL.new(Path.join(dir, "sessions"))
    {:ok, options} = Options.parse(["--config", "none", "--no-delegate"], command: :acp)
    owner = self()
    host = [provider: Scripted.new([]), store: store, supervisor: runtime, state_dir: dir]
    opts = [options: options, host: host, emit: &send(owner, {:wire, &1})]
    server = start_supervised!({Server, opts}, id: {:acp, runtime}, restart: :temporary)
    request(server, 1, "initialize", %{"protocolVersion" => 1})
    assert_receive {:wire, %{"id" => 1, "result" => %{"protocolVersion" => 1}}}
    {server, runtime}
  end

  defp watch_manager(runtime, id),
    do: Watches.resolve(%{supervisor: runtime, session_id: id})

  test "a rejected repeated v2 initialization preserves the initialized connection", %{
    tmp_dir: dir
  } do
    {server, _provider, _store} = connect(dir, [], 2)
    request(server, 2, "initialize", %{"protocolVersion" => 2})
    assert_receive {:wire, %{"id" => 2, "result" => %{"protocolVersion" => 2}}}
    request(server, 3, "initialize", %{"protocolVersion" => "invalid"})
    assert_receive {:wire, %{"id" => 3, "error" => %{"code" => -32_602}}}
    request(server, 4, "unknown", %{})
    assert_receive {:wire, %{"id" => 4, "error" => %{"code" => -32_601}}}
    assert :sys.get_state(server).version == 2
  end

  test "invalid envelopes and server options never create a session", %{tmp_dir: dir} do
    {server, provider, _store} = connect(dir, [])
    Server.receive_message(server, %{"method" => "session/new"})
    assert_receive {:wire, %{"id" => nil, "error" => %{"code" => -32_600}}}
    request(server, [], "session/new", %{"cwd" => dir})
    assert_receive {:wire, %{"id" => nil, "error" => %{"code" => -32_600}}}
    request(server, 3, "initialize", %{"protocolVersion" => 1})
    assert_receive {:wire, %{"id" => 3, "error" => %{"code" => -32_600}}}

    for params <- [
          [],
          %{},
          %{"cwd" => dir, "replayFrom" => 1},
          %{"cwd" => dir, "mcpServers" => [%{"url" => "https://example.invalid"}]},
          %{
            "cwd" => dir,
            "mcpServers" => [
              %{
                "command" => "unused",
                "name" => "s",
                "env" => [%{"name" => "KEY", "value" => "ok"}, %{}]
              }
            ]
          }
        ] do
      request(server, 4, "session/new", params)
      assert_receive {:wire, %{"id" => 4, "error" => %{"code" => -32_602}}}
    end

    assert :sys.get_state(server).sessions == %{}
    assert Scripted.requests(provider) == []
  end

  test "session listing returns a bounded continuation and rejects invalid cursors", %{
    tmp_dir: dir
  } do
    {server, _provider, store} = connect(dir, [])

    for n <- 1..51 do
      at = DateTime.add(~U[2026-01-01 00:00:00Z], n, :second)
      id = String.pad_leading("#{n}", 3, "0")

      :ok =
        Store.append(store, id, [
          Lemieux.Entry.new(:session, %{"cwd" => dir, "model" => "test:model"}, at: at),
          Lemieux.Entry.new(:user, %{"text" => "message #{n}"}, at: at)
        ])
    end

    request(server, 2, "session/list", %{"cwd" => dir})
    assert_receive {:wire, %{"id" => 2, "result" => %{"sessions" => page, "nextCursor" => "50"}}}
    assert length(page) == 50
    request(server, 3, "session/list", %{"cwd" => dir, "cursor" => "50"})
    assert_receive {:wire, %{"id" => 3, "result" => last}}
    assert [%{"sessionId" => "001"}] = last["sessions"]
    refute Map.has_key?(last, "nextCursor")
    refute Enum.any?(page, &(&1["sessionId"] == "001"))

    for invalid <- [
          %{"cwd" => []},
          %{"cursor" => 1},
          %{"cursor" => "10001"},
          %{"cursor" => "-1"},
          %{"cursor" => "2suffix"}
        ] do
      request(server, 4, "session/list", invalid)
      assert_receive {:wire, %{"id" => 4, "error" => %{"code" => -32_602}}}
    end
  end

  test "an idle session rejects invalid commands and cross-workspace resumes", %{tmp_dir: dir} do
    {server, provider, _store} = connect(dir, [])
    id = open(server, dir)

    for {method, params} <- [
          {"session/cancel", %{}},
          {"session/close", %{}},
          {"session/resume", %{"cwd" => dir}},
          {"session/prompt", %{"sessionId" => id, "prompt" => []}},
          {"_lemieux/steer", %{"sessionId" => id, "text" => 0}},
          {"_lemieux/fork", %{"sessionId" => id, "atSeq" => -1}},
          {"_lemieux/configure", %{"sessionId" => id, "reasoningEffort" => "unknown"}},
          {"session/resume", %{"sessionId" => id, "cwd" => Path.dirname(dir)}}
        ] do
      request(server, 3, method, params)
      assert_receive {:wire, %{"id" => 3, "error" => %{"code" => -32_602}}}
    end

    request(server, 4, "session/close", %{"sessionId" => id})
    assert_receive {:wire, %{"id" => 4, "result" => %{}}}
    request(server, 5, "session/resume", %{"sessionId" => id, "cwd" => Path.dirname(dir)})
    assert_receive {:wire, %{"id" => 5, "error" => %{"code" => -32_602}}}

    for method <- ["session/resume", "session/set_config_option"] do
      request(server, 6, method, %{"sessionId" => "UNKNOWN", "cwd" => dir})
      assert_receive {:wire, %{"id" => 6, "error" => %{"code" => -32_002}}}
    end

    assert Scripted.requests(provider) == []
  end

  test "a resource link becomes text and v2 resume advertises the durable idle state", %{
    tmp_dir: dir
  } do
    {server, provider, store} = connect(dir, [Scripted.complete("read it")], 2)
    id = open(server, dir)

    request(server, 3, "session/prompt", %{
      "sessionId" => id,
      "prompt" => [
        %{"type" => "text", "text" => "explain"},
        %{"type" => "resource_link", "uri" => "file:///example", "name" => "file"}
      ]
    })

    assert_receive {:wire, %{"id" => 3, "result" => %{"messageId" => _}}}
    assert_receive {:wire, %{"params" => %{"update" => %{"state" => "idle"}}}}
    assert {:ok, entries} = Store.read(store, id)

    assert Enum.find(entries, &(&1.type == :user)).payload["text"] ==
             "explain\nResource file: file:///example"

    request(server, 4, "session/resume", %{"sessionId" => id, "cwd" => dir})
    assert_receive {:wire, %{"params" => %{"update" => %{"state" => "idle"}}}}

    assert_receive {:wire,
                    %{
                      "params" => %{
                        "update" => %{
                          "sessionUpdate" => "session_info_update",
                          "updatedAt" => timestamp
                        }
                      }
                    }}

    assert {:ok, _, 0} = DateTime.from_iso8601(timestamp)
    assert_receive {:wire, %{"id" => 4, "result" => %{"sessionId" => ^id}}}
    assert length(Scripted.requests(provider)) == 1
  end

  test "cancellation notifications ignore unknown sessions and stop only the active turn", %{
    tmp_dir: dir
  } do
    owner = self()

    {server, provider, _store} =
      connect(dir, [
        fn _ ->
          send(owner, :started)
          [{:delay, 60_000}]
        end
      ])

    id = open_and_prompt(server, dir)
    assert_receive :started
    request(server, 4, "_lemieux/steer", %{"sessionId" => id, "text" => "check first"})
    assert_receive {:wire, %{"id" => 4, "result" => %{}}}

    for session <- ["UNKNOWN", id] do
      Server.receive_message(server, %{
        "jsonrpc" => "2.0",
        "method" => "session/cancel",
        "params" => %{"sessionId" => session}
      })
    end

    assert_receive {:wire, %{"id" => 3, "result" => %{"stopReason" => "cancelled"}}}
    assert length(Scripted.requests(provider)) == 1
    refute_received {:wire, %{"id" => nil}}
  end

  test "read_frames handles large byte-by-byte frames, exact limit, oversize, and partial EOF" do
    large = String.duplicate("a", 128_000)
    payload = large <> "\n{\"ok\":true}\npartial-without-newline"

    assert :ok =
             ACP.read_frames(byte_reader(payload), fn line -> send(self(), {:frame, line}) end)

    assert_receive {:frame, ^large}
    assert_receive {:frame, "{\"ok\":true}"}
    refute_receive {:frame, _partial}, 20

    # Exact max_line passes; max_line + 1 fails incrementally without waiting for newline.
    assert :ok =
             ACP.read_frames(
               byte_reader("abcd\n"),
               fn line -> send(self(), {:exact, line}) end,
               4
             )

    assert_receive {:exact, "abcd"}

    read_byte = byte_reader("abcdef")

    assert {:error, :oversized} =
             ACP.read_frames(
               read_byte,
               fn _line -> flunk("oversized line must not be emitted") end,
               4
             )

    assert read_byte.() == "f"
  end

  defp byte_reader(payload) do
    agent = start_supervised!({Agent, fn -> payload end}, id: make_ref())

    fn ->
      Agent.get_and_update(agent, fn
        <<byte::binary-size(1), rest::binary>> -> {byte, rest}
        "" -> {:eof, ""}
      end)
    end
  end

  test "a dead session is isolated and never crashes ACP.Server or sibling sessions", %{
    tmp_dir: dir
  } do
    {server, _provider, _store} = connect(dir, [Scripted.complete("sibling ok")])
    id1 = open(server, dir)
    id2 = open(server, dir)

    {dead_pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^dead_pid, :normal}

    # Replace id1's pid directly so the next Session.* call catches :exit before any :DOWN arrives.
    real_pid1 = :sys.get_state(server).sessions[id1].pid
    :sys.replace_state(server, fn s -> put_in(s.sessions[id1].pid, dead_pid) end)
    Runtime.stop_session(real_pid1)

    prompt(server, id1, 10)

    assert_receive {:wire, %{"id" => 10, "error" => %{"code" => -32_603}}}
    refute Map.has_key?(:sys.get_state(server).sessions, id1)
    assert Map.has_key?(:sys.get_state(server).sessions, id2)

    prompt(server, id2, 11, "still alive")

    assert_receive {:wire, %{"id" => 11, "result" => %{"stopReason" => "end_turn"}}}
  end

  test "_lemieux/fork populates config_options, inherits servers, and enforces the 16-session cap",
       %{tmp_dir: dir} do
    mcp_fixture = Path.expand("../../fixtures/mcp_server.py", __DIR__)
    {server, _provider, _store} = connect(dir, [Scripted.complete("done")])

    request(server, 2, "session/new", %{
      "cwd" => dir,
      "mcpServers" => [
        %{
          "name" => "echo",
          "command" => "python3",
          "args" => [mcp_fixture, "duplex"],
          "env" => []
        }
      ]
    })

    assert_receive {:wire, %{"id" => 2, "result" => %{"sessionId" => id}}}
    prompt(server, id)
    assert_receive {:wire, %{"id" => 3, "result" => %{"stopReason" => "end_turn"}}}

    source = :sys.get_state(server).sessions[id]
    assert [%{"name" => "echo"}] = source.servers
    assert Enum.any?(source.config_options, &(&1["id"] == "model"))

    request(server, 20, "_lemieux/fork", %{"sessionId" => id})
    assert_receive {:wire, %{"id" => 20, "result" => %{"sessionId" => forked}}}
    forked_state = :sys.get_state(server).sessions[forked]
    assert forked_state.config_options == source.config_options
    assert forked_state.servers == source.servers

    for n <- 3..16 do
      req_id = 100 + n
      request(server, req_id, "session/new", %{"cwd" => dir, "mcpServers" => []})
      assert_receive {:wire, %{"id" => ^req_id, "result" => %{"sessionId" => _}}}
    end

    assert map_size(:sys.get_state(server).sessions) == 16
    request(server, 200, "_lemieux/fork", %{"sessionId" => id})

    assert_receive {:wire,
                    %{
                      "id" => 200,
                      "error" => %{
                        "code" => -32_603,
                        "message" => "Connection session limit reached"
                      }
                    }}

    assert map_size(:sys.get_state(server).sessions) == 16
  end
end
