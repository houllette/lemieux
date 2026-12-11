defmodule Lemieux.PRReviewExampleTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Lemieux.Agent.Definition
  alias Lemieux.CLI
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session.Document
  alias Lemieux.Store

  @example Path.expand("../../examples/agents/pr-review", __DIR__)
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    runtime = __MODULE__
    start_supervised!({Lemieux.Supervisor, name: runtime})

    {:ok, definition} = Definition.load(@example)

    %{
      definition: definition,
      diff: File.read!(Path.join(@example, "sample.diff")),
      host: [supervisor: runtime, store: Store.JSONL.new(Path.join(dir, "sessions")), cwd: dir]
    }
  end

  test "both hosts send the saved diff without tools and persist the same findings", context do
    value = %{
      "summary" => "Zero stock is shown as available.",
      "findings" => [
        %{
          "severity" => "P2",
          "file" => "lib/inventory.ex",
          "line" => 2,
          "explanation" => "A quantity of zero now passes the availability check.",
          "evidence" => ["quantity >= 0"]
        }
      ]
    }

    turn = Scripted.complete(JSON.encode!(value))
    embedded = Scripted.new([turn])
    cli = Scripted.new([turn])

    assert {:ok, %{session_id: id, structured_result: report}} =
             Definition.run(
               context.definition,
               context.diff,
               Keyword.put(context.host, :provider, embedded)
             )

    assert {:ok, json} = run_cli(context, cli)
    assert %{"status" => "validated", "value" => ^value} = report
    assert json["structured_result"] == report

    assert [embedded_request] = Scripted.requests(embedded)
    assert [cli_request] = Scripted.requests(cli)
    assert embedded_request.system == cli_request.system
    assert embedded_request.model == cli_request.model

    for request <- [embedded_request, cli_request] do
      assert request.tools == []

      assert for(entry <- request.entries, entry.type == :user, do: entry.payload["text"]) == [
               context.diff
             ]
    end

    for session_id <- [id, json["session_id"]] do
      assert {:ok, entries} = Store.read(context.host[:store], session_id)

      assert {:ok, %{value: ^report}} =
               Document.read(Enum.reverse(entries), "lemieux.structured_result")
    end

    assert Lemieux.sessions(context.host[:supervisor]) == []
  end

  test "both hosts treat references in external input and hook rewrites literally", ctx do
    File.write!(Path.join(ctx.tmp_dir, "notes.md"), "local fixture")
    input = "Review this change mentioning @notes.md"
    hooks = [user_prompt: fn text, _ctx -> {:rewrite, text <> " (checked)"} end]
    ctx = %{ctx | diff: input, host: Keyword.put(ctx.host, :hooks, hooks)}
    answer = Scripted.complete(~s({"summary":"OK","findings":[]}))
    embedded = Scripted.new([answer])
    cli = Scripted.new([answer])

    assert {:ok, run} =
             Definition.run(ctx.definition, input, Keyword.put(ctx.host, :provider, embedded))

    assert {:ok, _} = run_cli(ctx, cli)

    for provider <- [cli, embedded] do
      assert [request] = Scripted.requests(provider)
      user = Enum.find(request.entries, &(&1.type == :user))
      assert user.payload["text"] == input <> " (checked)"
      assert Map.get(user.payload, "attachments", []) == []
    end

    assert {:ok, saved} = Definition.read_result(ctx.definition, ctx.host[:store], run.session_id)
    assert saved.prompt == input <> " (checked)"
  end

  test "schema mismatches and incomplete turns return no publishable value", context do
    for {turn, reason} <- [
          {Scripted.complete(~s({"findings":[]})), "schema_mismatch"},
          {Scripted.complete(~s({"summary":"OK","findings":[]}), finish_reason: :length),
           "incomplete_turn"}
        ] do
      host = Keyword.put(context.host, :provider, Scripted.new([turn]))

      assert {:error, %{structured_result: report}} =
               Definition.run(context.definition, context.diff, host)

      assert %{"status" => "invalid", "reason" => ^reason} = report
      refute Map.has_key?(report, "value")

      assert {{:error, _exit_status}, json} = run_cli(context, Scripted.new([turn]))
      assert json["structured_result"] == report
      refute json["error"]["message"] =~ "--resume"
    end
  end

  defp run_cli(context, provider) do
    argv = [
      "run",
      "--config",
      "none",
      "--agent",
      @example,
      "--output-format",
      "json",
      "-"
    ]

    opts = Keyword.merge(context.host, provider: provider, stdin: context.diff)

    {{status, _stderr}, stdout} =
      with_io(fn -> with_io(:stderr, fn -> CLI.run(argv, opts) end) end)

    {status, JSON.decode!(stdout)}
  end
end
