defmodule InferenceTrial.Alignment do
  @moduledoc """
  In a closed workflow, map one or two explicit clauses to the returned
  operations. The grammar belongs to this fixture. No job IDs, source
  lines, expected counts or reference answers are sent for scoring.
  Fully resolved log entries can still be for the wrong jobs.
  """
  alias LemieuxSystemOneInference.Decision

  @goal ~r/\ATrial \d+\. Diagnose incidents\.log for ([^.]+)\. Use the operations tools /
  @unclear ~r/[,;]|\b(two|both|except|not|or|instead|followed|before|after|each|all)\b/i
  @split ~r/\s+(?:and then|then|and)\s+/i
  @common ~w(the this that for and with now one its job run runs most last latest recent look identifier)

  @spec match(
          arm :: atom(),
          jobs :: [map()],
          user :: Lemieux.Entry.t(),
          context :: map(),
          scorer :: keyword()
        ) :: {:ok, [map()]} | :skip
  def match(arm, jobs, user, context, scorer) do
    with [_, goal] <- Regex.run(@goal, user.payload["text"]),
         false <- Regex.match?(@unclear, goal),
         parts when length(parts) == length(jobs) <- Regex.split(@split, goal) do
      align(arm, parts, jobs, user.id, context, scorer)
    else
      _ -> :skip
    end
  end

  defp align(arm, parts, jobs, id, context, scorer) do
    operations = Enum.map(jobs, & &1.operation)

    local = fn ->
      scores =
        for {part, i} <- Enum.with_index(parts, 1),
            {tool, j} <- Enum.with_index(operations, 1),
            into: %{} do
          text = tool["name"] <> " " <> tool["description"]
          {key(i, j), MapSet.size(MapSet.intersection(words(part), words(text)))}
        end

      assign(jobs, scores, fn best, other -> best >= 2 and best > other end)
    end

    case arm do
      :scored_join ->
        score(parts, jobs, operations, id, context, scorer)

      :hybrid_join ->
        case local.() do
          :skip -> score(parts, jobs, operations, id, context, scorer)
          answer -> answer
        end

      _ ->
        local.()
    end
  end

  defp words(text) do
    text
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
    |> Enum.reject(&(String.length(&1) < 3 or &1 in @common))
    |> MapSet.new()
  end

  defp key(i, j), do: "p#{i}_t#{j}"

  defp score(parts, jobs, operations, id, context, scorer) do
    state = Map.merge(labels("part", parts), labels("tool", operations))

    questions =
      for i <- 1..length(parts), j <- 1..length(operations), into: %{} do
        {key(i, j),
         "Does tool_#{j} retrieve the exact run requested in part_#{i}? A related service alone is insufficient."}
      end

    with {:ok, scores} <- Decision.ask(context, scorer, "assignment", id, state, questions) do
      assign(jobs, scores, fn best, other -> best >= 0.85 and other <= 0.15 end)
    end
  end

  defp labels(label, items) do
    items |> Enum.with_index(1) |> Map.new(fn {item, i} -> {"#{label}_#{i}", item} end)
  end

  defp assign([job], scores, accepts?) do
    if accepts?.(scores["p1_t1"], 0), do: {:ok, [job]}, else: :skip
  end

  defp assign([a, b], %{"p1_t1" => aa, "p1_t2" => ab, "p2_t1" => ba, "p2_t2" => bb}, accepts?) do
    cond do
      accepts?.(aa, ab) and accepts?.(bb, ba) -> {:ok, [a, b]}
      accepts?.(ab, aa) and accepts?.(ba, bb) -> {:ok, [b, a]}
      true -> :skip
    end
  end
end
