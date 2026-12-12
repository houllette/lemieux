defmodule LemieuxSystemOneInference.Decision do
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

  alias Lemieux.{JobBudget, Session}
  alias LemieuxSystemOne.Scorer

  @namespace "systemone_inference"
  @history 16

  # Comparing two missing IDs as equal would accept an incomplete hook
  # context as a root session. Injected entries can also carry tool output
  # or host-only feedback outside the caller's chosen data boundary.
  @doc false
  @spec root_prompt?(context :: map()) :: boolean()
  def root_prompt?(%{session_id: id, root_session_id: id, session: session} = context)
      when is_binary(id) and id != "" and not is_nil(session) do
    is_nil(context[:aside]) and
      not match?(
        %{source: source} when source in [:extension_injected, :resumed_history, :aside],
        context[:current_input]
      )
  end

  def root_prompt?(_context), do: false

  @doc false
  @spec ask(
          context :: map(),
          opts :: keyword(),
          stage :: String.t(),
          identity :: term(),
          state :: map(),
          prompts :: map()
        ) :: {:ok, map()} | :skip
  def ask(context, opts, stage, identity, state, prompts) when is_map(prompts),
    do: evaluate(context, opts, stage, identity, state, prompts)

  # Independent yes/no questions can all be true. For mutually exclusive
  # work profiles, ask for one label from a closed set. The rubric enters
  # the digest, and only its stable public label goes into the ledger.
  @doc false
  @spec pick(
          context :: map(),
          opts :: keyword(),
          stage :: String.t(),
          identity :: term(),
          state :: map(),
          rubric :: {String.t(), %{String.t() => String.t()}}
        ) ::
          {:ok, String.t()} | :skip
  def pick(context, opts, stage, identity, state, {instruction, criteria})
      when is_binary(instruction) and map_size(criteria) >= 2 do
    prompts = {:choice, instruction, criteria}

    with {:ok, %{"pick" => label}} <- evaluate(context, opts, stage, identity, state, prompts),
         do: {:ok, label}
  end

  defp evaluate(context, opts, stage, identity, state, prompts) do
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
          :skip

        prior = Enum.find(history, &(is_map(&1) and &1["key"] == key)) ->
          validated(prior["scores"], prompts)

        key in Map.get(ledger, "retired", []) or context[:retry] != nil or
            ledger["stopped"] == true ->
          :skip

        ledger["attempts"] >= Keyword.get(opts, :max_evaluations, 24) ->
          :skip

        # An optional decision is pointless if it uses the last request
        # the job has left. The actual reservation remains atomic and
        # independent of this advisory check when children are active.
        JobBudget.check(context[:job_budget], opts[:reservation_per_call_usd], 2) != :ok ->
          :skip

        not Scorer.budget_allows?(context.session, ledger, opts) ->
          :skip

        true ->
          call = %{
            client: client,
            stage: stage,
            key: key,
            state: state,
            questions: questions(prompts)
          }

          attempt(context, opts, call, ledger, doc.revision)
      end
    else
      _ -> :skip
    end
  end

  defp questions({:choice, instruction, criteria}) do
    %{"pick" => %{"type" => "choice", "instructions" => instruction, "criteria" => criteria}}
  end

  defp questions(prompts) do
    Map.new(prompts, fn {id, prompt} ->
      {id, %{"type" => "noul", "instructions" => prompt}}
    end)
  end

  defp valid?(%{"attempts" => attempts} = ledger, history)
       when is_integer(attempts) and attempts >= 0 and is_list(history) do
    spent = ledger["spent_usd"]
    retired = Map.get(ledger, "retired", [])

    is_list(retired) and length(retired) == max(0, attempts - @history) and
      length(history) == min(attempts, @history) and
      (is_nil(spent) or (is_number(spent) and spent >= 0)) and
      Enum.all?(retired, &is_binary/1) and
      Enum.all?(history, &(is_map(&1) and is_binary(&1["key"])))
  end

  defp valid?(_, _), do: false

  defp attempt(ctx, opts, call, ledger, revision) do
    pending = Map.put(ledger, "pending", call.key)
    opts = Keyword.put(opts, :job_budget, ctx[:job_budget])

    with {:ok, claim} <- Session.put_document(ctx.session, @namespace, revision, pending) do
      case Scorer.ask(call.client, call.state, call.questions, @namespace, opts) do
        :skip ->
          Session.put_document(ctx.session, @namespace, claim.revision, ledger)
          :skip

        {:ok, response, usage, ms} ->
          scores = if response == :error, do: :skip, else: response

          row = %{
            "stage" => call.stage,
            "key" => call.key,
            "status" => if(scores == :skip, do: "failed", else: "ok"),
            "latency_ms" => ms,
            "scores" => if(scores != :skip, do: elem(scores, 1))
          }

          {recent, dropped} = Enum.split([row | ledger["decisions"]], @history)

          updated = %{
            "decisions" => recent,
            "retired" => Enum.map(dropped, & &1["key"]) ++ Map.get(ledger, "retired", []),
            "attempts" => ledger["attempts"] + 1,
            "stopped" => scores == :skip,
            "spent_usd" => Scorer.cumulative_cost(ledger, usage)
          }

          case Session.put_document(ctx.session, @namespace, claim.revision, updated,
                 usage: usage
               ) do
            {:ok, _} -> scores
            {:error, _} -> :skip
          end
      end
    else
      _ -> :skip
    end
  end

  defp validated(%{"pick" => label} = answer, {:choice, _, criteria})
       when map_size(answer) == 1 and is_binary(label) and is_map_key(criteria, label),
       do: {:ok, answer}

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
