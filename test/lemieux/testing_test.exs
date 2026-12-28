defmodule Lemieux.TestingTest do
  use ExUnit.Case, async: true

  alias Lemieux.Entry
  alias Lemieux.Providers.Scripted
  alias Lemieux.Testing
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  test "captures observable session behavior without consuming an existing subscriber", context do
    script = [Scripted.complete("hello", fragments: ["hel", "lo"])]
    {session, _provider} = SessionFixtures.start_session(context, script, tools: [])

    assert {:ok, result} = Testing.prompt(session, "say hello")
    assert Enum.any?(result.events, &match?({:text_delta, %{text: "hel"}}, &1))
    assert result.stop_reason == :stop
    assert Enum.any?(result.entries, &match?(%Entry{type: :assistant}, &1))
    assert %Entry{type: :run_evidence} = List.last(result.entries)

    assert_receive {:lemieux, _, {:finished, :stop}}
  end
end
