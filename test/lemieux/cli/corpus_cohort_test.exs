defmodule Lemieux.CLI.CorpusCohortTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  alias Lemieux.CLI.Corpus
  alias Lemieux.Contract

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    registration = Path.join(dir, "registration.json")
    ledger = Path.join(dir, "decisions.json")
    feedback = Path.join(dir, "feedback")
    File.mkdir!(feedback)
    body = JSON.encode!(%{"start" => "2026-12-15T00:00:00Z", "source" => "PRIVATE"})
    File.write!(registration, body)
    File.write!(ledger, "[]")

    %{
      args: ["cohort", registration, ledger, "--feedback-dir", feedback],
      registration: registration,
      body: body,
      digest: Contract.sha256(body)
    }
  end

  test "pinning the registration preserves the anonymous aggregate", ctx do
    pinned = ctx.args ++ ["--registration-sha256", ctx.digest]
    unpinned = capture_io(fn -> assert :ok = Corpus.run(ctx.args, []) end)
    assert capture_io(fn -> assert :ok = Corpus.run(pinned, []) end) == unpinned
    assert %{"status" => "open", "remaining" => 20} = JSON.decode!(unpinned)
    refute unpinned =~ "PRIVATE"
    refute unpinned =~ ctx.digest
  end

  test "the pin covers all registration bytes before decoding or reading a decision", ctx do
    for changed <- [String.replace(ctx.body, "PRIVATE", "other"), ctx.body <> "\n", "{"] do
      File.write!(ctx.registration, changed)
      args = ctx.args ++ ["--registration-sha256", ctx.digest]

      error = capture_io(:stderr, fn -> assert {:error, 1} = Corpus.run(args, []) end)
      assert error =~ "registration_digest_mismatch"
      refute error =~ ctx.digest
      refute error =~ ctx.registration
      refute error =~ "PRIVATE"
    end
  end

  test "a malformed or repeated pin cannot silently choose a registration", ctx do
    for pins <- [[""], ["wrong"], [Contract.sha256("changed"), ctx.digest]] do
      args = ctx.args ++ Enum.flat_map(pins, &["--registration-sha256", &1])
      error = capture_io(:stderr, fn -> assert {:error, 1} = Corpus.run(args, []) end)
      assert error =~ "registration"
      refute error =~ ctx.digest
    end
  end
end
