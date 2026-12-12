defmodule InferenceTrial.ReadPlan do
  @moduledoc """
  Host control for a known CI job. For a fresh, exact fixture prompt the
  host proposes one or two log reads as the first turn. Lemieux still owns
  tool scheduling, permissions, budgets, errors and the transcript. The
  synthetic turn consumes one of the five turn slots. Mark it explicitly
  so it is never counted as an inference request. Only for these isolated
  fixtures with no provider routing, children or retries.
  """
  @behaviour Lemieux.Provider
  alias Lemieux.{ID, Provider}
  alias Lemieux.Tools.Read

  @spec wrap(
          provider :: Provider.t(),
          prompt :: String.t(),
          logs :: [String.t()],
          directory? :: boolean()
        ) :: Provider.t()
  def wrap(provider, prompt, logs, directory? \\ false) do
    unless length(logs) in 1..2 and logs == Enum.uniq(logs) and
             Enum.all?(logs, &(&1 =~ ~r/\A[\w-]{1,100}\.log\z/ and String.contains?(prompt, &1))) do
      raise ArgumentError, "expected one or two fixture logs named in the prompt"
    end

    if directory? and logs != ["incidents.log"],
      do: raise(ArgumentError, "unexpected directory log")

    {__MODULE__, {provider, prompt, logs, directory?}}
  end

  @impl true
  def run(_state, %{params: [{:fixture_answer, answer} | _]}, emit) when is_binary(answer) do
    emit.({:text_delta, answer})

    emit.(
      {:usage,
       %{
         "source" => "fixture_answer",
         "input_tokens" => 0,
         "output_tokens" => 0,
         "cost_usd" => 0.0
       }}
    )

    emit.({:done, :stop})
    :ok
  end

  def run({provider, prompt, logs, directory?}, request, emit) do
    if first?(request, prompt) do
      for path <- logs do
        emit.({:tool_call, %{name: "read", id: ID.generate(), arguments: %{"path" => path}}})
      end

      if directory? do
        for name <- InferenceTrial.Directory.lookups(request) do
          emit.({:tool_call, %{name: name, id: ID.generate(), arguments: %{}}})
        end
      end

      emit.(
        {:usage,
         %{
           "source" => "fixture_plan",
           "input_tokens" => 0,
           "output_tokens" => 0,
           "cost_usd" => 0.0
         }}
      )

      emit.({:done, :tool_calls})
      :ok
    else
      Provider.run(provider, request, emit)
    end
  end

  defp first?(request, prompt) do
    entries = Enum.reject(request.entries, &(&1.type in [:extension_state, :session]))

    match?([%{type: :user, payload: %{"text" => ^prompt}}], entries) and
      Read in request.tools and is_nil(request.output_schema)
  end

  @impl true
  def validate_model({provider, _, _, _}, model, tools),
    do: Provider.validate_model(provider, model, tools)

  @impl true
  def reasoning_efforts({provider, _, _, _}, model),
    do: Provider.reasoning_efforts(provider, model)

  @impl true
  def estimate_cost({provider, prompt, _, _}, request) do
    if first?(request, prompt), do: 0.0, else: Provider.estimate_cost(provider, request)
  end
end
