defmodule Lemieux.Extensions.PlanningTest do
  use ExUnit.Case, async: true
  alias Lemieux.Entry
  alias Lemieux.Extensions.Planning
  alias Lemieux.Extensions.Planning.Reducer
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Session.Document
  alias Lemieux.Tool.Descriptor
  alias Lemieux.Tool.Result

  @moduletag :tmp_dir
  setup {LemieuxTest.SessionFixtures, :runtime}

  setup context do
    harness = Planning.apply(%Lemieux.Harness{}, [])

    {session, provider} =
      LemieuxTest.SessionFixtures.start_session(context, [Scripted.complete("done")],
        model: "test:plan",
        harness: harness
      )

    %{session: session, provider: provider, harness: harness}
  end

  test "a brief is validated, survives task edits and stays behind on unrelated work", ctx do
    brief = %{"goal" => "Find invoices", "success" => "", "constraints" => "Keep the API"}
    capture = %{"action" => "new", "brief" => brief, "tasks" => []}
    assert {:ok, draft} = Planning.Tool.run(capture, %{session: ctx.session})
    assert draft.structured_content["plan"]["brief"] == brief

    for bad <- [
          nil,
          %{},
          %{brief | "goal" => " "},
          %{brief | "success" => String.duplicate("é", 2049)},
          Map.put(brief, "extra", "hidden")
        ] do
      assert {:error, _} = Planning.Tool.run(%{capture | "brief" => bad}, %{session: ctx.session})
    end

    assert {:ok, %{revision: 2, value: %{"brief" => ^brief}} = plan} =
             Planning.set(ctx.session, [%{"title" => "Check search", "status" => "pending"}])

    assert Planning.summary(plan) =~ "Scope: Keep the API"
    assert {:ok, fresh} = Planning.new(ctx.session, [])
    refute Map.has_key?(fresh.value, "brief")
  end

  test "optional subtasks retain identity, progress and durable hierarchy", ctx do
    children =
      for n <- 1..4,
          do: %{"title" => "part #{n}", "status" => if(n == 1, do: "completed", else: "pending")}

    assert {:ok, doc} =
             Planning.set(ctx.session, [
               %{"title" => "Build", "status" => "completed", "subtasks" => children}
             ])

    assert Planning.progress(Planning.tasks(doc.value)) == 25.0
    [parent | children] = Planning.tasks(doc.value)
    assert parent["status"] == "in_progress"
    assert Enum.all?(children, &(&1["parent_id"] == parent["id"]))

    assert {:ok, updated} =
             Planning.update(ctx.session, doc.revision, %{
               "action" => "update",
               "id" => Enum.at(children, 1)["id"],
               "status" => "completed"
             })

    assert Planning.progress(Planning.tasks(updated.value)) == 50.0
    assert Planning.summary(updated) =~ "  #{hd(children)["id"]}"
    assert {:ok, entries} = Lemieux.Store.read(ctx.store, Session.id(ctx.session))
    assert {:ok, restored} = Document.read(Enum.reverse(entries), Planning.namespace())
    assert restored.value == updated.value

    id = Session.id(ctx.session)
    :ok = Session.prompt(ctx.session, "Report the current plan")
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    assert {:ok, forked} = Lemieux.Transcript.fork(ctx.store, Session.id(ctx.session))
    assert {:ok, fork_entries} = Lemieux.Store.read(ctx.store, forked)
    assert {:ok, fork_plan} = Document.read(Enum.reverse(fork_entries), Planning.namespace())
    assert fork_plan.value == updated.value
  end

  test "mixed flat and nested work gives each root equal weight", ctx do
    assert {:ok, doc} =
             Planning.set(ctx.session, [
               %{"title" => "Flat", "status" => "completed"},
               %{
                 "title" => "Parent",
                 "status" => "pending",
                 "subtasks" => [
                   %{"title" => "Done", "status" => "completed"},
                   %{"title" => "Next", "status" => "pending"}
                 ]
               }
             ])

    assert Planning.progress(Planning.tasks(doc.value)) == 75.0

    assert {:error, _} =
             Planning.set(ctx.session, [
               %{
                 "title" => "Too deep",
                 "status" => "pending",
                 "subtasks" => [
                   %{
                     "title" => "Child",
                     "status" => "pending",
                     "subtasks" => [%{"title" => "Grandchild", "status" => "pending"}]
                   }
                 ]
               }
             ])
  end

  test "child completion, reopening and parent deletion update progress and evidence", ctx do
    {:ok, doc} =
      Planning.set(ctx.session, [
        %{
          "title" => "Parent",
          "status" => "pending",
          "subtasks" => [
            %{"title" => "First", "status" => "completed"},
            %{"title" => "Last", "status" => "pending"}
          ]
        }
      ])

    [parent, _first, last] = Planning.tasks(doc.value)

    assert {:ok, done} =
             Planning.update(ctx.session, doc.revision, %{
               "action" => "update",
               "id" => last["id"],
               "status" => "completed"
             })

    assert Planning.progress(Planning.tasks(done.value)) == 100.0
    assert hd(Planning.tasks(done.value))["status"] == "completed"

    # The aggregate completion starts without evidence. Seed a stored
    # reference so reopening must actually clear it.
    completed = put_in(done.value, ["tasks", Access.at(0), "evidence"], ["ci run 7"])

    assert {:ok, recorded} =
             Session.put_document(ctx.session, Planning.namespace(), done.revision, completed)

    assert {:ok, reopened} =
             Planning.update(ctx.session, recorded.revision, %{
               "action" => "reopen",
               "id" => last["id"],
               "reason" => "More verification needed"
             })

    assert Planning.progress(Planning.tasks(reopened.value)) == 50.0
    assert hd(reopened.value["tasks"])["evidence"] == []

    assert {:error, {:conflict, _}} =
             Planning.update(ctx.session, recorded.revision, %{
               "action" => "delete",
               "id" => parent["id"]
             })

    assert {:ok, deleted} =
             Planning.update(ctx.session, reopened.revision, %{
               "action" => "delete",
               "id" => parent["id"]
             })

    assert Planning.tasks(deleted.value) == []
    assert Planning.progress([]) == 0.0

    assert Enum.map(deleted.value["tasks"], & &1["id"]) ==
             Enum.map(doc.value["tasks"], & &1["id"])

    assert Enum.all?(deleted.value["tasks"], &(&1["status"] == "deleted"))
  end

  test "CAS, request projection and resume retain plans independently of tool output", ctx do
    assert {:ok, %{revision: 1}} =
             Planning.update(ctx.session, 0, %{"action" => "create", "title" => "Verify"})

    assert {:error, {:conflict, 1}} =
             Planning.update(ctx.session, 0, %{"action" => "create", "title" => "Stale"})

    assert {:ok, %{revision: 1}} =
             Planning.update(ctx.session, 1, %{
               "action" => "update",
               "id" => "t1",
               "title" => "Verify"
             })

    id = Session.id(ctx.session)
    :ok = Session.prompt(ctx.session, "continue")
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    [request] = Scripted.requests(ctx.provider)

    assert Enum.any?(
             request.entries,
             &(&1.type == :user and String.contains?(&1.payload["text"] || "", "Plan revision 1"))
           )

    assert {:ok, entries} = Lemieux.Store.read(ctx.store, id)
    checkpoint = Enum.find(entries, &(&1.type == :extension_state))
    assert checkpoint.v == 4
    assert checkpoint == Entry.decode!(Entry.encode!(checkpoint))
    assert_raise ArgumentError, fn -> Entry.decode!(Entry.encode!(%{checkpoint | v: 2})) end

    assert {:ok, forked} = Lemieux.Transcript.fork(ctx.store, id)
    assert {:ok, fork_entries} = Lemieux.Store.read(ctx.store, forked)

    assert {:ok, %{revision: 1}} =
             Document.read(Enum.reverse(fork_entries), "lemieux.plan")

    assert {:ok, %{revision: 2}} =
             Planning.update(ctx.session, 1, %{"action" => "create", "title" => "Parent only"})

    assert {:ok, unchanged} = Lemieux.Store.read(ctx.store, forked)
    assert unchanged == fork_entries

    DynamicSupervisor.terminate_child(
      Lemieux.Supervisor.session_supervisor(ctx.runtime),
      ctx.session
    )

    assert {:ok, resumed} =
             Lemieux.resume_session(
               supervisor: ctx.runtime,
               store: ctx.store,
               provider: ctx.provider,
               resume: id,
               harness: ctx.harness
             )

    assert {:ok,
            %{
              revision: 2,
              value: %{"tasks" => [%{"title" => "Verify"}, %{"title" => "Parent only"}]}
            }} =
             Planning.read(resumed)
  end

  @empty %{"version" => 1, "tasks" => [], "next_id" => 1}

  defp dependency_plan do
    assert {:ok, plan} = Reducer.apply(@empty, %{"action" => "create", "title" => "First"})

    assert {:ok, plan} =
             Reducer.apply(plan, %{
               "action" => "create",
               "title" => "Second",
               "depends_on" => ["t1"]
             })

    plan
  end

  test "dependencies reject cycles, early completion and deleting prerequisites" do
    plan = dependency_plan()

    assert {:error, _} =
             Reducer.apply(plan, %{"action" => "update", "id" => "t1", "depends_on" => ["t2"]})

    assert {:error, _} =
             Reducer.apply(plan, %{"action" => "update", "id" => "t2", "status" => "completed"})

    assert {:error, _} = Reducer.apply(plan, %{"action" => "delete", "id" => "t1"})

    assert {:ok, plan} =
             Reducer.apply(plan, %{"action" => "update", "id" => "t1", "status" => "completed"})

    assert {:error, :reopen_required} =
             Reducer.apply(plan, %{"action" => "update", "id" => "t1", "status" => "pending"})

    assert {:ok, plan} =
             Reducer.apply(plan, %{"action" => "reopen", "id" => "t1", "reason" => "New evidence"})

    assert hd(plan["tasks"])["reopened_reason"] == "New evidence"
  end

  defp set(plan, tasks), do: Reducer.apply(plan, %{"action" => "set", "tasks" => tasks})

  test "new starts an independent list without reusing task ids or erasing history", ctx do
    assert {:ok, %{revision: 1}} =
             Planning.set(ctx.session, [%{"title" => "Verify", "status" => "completed"}])

    assert {:ok, %Result{structured_content: %{"revision" => 2, "plan" => plan}}} =
             Planning.Tool.run(
               %{"action" => "new", "tasks" => [%{"title" => "Verify", "status" => "pending"}]},
               %{session: ctx.session}
             )

    assert [%{"id" => "t2", "title" => "Verify", "status" => "pending"}] = plan["tasks"]
    assert {:ok, entries} = Lemieux.Store.read(ctx.store, Session.id(ctx.session))
    assert Enum.count(entries, &(&1.type == :extension_state)) == 2

    assert {:error, _} =
             Planning.Tool.run(%{"action" => "new", "tasks" => [%{"title" => ""}]}, %{
               session: ctx.session
             })

    assert {:ok, %{revision: 2, value: ^plan}} = Planning.read(ctx.session)
  end

  test "completed plans are not presented as current obligations on later turns", ctx do
    assert {:ok, _} =
             Planning.set(ctx.session, [%{"title" => "Old work", "status" => "completed"}])

    request = Lemieux.Request.new("test:plan")
    assert {:ok, ^request} = Planning.prepare(request, %{session: ctx.session})
  end

  describe "set" do
    test "replaces the plan, keeping ids for restated titles and removing what it omits" do
      assert {:ok, plan} =
               set(@empty, [
                 %{"title" => "Read the failing test", "status" => "completed"},
                 %{"title" => "Fix the parser", "status" => "in_progress"},
                 %{"title" => "Run the suite", "status" => "pending"}
               ])

      assert Enum.map(plan["tasks"], &{&1["id"], &1["status"]}) == [
               {"t1", "completed"},
               {"t2", "in_progress"},
               {"t3", "pending"}
             ]

      assert {:ok, plan} =
               set(plan, [
                 %{"title" => "Fix the parser", "status" => "completed"},
                 %{"title" => "Run the suite", "status" => "in_progress"},
                 %{"title" => "Update the changelog", "status" => "pending"}
               ])

      assert Enum.map(plan["tasks"], &{&1["id"], &1["title"], &1["status"]}) == [
               {"t2", "Fix the parser", "completed"},
               {"t3", "Run the suite", "in_progress"},
               {"t4", "Update the changelog", "pending"}
             ]

      assert Reducer.valid?(plan)
    end

    test "an explicit id renames a task in place; an unknown one is refused" do
      assert {:ok, plan} = set(@empty, [%{"title" => "Draft", "status" => "pending"}])

      assert {:ok, renamed} =
               set(plan, [%{"id" => "t1", "title" => "Draft the fix", "status" => "in_progress"}])

      assert [%{"id" => "t1", "title" => "Draft the fix"}] = renamed["tasks"]

      assert {:error, :unknown_task} =
               set(plan, [%{"id" => "t9", "title" => "Ghost", "status" => "pending"}])
    end

    test "invalid statuses and items are refused rather than guessed at" do
      assert {:error, :invalid_plan_command} =
               set(@empty, [%{"title" => "Deleted", "status" => "deleted"}])

      assert {:error, :invalid_plan_command} = set(@empty, [%{"status" => "pending"}])
      assert {:error, _invalid} = set(@empty, [%{"title" => "", "status" => "pending"}])
    end

    test "restating a completed task as pending drops the evidence of that completion" do
      plan = %{
        "version" => 1,
        "next_id" => 2,
        "tasks" => [
          %{
            "id" => "t1",
            "title" => "Ship",
            "status" => "completed",
            "depends_on" => [],
            "evidence" => ["ci run 7"],
            "owner" => nil
          }
        ]
      }

      assert {:ok, %{"tasks" => [%{"status" => "pending", "evidence" => []}]}} =
               set(plan, [%{"title" => "Ship", "status" => "pending"}])

      assert {:ok, %{"tasks" => [%{"status" => "completed", "evidence" => ["ci run 7"]}]}} =
               set(plan, [%{"title" => "Ship", "status" => "completed"}])
    end

    test "recorded dependencies survive while they still hold and are released when reported past" do
      plan = dependency_plan()

      assert {:ok, kept} =
               set(plan, [
                 %{"title" => "First", "status" => "in_progress"},
                 %{"title" => "Second", "status" => "pending"}
               ])

      assert Enum.at(kept["tasks"], 1)["depends_on"] == ["t1"]

      assert {:ok, released} =
               set(plan, [
                 %{"title" => "First", "status" => "pending"},
                 %{"title" => "Second", "status" => "in_progress"}
               ])

      assert Enum.at(released["tasks"], 1)["depends_on"] == []

      assert {:ok, dropped} = set(plan, [%{"title" => "Second", "status" => "pending"}])
      assert [%{"id" => "t2", "depends_on" => []}] = dropped["tasks"]
    end

    test "commits without a revision, broadcasts the plan and is what the tool's set does", ctx do
      id = Session.id(ctx.session)
      namespace = Planning.namespace()

      assert {:ok, %{revision: 1}} =
               Planning.set(ctx.session, [%{"title" => "Verify", "status" => "in_progress"}])

      assert_receive {:lemieux, ^id,
                      {:entry,
                       %Entry{
                         type: :extension_state,
                         payload: %{"namespace" => ^namespace, "revision" => 1, "value" => plan}
                       }}}

      assert Planning.tasks(plan) == [
               %{"id" => "t1", "title" => "Verify", "status" => "in_progress"}
             ]

      context = %{session: ctx.session}

      assert {:ok, %Result{structured_content: %{"revision" => 2, "plan" => plan}}} =
               Planning.Tool.run(
                 %{
                   "action" => "set",
                   "tasks" => [
                     %{"title" => "Verify", "status" => "completed"},
                     %{"title" => "Report", "status" => "pending"}
                   ]
                 },
                 context
               )

      assert Enum.map(Planning.tasks(plan), & &1["status"]) == ["completed", "pending"]

      # Restating the same plan writes nothing.
      assert {:ok, %{revision: 2}} =
               Planning.set(ctx.session, [
                 %{"title" => "Verify", "status" => "completed"},
                 %{"title" => "Report", "status" => "pending"}
               ])
    end

    test "tasks/1 hides deleted tasks and tolerates an absent plan" do
      plan = %{
        "tasks" => [
          %{"id" => "t1", "title" => "Kept", "status" => "pending"},
          %{"id" => "t2", "title" => "Gone", "status" => "deleted"}
        ]
      }

      assert Planning.tasks(plan) == [%{"id" => "t1", "title" => "Kept", "status" => "pending"}]
      assert Planning.tasks(nil) == []
    end
  end

  # A resource-scoped call overlaps the other calls of its wave and is ordered
  # only against calls for the same resource — no longer the barrier every
  # plan update used to be, and never two plan writes racing each other.
  test "the todo tool shares a wave with other tools but serializes against itself" do
    descriptor = Lemieux.Tool.descriptor(Planning.Tool)

    assert Descriptor.concurrency(descriptor) == {:resource, "lemieux.plan"}
    assert descriptor.policy["approval"] == "never"
  end

  # The plan is what `Lemieux.Extensions.Continuation` reads, so the model is
  # told that open tasks mean the work is not done.
  test "the todo tool says open tasks mean the work is not done" do
    description = Planning.Tool.description()

    assert description =~ "finish its tasks before you end your turn"
    assert description =~ "a plan with open tasks says the work is not done"
    assert description =~ "provisional"
    assert description =~ "discovery"
    assert description =~ "no fixed task count"
  end

  test "discovery can replace a provisional outline with persisted, projected obligations", ctx do
    initial =
      for title <- ["Discover", "Implement", "Verify"],
          do: %{"title" => title, "status" => "pending"}

    assert {:ok, _} =
             Planning.Tool.run(%{"action" => "new", "tasks" => initial}, %{session: ctx.session})

    revised = [
      %{"id" => "t1", "title" => "Discover", "status" => "completed"},
      %{"id" => "t2", "title" => "Fix the transport", "status" => "in_progress"},
      %{"title" => "Preserve delayed diagnostics", "status" => "pending"},
      %{"title" => "Exercise reconnect cleanup", "status" => "pending"},
      %{"id" => "t3", "title" => "Verify", "status" => "pending"}
    ]

    assert {:ok, %Result{structured_content: %{"revision" => 2, "plan" => plan}}} =
             Planning.Tool.run(%{"action" => "set", "tasks" => revised}, %{session: ctx.session})

    assert length(Planning.tasks(plan)) == 5
    assert Enum.at(Planning.tasks(plan), 1)["id"] == "t2"

    id = Session.id(ctx.session)
    :ok = Session.prompt(ctx.session, "continue")
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    [request] = Scripted.requests(ctx.provider)
    assert [prompt, draft] = Enum.take(request.entries, -2)
    assert prompt.payload["text"] == "continue"
    assert draft.meta["synthetic"]
    projection = draft.payload["text"]
    assert projection =~ "Plan revision 2"
    assert projection =~ "Exercise reconnect cleanup"
    assert projection =~ "t2 [in_progress] Fix the transport"
    assert {:ok, entries} = Lemieux.Store.read(ctx.store, id)

    assert {:ok, %{revision: 2, value: ^plan}} =
             Document.read(Enum.reverse(entries), Planning.namespace())
  end

  test "document validation rejects oversized and non JSON state without killing session", ctx do
    assert {:error, :document_too_large} =
             Session.put_document(ctx.session, "test", 0, %{"x" => String.duplicate("x", 70_000)})

    assert {:error, :invalid_document} =
             Session.put_document(ctx.session, "test", 0, %{"x" => self()})

    assert {:ok, %{revision: 0}} = Session.document(ctx.session, "test")
  end
end
