defmodule Lemieux.CLI.TeamRoutesTest do
  use ExUnit.Case, async: true

  alias LemieuxTest.{CLI, HTTPFixture, Paths, SessionFixtures}

  @moduletag :tmp_dir
  @model "moonshotai/Kimi-K3.1-Pro"
  setup {SessionFixtures, :runtime}

  test "the stock CLI keeps two configured connections and their conversations separate", ctx do
    owner = self()

    worker =
      HTTPFixture.chat_completion(
        fn path, headers, body ->
          send(owner, {:worker, path, headers["authorization"], JSON.decode!(body)})
        end,
        "Worker evidence 314."
      )

    lead =
      HTTPFixture.url(
        fn path, headers, body, _socket ->
          request = JSON.decode!(body)
          send(owner, {:lead, path, headers["authorization"], request})
          respond(request)
        end,
        requests: 3
      )

    config =
      Paths.write_config(ctx.tmp_dir, %{
        "version" => 1,
        "capture" => false,
        "providers" => %{
          "vllm" => route(lead, "lead-fixture", "vllm:primary"),
          "baseten" => route(worker, "worker-fixture", "baseten:" <> @model)
        },
        "teams" => %{
          "profiles" => %{"qa" => %{"model" => "baseten:" <> @model, "tools" => []}}
        }
      })

    argv =
      ~w(run --team --model vllm:primary --max-requests 3 --no-sandbox --bare --no-user-extensions --config) ++
        [config, "Private lead question 271."]

    run = CLI.lmx(argv, Map.put(ctx, :supervisor, ctx.runtime), terminal?: false)
    assert run.status == :ok, run.stderr
    assert run.stdout == "Verified.\n"
    assert_receive {:lead, "/v1/chat/completions", "Bearer lead-fixture", %{"model" => "primary"}}
    assert_receive {:worker, "/v1/chat/completions", "Bearer worker-fixture", task}
    assert task["model"] == @model
    assert [%{"function" => %{"name" => "team"}}] = task["tools"]
    assert JSON.encode!(task["messages"]) =~ "Check the contract."
    refute JSON.encode!(task) =~ "Private lead question 271."
    refute JSON.encode!(task) =~ "lead-fixture"

    assert_receive {:lead, _, "Bearer lead-fixture", _}
    assert_receive {:lead, _, "Bearer lead-fixture", last}
    assert JSON.encode!(last["messages"]) =~ "Worker evidence 314."
    refute JSON.encode!(last) =~ "worker-fixture"
  end

  defp route(url, key, model) do
    %{
      "api_key" => key,
      "base_url" => url <> "/v1",
      "model" => model,
      "discover_context_window" => false
    }
  end

  defp respond(%{"messages" => messages}) do
    chunks =
      case Enum.count(messages, &(&1["role"] == "tool")) do
        0 -> call(%{"action" => "spawn", "profile" => "qa", "task" => "Check the contract."})
        1 -> call(%{"action" => "wait"})
        _ -> [%{choices: [%{index: 0, delta: %{content: "Verified."}, finish_reason: "stop"}]}]
      end

    %{
      status: 200,
      headers: [{"content-type", "text/event-stream"}],
      body: HTTPFixture.openai_sse(chunks)
    }
  end

  defp call(args) do
    call = %{
      index: 0,
      id: args["action"],
      type: "function",
      function: %{name: "team", arguments: JSON.encode!(args)}
    }

    [
      %{choices: [%{index: 0, delta: %{tool_calls: [call]}}]},
      %{choices: [%{index: 0, delta: %{}, finish_reason: "tool_calls"}]}
    ]
  end
end
