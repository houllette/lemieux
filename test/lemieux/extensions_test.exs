defmodule Lemieux.ExtensionsTest do
  use ExUnit.Case, async: true
  alias Lemieux.Extensions
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Tool

  test "coding defaults are an editable recipe, with no implicit interactive or network tools" do
    recipe = Extensions.coding("test:model", Scripted.new([]))
    assert Keyword.keys(recipe) == [:delegation, :systemone_inference]
    assert {:ok, harness} = Harness.assemble(Harness.new(), Keyword.values(recipe))
    assert Enum.map(harness.tools, &Tool.name/1) == ~w(read write edit bash subagents)

    assert [{:systemone_inference, _}] =
             Extensions.coding("test:model", Scripted.new([]), delegate: false)

    assert Extensions.coding("test:model", Scripted.new([]),
             delegate: false,
             systemone_inference: false
           ) == []

    assert Keyword.has_key?(harness.hooks, :prepare_next_turn)
    assert Keyword.has_key?(harness.hooks, :recommend_tools)

    refute Keyword.has_key?(
             Extensions.coding("test:model", Scripted.new([]),
               profile: Lemieux.Extensions.Planning
             ),
             :systemone_inference
           )
  end

  test "interactive equipment can be selected and removed without replacing the recipe" do
    recipe = Extensions.coding("test:model", Scripted.new([]), interactive: true)
    assert Keyword.keys(recipe) == [:interactive, :delegation, :systemone_inference]

    assert {:ok, harness} =
             Harness.assemble(
               Harness.new(),
               recipe |> Keyword.delete(:delegation) |> Keyword.values()
             )

    assert Enum.map(harness.tools, &Tool.name/1) == ~w(read write edit bash ask_user)
  end
end
