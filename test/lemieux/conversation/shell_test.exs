defmodule Lemieux.Conversation.ShellTest do
  use ExUnit.Case, async: true

  alias Lemieux.Conversation.Shell
  alias LemieuxTest.ScriptedEnvironment

  test "truncation counts clean bytes and keeps whole code points at both ends" do
    for chunks <- [
          ["abc😃middle😃xyz"],
          ["\e[31", "mabc😃", "middle", "😃xyz\e[0m"]
        ] do
      events = Enum.map(chunks, &{:data, &1}) ++ [{:exit_status, 1}]
      assert {:ok, result} = run(events, keep_bytes: 10)
      assert result.truncated?
      assert result.output == "abc\n… 14 bytes not shown …\nxyz"
      assert result.bytes == IO.iodata_length(chunks)
      assert Shell.display(result) =~ "(exit 1)"
    end

    assert {:ok, tiny} = run([{:data, "😃😃"}, {:exit_status, 0}], keep_bytes: 2)
    assert String.trim(tiny.output) == "… 8 bytes not shown …"
  end

  test "a long interactive result is further bounded before reuse in the next prompt" do
    edge = String.duplicate("a", 3999)
    output = edge <> "😃private middle😃" <> edge
    assert {:ok, result} = run([{:data, output}, {:exit_status, 0}], keep_bytes: 12_000)
    assert Shell.display(result) =~ "private middle"
    refute result.truncated?
    note = Shell.context(result)
    assert note =~ "The person ran this command"
    assert note =~ edge <> "\n… 22 bytes not shown …\n" <> edge
    refute note =~ "private middle"
  end

  test "a partial stream reports how it ended independently of the retained output" do
    for {event, ending} <- [
          {{:timeout, 5_000}, "stopped at its deadline"},
          {{:output_limit, 4096}, "stopped: it printed too much"},
          {{:failed, :closed}, "failed to run: :closed"},
          {{:failed, "lost"}, "failed to run: lost"},
          {:unexpected, "failed to run: :no_exit_status"}
        ] do
      assert {:ok, result} = run([{:data, ""}, {:data, "partial"}, event])
      assert result.output == "partial"
      assert Shell.ending(result) == ending
      assert String.ends_with?(Shell.context(result), "(#{ending})")
    end

    assert {:error, "could not run inspect: :denied"} = run({:error, :denied})
  end

  defp run(events, opts \\ []),
    do: Shell.run({ScriptedEnvironment, events}, "inspect", "/repo", opts)
end
