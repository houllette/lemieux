defmodule Lemieux.Extensions.SystemOne.Decision do
  @moduledoc """
  Bounded decision checkpoints. Store scores, provenance and timing, never a
  second copy of the goal, excerpts, tool definitions or credentials.
  Keep the last 16 decisions and only digests for older attempts. Once
  its scores expire a repeated input falls back to ordinary generation.
  Forgetting the digest as well would bill the same log on long tasks.

  Claim the next attempt before sending. A killed hook leaves a pending
  claim, so a resume cannot issue another call under an uncertain balance.
  The job ledger checkpoints its reservation independently. Refusal before
  dispatch releases the claim. Failure after dispatch is charged and trips
  a session-local circuit breaker, avoiding a timeout on every subsequent
  turn. Neither an incomplete reply nor a stored record grants authority.
  """

  alias Lemieux.{Entry, JobBudget, RequestSnapshot, Session}
  alias Lemieux.Extensions.SystemOne.Scorer

  @namespace "systemone_inference"
  @history 16

  # Comparing two missing IDs as equal would accept an incomplete hook
  # context as a root session. Injected entries can also carry tool output
  # or host-only feedback outside the caller's chosen data boundary.
  @doc false
  @spec root_prompt?(context :: map()) :: boolean()
  def root_prompt?(%{session_id: id, root_session_id: id, session: session} = context)
      when is_binary(id) and id != "" and not is_nil(session) do
    is_nil(context[:aside]) and not match?(%{authored?: false}, context[:prompt_entry]) and
      not match?(%{transformed?: true}, context[:current_input]) and
      not match?(
        %{source: source} when source in [:extension_injected, :resumed_history, :aside],
        context[:current_input]
      )
  end

  def root_prompt?(_context), do: false

  @doc false
  @spec prompt(request :: Lemieux.Request.t(), context :: map()) :: {Entry.t(), [Entry.t()]} | nil
  def prompt(request, context) do
    with true <- root_prompt?(context),
         %{id: id, digest: digest, authored?: true} <- context[:prompt_entry],
         [%Entry{type: :user, payload: %{"text" => goal} = payload} = user | tail]
         when is_binary(goal) and byte_size(goal) in 1..2000 and
                not is_map_key(payload, "stop_hook") and not is_map_key(payload, "source") <-
           Enum.drop_while(request.entries, &(&1.id != id)),
         true <- RequestSnapshot.entry_digest(user) == digest,
         false <- Enum.any?(tail, &supersedes?(&1, id)) do
      {user, Enum.filter(tail, &(&1.type in [:tool_result, :assistant]))}
    else
      _ -> nil
    end
  end

  defp supersedes?(%{id: id}, id), do: true

  defp supersedes?(%{type: :user, payload: payload}, _),
    do: Map.has_key?(payload, "source") or Map.has_key?(payload, "stop_hook")

  defp supersedes?(_, _), do: false

  @doc false
  @spec ask(
          context :: map(),
          opts :: keyword(),
          stage :: String.t(),
          identity :: term(),
          state :: map(),
          prompts :: map()
        ) :: {:ok, map()} | :skip
  def ask(context, opts, stage, identity, state, prompts) when is_map(prompts) do
    with {:ok, doc} <- Session.document(context.session, @namespace),
         client when not is_nil(client) <- Scorer.client(opts) do
      ledger = doc.value || %{"attempts" => 0, "decisions" => []}

      key =
        digest(
          {Scorer.provider_name(opts), client.default_model, stage, identity, state, prompts}
        )

      history = ledger["decisions"]

      cond do
        not valid?(ledger, history) or ledger["pending"] != nil ->
          skip(context, :unresolved_charge)

        prior = Enum.find(history, &(&1["key"] == key)) ->
          observe(context, :scoring, :reused)
          validated(prior["scores"], prompts)

        true ->
          call = %{
            client: client,
            stage: stage,
            key: key,
            state: state,
            questions: questions(prompts)
          }

          admit(context, opts, call, ledger, doc.revision)
      end
    else
      _ -> skip(context, :unavailable)
    end
  end

  defp admit(context, opts, call, ledger, revision) do
    cond do
      call.key in Map.get(ledger, "retired", []) or context[:retry] != nil ->
        skip(context, :already_attempted)

      ledger["stopped"] == true ->
        skip(context, :previous_failure)

      ledger["attempts"] >= Keyword.get(opts, :max_evaluations, 24) ->
        skip(context, :call_limit)

      # Keep the last job request for generation. The actual reservation
      # remains atomic even when other sessions share this job.
      JobBudget.check(context[:job_budget], opts[:reservation_per_call_usd], 2) != :ok ->
        skip(context, :job_budget)

      not Scorer.budget_allows?(context.session, ledger, opts) ->
        skip(context, :budget_or_deadline)

      true ->
        attempt(context, opts, call, ledger, revision)
    end
  end

  defp skip(context, reason) do
    observe(context, :scoring, reason)
    :skip
  end

  @doc false
  @spec observe(context :: map(), kind :: atom(), outcome :: atom(), measurements :: map()) :: :ok
  def observe(context, kind, outcome, measurements \\ %{}) do
    Lemieux.Telemetry.event([:inference, :decision], measurements, %{
      kind: kind,
      outcome: outcome,
      session_id: context[:session_id],
      request_id: context[:request_id]
    })
  end

  defp questions(prompts) do
    Map.new(prompts, fn {id, prompt} ->
      {id, %{"type" => "noul", "instructions" => prompt}}
    end)
  end

  defp valid?(%{"attempts" => attempts} = ledger, history)
       when is_integer(attempts) and attempts >= 0 and is_list(history) do
    retired = Map.get(ledger, "retired", [])

    is_list(retired) and length(retired) == max(0, attempts - @history) and
      length(history) == min(attempts, @history) and
      valid_spend?(ledger["spent_usd"]) and
      Enum.all?(retired, &is_binary/1) and
      Enum.all?(history, &(is_map(&1) and is_binary(&1["key"])))
  end

  defp valid?(_, _), do: false

  defp valid_spend?(cost), do: is_nil(cost) or (is_number(cost) and cost >= 0)

  defp attempt(ctx, opts, call, ledger, revision) do
    pending = Map.put(ledger, "pending", call.key)
    opts = Keyword.put(opts, :job_budget, ctx[:job_budget])

    case Session.put_document(ctx.session, @namespace, revision, pending,
           charge: {:reserve, opts[:reservation_per_call_usd]}
         ) do
      {:ok, claim} -> dispatch(ctx, opts, call, ledger, claim.revision)
      _ -> skip(ctx, :claim_denied)
    end
  end

  defp dispatch(ctx, opts, call, ledger, revision) do
    case Scorer.ask(call.client, call.state, call.questions, @namespace, opts) do
      :skip ->
        Session.put_document(ctx.session, @namespace, revision, ledger, charge: :release)
        skip(ctx, :not_dispatched)

      {:ok, response, usage, ms} ->
        scores = if response == :error, do: :skip, else: response
        outcome = if scores == :skip, do: :failed, else: :ok

        row = %{
          "stage" => call.stage,
          "key" => call.key,
          "status" => Atom.to_string(outcome),
          "latency_ms" => ms,
          "scores" => if(scores != :skip, do: elem(scores, 1))
        }

        observe(ctx, :scoring, outcome, %{calls: 1, latency_ms: ms, cost_usd: usage["cost_usd"]})
        updated = record(ledger, row, usage)

        case Session.put_document(ctx.session, @namespace, revision, updated,
               charge: :settle,
               usage: usage
             ) do
          {:ok, _} -> scores
          {:error, _} -> :skip
        end
    end
  end

  defp record(ledger, row, usage) do
    {recent, dropped} = Enum.split([row | ledger["decisions"]], @history)

    %{
      "decisions" => recent,
      "retired" => Enum.map(dropped, & &1["key"]) ++ Map.get(ledger, "retired", []),
      "attempts" => ledger["attempts"] + 1,
      "stopped" => row["status"] == "failed",
      "spent_usd" => Scorer.cumulative_cost(ledger, usage)
    }
  end

  defp validated(scores, questions)
       when is_map(scores) and map_size(scores) == map_size(questions) do
    valid? =
      Enum.all?(questions, fn {id, _} ->
        p = scores[id]
        is_number(p) and p >= 0 and p <= 1
      end)

    if valid?, do: {:ok, scores}, else: :skip
  end

  defp validated(_, _), do: :skip

  @doc false
  @spec digest(data :: term()) :: String.t()
  def digest(data) do
    :crypto.hash(:sha256, :erlang.term_to_binary(data, [:deterministic]))
    |> Base.encode16(case: :lower)
  end
end
