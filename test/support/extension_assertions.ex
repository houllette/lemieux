defmodule LemieuxTest.ExtensionAssertions do
  @moduledoc false

  import ExUnit.Assertions

  alias Lemieux.CLI.Extensions

  @spec assert_load_error(directory :: Path.t(), fragments :: [String.t(), ...]) :: :ok
  def assert_load_error(directory, [_ | _] = fragments) do
    assert {:error, message} = Extensions.load(directory)
    Enum.each(fragments, fn fragment -> assert message =~ fragment end)
  end
end
