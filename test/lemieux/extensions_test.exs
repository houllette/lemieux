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

  test "a coding host can restore its original MCP catalog or keep explicit discovery" do
    provider = Scripted.new([])
    opts = [mcp: Extensions.MCP, delegate: false]

    keys = fn extra ->
      Extensions.coding("test:model", provider, opts ++ extra) |> Keyword.keys()
    end

    assert keys.([]) == [:mcp, :mcp_discovery, :systemone_inference]
    assert keys.(systemone_inference: false) == [:mcp]
    assert keys.(systemone_inference: false, mcp_discovery: true) == [:mcp, :mcp_discovery]
    assert keys.(mcp_discovery: false) == [:mcp, :systemone_inference]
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
