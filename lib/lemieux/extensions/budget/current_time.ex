defmodule Lemieux.Extensions.Budget.CurrentTime do
  @moduledoc false
  @behaviour Lemieux.Tool

  alias Lemieux.Clock

  @impl true
  def name, do: "curr_time"

  @impl true
  def description,
    do: "Read the current UTC time to check the client deadline. Takes no arguments."

  @impl true
  def schema, do: %{"type" => "object", "properties" => %{}, "additionalProperties" => false}

  @impl true
  def read_only?, do: true

  @impl true
  def parallel_safe?, do: true

  @impl true
  def run(args, context) when map_size(args) == 0 do
    {:ok, context[:clock] |> Clock.utc_ms() |> Clock.utc_iso8601()}
  end

  def run(_args, _context), do: {:error, "curr_time takes no arguments"}
end
