defmodule Lemieux.Agent.Team.JournalTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team.{Board, Journal, Policy, Tasks}
  alias Lemieux.Extensions.Team.Tool
  alias Lemieux.ID
  alias Lemieux.Session
  alias Lemieux.Usage
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup {SessionFixtures, :runtime}

  setup ctx do
    {lead, _} = SessionFixtures.start_session(ctx, [])
    lead_id = Session.id(lead)
    id = ID.generate()

    state = %{
      parent: lead,
      lead_id: lead_id,
      id: id,
      revision: 0,
      board: Board.restore(lead_id, id, []),
      mode: "orchestrated",
      status: "running",
      members: %{},
      tasks: []
    }

    {:ok, policy} = Policy.new([])
    %{lead: lead, state: state, tool: %Tool{role: :lead, policy: policy}}
  end

  defp label(number), do: String.pad_leading(to_string(number), 48, "x")

  defp member(number, text) do
    name = label(number)
    paths = for i <- 1..6, do: "#{number}-#{i}" <> String.duplicate("p", 246)

    %{
      "name" => name,
      "session_id" => ID.generate(),
      "profile" => label(0),
      "model" => "host:" <> String.duplicate("\x01", 251),
      "independent" => false,
      "reasoning_effort" => String.duplicate("\x01", 32),
      "status" => "integrated",
      "task_id" => label(24 + number),
      "task" => Tasks.summary(text),
      "result" => Tasks.summary(text),
      "paths" => paths,
      "usage" => Map.put(Usage.empty(), "requests", 52),
      "digest" => String.duplicate("a", 64),
      "transaction_id" => ID.generate(),
      "started_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "finished_at" => DateTime.to_iso8601(DateTime.utc_now())
    }
  end

  defp full(state, count \\ 32, text \\ String.duplicate("\"", 239)) do
    members = Map.new(1..8, &{label(&1), member(&1, text)})

    tasks =
      for i <- 1..count do
        %{
          "id" => label(i),
          "owner" => label(rem(i - 1, 8) + 1),
          "task" => text,
          "dependencies" => Enum.map(max(i - 6, 1)..(i - 1)//1, &label/1),
          "status" => "integrated"
        }
      end

    %{state | members: members, tasks: tasks}
  end

  test "a full roster still checkpoints exact paths, ownership and dependencies", ctx do
    state = full(ctx.state, 128, String.duplicate("\x01", 8192))
    assert %{revision: 1} = Journal.save(state)
    assert {:ok, %{value: %{"brief" => true}}} = Session.document(ctx.lead, "lemieux.team")
    assert {:ok, saved} = Journal.roster(ctx.lead)

    assert Enum.map(saved["tasks"], &Map.delete(&1, "task")) ==
             Enum.map(state.tasks, &Map.delete(&1, "task"))

    assert length(saved["members"]) == 8

    for m <- saved["members"] do
      assert Map.drop(m, ["task", "result"]) ==
               Map.drop(state.members[m["name"]], ["task", "result"])
    end

    for action <- ~w(wait status) do
      assert {:ok, result} = Tool.run(ctx.tool, %{"action" => action}, %{session: ctx.lead})
      assert byte_size(result.model_text) <= 30_000
      assert %{"partial" => true, "tasks" => tasks} = JSON.decode!(result.model_text)
      assert Enum.map(tasks, & &1["id"]) == Enum.map(state.tasks, & &1["id"])
    end

    refute Map.has_key?(saved, "indexed_dependencies")
  end

  test "the default admits 128 assignments and refuses the next one", ctx do
    state = %{tasks: full(ctx.state, 127).tasks, policy: ctx.tool.policy}
    attrs = %{"task" => "Last assignment", "dependencies" => [label(127)]}
    assert {:ok, task} = Tasks.build(state, attrs, nil)
    assert {:error, :task_limit} = Tasks.build(Tasks.put(state, task), attrs, nil)
  end

  test "expiry can still identify unfinished work in the previous compact checkpoint", ctx do
    # Four control bytes fill the entire encoded preview allowance.
    state = full(ctx.state, 128, String.duplicate("\x01", 4))
    last = [:tasks, Access.at(-1), "status"]
    active = state |> put_in(last, "running") |> Journal.save()
    active |> Map.put(:status, "expired") |> put_in(last, "cancelled") |> Journal.save()

    assert {:ok, %{"brief" => true, "status" => "expired"}} = Journal.roster(ctx.lead)
    assert {:deny, text} = Journal.interruption(ctx.lead, state.lead_id)
    assert text =~ "timed out"
    assert :allow = Journal.interruption(ctx.lead, state.lead_id)
  end

  test "an imported graph cannot restore a missing or forward dependency", ctx do
    state = full(ctx.state, 2)
    Journal.save(state)
    assert {:ok, %{value: roster}} = Session.document(ctx.lead, "lemieux.team")
    [first, second] = roster["tasks"]

    for {bad, rev} <- Enum.with_index([[1], [2], nil], 1) do
      tasks = [%{first | "dependencies" => bad}, %{second | "dependencies" => [0]}]
      imported = Map.merge(roster, %{"indexed_dependencies" => true, "tasks" => tasks})
      assert {:ok, _} = Session.put_document(ctx.lead, "lemieux.team", rev, imported)
      assert {:error, :no_team} = Journal.roster(ctx.lead)
      assert :allow = Journal.interruption(ctx.lead, state.lead_id)
    end
  end

  test "an oversized status offers a smaller view and never hands the model reopen receipts",
       ctx do
    reader =
      member(1, "review")
      |> Map.merge(%{"receipt" => ID.generate(), "paths" => [], "status" => "idle"})

    state = full(ctx.state)
    state = put_in(state, [:members, label(1)], reader)
    Journal.save(state)

    for action <- ~w(wait status) do
      assert {:ok, result} = Tool.run(ctx.tool, %{"action" => action}, %{session: ctx.lead})
      assert byte_size(result.model_text) <= 30_000
      assert result.structured_content["partial"]
      assert length(result.structured_content["tasks"]) == 32
    end

    args = %{"action" => "status", "name" => label(1)}
    assert {:ok, detail} = Tool.run(ctx.tool, args, %{session: ctx.lead})
    assert [member] = detail.structured_content["members"]
    assert member["model"] == reader["model"]
    refute Map.has_key?(member, "receipt")
    assert length(detail.structured_content["tasks"]) == 4

    assert {:ok, page} =
             Tool.run(ctx.tool, %{"action" => "status", "task_id" => label(32)}, %{
               session: ctx.lead
             })

    assert [%{"id" => id}] = page.structured_content["tasks"]
    assert id == label(32)
  end
end
