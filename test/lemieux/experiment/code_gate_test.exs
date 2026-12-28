defmodule Lemieux.Experiment.CodeGateTest do
  use ExUnit.Case, async: true

  alias Lemieux.Experiment.CodeGate

  @required ~w(clean_worktree microvm pinned_base precommit safety compatibility held_out)

  test "every gate requires passing evidence with a digest" do
    assert Enum.sort(CodeGate.required_evidence()) == Enum.sort(@required)

    for key <- @required,
        invalid <- [
          nil,
          true,
          %{"passed" => false, "digest" => key},
          %{"passed" => true, "digest" => ""}
        ] do
      assert {:error, {:missing_evidence, [^key]}} =
               CodeGate.evaluate(Map.put(passing_evidence(), key, invalid))
    end
  end

  defp passing_evidence do
    Map.new(@required, fn key -> {key, %{"passed" => true, "digest" => key}} end)
  end

  test "a passing candidate still requires a human release decision" do
    evidence = passing_evidence()
    assert {:ok, result} = CodeGate.evaluate(evidence)
    assert %{passed: true, production_active: false, evidence: ^evidence} = result
    assert result.next_gate == :human_release_approval
  end
end
