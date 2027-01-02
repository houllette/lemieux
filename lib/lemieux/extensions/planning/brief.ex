defmodule Lemieux.Extensions.Planning.Brief do
  @moduledoc """
  The outcome a plan is meant to deliver. A brief can precede any tasks.
  Empty success criteria or constraints mean the person has yet to specify them.
  The same byte limits apply when a host copies the brief into an editor.
  """

  @limits %{goal: 8192, success: 4096, constraints: 4096}

  @doc "Maximum UTF-8 byte length of a brief field."
  @spec limit(field :: :goal | :success | :constraints) :: pos_integer()
  def limit(field), do: Map.fetch!(@limits, field)

  @doc false
  @spec schema() :: map()
  def schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "description" =>
        "For new or set, the shared outcome. Use empty strings for unknown details.",
      "required" => ~w(goal success constraints),
      "properties" => %{
        "goal" => %{"type" => "string", "description" => "What should change and for whom."},
        "success" => %{"type" => "string", "description" => "Observable checks for success."},
        "constraints" => %{"type" => "string", "description" => "Scope, exclusions and limits."}
      }
    }
  end

  @doc false
  @spec valid?(brief :: term()) :: boolean()
  def valid?(brief) when is_map(brief) and map_size(brief) == 3 do
    Enum.all?(@limits, fn {field, limit} ->
      text = brief[Atom.to_string(field)]
      is_binary(text) and byte_size(text) <= limit and String.valid?(text)
    end) and String.trim(brief["goal"]) != ""
  end

  def valid?(_), do: false

  @doc "Renders a stored brief for review and execution."
  @spec lines(brief :: map() | nil, fields :: :all | :filled) :: [String.t()]
  def lines(brief, fields \\ :all)
  def lines(nil, _fields), do: []

  def lines(brief, fields) do
    for {label, key} <- [{"Goal", "goal"}, {"Done", "success"}, {"Scope", "constraints"}],
        fields == :all or String.trim(brief[key]) != "" do
      label <>
        ": " <> if(String.trim(brief[key]) == "", do: "Open for discussion", else: brief[key])
    end
  end
end
