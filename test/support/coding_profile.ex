defmodule LemieuxTest.CodingProfile do
  @moduledoc false

  alias Lemieux.Extension.Profile

  @spec quota(turns :: pos_integer(), tokens :: pos_integer(), extra :: map()) :: map()
  def quota(turns, tokens, extra \\ %{"tool_descriptions" => %{}}) do
    options = %{
      "system" => "You are a careful coding agent.",
      "max_turns" => turns,
      "max_tokens" => tokens,
      "max_cost_usd" => 1.0,
      "reasoning_effort" => "default",
      "temperature" => 0.0
    }

    Profile.quota(
      %{
        "execution" => "live",
        "model" => "test:model",
        "tools" => ["read", "write", "edit", "bash"],
        "options" => Map.merge(options, extra)
      },
      turns
    )
  end
end
