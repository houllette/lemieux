defmodule Lemieux.ActivityDigestExampleTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Lemieux.Agent.Definition
  alias Lemieux.CLI
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store

  @dir Path.expand("../../examples/agents/activity-digest", __DIR__)
  Code.require_file(Path.join(@dir, "host.exs"))
  @moduletag :tmp_dir
  @start ~U[2026-01-01 12:00:00Z]
  @value %{"summary" => "Inventory sync completed.", "highlights" => ["Synced 62 records."]}

  setup %{tmp_dir: dir} do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    {:ok, definition} = Definition.load(@dir)

    %{
      definition: definition,
      events: File.read!(Path.join(@dir, "events.json")) |> JSON.decode!(),
      host: [supervisor: __MODULE__, store: Store.JSONL.new(Path.join(dir, "sessions"))],
      destination: Path.join(dir, "digests")
    }
  end

  test "adjacent five-minute windows partition their boundary event", %{events: events} do
    assert {:ok, prompt} = ActivityDigest.prepare(@start, events)
    assert %{"events" => selected, "window_end" => "2026-01-01T12:05:00Z"} = JSON.decode!(prompt)

    assert Enum.map(selected, & &1["message"]) == [
             "Started the inventory sync.",
             "Synced 62 inventory records."
           ]

    assert {:ok, next} = ActivityDigest.prepare(DateTime.add(@start, 300, :second), events)
    assert [%{"message" => "Closed the maintenance window."}] = JSON.decode!(next)["events"]
    assert {:ok, empty} = ActivityDigest.prepare(DateTime.add(@start, 600, :second), events)
    assert JSON.decode!(empty)["events"] == []

    assert {:error, :invalid_event} =
             ActivityDigest.prepare(@start, events ++ [%{"at" => "yesterday", "message" => "x"}])

    assert {:error, :invalid_events} = ActivityDigest.prepare(@start, %{})
  end

  test "a completed session and the CLI can deliver the same saved digest after shutdown", ctx do
    assert {:ok, prompt} = ActivityDigest.prepare(@start, ctx.events)
    scripted = Scripted.new([Scripted.complete(JSON.encode!(@value))])
    host = Keyword.put(ctx.host, :provider, scripted)
    assert {:ok, result} = Definition.run(ctx.definition, prompt, host)

    cli_provider = Scripted.new([Scripted.complete(JSON.encode!(@value))])
    argv = ["run", "--config", "none", "--agent", @dir, "--output-format", "json", "-"]
    cli_opts = Keyword.merge(ctx.host, provider: cli_provider, stdin: prompt, cwd: ctx.tmp_dir)

    assert {{:ok, _stderr}, stdout} =
             with_io(fn -> with_io(:stderr, fn -> CLI.run(argv, cli_opts) end) end)

    cli_result = JSON.decode!(stdout)
    assert cli_result["structured_result"] == result.structured_result
    assert Lemieux.sessions(__MODULE__) == []

    # Simulate an unavailable destination after the model has already finished.
    File.write!(ctx.destination, "occupied")
    assert {:error, _reason} = deliver(ctx, result.session_id)
    File.rm!(ctx.destination)

    deliveries =
      [result.session_id, cli_result["session_id"]]
      |> Task.async_stream(&deliver(ctx, &1), max_concurrency: 2)
      |> Enum.to_list()

    assert [{:ok, {:ok, path}}, {:ok, {:ok, same_path}}] = deliveries
    assert path == same_path
    assert Path.dirname(path) == ctx.destination
    assert File.ls!(ctx.destination) == ["digest-#{DateTime.to_unix(@start, :microsecond)}.json"]
    assert JSON.decode!(File.read!(path)) == @value

    for provider <- [scripted, cli_provider] do
      assert [%{tools: [], entries: entries}] = Scripted.requests(provider)
      assert for(entry <- entries, entry.type == :user, do: entry.payload["text"]) == [prompt]
    end
  end

  test "invalid and conflicting results cannot change the published digest", ctx do
    assert {:ok, prompt} = ActivityDigest.prepare(@start, [])

    run = fn value ->
      provider = Scripted.new([Scripted.complete(JSON.encode!(value))])
      Definition.run(ctx.definition, prompt, Keyword.put(ctx.host, :provider, provider))
    end

    assert {:error, %{session_id: invalid}} = run.(Map.put(@value, "destination", "elsewhere"))
    assert {:error, :no_validated_result} = deliver(ctx, invalid)
    refute File.exists?(ctx.destination)

    empty_digest = %{"summary" => "No activity.", "highlights" => []}
    assert {:ok, first} = run.(empty_digest)
    assert {:ok, second} = run.(%{empty_digest | "summary" => "Window was quiet."})
    assert {:ok, path} = deliver(ctx, first.session_id)
    assert {:error, :delivery_conflict} = deliver(ctx, second.session_id)
    assert JSON.decode!(File.read!(path)) == empty_digest
  end

  test "delivery uses the job window when a hook rewrites the effective prompt", ctx do
    {:ok, input} = ActivityDigest.prepare(@start, ctx.events)
    hooks = [user_prompt: fn _text, _context -> {:rewrite, "redacted events"} end]
    provider = Scripted.new([Scripted.complete(JSON.encode!(@value))])
    host = Keyword.merge(ctx.host, provider: provider, hooks: hooks)
    assert {:ok, run} = Definition.run(ctx.definition, input, host)
    assert {:ok, path} = deliver(ctx, run.session_id)
    assert Path.basename(path) == "digest-#{DateTime.to_unix(@start, :microsecond)}.json"
  end

  test "replay requires the original profile and schema", ctx do
    assert {:ok, prompt} = ActivityDigest.prepare(@start, ctx.events)
    provider = Scripted.new([Scripted.complete(JSON.encode!(@value))])

    assert {:ok, run} =
             Definition.run(ctx.definition, prompt, Keyword.put(ctx.host, :provider, provider))

    for {field, update} <- [
          {"profile.json", &put_in(&1, ["options", "system"], "Summarize maintenance only.")},
          {"result.schema.json", &Map.put(&1, "description", "Revised digest")}
        ] do
      other_dir = Path.join(ctx.tmp_dir, "other-" <> field)
      File.cp_r!(@dir, other_dir)
      file = Path.join(other_dir, field)
      File.write!(file, file |> File.read!() |> JSON.decode!() |> update.() |> JSON.encode!())
      assert {:ok, other} = Definition.load(other_dir)

      assert {:error, :no_validated_result} =
               deliver(%{ctx | definition: other}, run.session_id)
    end

    refute File.exists?(ctx.destination)
    assert {:ok, _path} = deliver(ctx, run.session_id)
  end

  defp deliver(ctx, id) do
    job = %{session_id: id, window_start: @start}
    ActivityDigest.deliver(ctx.definition, ctx.host[:store], job, ctx.destination)
  end
end
