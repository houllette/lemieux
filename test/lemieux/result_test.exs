defmodule Lemieux.ResultTest do
  use ExUnit.Case, async: true

  alias Lemieux.Result

  test "returns transformed values in input order" do
    assert {:ok, [6, 2, 4]} = Result.traverse([3, 1, 2], &{:ok, &1 * 2})
    assert {:ok, []} = Result.traverse([], fn _ -> flunk("unexpected call") end)
  end

  test "returns the first failure without evaluating later items" do
    assert {:error, {:bad_item, 2}} =
             Result.traverse([1, 2, 3], fn
               1 -> {:ok, :first}
               2 -> {:error, {:bad_item, 2}}
               3 -> flunk("continued after failure")
             end)
  end
end
