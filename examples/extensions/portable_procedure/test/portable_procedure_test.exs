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

  defp attrs do
    %{
      "kind" => "skill",
      "payload" => %{"name" => "preserve-records"},
      "requires_tools" => ["write"],
      "triggers" => ["normalize records"],
      "files" => %{
        "SKILL.md" =>
          "---\nname: preserve-records\ndescription: Use to normalize records.\n---\nRead [rules](references/rules.json) before editing.\n",
        "references/rules.json" => JSON.encode!(%{"preserve_empty" => true})
      }
    }
  end
end
