defmodule Lemieux.CLI.HelpPermissionsTest do
  # `lmx help permissions` described `auto` as "everything runs unasked
  # inside a sandbox", as if the mode brought a sandbox with it. It does not:
  # command confinement and the public browser have independent rules.
  use ExUnit.Case, async: true

  alias Lemieux.CLI.Help

  test "auto says what it does with and without --sandbox" do
    {:ok, text} = Help.topic("permissions")
    prose = String.replace(text, ~r/\s+/, " ")

    refute prose =~ "everything runs unasked inside a sandbox"
    assert prose =~ "auto with --sandbox (lmx help sandbox), edits and commands run unasked"
    assert prose =~ "Without it, commands ask"
    assert prose =~ "Public browsing runs automatically"
    assert prose =~ "clicks, form input, MCP, search, HTTP fetch and eval still ask"
  end
end
