defmodule Lemieux.WebSearchSessionTest do
  use ExUnit.Case, async: true

  alias Lemieux.Entry
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tools.WebSearch
  alias Lemieux.WebSearch.Result
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir

  defmodule Backend do
    @moduledoc false
    @behaviour Lemieux.WebSearch.Backend

    @impl Lemieux.WebSearch.Backend
    def search(test_pid, query, _opts) do
      send(test_pid, {:searched, query})

      {:ok, [%Result{title: "Result", url: "https://example.com", snippet: "A result."}],
       %{"requests" => 1, "cost_usd" => 0.005}}
    end
  end

  setup {LemieuxTest.SessionFixtures, :runtime}

  test "refuses a paid search before it can cross the session cost cap", context do
    {session, provider} = start_search(context, 0.001, 0.004)
    :ok = Session.prompt(session, "search")

    SessionFixtures.await_stop(session)
    assert length(Scripted.requests(provider)) == 2
    refute_received {:searched, _query}

    result =
      session
      |> Session.snapshot()
      |> Map.fetch!(:entries)
      |> Enum.find(&(&1.type == :tool_result))

    assert %Entry{payload: %{"outcome" => "budget", "error" => true}} = result
    assert result.payload["output"] =~ "would exceed"
  end

  test "persists search cost, includes it in spend and gates the following model request",
       context do
    {session, provider} = start_search(context, 0.002, 0.007)
    :ok = Session.prompt(session, "search")

    assert_receive {:searched, "current Elixir docs"}

    assert_receive {:lemieux, _,
                    {:finished, {:budget, %{spent: spent, estimate: 0.002, cap: 0.007}}}}

    assert_in_delta spent, 0.006, 1.0e-12
    assert length(Scripted.requests(provider)) == 1

    snapshot = Session.snapshot(session)
    assert_in_delta snapshot.spent_usd, 0.006, 1.0e-12

    result = Enum.find(snapshot.entries, &(&1.type == :tool_result))
    assert result.payload["cost"] == %{"usd" => 0.005}
    assert result.payload["metadata"]["usage"]["requests"] == 1
  end

  defp search_tool(test_pid) do
    WebSearch.new(
      backend: {Backend, test_pid},
      max_results: 5,
      max_output_bytes: 12_000,
      max_cost_usd: 0.005
    )
  end

  defp start_search(context, estimate, cap) do
    call = %{id: "search-1", name: "web_search", arguments: %{"query" => "current Elixir docs"}}

    script = [
      [
        {:usage, %{"input_tokens" => 5, "output_tokens" => 1, "cost_usd" => 0.001}},
        {:tool_call, call},
        {:done, :tool_calls}
      ],
      [{:done, :stop}]
    ]

    SessionFixtures.start_session(context, script,
      tools: [search_tool(self())],
      estimated_cost_usd: estimate,
      max_cost_usd: cap
    )
  end
end
