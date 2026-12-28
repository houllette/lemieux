defmodule Lemieux.CLI.HistoryTest do
  use ExUnit.Case, async: true

  alias Lemieux.Entry
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    store = JSONL.new(tmp_dir)

    entries = [
      Entry.new(:user, %{"text" => "what is in the file?"}),
      Entry.new(:assistant, %{
        "content" => [%{"type" => "text", "text" => "let me look"}],
        "tool_calls" => [%{"id" => "t1", "name" => "read", "arguments" => %{"path" => "a.txt"}}]
      }),
      Entry.new(:tool_result, %{
        "call_id" => "t1",
        "name" => "read",
        "arguments" => %{"path" => "a.txt"},
        "output" => "alpha",
        "error" => false
      }),
      Entry.new(:assistant, %{"content" => [%{"type" => "text", "text" => "it says alpha"}]})
    ]

    :ok = Store.append(store, "stored", entries)

    %{store: store, tmp_dir: tmp_dir, entries: entries}
  end

  defp lmx(argv, context, opts \\ []) do
    opts =
      Keyword.merge(
        [
          store: context.store,
          provider: Scripted.new([]),
          supervisor: :"lemieux_history_test_#{System.unique_integer([:positive])}"
        ],
        opts
      )

    argv = argv ++ ["--sessions-dir", context.tmp_dir]

    LemieuxTest.CLI.lmx(argv, opts)
  end

  defp configure(context, tools) do
    :ok =
      Store.append(context.store, "configured", [
        Entry.new(:session, %{
          "model" => "test:recorded",
          "system" => "be terse",
          "tools" => tools,
          "cwd" => "/tmp"
        })
      ])
  end

  test "the log separates measured helper work from claims and omits private content", context do
    state = fn namespace, value, usage ->
      Entry.new(:extension_state, %{"namespace" => namespace, "value" => value}, usage: usage)
    end

    :ok =
      Store.append(context.store, "observed", [
        Entry.new(:session, %{"model" => "test:model", "tools" => ["stale"]}),
        Entry.new(:request, %{"tools" => []}),
        Entry.new(:fork, %{"from" => "parent", "at" => "entry"}),
        Entry.new(:assistant, %{
          "content" => [
            %{"type" => "thinking", "text" => "private notes"},
            %{"type" => "unknown", "text" => "private unknown"}
          ],
          "tool_calls" => [%{"name" => "status", "arguments" => %{"count" => 1}}]
        }),
        Entry.new(:tool_result, %{"output" => "first\nprivate detail"}),
        Entry.new(:tool_result, %{"output" => nil}),
        state.(
          "systemone_inference.view",
          %{"applied" => false, "views" => [], "effort" => "low"},
          nil
        ),
        state.("systemone_inference.extraction", %{"latency_ms" => 27}, %{"cost_usd" => 1}),
        state.("systemone_inference.extraction", %{"latency_ms" => 5, "stopped" => true}, %{}),
        state.("systemone_inference.extraction", %{"latency_ms" => "private claim"}, %{}),
        state.(
          "lemieux.mcp.selection",
          %{"suggested_for" => "r1", "selected" => %{"private" => %{}}},
          nil
        ),
        Entry.new(:cancelled, %{})
      ])

    assert %{status: :ok, stdout: log} = lmx(["log", "observed"], context)

    for expected <- [
          "tools: none",
          "forked from parent at entry",
          "status",
          "first …",
          "System One shadow: low reasoning effort",
          "1 call · 27 ms · $1",
          "1 call (failed) · 5 ms · unknown cost",
          "1 suggested schemas",
          "cancelled"
        ] do
      assert log =~ expected
    end

    refute log =~ "private"
    refute log =~ "stale"
  end

  test "bad selectors and missing request ids return actionable usage errors", context do
    for {argv, message} <- [
          {["request", "stored"], "log SESSION --jsonl"},
          {["request", "stored", "absent"], "no request absent"},
          {["fork", "stored", "--at-seq=-1"], "must be non-negative"},
          {["fork", "stored", "--at-turn=0"], "must be positive"},
          {["fork", "stored", "--at-seq", "99"], "no sequence 99"},
          {["fork", "stored", "--at-turn", "99"], "no completed turn 99"}
        ] do
      assert %{status: {:error, 1}, stderr: error} = lmx(argv, context)
      assert error =~ message
    end

    assert {:ok, entries} = Store.read(context.store, "stored")
    assert Enum.map(entries, & &1.id) == Enum.map(context.entries, & &1.id)
  end

  describe "log" do
    test "a call without an argument map still leaves the rest of the log readable", context do
      calls = [%{"name" => "status", "arguments" => nil}]

      :ok =
        Store.append(context.store, "incomplete", [
          Entry.new(:assistant, %{"tool_calls" => calls}),
          Entry.new(:user, %{"text" => "next turn"})
        ])

      assert %{status: :ok, stdout: output} = lmx(["log", "incomplete"], context)
      assert output =~ "status"
      assert output =~ "next turn"
    end

    test "renders a stored transcript", context do
      assert %{status: :ok, stdout: output} = lmx(["log", "stored"], context)
      assert output =~ "what is in the file?"
      assert output =~ "it says alpha"
    end

    test "a stop hook's message is labelled as lmx's, not the person's", context do
      :ok =
        Store.append(context.store, "hooked", [
          Entry.new(:user, %{"text" => "do the steps"}),
          Entry.new(:user, %{
            "text" => "[lmx continue] You ended your turn, but your plan still has open tasks:",
            "stop_hook" => true
          })
        ])

      assert %{status: :ok, stdout: output} = lmx(["log", "hooked"], context)

      assert output =~ "you: do the steps"
      assert output =~ "lmx: [lmx continue] You ended your turn"
      refute output =~ "you: [lmx continue]"
    end

    test "shows the tools that ran, not just what was said", context do
      assert %{status: :ok, stdout: output} = lmx(["log", "stored"], context)

      assert output =~ "read"
      assert output =~ "alpha"
    end

    test "--jsonl preserves every durable entry for machine consumers", context do
      assert %{status: :ok, stdout: output} = lmx(["log", "stored", "--jsonl"], context)

      decoded = output |> String.split("\n", trim: true) |> Enum.map(&Entry.decode!/1)
      assert decoded == context.entries
    end

    # The whole point of an owned transcript: reading it back costs nothing and
    # asks nobody.
    test "makes no request to any provider", context do
      provider = Scripted.new([])

      assert %{status: :ok} = lmx(["log", "stored"], context, provider: provider)
      assert Scripted.requests(provider) == []
    end

    test "shows what the session was configured with", context do
      configure(context, ["Elixir.Lemieux.Tools.Read"])

      assert %{status: :ok, stdout: output} = lmx(["log", "configured"], context)

      assert output =~ "test:recorded"
      assert output =~ "read"
    end

    test "an unknown session is an error on stderr", context do
      assert %{status: {:error, 1}, stdout: "", stderr: error} = lmx(["log", "nope"], context)
      assert error =~ "no stored session has the id or name nope"
    end

    test "log needs a session id", context do
      assert %{status: {:error, 1}} = lmx(["log"], context)
    end
  end

  describe "request" do
    test "prints a canonical request entry as JSON", context do
      request =
        Entry.new(:request, %{
          "id" => "req-1",
          "kind" => "turn",
          "model" => "test:model",
          "entry_ids" => [],
          "tools" => [],
          "params" => %{},
          "sha256" => "abc"
        })

      :ok = Store.append(context.store, "requests", [request])
      assert %{status: :ok, stdout: output} = lmx(["request", "requests", "req-1"], context)
      assert Entry.decode!(String.trim(output)) == request
    end
  end

  describe "fork" do
    # So `lmx fork ... | xargs lmx --resume` works, anything else belongs on stderr.
    test "prints only the id of the new transcript on stdout", context do
      assert %{status: :ok, stdout: output} = lmx(["fork", "stored"], context)

      id = String.trim(output)
      assert {:ok, entries} = Store.read(context.store, id)
      assert output == id <> "\n"
      assert List.last(entries).type == :fork
    end

    test "--unsafe --at permits an explicitly chosen mid-turn entry", context do
      at = Enum.at(context.entries, 0).id

      assert %{status: :ok, stdout: output} =
               lmx(["fork", "stored", "--at", at, "--unsafe"], context)

      id = String.trim(output)

      assert {:ok, entries} = Store.read(context.store, id)
      assert Enum.map(entries, & &1.type) == [:user, :fork]
    end

    test "a mid-turn cut is rejected by default", context do
      at = Enum.at(context.entries, 0).id

      assert %{status: {:error, 1}, stdout: ""} = lmx(["fork", "stored", "--at", at], context)
    end

    test "--at-turn selects a safe completed assistant turn", context do
      assert %{status: :ok, stdout: output} = lmx(["fork", "stored", "--at-turn", "2"], context)
      id = String.trim(output)

      assert {:ok, entries} = Store.read(context.store, id)
      assert Enum.map(entries, & &1.type) == [:user, :assistant, :tool_result, :assistant, :fork]
    end

    test "an unknown cut point is an error, not a whole-transcript fork", context do
      assert %{status: {:error, 1}, stdout: ""} = lmx(["fork", "stored", "--at", "nope"], context)
    end

    test "forking an unknown session is an error", context do
      assert %{status: {:error, 1}} = lmx(["fork", "nope"], context)
    end

    test "fork needs a session id", context do
      assert %{status: {:error, 1}} = lmx(["fork"], context)
    end
  end

  describe "run --resume" do
    test "continues a stored transcript rather than starting a new one", context do
      provider = Scripted.new([[{:text_delta, "still alpha"}, {:done, :stop}]])

      assert %{status: :ok} =
               lmx(["run", "--resume", "stored", "and now?"], context, provider: provider)

      assert [%{entries: entries}] = Scripted.requests(provider)
      assert length(entries) == 6
      assert List.last(entries).payload == %{"text" => "and now?"}
    end

    # The CLI always has a model to hand — its own default — so it must pass it
    # only when somebody actually asked for one, or every resume would quietly
    # switch the conversation's model.
    test "keeps the recorded model when --model is not given", context do
      configure(context, [])

      provider = Scripted.new([[{:done, :stop}]])
      # `--bare`, because `lmx run` now composes the repository's workspace
      # over a resumed session's prompt, as the terminal UI does; what this
      # test pins is the model, and the recorded prompt and tools with it.
      assert %{status: :ok} =
               lmx(["run", "--bare", "--resume", "configured", "hi"], context, provider: provider)

      assert [%{model: "test:recorded", system: "be terse", tools: []}] =
               Scripted.requests(provider)
    end

    test "an explicit --model still wins", context do
      configure(context, [])

      provider = Scripted.new([[{:done, :stop}]])

      assert %{status: :ok} =
               lmx(["run", "--resume", "configured", "--model", "test:asked-for", "hi"], context,
                 provider: provider
               )

      assert [%{model: "test:asked-for"}] = Scripted.requests(provider)
    end

    test "resuming a session that does not exist is a usage error", context do
      assert %{status: {:error, 2}} = lmx(["run", "--resume", "nope", "hello"], context)
    end
  end
end
