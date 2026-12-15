defmodule PortableProcedureTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent
  alias Lemieux.Entry
  alias Lemieux.Harness
  alias Lemieux.Hooks
  alias Lemieux.Learning.Asset
  alias Lemieux.Learning.Asset.Source
  alias Lemieux.Request
  alias Lemieux.RequestSnapshot
  alias Lemieux.Tool.Override
  alias Lemieux.Tools.Write
  alias PortableProcedure.Receiver

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    {:ok, version} = Asset.new(attrs(), PortableProcedure.context())
    source = Path.join(root, "source")
    :ok = Source.write(version, source, PortableProcedure.context())
    supervisor = :"portable_example_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: supervisor})
    %{source: source, version: version, supervisor: supervisor}
  end

  test "a real session consumes packaged rules; removing the adaptation restores baseline behavior",
       ctx do
    for {mode, expected, requests} <- [
          {"baseline", ["alpha", "beta"], 2},
          {"adapted", ["alpha", "", "beta"], 4},
          {"rollback", ["alpha", "beta"], 2}
        ] do
      cwd = Path.join(ctx.tmp_dir, mode)
      File.mkdir!(cwd)
      File.write!(Path.join(cwd, "records.json"), JSON.encode!([" alpha ", "", " beta "]))
      input = %{prompt: "Normalize the records", cwd: cwd, timeout_ms: 10_000}

      assert {:ok, result} =
               Agent.run(PortableProcedure, input,
                 enabled: mode == "adapted",
                 source: ctx.source,
                 context: PortableProcedure.context([ctx.version.digest]),
                 supervisor: ctx.supervisor,
                 sessions_dir: Path.join(ctx.tmp_dir, "sessions")
               )

      assert JSON.decode!(File.read!(Path.join(cwd, "normalized.json"))) == expected
      assert result["rolled_back"]
      assert result["tool_metrics"]["requests"] == requests
      assert_delivery(result, mode)

      assert Enum.map(result["resolved_assets"], & &1["sha256"]) ==
               if(mode == "adapted", do: [ctx.version.digest], else: [])
    end
  end

  defp assert_delivery(result, mode) do
    entries = Enum.map(result["transcript"], &Entry.from_json!/1)
    reads = for %{type: :tool_result, payload: %{"name" => "skill"}} = read <- entries, do: read

    if mode == "adapted" do
      assert [body, policy] = reads
      assert body.payload["arguments"] == %{"name" => "preserve-records"}
      assert policy.payload["arguments"]["file"] == "references/rules.json"
      [_, _, write, _] = Enum.filter(entries, &(&1.type == :request))
      assert :ok = RequestSnapshot.verify(write.payload)

      for read <- reads do
        assert write.payload["audited_entry_sha256"][read.id] ==
                 RequestSnapshot.entry_digest(read)
      end
    else
      assert reads == []
    end
  end

  test "an imported source does not grant permission to use itself", ctx do
    File.write!(Path.join(ctx.tmp_dir, "records.json"), "[]")
    input = %{prompt: "Normalize", cwd: ctx.tmp_dir, timeout_ms: 10_000}

    assert {:error, _} =
             Agent.run(PortableProcedure, input,
               enabled: true,
               source: ctx.source,
               context: PortableProcedure.context(),
               supervisor: ctx.supervisor,
               sessions_dir: Path.join(ctx.tmp_dir, "sessions")
             )

    refute File.exists?(Path.join(ctx.tmp_dir, "normalized.json"))
    assert Lemieux.sessions(ctx.supervisor) == []

    assert {:error, :offline_example_profile_required} =
             PortableProcedure.configure(%{"execution" => "live"})
  end

  test "the receiving profile needs a fresh approval for its exact model, workspace and files",
       ctx do
    assert {:ok, review} = Receiver.review(ctx.source, "test:receiver", ctx.tmp_dir)
    assert review["source_sha256"] == ctx.version.digest
    refute review["asset_sha256"] == review["source_sha256"]
    {pin, options} = Map.pop!(review, "asset_sha256")
    approved = Map.put(options, "approved_sha256", pin)

    for invalid <- [
          %{},
          review,
          Map.put(approved, "model", "another"),
          Map.put(approved, "routes", []),
          Map.put(approved, "approved_sha256", ctx.version.digest)
        ] do
      assert {:error, _} = Receiver.init(config: invalid, source: ctx.source)
    end

    base = Harness.new(tools: [Write], system: "receiving host")
    {:ok, harness} = Harness.assemble(base, [{Receiver, [config: approved, source: ctx.source]}])
    assert harness.tools == base.tools
    assert [%{"sha256" => ^pin}] = harness.harness_context["resolved_assets"]
    request = Request.new("test:receiver", tools: harness.tools ++ harness.host_tools)
    context = %{cwd: ctx.tmp_dir}
    assert {:ok, ^request} = Hooks.prepare_next_turn(harness.hooks, request, context)

    for {next, where} <- [
          {%{request | model: "other"}, context},
          {request, %{cwd: ctx.source}},
          {%{request | tools: [Write]}, context}
        ] do
      assert {:deny, _} = Hooks.prepare_next_turn(harness.hooks, next, where)
    end

    File.write!(Path.join(ctx.source, "files/references/rules.json"), "{}")
    assert {:error, _} = Receiver.init(config: approved, source: ctx.source)
  end

  test "the shipped procedure refuses invalid dependencies, triggers and excessive context",
       ctx do
    context = PortableProcedure.context()
    candidate = attrs()
    oversized = String.duplicate("x", 16_385)
    files = Map.new(1..4, &{"references/#{&1}.txt", String.duplicate("a", 16_384)})

    for invalid <- [
          update_in(candidate["files"], &Map.delete(&1, "references/rules.json")),
          put_in(candidate["files"]["../rules.json"], "{}"),
          put_in(candidate["files"]["references/rules.json"], oversized),
          update_in(candidate["files"], &Map.merge(&1, files)),
          %{candidate | "requires_tools" => ["unavailable"]}
        ] do
      assert {:error, :invalid_typed_asset} = Asset.new(invalid, context)
    end

    {:ok, invalid} = Asset.new(%{candidate | "triggers" => ["wrong operation"]}, context)

    assert {:error, :typed_asset_loader_mismatch} =
             Asset.materialize(invalid, Path.join(ctx.tmp_dir, "mismatch"), context)

    assert Lemieux.sessions(ctx.supervisor) == []
  end

  test "receiving approval cannot displace a skill, replace a loader or grant a tool", ctx do
    {:ok, review} = Receiver.review(ctx.source, "test:receiver", ctx.tmp_dir)
    {pin, options} = Map.pop!(review, "asset_sha256")
    config = Map.put(options, "approved_sha256", pin)
    extension = {Receiver, [config: config, source: ctx.source]}
    base = Harness.new(tools: [Write])
    assert {:ok, active} = Harness.assemble(base, [extension])
    occupied = Override.new!(Write, name: "skill")

    assert_raise ArgumentError, ~r/already loaded skill/, fn ->
      Harness.assemble(%{base | host_tools: active.host_tools}, [extension])
    end

    assert_raise ArgumentError, ~r/host skill loader/, fn ->
      Harness.assemble(%{base | host_tools: [occupied]}, [extension])
    end

    assert_raise ArgumentError, ~r/unavailable tools: write/, fn ->
      Harness.assemble(Harness.new(tools: []), [extension])
    end

    assert Lemieux.sessions(ctx.supervisor) == []
  end

  defp attrs do
    %{
      "kind" => "skill",
      "payload" => %{"name" => "preserve-records"},
      "requires_tools" => ["write"],
      "triggers" => ["normalize records"],
      "files" =>
        Map.new(~w(SKILL.md references/rules.json), fn file ->
          {file, File.read!(Path.expand("../procedure/#{file}", __DIR__))}
        end)
    }
  end
end
