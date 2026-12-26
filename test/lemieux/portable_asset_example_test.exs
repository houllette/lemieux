Code.require_file("../../examples/portable_use.exs", __DIR__)

defmodule Lemieux.PortableAssetExampleTest do
  use ExUnit.Case, async: true, group: :learning_runtime
  alias Lemieux.Contract
  alias Lemieux.Entry
  alias Lemieux.Learning.Extension.Export
  alias Lemieux.Store

  @moduletag :tmp_dir
  # Two separately bounded consumer commands plus export/verification. Keep
  # the case deadline outside their sum so a failed build retains its log.
  @tag timeout: :timer.minutes(7)
  test "the documented offline command exports, runs and rolls back an asset in fresh consumers",
       ctx do
    output = Path.join(ctx.tmp_dir, "review")
    options = [stderr_to_stdout: true, env: [{"MIX_ENV", Atom.to_string(Mix.env())}]]
    reuse? = System.get_env("LEMIEUX_COLD_PORTABLE_CONSUMER") != "1"

    args = [
      "run",
      "--no-compile",
      "--no-start",
      "examples/portable_asset.exs",
      "--output",
      output
    ]

    args = if reuse?, do: args ++ ["--reuse-dependencies"], else: args

    {log, status} =
      System.cmd(
        "mix",
        args,
        options
      )

    assert status == 0, log

    consumer = Path.join(output, "consumer")
    timings = JSON.decode!(File.read!(Path.join(consumer, "timings.json")))
    library = Path.join(consumer, "_build/lib")

    # A copied relative priv link used to point outside the consumer.
    # The example can appear to work without ever reading the catalog.
    catalog = "llm_db/priv/llm_db/catalog.cdb"
    assert File.read!(Path.join(library, catalog)) == File.read!(Path.join("deps", catalog))
    assert File.dir?(Path.join(library, "req_llm/priv"))
    refute File.exists?(Path.join(library, "plumbline"))

    warmed = timings["warmed_hex_apps"] ++ timings["warmed_git_apps"]
    refute "lemieux" in warmed
    refute "portable_procedure" in warmed

    if reuse? do
      assert "llm_db" in warmed
      assert "req_llm" in warmed
    else
      assert warmed == []
    end

    report = JSON.decode!(File.read!(Path.join(output, "review.json")))
    assert :ok = Contract.verify_digest(report, "sha256")
    assert report["driver_sha256"] == Contract.sha256(File.read!("examples/portable_asset.exs"))
    assert report["qualification"] == "unassessed"
    assert report["independent_confirmation"] == "not_run"
    assert report["hosted_requests"] == 0
    assert report["production_active"] == false
    assert report["before"]["records"] == ["alpha", "beta"]
    assert report["applied"]["records"] == ["alpha", "", "beta"]
    assert report["after_undo"]["records"] == report["before"]["records"]
    assert report["installed_consumer"]["records"] == report["applied"]["records"]
    assert report["installed_consumer"]["resolved_assets"] == report["applied"]["assets"]
    assert report["installed_consumer"]["rolled_back"]

    assert report["installed_consumer"]["runtime"]["req_llm"] ==
             to_string(Application.spec(:req_llm, :vsn))

    assert Enum.map(~w(before applied after_undo), &report[&1]["requests"]) == [2, 4, 2]

    assert report["applied"]["procedure_use"]["delivered_files"] == [
             "SKILL.md",
             "references/rules.json"
           ]

    assert report["applied"]["procedure_use"]["action"] == "write"
    assert :ok = Contract.verify_digest(report["applied"]["procedure_use"], "sha256")
    assert [%{"sha256" => digest, "qualification" => "unconfirmed"}] = report["applied"]["assets"]
    assert digest == report["asset_sha256"]
    check_use(output, report["applied"])
    assert :ok = Export.verify(Path.join(output, "package"))
    assert File.read!(Path.join(output, "package/LICENSE")) == File.read!("LICENSE")
    refute File.exists?(Path.join(output, "package/lemieux-extension-qualification.json"))
    assert "microvm" in report["missing_code_gate_evidence"]

    archive = Path.join(ctx.tmp_dir, "archive")

    build = fn name, digest ->
      System.cmd(
        "mix",
        [
          "run",
          "--no-compile",
          "--no-start",
          "examples/portable_archive.exs",
          "--review",
          output,
          "--sha256",
          digest,
          "--output",
          name
        ],
        options
      )
    end

    {log, status} = build.(archive, report["sha256"])
    assert status == 0, log
    receipt = JSON.decode!(File.read!(Path.join(archive, "archive.json")))
    assert :ok = Contract.verify_digest(receipt, "sha256")
    assert receipt["qualification"] == "unassessed"
    assert receipt["production_active"] == false
    assert receipt["review_sha256"] == report["sha256"]
    assert receipt["source_sha256"] == report["package_sha256"]
    assert receipt["adapted_build_sha256"] == report["adapted_build_sha256"]
    assert receipt["asset_sha256"] == report["asset_sha256"]
    assert receipt["ebin"] == report["installed_consumer"]["ebin"]

    assert receipt["archive_sha256"] ==
             Contract.sha256(File.read!(Path.join(archive, "portable_procedure-0.1.0.tar")))

    rejected = Path.join(ctx.tmp_dir, "rejected")
    {_, status} = build.(rejected, Contract.sha256("wrong review"))
    assert status != 0
    refute File.exists?(rejected)

    beam =
      Path.join(
        output,
        "consumer/_build/lib/portable_procedure/ebin/Elixir.PortableProcedure.Receiver.beam"
      )

    File.write!(beam, "changed")
    {_, status} = build.(rejected, report["sha256"])
    assert status != 0
    refute File.exists?(rejected)

    {refused, status} =
      System.cmd(
        "mix",
        ["run", "--no-compile", "--no-start", "examples/portable_asset.exs", "--output", output],
        options
      )

    assert status != 0
    assert refused =~ "already exists"
    assert JSON.decode!(File.read!(Path.join(output, "review.json"))) == report
  end

  # An installed procedure and a correct artifact alone do not show whether
  # the policy reached the request responsible for the write.
  defp check_use(output, %{"assets" => [asset], "records" => records}) do
    [session] = Path.wildcard(Path.join(output, "consumer/sessions/*.jsonl"))
    store = Store.JSONL.new(Path.dirname(session))
    assert {:ok, expanded} = Store.read(store, Path.basename(session, ".jsonl"))
    entries = Enum.map(expanded, &JSON.decode!(Entry.encode!(&1)))
    receipt = PortableUse.observe!(entries, asset, records)
    assert :ok = Contract.verify_digest(receipt, "sha256")
    assert receipt["asset_sha256"] == asset["sha256"]

    [body, policy] =
      Enum.filter(entries, &(&1["type"] == "tool_result" and &1["payload"]["name"] == "skill"))

    substitute = fn replacement ->
      Enum.map(entries, fn
        ^policy -> replacement
        other -> other
      end)
    end

    for changed <- [
          List.delete(entries, body),
          List.delete(entries, policy),
          substitute.(put_in(policy, ["payload", "error"], true)),
          substitute.(put_in(policy, ["payload", "output"], "quoted in the answer")),
          substitute.(put_in(policy, ["payload", "hook_rewritten"], true))
        ] do
      assert_raise MatchError, fn -> PortableUse.observe!(changed, asset, records) end
    end

    changed = Map.put(asset, "sha256", Contract.sha256("different approval"))
    assert_raise MatchError, fn -> PortableUse.observe!(entries, changed, records) end
  end
end
