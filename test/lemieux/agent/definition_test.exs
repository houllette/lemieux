defmodule Lemieux.Agent.DefinitionTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Definition
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir
  @schema %{
    "type" => "object",
    "required" => ["ok"],
    "properties" => %{"ok" => %{"type" => "boolean"}}
  }

  defmodule Lookup do
    @behaviour Lemieux.Tool
    def name, do: "lookup"
    def description, do: "Return a fixture value."
    def schema, do: %{"type" => "object", "properties" => %{}}
    def run(_args, _ctx), do: {:ok, "resolved"}
  end

  setup %{tmp_dir: dir} do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})

    profile = %{
      "execution" => "live",
      "model" => "test:model",
      "tools" => [],
      "options" => %{
        "system" => "Summarize the input.",
        "max_turns" => 3,
        "max_requests" => 2,
        "max_cost_usd" => nil,
        "usage_mode" => "quota",
        "max_tokens" => 500,
        "reasoning_effort" => "default",
        "temperature" => 0
      }
    }

    File.write!(Path.join(dir, "profile.json"), JSON.encode!(profile))
    File.write!(Path.join(dir, "result.schema.json"), JSON.encode!(@schema))

    %{
      dir: dir,
      profile: profile,
      host: [supervisor: __MODULE__, store: JSONL.new(Path.join(dir, "sessions")), cwd: dir]
    }
  end

  test "load reports the bad asset, including non-regular and oversized files", ctx do
    schema = Path.join(ctx.dir, "result.schema.json")

    for {bytes, expected} <- [
          {"", :invalid_json},
          {"{", :invalid_json},
          {JSON.encode!(Map.put(@schema, "$ref", "https://example.test/schema")),
           :invalid_schema},
          {String.duplicate(" ", 48_001), :file_too_large}
        ] do
      File.write!(schema, bytes)
      assert {:error, {^schema, ^expected}} = Definition.load(ctx.dir)
    end

    File.rm!(schema)
    assert {:error, {^schema, :enoent}} = Definition.load(ctx.dir)
    File.mkdir!(schema)
    assert {:error, {^schema, :not_regular_file}} = Definition.load(ctx.dir)

    path = Path.join(ctx.dir, "profile.json")
    File.write!(path, "{}")
    assert {:error, {^path, :invalid_session_profile}} = Definition.load(ctx.dir)
  end

  test "a loaded definition remains usable after both source files change", ctx do
    assert {:ok, definition} = Definition.load(ctx.dir)

    for name <- ["profile.json", "result.schema.json"],
        do: File.write!(Path.join(ctx.dir, name), "{}")

    provider = Scripted.new([Scripted.complete(~s({"ok":true}))])

    assert {:ok, %{structured_result: %{"value" => %{"ok" => true}}}} =
             Definition.run(definition, "report", Keyword.put(ctx.host, :provider, provider))

    assert [%{tools: [], system: system}] = Scripted.requests(provider)
    assert system =~ "Summarize the input."
    assert Lemieux.sessions(__MODULE__) == []
  end

  test "a saved single-prompt result can be read after shutdown, under its original ID", ctx do
    assert {:ok, definition} = Definition.load(ctx.dir)
    store = ctx.host[:store]
    provider = Scripted.new([Scripted.complete(~s({"ok":true}))])
    prompt = "exact input\n"

    assert {:ok, result} =
             Definition.run(definition, prompt, Keyword.put(ctx.host, :provider, provider))

    id = result.session_id
    assert {:ok, fork} = Lemieux.Transcript.fork(store, id, nil, unsafe: true)

    stop_supervised!(Lemieux.Supervisor)

    assert Definition.read_result(definition, store, id) ==
             {:ok, Map.put(result, :prompt, prompt)}

    assert {:error, :no_validated_result} = Definition.read_result(definition, store, fork)
    assert {:error, :not_found} = Definition.read_result(definition, store, Lemieux.ID.generate())
  end

  test "a checked read requires the host identifiers recorded before prompt rewrites", ctx do
    {:ok, definition} = Definition.load(ctx.dir)
    provider = Scripted.new([Scripted.complete(~s({"ok":true}))])
    store = ctx.host[:store]
    ids = %{"tenant_id" => "tenant-a", "job_id" => "job-42"}

    hooks = [
      user_prompt: fn _, _ -> {:rewrite, "saved input"} end,
      prepare_next_turn: fn request, _ ->
        entries =
          Enum.map(request.entries, fn
            %{type: :user} = entry -> put_in(entry.payload["text"], "provider input")
            entry -> entry
          end)

        {:ok, %{request | entries: entries}}
      end
    ]

    opts = Keyword.merge(ctx.host, provider: provider, hooks: hooks, correlation_ids: ids)
    assert {:ok, %{session_id: id}} = Definition.run(definition, "original", opts)
    assert [request] = Scripted.requests(provider)
    assert Enum.find(request.entries, &(&1.type == :user)).payload["text"] == "provider input"
    stop_supervised!(Lemieux.Supervisor)

    assert {:ok, %{prompt: "saved input"}} =
             Definition.read_result(definition, store, id, correlation_ids: ids)

    for wrong <- [%{ids | "tenant_id" => "tenant-b"}, %{"missing" => "job-42"}] do
      assert {:error, :no_validated_result} =
               Definition.read_result(definition, store, id, correlation_ids: wrong)
    end

    {:ok, entries} = Store.read(store, id)

    changed =
      Enum.map(entries, fn
        %{type: :harness_snapshot} = entry ->
          put_in(entry.payload["correlations"]["job_id"], "other")

        entry ->
          entry
      end)

    restored = JSONL.new(Path.join(ctx.dir, "edited"))
    :ok = Store.append(restored, id, changed)

    assert {:error, :no_validated_result} =
             Definition.read_result(definition, restored, id,
               correlation_ids: %{"job_id" => "other"}
             )
  end

  test "a missing host binding cannot satisfy a checked read", ctx do
    {:ok, definition} = Definition.load(ctx.dir)
    provider = Scripted.new([Scripted.complete(~s({"ok":true}))])
    opts = Keyword.put(ctx.host, :provider, provider)
    assert {:ok, %{session_id: id}} = Definition.run(definition, "job-42", opts)

    assert {:error, :no_validated_result} =
             Definition.read_result(definition, ctx.host[:store], id,
               correlation_ids: %{"job_id" => "job-42"}
             )

    for ids <- [nil, %{}, %{"job_id" => ""}, %{"session_id" => id}] do
      assert_raise ArgumentError, fn ->
        Definition.read_result(definition, ctx.host[:store], id, correlation_ids: ids)
      end

      assert_raise ArgumentError, fn ->
        Definition.run(definition, "job", Keyword.put(opts, :correlation_ids, ids))
      end
    end

    assert [_] = Scripted.requests(provider)
  end

  test "resuming with a new prompt makes the previous result ineligible", ctx do
    assert {:ok, definition} = Definition.load(ctx.dir)
    provider = Scripted.new([Scripted.complete(~s({"ok":true})), Scripted.complete("later")])
    host = Keyword.put(ctx.host, :provider, provider)
    assert {:ok, %{session_id: id}} = Definition.run(definition, "original", host)
    assert {:ok, %{text: "later"}} = Lemieux.run("another prompt", Keyword.put(host, :resume, id))

    assert {:error, :no_validated_result} =
             Definition.read_result(definition, ctx.host[:store], id)
  end

  test "only the original validated checkpoint is eligible", ctx do
    assert {:ok, definition} = Definition.load(ctx.dir)
    host = Keyword.put(ctx.host, :provider, Scripted.new([Scripted.complete(~s({"ok":true}))]))
    store = ctx.host[:store]

    assert {:ok, %{session_id: id, structured_result: report}} =
             Definition.run(definition, "input", host)

    assert {:ok, entries} = Store.read(store, id)
    {history, [checkpoint]} = Enum.split(entries, -1)
    restored = JSONL.new(Path.join(ctx.dir, "restored"))
    assert :ok = Store.append(restored, id, history)
    assert {:error, :no_validated_result} = Definition.read_result(definition, restored, id)

    invalid = put_in(checkpoint.payload["value"]["value"], %{"ok" => 42})
    assert :ok = Store.append(restored, id, [invalid])
    assert {:error, :no_validated_result} = Definition.read_result(definition, restored, id)

    assert {:ok, session} = Lemieux.resume_session(Keyword.put(host, :resume, id))

    assert {:ok, _} =
             Lemieux.Session.put_document(
               session,
               "lemieux.structured_result",
               1,
               Map.put(report, "value", %{"ok" => false})
             )

    stop_supervised!(Lemieux.Supervisor)
    assert {:error, :no_validated_result} = Definition.read_result(definition, store, id)
  end

  test "stop-hook feedback still belongs to the original prompt", ctx do
    {:ok, definition} = Definition.load(ctx.dir)
    provider = Scripted.new([Scripted.complete("draft"), Scripted.complete(~s({"ok":true}))])

    stop = fn _reason, context ->
      if context.stop_hook_active, do: :allow, else: {:deny, "revise"}
    end

    host = Keyword.merge(ctx.host, provider: provider, hooks: [stop: stop])

    assert {:ok, %{session_id: id, structured_result: report}} =
             Definition.run(definition, "check", host)

    assert {:ok, %{prompt: "check", structured_result: ^report}} =
             Definition.read_result(definition, ctx.host[:store], id)
  end

  test "registered tools run under the calling host's policy", ctx do
    path = Path.join(ctx.dir, "profile.json")
    File.write!(path, JSON.encode!(%{ctx.profile | "tools" => ["lookup"]}))
    assert {:error, {^path, :invalid_session_profile}} = Definition.load(ctx.dir)
    assert {:ok, definition} = Definition.load(ctx.dir, tool_registry: [Lookup])

    approval = [before_tool_call: fn _call, _ctx -> {:deny, "held for review"} end]

    for {policy, advertised, output, denied?} <- [
          {[], [Lookup], "resolved", false},
          {[hooks: approval], [Lookup], "held for review", true},
          {[disabled_tools: ["lookup"]], [], "is not available", true}
        ] do
      provider =
        Scripted.new([
          Scripted.tool_call("check", "lookup", %{}),
          Scripted.complete(~s({"ok":true}))
        ])

      host = Keyword.merge(ctx.host, [provider: provider, tool_registry: [Lookup]] ++ policy)
      assert {:ok, _result} = Definition.run(definition, "check", host)
      assert [%{tools: ^advertised}, second] = Scripted.requests(provider)

      assert [receipt] =
               for(entry <- second.entries, entry.type == :tool_result, do: entry.payload)

      assert receipt["output"] =~ output
      assert receipt["error"] == denied?
    end

    provider = Scripted.new([])

    assert {:error, {Lemieux.Extension.Profile, :invalid_session_profile}} =
             Definition.run(definition, "check", Keyword.put(ctx.host, :provider, provider))

    assert Scripted.requests(provider) == []
  end

  test "the request allowance is the lower of the profile and host budgets", ctx do
    for {profile_limit, host_limit} <- [{2, 1}, {1, 2}] do
      profile =
        ctx.profile
        |> Map.put("tools", ["read"])
        |> put_in(["options", "max_requests"], profile_limit)

      File.write!(Path.join(ctx.dir, "profile.json"), JSON.encode!(profile))
      assert {:ok, definition} = Definition.load(ctx.dir)

      provider =
        Scripted.new([
          Scripted.tool_call("read", "read", %{"path" => "profile.json"}),
          Scripted.complete(~s({"ok":true}))
        ])

      host = Keyword.merge(ctx.host, provider: provider, max_requests: host_limit)

      assert {:error, %{structured_result: %{"reason" => "incomplete_turn"}}} =
               Definition.run(definition, "check", host)

      assert length(Scripted.requests(provider)) == 1
    end
  end

  test "a wall-clock deadline returns the session reference and ends the owned session", ctx do
    assert {:ok, definition} = Definition.load(ctx.dir)

    provider =
      Scripted.new([Scripted.delayed(:timer.minutes(1), Scripted.complete(~s({"ok":true})))])

    assert {:error, %{session_id: id, reason: :deadline_exceeded}} =
             Definition.run(
               definition,
               "slow",
               Keyword.merge(ctx.host, provider: provider, run_deadline_ms: 100)
             )

    assert {:ok, _entries} = Lemieux.Store.read(ctx.host[:store], id)
    assert Lemieux.sessions(__MODULE__) == []
  end

  test "caller loss stops its session and the in-flight provider work", ctx do
    parent = self()

    provider =
      Scripted.new([
        fn _request ->
          send(parent, {:provider, self()})
          Scripted.delayed(:timer.minutes(1), Scripted.complete(~s({"ok":true})))
        end
      ])

    assert {:ok, definition} = Definition.load(ctx.dir)

    caller =
      spawn(fn ->
        Definition.run(definition, "slow", Keyword.put(ctx.host, :provider, provider))
      end)

    assert_receive {:provider, worker}
    [{_id, session}] = Lemieux.sessions(__MODULE__)
    session_ref = Process.monitor(session)
    worker_ref = Process.monitor(worker)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^session_ref, :process, ^session, _reason}
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, _reason}
  end

  test "a host shutdown during a turn returns its session ID", ctx do
    parent = self()

    provider =
      Scripted.new([
        fn _request ->
          send(parent, :working)
          Scripted.delayed(:timer.minutes(1), Scripted.complete(~s({"ok":true})))
        end
      ])

    assert {:ok, definition} = Definition.load(ctx.dir)

    task =
      Task.async(fn ->
        Definition.run(definition, "slow", Keyword.put(ctx.host, :provider, provider))
      end)

    assert_receive :working
    [{id, _session}] = Lemieux.sessions(__MODULE__)
    stop_supervised!(Lemieux.Supervisor)
    assert {:error, %{session_id: ^id, reason: {:session_down, :shutdown}}} = Task.await(task)
  end

  test "empty input and unknown host options start no request", ctx do
    assert {:ok, definition} = Definition.load(ctx.dir)
    provider = Scripted.new([])
    host = Keyword.put(ctx.host, :provider, provider)
    assert {:error, :empty_prompt} = Definition.run(definition, " \n ", host)

    assert_raise ArgumentError, fn ->
      Definition.run(definition, "report", Keyword.put(host, :tool_registy, []))
    end

    assert Scripted.requests(provider) == []
    assert Lemieux.sessions(__MODULE__) == []
  end
end
