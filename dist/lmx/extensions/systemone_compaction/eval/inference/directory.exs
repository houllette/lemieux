defmodule InferenceTrial.Directory do
  @moduledoc """
  A closed, read-only operations directory. Only used with the Python
  fixture in this directory. The host approves all 64 lookups in advance,
  knows each takes an empty object and owns the event grammar. Nothing
  about an arbitrary MCP server, even a read-only hint, implies that grant.

  Propose the offered operations in a single wave with incidents.log. The
  ordinary scheduler, discovery binding and tool hooks still decide which
  calls run. For direct answers, join opaque results to two unique log
  lines. Optional verification sends the goal and operations, never the
  identifiers or log. Anything inconclusive invokes the real generator.
  This module takes no fixture answers, reference locations or target count.
  """
  alias Lemieux.{Harness, Request, Tool}
  alias LemieuxSystemOneInference.Decision

  @ordered ~w(lexical_ordered ordered_join scored_join hybrid_join wide_ordered wide_parts wide_terms wide_fill)a
  @arms @ordered ++
          [:parallel_plan, :wide_plan, :lexical_join, :lexical_check, :tree_join, :checked_join]

  @spec planned?(arm :: atom()) :: boolean()
  def planned?(arm), do: arm in @arms

  @spec lookups(request :: Request.t()) :: [String.t()]
  def lookups(request) do
    tools = operations(request)
    if length(tools) <= 2, do: Enum.map(tools, &Tool.name/1), else: []
  end

  defp operations(request) do
    request.tools
    |> Enum.filter(fn tool ->
      Tool.name(tool) =~ ~r/\Aops__[a-z]+_[a-z]+\z/ and
        Tool.descriptor(tool).origin["type"] == "mcp"
    end)
    |> Enum.sort_by(&Tool.name/1)
  end

  @spec attach(harness :: Harness.t(), arm :: atom(), scorer :: keyword()) :: Harness.t()
  def attach(harness, arm, scorer)
      when arm in @arms and arm not in [:parallel_plan, :wide_plan] do
    Harness.append_hooks(harness,
      prepare_next_turn: fn request, context ->
        with {:ok, user, results} <- wave(request),
             tools = operations(request),
             {:ok, jobs} <- resolve(tools, results),
             {:ok, ordered} <- order(arm, jobs, user, context, scorer) do
          text =
            JSON.encode!(%{
              "answer" => Enum.map_join(ordered, "/", & &1.answer),
              "sources" => Enum.flat_map(ordered, & &1.sources)
            })

          {:ok, %{request | params: [{:fixture_answer, text} | request.params]}}
        else
          _ -> {:ok, request}
        end
      end
    )
  end

  def attach(harness, _, _), do: harness

  defp wave(request) do
    entries = Enum.filter(request.entries, &(&1.type in [:assistant, :user]))
    results = for e <- request.entries, e.type == :tool_result, do: e.payload

    with [%{type: :user} = user, %{type: :assistant, usage: %{"source" => "fixture_plan"}}] <-
           entries,
         true <- Enum.all?(results, &clean?/1) do
      {:ok, user, results}
    else
      _ -> :skip
    end
  end

  defp clean?(%{"error" => false, "outcome" => "success", "hook_rewritten" => false}), do: true
  defp clean?(_), do: false

  defp resolve(tools, results)
       when length(tools) in 1..2 and length(results) == length(tools) + 1 do
    with [%{"arguments" => %{"path" => "incidents.log"}, "output" => log}] <-
           Enum.filter(results, &(&1["name"] == "read")) do
      jobs = Enum.map(tools, &job(&1, results, log))

      if Enum.all?(jobs) and length(Enum.uniq_by(jobs, & &1.id)) == length(tools),
        do: {:ok, jobs},
        else: :skip
    else
      _ -> :skip
    end
  end

  defp resolve(_, _), do: :skip

  defp job(tool, results, log) do
    name = Tool.name(tool)

    with [%{"output" => id, "arguments" => args}] when map_size(args) == 0 <-
           Enum.filter(results, &(&1["name"] == name)),
         true <- id =~ ~r/\AV[0-9]{4}\z/,
         [first, retry] <- Enum.filter(String.split(log, "\n"), &String.contains?(&1, "\t#{id} ")),
         [_, a, cap, actual] <-
           Regex.run(~r/\A(\d+)\t#{id} first FAIL allowed=(\d+)ms actual=(\d+)ms\z/, first),
         [_, b, status] <- Regex.run(~r/\A(\d+)\t#{id} retry (PASS|FAIL)\z/, retry),
         excess when excess > 0 <- String.to_integer(actual) - String.to_integer(cap) do
      label = if status == "PASS", do: "RECOVERED", else: "REPEATED"

      %{
        id: id,
        operation: %{"name" => name, "description" => Tool.description(tool)},
        answer: "#{id}:#{excess}:#{label}",
        sources: ["incidents.log:#{a}", "incidents.log:#{b}"]
      }
    else
      _ -> nil
    end
  end

  defp order(arm, jobs, _, _, _) when arm in [:lexical_join, :tree_join], do: {:ok, jobs}

  defp order(arm, jobs, user, context, scorer) when arm in @ordered,
    do: InferenceTrial.Alignment.match(arm, jobs, user, context, scorer)

  defp order(_arm, jobs, user, context, scorer) do
    [goal | _] = String.split(user.payload["text"], ". Use the operations tools", parts: 2)
    data = %{"task" => goal, "lookups" => Enum.map(jobs, & &1.operation)}

    checks = %{
      "covers" =>
        "Do these lookups cover exactly the requested runs, with no missing or extra runs?"
    }

    prompts =
      if length(jobs) == 2 do
        Map.merge(checks, %{
          "forward" => "Does the user want the first listed lookup before the second?",
          "reverse" => "Does the user want the second listed lookup before the first?"
        })
      else
        checks
      end

    with {:ok, scores} <- Decision.ask(context, scorer, "coverage", user.id, data, prompts),
         true <- scores["covers"] >= 0.85 do
      cond do
        length(jobs) == 1 -> {:ok, jobs}
        scores["forward"] >= 0.85 and scores["reverse"] <= 0.15 -> {:ok, jobs}
        scores["reverse"] >= 0.85 and scores["forward"] <= 0.15 -> {:ok, Enum.reverse(jobs)}
        true -> :skip
      end
    else
      _ -> :skip
    end
  end
end
