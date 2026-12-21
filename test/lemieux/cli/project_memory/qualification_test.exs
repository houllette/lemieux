defmodule Lemieux.CLI.ProjectMemory.QualificationTest do
  use ExUnit.Case, async: true

  alias LemieuxTest.MemoryQualification, as: Qualification
  alias LemieuxTest.RecallEvaluation
  alias LemieuxTest.RecallFixtures

  @tag :tmp_dir
  test "the offline controls verify identity and bytes independently of ranking and suggestions",
       %{tmp_dir: tmp} do
    runtime = :"lmx_qualification_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})

    project = %{
      name: "press",
      digest: "exercise",
      records: [
        ["ink.stock", "Use quartz for press exports."],
        [
          "@sheet",
          "Print labels on letter paper.",
          %{"previous" => "Use A3.", "alias" => "shipping stationery"}
        ],
        ["@old", "Withdraw the teal coating.", %{"withdraw" => true}]
      ],
      questions: [
        ["exact", "ink.stock", "ink.stock"],
        ["alias", "shipping stationery", "@sheet"],
        ["unrelated", "Where do we issue refunds?", nil]
      ]
    }

    for arm <- ["words", "aliases", "hashed"] do
      {options, counters} = Qualification.instrument(arm, &RecallEvaluation.hashed/1)
      c = RecallFixtures.workspace(Path.join(tmp, arm), runtime, options)
      result = Qualification.run(c, project, arm, counters)
      [exact, reviewed, none] = result.cases
      saved = result |> Qualification.pack() |> JSON.encode!() |> JSON.decode!()
      assert Qualification.unpack(saved, project) == result.cases

      assert_raise MatchError, fn ->
        Qualification.unpack(saved, %{project | digest: "changed"})
      end

      assert exact.rank == 1
      assert exact.delivery == :correct
      assert exact.bytes > 0
      assert exact.delivered == "ink.stock"
      assert reviewed.rank == if(arm == "words", do: nil, else: 1)
      assert none.delivery == :abstain
      assert none.bytes == 0
      assert is_nil(none.delivered)
      refute inspect(result) =~ "quartz"

      if arm == "hashed" do
        assert result.build.documents == 1
        assert result.build.indexed == 2
        assert result.build.storage_bytes > 0
        assert result.searches.queries == 2
        assert exact.semantic == nil
      else
        assert result.build.documents == 0
        assert result.build.storage_bytes == 0
        assert result.searches.queries == 0
        assert result.passive.queries == 0
      end
    end
  end

  test "a proposed match is scored as a separate risk and never inflates verified delivery" do
    question = %{target: "@sheet", delivered: nil, proposed: "@sheet"}
    assert Qualification.score(question, :delivered) == :miss
    assert Qualification.score(question, :candidate) == :correct
    assert Qualification.score(%{question | target: nil}, :candidate) == :wrong
    assert Qualification.score(%{question | target: nil}, :delivered) == :abstain
    assert Qualification.score(%{question | delivered: "other"}, :candidate) == :wrong
    assert Qualification.score(%{question | target: ["x", "y"]}, :candidate) == :wrong
  end

  test "the more selective policy cannot grant access or lower any threshold" do
    gate = %{"cosine" => 7000, "margin" => 1000, "lexical" => 5000}
    row = %{signal: [7000, 1000, 5000], delivered: nil, proposed: "@sheet"}
    assert Qualification.screen(row, gate) == "@sheet"
    assert Qualification.screen(%{row | proposed: nil}, gate) == nil

    for signal <- [nil, [6999, 1100, 6000], [9000, 999, 6000], [8000, 2000, 4999]] do
      refute Qualification.screen(%{row | signal: signal}, gate)
    end

    assert Qualification.screen(%{row | delivered: "paper"}, gate) == "paper"
  end
end
