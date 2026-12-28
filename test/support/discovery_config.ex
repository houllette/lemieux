defmodule LemieuxTest.DiscoveryConfig do
  @moduledoc false

  alias Lemieux.Extension.Profile

  # Mix evaluates the file in the caller. Keep scripted provider closures and
  # the test's request log local to that process, even on parallel test runs.
  @spec write(directory :: Path.t(), config :: keyword()) :: Path.t()
  def write(directory, config) do
    path = Path.join(directory, "scripted.exs")
    Process.put({__MODULE__, path}, config)

    File.write!(
      path,
      "Process.get({#{inspect(__MODULE__)}, __ENV__.file}) || raise \"missing scripted fixture\"\n"
    )

    path
  end

  @spec budget(candidates :: pos_integer(), tokens :: pos_integer()) :: map()
  def budget(candidates, tokens) do
    %{
      "maximum_candidates" => candidates,
      "maximum_tokens" => tokens,
      "maximum_cost_usd" => 0.0,
      "maximum_time_ms" => 600_000,
      "unknown_cost" => "allow"
    }
  end

  @spec quota(
          system :: String.t(),
          tokens :: pos_integer(),
          requests :: pos_integer(),
          tools :: [String.t()]
        ) :: map()
  def quota(system, tokens, requests, tools \\ ~w(read write edit bash)) do
    Profile.quota(
      %{
        "execution" => "live",
        "model" => "test:model",
        "tools" => tools,
        "options" => %{
          "system" => system,
          "max_turns" => 4,
          "max_tokens" => tokens,
          "max_cost_usd" => 1.0,
          "reasoning_effort" => "default",
          "temperature" => 0.0,
          "tool_descriptions" => %{}
        }
      },
      requests
    )
  end
end
