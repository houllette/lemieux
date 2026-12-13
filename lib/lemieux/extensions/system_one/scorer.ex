defmodule Lemieux.Extensions.SystemOne.Scorer do
  @moduledoc """
  One ReqLLM boundary for the bundled System One extensions. Each call gets
  its own job reservation and settlement, including malformed replies.
  The caller records the returned usage exactly once in its session document.
  """
  alias Lemieux.Extensions.SystemOne.Client
  alias Lemieux.{JobBudget, Session}

  @default_model "jev-1.13.0"
  @typesafe_input_per_million 0.042

  @doc false
  @spec ask(
          client :: Client.t(),
          state :: map(),
          questions :: map(),
          source :: String.t(),
          opts :: keyword()
        ) ::
          {:ok, term(), map(), non_neg_integer()} | :skip
  def ask(client, state, questions, source, opts) do
    model = client.default_model
    limit = Keyword.get(opts, :max_request_bytes, 60_000)
    body = %{"model" => model, "state" => state, "questions" => questions}

    if byte_size(JSON.encode!(body)) <= limit do
      metered(source, opts, fn ->
        reply = Client.evaluate(client, state, questions, Keyword.get(opts, :timeout_ms, 15_000))
        usage = external_usage(reply, Keyword.put(opts, :requested_model, model))
        {validated(reply, questions, model), usage}
      end)
    else
      :skip
    end
  end

  @doc false
  @spec metered(source :: String.t(), opts :: keyword(), call :: (-> {term(), map()})) ::
          {:ok, term(), map(), non_neg_integer()} | :skip
  def metered(source, opts, call) do
    budget = opts[:job_budget]

    case JobBudget.reserve(budget, opts[:reservation_per_call_usd], 1) do
      {:ok, lease} ->
        :ok = JobBudget.checkpoint(budget)
        started = System.monotonic_time(:millisecond)
        {result, charge} = call.()
        latency_ms = max(System.monotonic_time(:millisecond) - started, 0)
        JobBudget.settle(budget, lease, charge["cost_usd"])
        :ok = JobBudget.checkpoint(budget)
        {:ok, result, Map.put(charge, "source", source), latency_ms}

      _ ->
        :skip
    end
  end

  # Strict validation checks the requested questions. Reject extras,
  # incorrect model IDs and missing raw token counts as well. Normalized
  # usage alone may fill in a missing counter with zero.
  defp validated(
         {:ok,
          %ReqLLM.Response{
            model: model,
            object: answers,
            provider_meta: %{
              raw_response: %{"usage" => %{"input_tokens" => input, "output_tokens" => output}}
            }
          }},
         questions,
         model
       )
       when map_size(answers) == map_size(questions) and is_integer(input) and input >= 0 and
              is_integer(output) and output >= 0 do
    answers(answers, questions)
  end

  defp validated(_, _, _), do: :error

  defp answers(answers, questions) do
    scores =
      for {key, %{"type" => "boolean", "probability" => p}} <- answers,
          is_number(p) and p >= 0 and p <= 1 and is_map_key(questions, key),
          into: %{},
          do: {key, p}

    if map_size(scores) == map_size(questions), do: {:ok, scores}, else: :error
  end

  @doc false
  @spec budget_allows?(session :: GenServer.server(), document :: map(), opts :: keyword()) ::
          boolean()
  def budget_allows?(session, document, opts) do
    reservation = Keyword.get(opts, :reservation_per_call_usd)
    local_cap = Keyword.get(opts, :max_cost_usd)
    local_spent = Map.get(document, "spent_usd", 0.0)
    global = Session.budget(session)

    capacity?(global, opts) and
      priced?(global, opts) and
      within?(local_spent, reservation, local_cap) and
      within?(global.spent_usd, reservation, global.max_cost_usd)
  end

  defp capacity?(global, opts) do
    (is_nil(global.max_requests) or global.requests < global.max_requests) and
      (is_nil(global.time_left_ms) or global.time_left_ms > Keyword.get(opts, :timeout_ms, 15_000))
  end

  defp priced?(global, opts) do
    {input_rate, output_rate} = rates(opts)
    caps = [opts[:max_cost_usd], global.max_cost_usd, get_in(global, [:job, :max_cost_usd])]

    # The automatic cache check compares token counts only. A dollar
    # forecast or any spending cap still requires a known scorer tariff.
    (is_number(input_rate) and is_number(output_rate)) or
      (opts[:economics] in [nil, :auto] and Enum.all?(caps, &is_nil/1))
  end

  @doc false
  @spec valid_costs?(opts :: keyword()) :: boolean()
  def valid_costs?(opts) do
    Enum.all?(
      [:input_per_million, :output_per_million, :reservation_per_call_usd, :max_cost_usd],
      fn key ->
        is_nil(opts[key]) or (is_number(opts[key]) and opts[key] >= 0)
      end
    )
  end

  defp within?(_spent, _reservation, nil), do: true

  defp within?(spent, reservation, cap)
       when is_number(spent) and is_number(reservation) and reservation > 0,
       do: spent + reservation <= cap

  defp within?(_spent, _reservation, _cap), do: false

  @doc false
  @spec cumulative_cost(document :: map(), usage :: map()) :: number() | nil
  def cumulative_cost(document, %{"cost_usd" => cost}) do
    case {Map.get(document, "spent_usd", 0.0), cost} do
      {spent, current} when is_number(spent) and is_number(current) -> spent + current
      _unknown -> nil
    end
  end

  defp external_usage({:ok, %ReqLLM.Response{provider_meta: %{raw_response: body}}}, opts),
    do: response_usage(body, opts)

  defp external_usage({:error, %{status: status, response_body: body}}, opts)
       when status in 200..299,
       do: response_usage(body, opts)

  defp external_usage(_, opts), do: response_usage(nil, opts)

  defp response_usage(
         %{"model" => model, "usage" => %{"input_tokens" => input, "output_tokens" => output}},
         opts
       )
       when is_binary(model),
       do: value_usage(input, output, model, opts)

  defp response_usage(_result, opts),
    do: %{
      "model" => Keyword.get(opts, :requested_model) || @default_model,
      "input_tokens" => 0,
      "output_tokens" => 0,
      "cost_usd" => nil,
      "cost_basis" => "unknown",
      "route" => route_name(opts)
    }

  @doc false
  @spec extraction_usage(reply :: term(), opts :: keyword()) :: map()
  def extraction_usage(reply, opts) do
    route = if opts[:cloudflare], do: "cloudflare_workers_ai", else: "custom"
    response_usage(reply, opts) |> Map.put("route", route)
  end

  defp token_count?(n), do: is_integer(n) and n >= 0

  defp value_usage(input, output, model, opts) do
    {input_rate, output_rate} = rates(opts)

    cost =
      if model == opts[:requested_model] and
           token_count?(input) and token_count?(output) and
           is_number(input_rate) and is_number(output_rate),
         do: (input * input_rate + output * output_rate) / 1_000_000,
         else: nil

    %{
      # A rejected service can echo the source in any string field.
      # Keep the counts, but never persist an unrecognized model name.
      "model" => if(model == opts[:requested_model], do: model, else: "unknown"),
      "input_tokens" => if(token_count?(input), do: input, else: 0),
      "output_tokens" => if(token_count?(output), do: output, else: 0),
      "cost_usd" => cost,
      "cost_basis" => cost_basis(cost, opts),
      "route" => route_name(opts)
    }
  end

  defp route_name(opts), do: provider_name(opts) || "unavailable"

  @doc false
  @spec provider_name(opts :: keyword()) :: String.t() | nil
  def provider_name(opts) do
    case selected(opts) do
      {:ok, %{name: name}} -> name
      :unavailable -> nil
    end
  end

  defp cost_basis(nil, _opts), do: "unknown"

  defp cost_basis(_cost, opts) do
    if hosted_route?(opts) and
         not Keyword.has_key?(opts, :input_per_million) and
         not Keyword.has_key?(opts, :output_per_million),
       do: "typesafe_published_2026_09_22",
       else: "declared_rate"
  end

  defp rates(opts) do
    defaults = if hosted_route?(opts), do: {@typesafe_input_per_million, 0.0}, else: {nil, nil}

    {Keyword.get(opts, :input_per_million, elem(defaults, 0)),
     Keyword.get(opts, :output_per_million, elem(defaults, 1))}
  end

  # Only TypeSafe's own service carries TypeSafe's published rates. A host's
  # client, an Ixway gateway and a declared endpoint are unpriced until the
  # host declares their tariff.
  defp hosted_route?(opts) do
    case selected(opts) do
      {:ok, %{type: :typesafe, base_url: url}} ->
        url |> String.trim() |> String.trim_trailing("/") == "https://api.typesafe.ai"

      _ ->
        false
    end
  end

  @doc "Builds the selected ReqLLM client without contacting the endpoint."
  @spec client(opts :: keyword()) :: Client.t() | nil
  def client(opts) do
    case Keyword.get(opts, :client) do
      %Client{} = client -> client
      nil -> configured_client(opts)
      _invalid -> nil
    end
  end

  defp configured_client(opts), do: Client.new(opts[:provider])

  defp selected(opts) do
    cond do
      match?(%Client{}, opts[:client]) -> {:ok, %{name: "custom", type: :client}}
      client(opts) != nil -> {:ok, opts[:provider]}
      true -> :unavailable
    end
  end

  @doc false
  @spec validate_provider!(provider :: term()) :: :ok
  defdelegate validate_provider!(provider), to: Client
end
