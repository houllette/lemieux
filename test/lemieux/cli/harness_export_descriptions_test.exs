defmodule Lemieux.CLI.HarnessExportDescriptionsTest do
  # `lmx harness export` writes the repository's `.lmx/harness.json` unless
  # told otherwise, and a repository's overlay may no longer re-describe
  # tools: `lmx` applies its system-prompt text alone. An export that wrote
  # tool descriptions there and said nothing left a person believing a
  # learned improvement was in force while every start dropped it.
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Lemieux.CLI.Harness, as: HarnessCLI
  alias Lemieux.Learning.Overlay

  @moduletag :tmp_dir

  @description "Run one shell command in the working directory."

  # The proposer re-describes `bash` and extends the prompt; the case run
  # writes the answer.

  defp export(ctx, target) do
    capture_io(:stderr, fn ->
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
    end)
  end

  test "exporting tool descriptions to a repository's overlay says they will not apply", ctx do
    ctx =
      LemieuxTest.CampaignExample.campaign(ctx.tmp_dir, "export-descriptions-test", @description)

    target = Path.join([ctx.tmp_dir, "repository", ".lmx", "harness.json"])
    stderr = export(ctx, target)

    # Written as asked: the file is the person's to review and commit.
    assert {:ok, %Overlay{tool_descriptions: %{"bash" => @description}}} = Overlay.read(target)

    assert stderr =~ "its descriptions of bash do not apply from #{target}"
    assert stderr =~ "Only your own ~/.lmx/harness.json may describe tools"
    assert stderr =~ "--to ~/.lmx/harness.json"
  end

  test "the note says when nothing in the overlay would apply" do
    overlay = %Overlay{tool_descriptions: %{"edit" => "x", "bash" => "y"}}
    note = HarnessCLI.descriptions_note(overlay, ".lmx/harness.json", "/home/someone/.lmx/h.json")

    assert note =~ "nothing in this overlay applies from .lmx/harness.json"
    assert note =~ "It only describes tools (bash, edit)"
  end

  test "nothing is said when the descriptions will apply, or there are none" do
    personal = "/home/someone/.lmx/harness.json"
    described = %Overlay{system_suffix: "s", tool_descriptions: %{"bash" => "y"}}

    assert HarnessCLI.descriptions_note(described, personal, personal) == nil

    assert HarnessCLI.descriptions_note(%Overlay{system_suffix: "s"}, ".lmx/h.json", personal) ==
             nil
  end
end
