defmodule Lemieux.CLI.HarnessExportTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Lemieux.CLI.Harness, as: HarnessCLI
  alias Lemieux.Learning.Overlay

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    LemieuxTest.CampaignExample.campaign(dir, "export-test", nil)
  end

  test "export refuses an unconfirmed candidate unless asked, then writes a labeled overlay",
       ctx do
    target = Path.join(ctx.tmp_dir, "out/harness.json")

    output =
      capture_io(:stderr, fn ->
        assert {:error, 1} =
                 HarnessCLI.run(["export", ctx.archive, ctx.candidate.id, "--to", target])
      end)

    assert output =~ "unconfirmed"
    refute File.exists?(target)

    output =
      capture_io(fn ->
        assert :ok =
                 HarnessCLI.run([
                   "export",
                   ctx.archive,
                   ctx.candidate.id,
                   "--to",
                   target,
                   "--unconfirmed"
                 ])
      end)

    assert output =~ "exported unconfirmed overlay"
    assert {:ok, overlay} = Overlay.read(target)
    assert overlay.system_suffix == "Learned line."
    assert overlay.provenance["candidate_id"] == ctx.candidate.id
    assert overlay.qualification == "unconfirmed"

    output =
      capture_io(:stderr, fn ->
        assert {:error, 1} =
                 HarnessCLI.run([
                   "export",
                   ctx.archive,
                   ctx.candidate.id,
                   "--to",
                   target,
                   "--unconfirmed"
                 ])
      end)

    assert output =~ "overlay_exists"
  end
end
