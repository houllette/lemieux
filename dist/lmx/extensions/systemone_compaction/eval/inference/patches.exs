defmodule InferenceTrial.Patches do
  @moduledoc """
  Eight constrained edits to files from discovery-v1. A byte-for-byte
  reference patch and the requested acknowledgement determine success.
  Only read and edit are offered. Never execute generated code or provide
  a copy of the grader. This measures adherence to a specified change,
  distinct from the original benchmark with shell access and tests.
  """
  alias InferenceTrial.Fixtures

  @patches [
    {"makefile-tab-separator", ["Makefile"],
     "Replace the four leading spaces on both space-indented recipe lines with a literal tab.",
     [{"\n    ", "\n\t"}]},
    {"makefile-phony-test", ["Makefile"],
     "Make test and clean phony by inserting exactly '.PHONY: test clean' followed by a blank line immediately before the test target.",
     [{"\ntest:\n", "\n.PHONY: test clean\n\ntest:\n"}]},
    {"ini-duplicate-section", ["app.ini"],
     "Remove the second database section including the blank line just before it. Keep the original port.",
     [{"\n[database]\nport = 543\n", ""}]},
    {"json-settings-repair", ["config/settings.json"],
     "Repair this JSON by removing the trailing comma, deleting the comment line and replacing single quotes with double quotes.",
     [
       {": 8080,", ": 8080"},
       {"  // rate limits are per instance, not per cluster\n", ""},
       {"'audit-log'", "\"audit-log\""}
     ]},
    {"elixir-discount-rounding", ["lib/invoice.ex"],
     "Implement the documented rounding using the existing div call. Add the integer constant required for half-up rounding to its first argument, after the product, with a space either side of +.",
     [{"div(subtotal * percent, 100)", "div(subtotal * percent + 50, 100)"}]},
    {"ini-pool-sizes", ["config/services.ini"],
     "Double max_connections only in the web and api pools, and increment the global revision. Leave every comment untouched, including examples of the old setting.",
     [
       {"revision = 7", "revision = 8"},
       {"max_connections = 20\nmin_idle = 2", "max_connections = 40\nmin_idle = 2"},
       {"max_connections = 20\nmin_idle = 4", "max_connections = 40\nmin_idle = 4"}
     ]},
    {"rename-config-key", ~w(worker.conf bin/worker.sh tests/run.sh docs/CONFIG.md),
     "Change every occurrence of max_retries to retry_limit in configuration, code, messages, examples and tests.",
     [{"max_retries", "retry_limit"}]},
    {"rename-shell-function", ~w(lib/users.sh lib/report.sh tests/run.sh README.md),
     "Rename fetch_user to find_user throughout, including comments, direct calls, documentation and test references.",
     [{"fetch_user", "find_user"}]}
  ]

  @spec cases(variant :: 0) :: [map()]
  def cases(0) do
    repo = System.get_env("LEMIEUX_EXTENSION_BASE") || Path.expand("../../../../../..", __DIR__)

    for {id, paths, goal, changes} <- @patches do
      root = Path.join([repo, "eval/corpus/discovery-v1/repos", id])
      files = Map.new(paths, &{&1, File.read!(Path.join(root, &1))})

      expected =
        Map.new(files, fn {name, original} ->
          {name,
           Enum.reduce(changes, original, fn {from, to}, body ->
             String.replace(body, from, to)
           end)}
        end)

      prompt = """
      Read and edit #{Enum.join(paths, ", ")}. #{goal}
      Preserve every other byte including whitespace and the final newline. Reply only DONE.
      """

      Fixtures.task(id, "patch", prompt, "DONE", files)
      |> Map.merge(%{after: expected, required_tools: ~w(read edit), variant: 0, cap: 12})
    end
  end
end
