defmodule LemieuxSystemOneCompaction.DependencySecurityTest do
  use ExUnit.Case, async: true

  test "regex budget exhaustion cannot bypass schema validation" do
    pattern = "^(?:(a+)+b|a+!)$"
    padded = String.duplicate("a", 20) <> "!"

    object_schema =
      JSV.build!(%{
        "type" => "object",
        "patternProperties" => %{pattern => %{"type" => "integer"}}
      })

    denied_schema = JSV.build!(%{"not" => %{"pattern" => pattern}})

    assert {:error, _error} = JSV.validate(%{padded => "not an integer"}, object_schema)
    assert {:error, _error} = JSV.validate(padded, denied_schema)
    assert {:ok, %{"aaa!" => 1}} = JSV.validate(%{"aaa!" => 1}, object_schema)
  end

  test "the ReqLLM schema builder remains compatible with the patched validator" do
    json_schema = ReqLLM.Schema.to_json(keep: [type: :boolean, required: true])
    schema = JSV.build!(json_schema)
    assert {:ok, %{"keep" => true}} = JSV.validate(%{"keep" => true}, schema)
    assert {:error, _error} = JSV.validate(%{"keep" => "yes"}, schema)
    assert {:error, _error} = JSV.validate(%{}, schema)
  end

  test "the bundled route has no dependency on the previous SDK or its validator" do
    refute :system_one_sdk in Map.keys(Mix.Project.deps_paths())
    refute :sinter in Map.keys(Mix.Project.deps_paths())
  end
end
