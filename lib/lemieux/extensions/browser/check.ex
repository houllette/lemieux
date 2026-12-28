defmodule Lemieux.Extensions.Browser.Check do
  @moduledoc false

  alias Lemieux.Contract
  alias Lemieux.Extensions.Browser
  alias Lemieux.Extensions.Browser.Actions
  alias Lemieux.Extensions.Browser.Evidence
  alias Lemieux.Extensions.Browser.Owner
  alias Lemieux.Tools

  @inputs ~w(click select fill scroll)
  @invalid "expected a version 1 plan ending in an explicit verify step"

  @doc "Validates the entire plan, runs each step through tool policy and releases the browser on exit."
  @spec verify(plan :: map(), opts :: keyword(), context :: map()) ::
          {:ok, map()} | {:error, map()}
  def verify(plan, opts, %{supervisor: _, environment: _, cwd: _} = context) do
    with {:ok, config} <- Browser.init(opts),
         :ok <- validate(plan, config) do
      ctx =
        context
        |> approval()
        |> Map.put_new(:session, self())
        |> Map.put_new(:session_id, "browser-check")
        |> Map.put_new(:tool_output_bytes, 65_536)

      # A standalone check can run inside an existing session. Its teardown
      # must never dispose the session's interactive browser or its budget.
      config =
        Map.merge(config, %{
          id: make_ref(),
          check: %{owner: self(), digest: Contract.digest(plan)}
        })

      check = %{context: ctx, tools: Actions.tools(config)}
      run(check, config, plan)
    else
      {:error, reason} -> {:error, failure("invalid", reason)}
    end
  end

  def verify(_plan, _opts, _context),
    do: {:error, failure("invalid", "missing browser check context")}

  defp approval(%{session: pid} = context) when is_pid(pid), do: context
  defp approval(context), do: Map.put(context, :approval_mode, :deny)

  # Validate the entire plan before any page can run. A missing assertion
  # at the end must not be discovered after a form was submitted.
  @doc false
  @spec validate(plan :: map(), config :: Browser.t()) :: :ok | {:error, String.t()}
  def validate(%{"schema_version" => 1, "url" => url, "steps" => steps} = plan, config)
      when map_size(plan) == 3 and is_list(steps) and length(steps) in 1..199 do
    with %{"action" => "verify"} <- List.last(steps),
         :ok <- Actions.validate(config, "browser_open", %{"url" => url}),
         true <- Enum.all?(steps, &valid_step?(&1, config)),
         true <-
           1 + length(steps) + Enum.count(steps, &(&1["action"] in @inputs)) <= config.max_steps do
      :ok
    else
      _ -> {:error, @invalid <> ", authorized origins and enough steps"}
    end
  end

  def validate(_, _), do: {:error, @invalid}

  defp valid_step?(%{"action" => op, "label" => label} = step, config)
       when op in @inputs and is_binary(label) and byte_size(label) in 1..500 do
    map_size(step) == if(op == "fill", do: 3, else: 2) and
      String.trim(label) != "" and
      Actions.validate(config, "browser_act", input(step, "pending")) == :ok
  end

  defp valid_step?(%{"action" => op} = step, config) when op in ["wait", "verify"],
    do: Actions.validate(config, "browser_" <> op, Map.delete(step, "action")) == :ok

  defp valid_step?(_step, _config), do: false

  defp input(step, ref),
    do:
      Map.merge(Map.take(step, ["text", "label"]), %{"operation" => step["action"], "ref" => ref})

  defp run(check, config, plan) do
    outcome =
      with {:ok, _} <- call(check, "open", %{"url" => plan["url"]}) do
        steps(check, plan["steps"], [], 0)
      end

    call(check, "close", %{})
    {status, report} = outcome
    Evidence.finish(config, check.context, plan["url"], status, report)
  after
    # Closing is a normal tool call. Resource teardown also runs on denial.
    Owner.dispose(config, check.context)
  end

  # Preserve each explicit observation. A passing final assertion cannot
  # substitute for an earlier one, even when the plan later navigates away.
  defp steps(check, [step | rest], previous, count) do
    case step(check, step) do
      {:ok, report} when rest == [] ->
        complete({:ok, report}, previous, count + 1)

      {:ok, result} ->
        evidence = if step["action"] == "verify", do: [result | previous], else: previous
        steps(check, rest, evidence, count + 1)

      {:error, _} = error ->
        complete(error, previous, count)
    end
  end

  defp complete({status, report}, previous, count) do
    data =
      Enum.reduce(previous, report, fn result, acc ->
        acc
        |> Map.update!("artifacts", &(result["artifacts"] ++ &1))
        |> Map.update(
          "assertions",
          result["assertions"],
          &(result["assertions"] ++ &1)
        )
      end)

    {status, Map.put(data, "completed_steps", count)}
  end

  defp step(check, %{"action" => op} = step) when op in @inputs do
    case call(check, "snapshot", %{}) do
      {:ok, %{structured_content: %{"actions_truncated" => true}}} ->
        unresolved(check, "control list truncated, could not verify a unique target")

      {:ok, %{structured_content: %{"actions" => actions}}} ->
        controls = Enum.filter(actions, &(&1["operation"] == op and &1["label"] == step["label"]))
        select_control(check, step, controls)

      {:error, _} = error ->
        error

      _ ->
        {:error, failure("failed", "incomplete browser snapshot")}
    end
  end

  defp step(check, %{"action" => "verify"} = step) do
    with {:ok, result} <- call(check, "verify", Map.delete(step, "action")), do: verified(result)
  end

  defp step(check, %{"action" => op} = step), do: call(check, op, Map.delete(step, "action"))

  defp select_control(check, step, [control]), do: call(check, "act", input(step, control["ref"]))

  defp select_control(check, _step, _controls),
    do: unresolved(check, "expected a unique matching visible control")

  defp unresolved(check, reason) do
    report = failure("failed", reason)

    case call(check, "screenshot", %{}) do
      {:ok, %{structured_content: page, artifacts: refs}} ->
        {:error, Map.merge(page, Map.put(report, "artifacts", refs))}

      _ ->
        {:error, report}
    end
  end

  defp verified(%{
         structured_content: %{"status" => "passed"} = report,
         artifacts: [_, _] = refs
       }),
       do: {:ok, Map.put(report, "artifacts", refs)}

  defp verified(_result), do: {:error, failure("failed", "incomplete browser evidence")}

  defp call(check, name, args) do
    id = "browser-check-#{System.unique_integer([:positive])}"
    call = %{id: id, name: "browser_" <> name, arguments: args}
    ctx = Map.put(check.context, :call_id, id)
    # A policy can narrow or refuse a plan. Rewriting its assertions would
    # otherwise let an unrelated success stand for the requested outcome.
    guard = fn
      %{arguments: ^args}, _ -> :allow
      _, _ -> {:deny, "verification plan changed during authorization"}
    end

    hooks = (ctx[:hooks] || []) ++ [before_tool_call: guard]
    check.tools |> Tools.run(hooks, call, ctx) |> outcome()
  end

  defp outcome(%{error?: false} = result), do: {:ok, result}

  defp outcome(%{structured_content: %{"status" => status} = report} = result)
       when status in ["failed", "stale", "uncertain"],
       do: {:error, Map.put(report, "artifacts", Map.get(result, :artifacts, []))}

  defp outcome(%{outcome: :denied, output: reason}), do: {:error, failure("denied", reason)}
  defp outcome(result), do: {:error, failure("failed", result.output)}

  defp failure(status, reason),
    do: %{
      "schema_version" => 1,
      "status" => status,
      "model_requests" => 0,
      "failures" => [String.slice(reason, 0, 1000)],
      "artifacts" => []
    }
end
