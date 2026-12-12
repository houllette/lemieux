System.put_env("LMX_CONFIG", "none")

# The live check against a System One server on this machine runs only when
# one is named; see test/systemone_compaction/local_server_test.exs.
exclude = if System.get_env("LOCAL_SYSTEM_ONE_URL"), do: [], else: [:local_system_one]
# Initialize the local model catalog once, outside tests which compare the
# elapsed time of a fixture request to a forecast.
{:ok, _} = ReqLLM.model("typesafe:jev-latest")
ExUnit.start(exclude: exclude, assert_receive_timeout: 5_000)

defmodule LemieuxSystemOne.Test do
  @moduledoc false
  # Replace only the Req adapter. Encoding, authentication, strict validation
  # and decoding all pass through the same ReqLLM steps as a real request.
  alias Lemieux.Extensions.SystemOne.Client

  defmodule Efforts do
    @moduledoc false
    @behaviour Lemieux.Provider
    @impl true
    def run(provider, request, emit), do: Lemieux.Provider.run(provider, request, emit)
    @impl true
    def reasoning_efforts(_provider, _model), do: ["default", "low", "high"]
  end

  def client do
    {:ok, pid} = Agent.start(fn -> {[], []} end)

    adapter = fn
      :tracker -> pid
      request -> dispatch(pid, request)
    end

    %Client{
      provider: :typesafe,
      base_url: "https://example.invalid",
      api_key: "typesafe-test-key",
      default_model: "jev-latest",
      adapter: adapter
    }
  end

  def close(client), do: Agent.stop(client.adapter.(:tracker))

  def requests(client) do
    Agent.get(client.adapter.(:tracker), fn {calls, _} -> Enum.reverse(calls) end)
  end

  def verify!(client) do
    {_, []} = Agent.get(client.adapter.(:tracker), & &1)
    :ok
  end

  def stub(client, answers, opts \\ []), do: stub_sequence(client, [{:answers, answers, opts}])
  def stub_response(client, body), do: stub_sequence(client, [{:http, 200, body}])
  def stub_http_error(client, status), do: stub_sequence(client, [{:http, status, %{}}])
  def stub_transport_error(client, reason), do: stub_sequence(client, [{:error, reason}])
  def stub_callback(client, fun), do: stub_sequence(client, [fun])

  def stub_sequence(client, steps) do
    Agent.update(client.adapter.(:tracker), fn {calls, rest} -> {calls, rest ++ steps} end)
  end

  defp dispatch(pid, req) do
    step =
      Agent.get_and_update(pid, fn
        {calls, [next | rest]} -> {next, {[req | calls], rest}}
        {calls, []} -> {:unexpected, {[req | calls], [:unexpected]}}
      end)

    {req, reply(if(is_function(step), do: step.(req), else: step))}
  end

  defp reply({:answers, answers}), do: reply({:answers, answers, []})

  defp reply({:answers, answers, opts}) do
    body = %{
      "model" => opts[:model] || "jev-latest",
      "usage" => opts[:usage] || %{input_tokens: 50, output_tokens: 1},
      "answers" =>
        Map.new(answers, fn {key, {:noul, score}} ->
          {key, %{"type" => "noul", "noul" => score}}
        end)
    }

    reply({:http, 200, body})
  end

  defp reply({:http, status, body}) do
    Req.Response.new(
      status: status,
      headers: [{"content-type", "application/json"}],
      body: JSON.encode!(body)
    )
  end

  defp reply({:error, reason}), do: %Req.TransportError{reason: reason}
end
