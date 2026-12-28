defmodule Lemieux.Subagent.LifecycleTest do
  @moduledoc """
  Generated lifecycle sequences over one real fan-out.

  The individual behaviours — a child that answers, one that times out, one
  whose session crashes — each have their own test. What those cannot catch is
  the interaction: a cancellation that arrives while one sibling is already
  terminal and another is still queued, a duplicate delivery of a completion,
  a parent that exits mid-flight. Those are orderings, and orderings are what
  a hand-written test picks one of.

  So the scripts below are generated from a small vocabulary of child
  behaviours and control actions, and every combination is run against a real
  group with real sessions. Each run then has to satisfy the same invariants,
  which are the ones the delegation plan says must hold before the tree gets
  any wider than this.
  """

  use ExUnit.Case, async: true

  # A read-only store over a fixed map of transcripts, for replaying prefixes
  # without touching the disk. See `assert_replayable_prefixes/4`.
  defmodule PrefixStore do
    @moduledoc false
    @behaviour Lemieux.Store

    @spec new(sessions :: map()) :: Lemieux.Store.t()
    def new(sessions) when is_map(sessions), do: {__MODULE__, sessions}

    @impl Lemieux.Store
    def append(_sessions, _session_id, _entries), do: {:error, :read_only}

    @impl Lemieux.Store
    def read(sessions, session_id) do
      case Map.fetch(sessions, session_id) do
        {:ok, entries} -> {:ok, entries}
        :error -> {:error, :not_found}
      end
    end

    @impl Lemieux.Store
    def list_sessions(sessions), do: {:ok, Map.keys(sessions)}
  end

  alias Lemieux.Providers.Scripted
  alias Lemieux.Store
  alias Lemieux.Subagent
  alias Lemieux.Subagent.Admission
  alias Lemieux.Subagent.Replay
  alias Lemieux.Subagent.Request
  alias Lemieux.Subagent.Task
  alias Lemieux.Supervisor, as: Sup
  alias Lemieux.Tools.Read
  alias LemieuxTest.SubagentFixtures
  alias LemieuxTest.Sync

  @moduletag :tmp_dir

  @terminal [:ok, :failed, :timeout, :cancelled, :budget_exhausted]

  # How each child behaves. Every script is a combination of these.
  @behaviours [:answers, :prose, :errors, :hangs]

  # What the controller does while they run.
  @actions [:none, :cancel_group, :cancel_child, :steer, :duplicate_finish, :parent_cancel]

  setup {LemieuxTest.SessionFixtures, :runtime}

  # Two behaviours per group is enough to produce an ordering: one child that
  # settles and one that does something else, in both orders.
  defp scripts do
    for first <- @behaviours,
        second <- @behaviours,
        action <- @actions,
        first != second or action != :none,
        do: {[first, second], action}
  end

  # Ninety-two fan-outs, one after another: four seconds on a quiet machine
  # (2026-10-04), and many times that under outside load, where each of them
  # waits for a CPU. A slow machine is not a failed lifecycle, so the test has
  # more than the suite's sixty seconds.
  @tag timeout: :timer.minutes(3)
  test "every generated lifecycle leaves exactly one terminal result per child", context do
    for {behaviours, action} <- scripts() do
      run(context, behaviours, action)
    end
  end

  test "a parent's actual death cancels active provider workers and releases every reservation",
       context do
    parent = start_parent(context)
    parent_id = Lemieux.Session.id(parent)
    owner = self()

    requests =
      for id <- ~w(first second) do
        child = %{definition(id, :hangs) | timeout: 60_000}
        Request.new(child, task("hold until the parent is lost"))
      end

    providers =
      Map.new(~w(first second), fn id ->
        provider =
          Scripted.new(
            [
              fn _request ->
                send(owner, {:held_provider, id, self()})
                Scripted.delayed(60_000, Scripted.complete("fixture should have been cancelled"))
              end
            ],
            estimated_cost_usd: 0.01
          )

        {id, provider}
      end)

    assert {:ok, group_ref} =
             Subagent.spawn_many(parent, requests,
               max_cost_usd: 1.0,
               timeout: 60_000,
               cancel_grace_ms: 100,
               providers: providers
             )

    assert {:ok, children} = Subagent.children(group_ref)

    workers =
      for id <- ~w(first second) do
        assert_receive {:held_provider, ^id, worker}
        {worker, Process.monitor(worker)}
      end

    admission = Sup.subagent_admission(context.runtime)
    assert [account] = Map.values(Admission.snapshot(admission).roots)

    assert account.children == 2
    assert account.reserved_micros > 0

    # An already registered waiter retains the terminal result even when a
    # coordinator settles and exits as it processes the parent's DOWN message.
    assert {:ok, group} = Subagent.group(group_ref)
    waiter = Elixir.Task.async(fn -> Subagent.await(group_ref) end)
    Sync.state(group, &(&1.result != nil or &1.waiters != []))
    group_monitor = Process.monitor(group)
    Sync.kill_and_wait(parent)
    assert {:ok, result} = Elixir.Task.await(waiter, :infinity)
    assert_receive {:DOWN, ^group_monitor, :process, ^group, _}
    assert_one_terminal_result(result, children, requests, "parent died")
    assert Enum.map(result.results, & &1.status) == [:cancelled, :cancelled]

    for {worker, monitor} <- workers do
      assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}
    end

    # Parent death removes the account. The independent reservation indexes
    # must also be empty before another parent can reuse these requests.
    Sync.state(admission, &(map_size(&1.root_accounts) == 0))
    assert %{active: 0, queued: 0, duplicates: 0} = Admission.snapshot(admission)
    assert_replayable_prefixes(context, parent_id, "parent died")
  end

  test "a settled sibling survives either process dying in both submission orders", context do
    for outcome <- [:answers, :prose, :errors],
        target <- [:session, :group],
        order <- [:first, :last] do
      crash_case(context, outcome, target, order)
    end
  end

  defp crash_case(context, outcome, target, order) do
    parent = start_parent(context)
    id = Lemieux.Session.id(parent)
    owner = self()

    held =
      Scripted.new(
        [
          fn _ ->
            send(owner, {:started, self()})
            Scripted.delayed(60_000, Scripted.complete("never"))
          end
        ],
        estimated_cost_usd: 0.01
      )

    one = Request.new(definition("answer", outcome), task("check a sibling"))

    two =
      Request.new(%{definition("held", :hangs) | timeout: 60_000}, task("wait for interruption"))

    requests = if order == :first, do: [one, two], else: [two, one]

    {:ok, ref} =
      Subagent.spawn_many(parent, requests,
        max_cost_usd: 1.0,
        providers: %{"answer" => provider(outcome), "held" => held}
      )

    {:ok, children} = Subagent.children(ref)
    [done, pending] = if order == :first, do: children, else: Enum.reverse(children)
    assert_receive {:started, worker}
    {:ok, preserved} = Subagent.await(done, 5000)
    {:ok, session} = Lemieux.session(context.runtime, pending.id)
    {:ok, group} = Subagent.group(ref)
    down = Process.monitor(worker)
    Process.exit(if(target == :session, do: session, else: group), :kill)
    assert_receive {:DOWN, ^down, :process, ^worker, _}
    assert {:ok, result} = Subagent.await(ref, 5000)
    label = "#{outcome} #{target} #{order}"
    assert_one_terminal_result(result, children, requests, label)
    assert preserved in result.results
    assert {:ok, ^result} = Replay.group_result(context.store, id, ref.id)
    assert_replayable_prefixes(context, id, label)
    Sync.state(Sup.subagent_admission(context.runtime), &(map_size(&1.active) == 0))
    assert_reservations_released(context.runtime, label)
    GenServer.stop(parent)
  end

  defp run(context, behaviours, action) do
    parent = start_parent(context)

    requests =
      behaviours
      |> Enum.with_index()
      |> Enum.map(fn {behaviour, index} ->
        Request.new(definition("child-#{index}", behaviour), task("investigate #{behaviour}"))
      end)

    providers =
      behaviours
      |> Enum.with_index()
      |> Map.new(fn {behaviour, index} -> {"child-#{index}", provider(behaviour)} end)

    {:ok, group_ref} =
      Subagent.spawn_many(parent, requests,
        max_cost_usd: 1.0,
        # Only the hanging child has a short deadline. Give the group time
        # to finish its other children even when several cases share a CPU.
        timeout: 5_000,
        cancel_grace_ms: 100,
        providers: providers
      )

    {:ok, children} = Subagent.children(group_ref)
    perform(action, group_ref, children, parent)

    {:ok, result} = Subagent.await(group_ref, 10_000)
    label = "#{inspect(behaviours)} + #{action}"

    assert_one_terminal_result(result, children, requests, label)
    assert_no_lost_success(result, behaviours, action, label)
    assert_inclusive_usage(result, label)
    assert_no_escalation(context.store, result, providers, label)
    assert_reservations_released(context.runtime, label)
    assert_replayable_prefixes(context, Lemieux.Session.id(parent), label, children)
  end

  # One result per child, in input order, and every one of them terminal. A
  # group that answered with a missing or duplicated child would be a group a
  # parent cannot reason about at all.
  defp assert_one_terminal_result(result, children, requests, label) do
    # The group's reference list and aggregate share the same internal order.
    # Only the submitted requests independently establish order and count.
    assert Enum.map(result.results, & &1.definition_id) == Enum.map(requests, & &1.definition.id),
           "#{label}: results differ from the submitted requests"

    ids = Enum.map(result.results, & &1.child_id)

    assert ids == Enum.map(children, & &1.id), "#{label}: results are not the children, in order"
    assert length(ids) == length(Enum.uniq(ids)), "#{label}: a child reported twice"

    Enum.each(result.results, fn child ->
      assert child.status in @terminal, "#{label}: #{child.child_id} is #{child.status}"
    end)
  end

  # A sibling that answered is never discarded because another one did not.
  # Without a cancellation, a child that answered at all — in the envelope or
  # in prose — reports its answer.
  defp assert_no_lost_success(result, behaviours, :none, label) do
    behaviours
    |> Enum.zip(result.results)
    |> Enum.each(fn
      {behaviour, child} when behaviour in [:answers, :prose] ->
        assert child.status == :ok, "#{label}: #{behaviour} child reported #{child.status}"
        expected = if behaviour == :answers, do: "the answer", else: "just words"

        assert child.answer == expected,
               "#{label}: #{behaviour} returned #{inspect(child.answer)}"

      {_behaviour, _child} ->
        :ok
    end)
  end

  defp assert_no_lost_success(_result, _behaviours, _action, _label), do: :ok

  # The group's usage is its children's, exactly. An aggregate that dropped a
  # cancelled child's tokens would under-report what the tree cost.
  defp assert_inclusive_usage(result, label) do
    expected =
      result.results
      |> Enum.map(&(&1.usage["input_tokens"] || 0))
      |> Enum.sum()

    assert result.usage["input_tokens"] == expected, "#{label}: usage is not inclusive"
  end

  # No child ever holds more authority than its definition declared, whatever
  # happened to it: read-only tools, no delegate, depth one.
  defp assert_no_escalation(store, result, providers, label) do
    for child <- result.results do
      requests = Scripted.requests(Map.fetch!(providers, child.definition_id))

      for request <- requests do
        assert request.tools == [Read], "#{label}: unexpected tools for #{child.child_id}"
      end

      case Store.read(store, child.transcript_id) do
        {:ok, entries} ->
          assert %{payload: %{"tools" => tools}} = Enum.find(entries, &(&1.type == :session))
          assert tools == [to_string(Read)], "#{label}: #{child.child_id} had #{inspect(tools)}"

          refute Enum.any?(entries, &(&1.type == :subagent_spawn)),
                 "#{label}: a child spawned its own children"

        {:error, :not_found} ->
          assert requests == [] and child.status in [:cancelled, :timeout],
                 "#{label}: missing transcript for #{child.child_id}"
      end
    end
  end

  # Every reservation taken is released, whatever terminal state its child
  # reached. A leak here is a tree budget that shrinks with every fan-out.
  defp assert_reservations_released(runtime, label) do
    snapshot = Admission.snapshot(Sup.subagent_admission(runtime))

    Enum.each(snapshot.roots, fn {root, account} ->
      assert account.reserved_micros == 0, "#{label}: #{root} still reserves #{inspect(account)}"
      assert account.children == 0, "#{label}: #{root} still holds children"
    end)
  end

  # Every durable prefix of the parent transcript replays, and a child never
  # moves backwards: once a prefix shows it terminal, no longer prefix says it
  # is incomplete again.
  #
  # Each prefix is replayed from memory, in the form the JSONL store keeps it:
  # every entry is encoded and decoded once, so a prefix is still the durable
  # form. Writing each prefix to disk put a directory removal, a mkdir and an
  # append per prefix length through the node's single file server, and under
  # the parallel suite on CI that alone ran this test past its 60-second
  # timeout (2026-09-29).
  defp assert_replayable_prefixes(context, parent_id, label, children \\ nil) do
    {:ok, entries} = Store.read(context.store, parent_id)
    # A parent that dies may never record a result. For the generated runs
    # it survives, so check each receipt before replay can merge duplicates.
    if children do
      ids = Enum.map(children, & &1.id)
      assert child_ids(entries, :subagent_spawn) == ids, "#{label}: missing or reordered spawns"

      assert Enum.sort(child_ids(entries, :subagent_result)) == Enum.sort(ids),
             "#{label}: missing or duplicate child receipts"
    end

    durable = Enum.map(entries, &(&1 |> Lemieux.Entry.encode!() |> Lemieux.Entry.decode!()))

    for length <- 1..length(durable)//1 do
      prefix = Enum.take(durable, length)
      prefix_store = PrefixStore.new(%{parent_id => prefix})
      assert {:ok, tree} = Replay.tree(prefix_store, parent_id), "#{label}: prefix #{length}"

      # Every prefix retains every spawn and every earlier terminal receipt.
      # The prefix store contains only the parent, so a missing receipt means
      # incomplete even if the real child session has since finished.
      children = Enum.flat_map(tree.groups, & &1.children)

      assert Enum.map(children, & &1.id) == child_ids(prefix, :subagent_spawn),
             "#{label}: child list at prefix #{length}"

      statuses =
        for entry <- prefix,
            entry.type == :subagent_result,
            into: %{},
            do: {entry.payload["child_id"], entry.payload["status"]}

      for child <- children do
        assert Atom.to_string(child.status) == Map.get(statuses, child.id, "incomplete"),
               "#{label}: #{child.id} replayed as #{child.status} at prefix #{length}"
      end
    end
  end

  defp child_ids(entries, type) do
    for entry <- entries, entry.type == type, do: entry.payload["child_id"]
  end

  defp perform(:none, _group_ref, _children, _parent), do: :ok

  defp perform(:cancel_group, group_ref, _children, _parent),
    do: Subagent.cancel(group_ref, "the operator changed their mind")

  defp perform(:cancel_child, _group_ref, [first | _rest], _parent),
    do: Subagent.cancel(first, {:superseded, "a newer question"})

  defp perform(:steer, _group_ref, [first | _rest], _parent),
    do: Subagent.steer(first, "look at the config first")

  # The same completion delivered twice, which a monitor and a session event
  # can both produce for one child.
  defp perform(:duplicate_finish, group_ref, [first | _rest], _parent) do
    with {:ok, group} <- Subagent.group(group_ref) do
      send(group, {:lemieux, first.id, {:finished, :stop}})
      send(group, {:lemieux, first.id, {:finished, :stop}})
    end
  end

  defp perform(:parent_cancel, _group_ref, _children, parent),
    do: Lemieux.Session.cancel(parent, :cancelled)

  defp start_parent(context) do
    provider = Scripted.new([Scripted.complete("parent")], estimated_cost_usd: 0.01)

    {:ok, parent} =
      Lemieux.start_session(
        supervisor: context.runtime,
        provider: provider,
        store: context.store,
        model: "test:parent",
        tools: [],
        cwd: context.tmp_dir
      )

    parent
  end

  defp definition(id, behaviour) do
    SubagentFixtures.definition(id,
      description: "Investigates #{behaviour}",
      timeout: child_timeout(behaviour)
    )
  end

  # Only the child that is supposed to miss its deadline gets a short one.
  # Sharing a short deadline with the others made a scripted child that was
  # merely slow under a loaded suite come back as a timeout, which is the
  # suite measuring the machine.
  defp child_timeout(:hangs), do: 150
  defp child_timeout(_behaviour), do: 5_000

  defp task(objective) do
    Task.new(objective: objective, snapshot: %{"git_commit" => "abc123"})
  end

  defp usage, do: %{"input_tokens" => 7, "output_tokens" => 2, "cost_usd" => 0.01}

  defp provider(:answers) do
    body = SubagentFixtures.answer_body("the answer")

    Scripted.new([Scripted.complete(body, usage: usage())],
      estimated_cost_usd: 0.01
    )
  end

  defp provider(:prose),
    do: Scripted.new([Scripted.complete("just words", usage: usage())], estimated_cost_usd: 0.01)

  defp provider(:errors),
    do: Scripted.new([Scripted.error(:closed)], estimated_cost_usd: 0.01)

  defp provider(:hangs) do
    Scripted.new([Scripted.delayed(10_000, Scripted.complete("too late"))],
      estimated_cost_usd: 0.01
    )
  end
end
