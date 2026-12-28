defmodule Lemieux.OptionsTest do
  use ExUnit.Case, async: true

  alias Lemieux.Options

  test "defaults distinguish an absent key from explicit nil" do
    assert Options.positive!([], :limit, 5) == 5

    assert_raise ArgumentError, ":limit must be a positive integer, got: nil", fn ->
      Options.positive!([limit: nil], :limit, 5)
    end

    assert Options.optional_positive!([limit: nil], :limit) == nil
    assert Options.optional_positive!([limit: 3, limit: 7], :limit) == 3
  end

  test "optional limits still reject nonpositive integers and non-integers" do
    for value <- [0, -1, 2.0, :infinity] do
      assert_raise ArgumentError,
                   ":limit must be a positive integer, got: #{inspect(value)}",
                   fn ->
                     Options.optional_positive!([limit: value], :limit)
                   end
    end
  end
end
