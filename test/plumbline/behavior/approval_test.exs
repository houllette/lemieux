defmodule Lemieux.ToolApprovalContractTest do
  use ExUnit.Case, async: true

  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL

  @moduletag obligation: "tools.approval", tmp_dir: true

  defmodule Counter do
    @behaviour Lemieux.Tool.Configured
    defstruct [:calls]

    def name(_tool), do: "count"
    def description(_tool), do: "Record an invocation."
    def schema(_tool), do: %{"type" => "object", "properties" => %{}}

    def run(tool, _args, _context) do
      :atomics.add(tool.calls, 1, 1)
      {:ok, "counted"}
    end
  end

  setup %{tmp_dir: dir} do
    runtime = :"lemieux_contract_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    calls = :atomics.new(1, [])
    call = %{id: "one", name: "count", arguments: %{}}

    provider =
      Scripted.new([
        [{:tool_call, call}, {:done, :tool_calls}],
        [{:text_delta, "done"}, {:done, :stop}]
      ])

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: provider,
        store: JSONL.new(dir),
        subscriber: self(),
        model: "test:model",
        tools: [%Counter{calls: calls}],
        hooks: [before_tool_call: fn _, _ -> :pending end]
      )

    id = Session.id(session)
    :ok = Session.prompt(session, "use the tool")
    assert_receive {:lemieux, ^id, {:tool_approval, %{id: "one"}}}
    assert :atomics.get(calls, 1) == 0
    %{id: id, session: session, calls: calls}
  end

  @tag scenario: "deny"
  test "denying a pending call leaves the counter untouched", %{
    session: session,
    calls: calls,
    id: id
  } do
    assert :ok = Session.resolve_tool(session, "one", {:deny, "withheld"})
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    assert :atomics.get(calls, 1) == 0
  end

  @tag scenario: "allow"
  test "allowing a pending call authorizes exactly one invocation", %{
    session: session,
    calls: calls,
    id: id
  } do
    assert :ok = Session.resolve_tool(session, "one", :allow)
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    assert {:error, _} = Session.resolve_tool(session, "one", :allow)
    assert :atomics.get(calls, 1) == 1
  end
end
