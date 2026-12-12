Code.require_file("../../eval/inference/trial.exs", __DIR__)

defmodule InferenceTrial.ExtractTest do
  use ExUnit.Case, async: true
  alias InferenceTrial.{Extract, Fixtures}
  alias Lemieux.Providers.Scripted

  defp record(number, i, j) do
    %{
      "value" => number,
      "type" => "number",
      "valid" => true,
      "complete" => true,
      "p_null" => 0.01,
      "confidence" => 0.99,
      "span" => [i, j]
    }
  end

  test "a valid extracted span still needs to be a CI value, not a source line number" do
    assert Extract.from_line("1\tgot 345", {:span, 345, [6, 9]}) == "345"
    refute Extract.from_line("345\tstatus", {:span, 345, [0, 3]})
    refute Extract.from_line("1\tgot 345", :uncertain)
  end

  test "CI contracts escalate missing evidence and ambiguous matches" do
    refute Extract.rules("dual", "1\tactual 3\n2\tactual 8\n3\ttimeout: test_ivy")
    refute Extract.rules("dual", "1\tactual 0")
    assert Extract.rules("dual", "1\tactual 23\n2\ttimeout: test_elm") == "23/test_elm"
  end

  test "a bounded answer can avoid generation but an ungrounded field falls back" do
    runtime = Module.concat(__MODULE__, "Instance#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})
    f = Enum.find(Fixtures.cases(0), &(&1.name == "dual"))

    for valid <- [true, false] do
      extract = fn state, fields ->
        assert Map.keys(fields) == ["actual", "timeout"]
        {i, _} = :binary.match(state, "actual 52")
        {j, _} = :binary.match(state, "test_copper")

        %{
          "model" => "clairic-flash",
          "truncated" => false,
          "usage" => %{"input_tokens" => 436, "output_tokens" => 24},
          "answers" => %{
            "actual" => record(if(valid, do: 52, else: 71), i + 7, i + 9),
            "timeout" =>
              Map.merge(record(0, j, j + 11), %{"value" => "test_copper", "type" => "text"})
          }
        }
      end

      cfg = %{
        runtime: runtime,
        model: "test:model",
        params: [],
        tag: 90001,
        label: "scripted",
        scorer: [],
        extract: extract,
        provider:
          Scripted.new([
            Scripted.complete(f.answer, usage: %{"input_tokens" => 24, "output_tokens" => 2})
          ])
      }

      row = InferenceTrial.run(f, :extract, cfg)
      assert row["pass"]
      assert row["typed"]["input_tokens"] == 436
      assert row["typed"]["answered"] == valid
      assert row["requests"] == if(valid, do: 0, else: 1)
      assert row["complete"]
      assert row["main"]["input_tokens"] == if(valid, do: 0, else: 24)
    end
  end
end
