Code.require_file("../../../examples/agents/standing/episode_queue.exs", __DIR__)

defmodule Lemieux.Memory.EpisodeBackgroundTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Embeddings, Entry}
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.Local
  alias Standing.{EpisodeQueue, EpisodeWork}

  @budget %{time_ms: 60_000, tokens: 1024, cost_micros: 30}
  @limits %{calls: 3, time_ms: 180_000, tokens: 3072, cost_micros: 90}

  setup do
    tasks = start_supervised!(Task.Supervisor)
    history = start_supervised!({Local, scope: "scope-A"})

    {:ok, grant} =
      Episodes.new(
        backend: {Local, history},
        scope: "scope-A",
        epoch: "one",
        authorize: fn _, _ -> :allow end
      )

    text = "Private delivery details"
    e = Entry.new(:user, %{"text" => text})

    {:ok, rev} =
      Episodes.put(grant, %{id: "parcel"}, [{"source", e, %{kind: :decision, excerpt: text}}])

    {:ok, [pin]} = Episodes.search(grant, %{id: "parcel"})
    auth = start_supervised!({Agent, fn -> %{grant: grant, consent: :allow} end})

    access = %{
      reader: fn -> {:ok, Agent.get(auth, & &1.grant)} end,
      consent: fn _kind, binding, _target ->
        if binding == Episodes.binding_digest(grant),
          do: Agent.get(auth, & &1.consent),
          else: :deny
      end
    }

    %{tasks: tasks, grant: grant, rev: rev, access: access, pin: pin, auth: auth, text: text}
  end

  test "an encoder receives only consented text and never runs at startup", c do
    parent = self()

    engine =
      rank(fn intent, texts ->
        send(parent, {:called, intent, texts})
        {:ok, [[1.0, 0.0]]}
      end)

    queue = queue(c)
    cache = EpisodeQueue.cache(queue)
    assert EpisodeQueue.report(queue).calls == 0
    Agent.update(c.auth, &%{&1 | consent: :deny})
    assert {:error, :denied} = EpisodeWork.new(c.access, engine, {:document, c.pin})
    assert {:error, :denied} = EpisodeWork.new(c.access, engine, {:query, "sensitive prompt"})
    Agent.update(c.auth, &%{&1 | consent: :allow})
    job = document(c, engine)
    assert :miss = EpisodeQueue.lookup(cache, job)
    refute_receive {:called, _, _}, 30
    {:ok, _} = EpisodeQueue.submit(queue, job, @budget)
    assert_receive {:called, :document, [text]}
    assert text == c.text
    :ok = EpisodeQueue.drain(queue)
    assert EpisodeQueue.lookup(cache, job) == {:ok, [1.0, 0.0]}
    assert :miss = EpisodeQueue.lookup(cache, document(c, rank(fn _, _ -> :never end, "v2")))
    assert :miss = EpisodeQueue.lookup(cache, document(c, extract(fn _ -> :never end)))
    Agent.update(c.auth, &%{&1 | consent: :deny})
    assert :miss = EpisodeQueue.lookup(cache, job)
    refute inspect(EpisodeQueue.report(queue)) =~ c.text
  end

  for kind <- [:ranking, :extraction] do
    describe "#{kind} background jobs" do
      @describetag kind: kind

      test "pressure, cancellation and a queued job never wait in the lookup path", c do
        parent = self()
        job = document(c, held(c.kind, parent))
        queue = queue(c)
        cache = EpisodeQueue.cache(queue)
        {:ok, ticket} = EpisodeQueue.submit(queue, job, @budget)
        assert_receive {:started, worker}
        monitor = Process.monitor(worker)
        {:ok, waiting} = EpisodeQueue.submit(queue, job, @budget)
        assert {:error, :capacity} = EpisodeQueue.submit(queue, job, @budget)
        assert :miss = EpisodeQueue.lookup(cache, job)
        assert :ok = EpisodeQueue.cancel(queue, waiting)
        assert :ok = EpisodeQueue.cancel(queue, ticket)
        assert_receive {:DOWN, ^monitor, :process, ^worker, _}
        assert :ok = EpisodeQueue.drain(queue)
        assert {:error, :finished} = EpisodeQueue.cancel(queue, ticket)
        assert :miss = EpisodeQueue.lookup(cache, job)
        report = EpisodeQueue.report(queue)
        assert report.calls == 1
        assert report.unknown_costs == 1
        assert report.reasons == %{cancelled: 2, capacity: 1}
        assert report.reserved.cost_micros == 60
        refute_receive {:started, _}, 30
      end

      test "withdrawal while running invalidates completion and a queued copy", c do
        queue = queue(c)
        job = document(c, held(c.kind, self()))
        {:ok, _} = EpisodeQueue.submit(queue, job, @budget)
        assert_receive {:started, worker}
        {:ok, _} = EpisodeQueue.submit(queue, job, @budget)
        :ok = Episodes.forget(c.grant, c.rev)
        send(worker, :finish)
        :ok = EpisodeQueue.drain(queue)
        assert :miss = EpisodeQueue.lookup(EpisodeQueue.cache(queue), job)
        assert %{calls: 1, unknown_costs: 1, reasons: %{stale: 2}} = EpisodeQueue.report(queue)
        refute_receive {:started, _}, 30
      end

      test "a rotated grant cannot publish an old completion", c do
        queue = queue(c)
        job = document(c, held(c.kind, self()))
        {:ok, _} = EpisodeQueue.submit(queue, job, @budget)
        assert_receive {:started, worker}
        Agent.update(c.auth, &%{&1 | grant: %{c.grant | epoch: "rotated"}})
        send(worker, :finish)
        :ok = EpisodeQueue.drain(queue)
        Agent.update(c.auth, &%{&1 | grant: c.grant})
        assert :miss = EpisodeQueue.lookup(EpisodeQueue.cache(queue), job)
        assert %{calls: 1, reasons: %{stale: 1}} = EpisodeQueue.report(queue)
      end

      test "interruption, malformed output and a deadline settle exactly once", c do
        queue = queue(c)
        bad = if c.kind == :ranking, do: [[0.0]], else: ["unsupported"]

        for engine <- [
              script(c.kind, fn -> Process.exit(self(), :kill) end),
              script(c.kind, fn -> {:ok, bad} end)
            ] do
          {:ok, _} = EpisodeQueue.submit(queue, document(c, engine), @budget)
          :ok = EpisodeQueue.drain(queue)
        end

        job = document(c, held(c.kind, self()))
        {:ok, ticket} = EpisodeQueue.submit(queue, job, %{@budget | time_ms: 500})
        assert_receive {:started, worker}
        monitor = Process.monitor(worker)
        assert_receive {:DOWN, ^monitor, :process, ^worker, _}
        :ok = EpisodeQueue.drain(queue)
        assert {:error, :finished} = EpisodeQueue.cancel(queue, ticket)
        assert :miss = EpisodeQueue.lookup(EpisodeQueue.cache(queue), job)
        report = EpisodeQueue.report(queue)
        assert report.calls == 3
        assert report.unknown_costs == 3
        assert report.reasons == %{interrupted: 1, malformed: 1, timeout: 1}
      end
    end
  end

  test "a failed or unpriced attempt never refunds the next operation", c do
    queue =
      queue(c,
        meter: fn _id, reason ->
          if reason == :ok, do: %{tokens: 6, cost_micros: 13}, else: :unknown
        end
      )

    bad = rank(fn _, _ -> raise "private credentials" end)
    good = extract(fn _ -> {:ok, ["delivery"]} end)

    for engine <- [bad, good] do
      {:ok, _} = EpisodeQueue.submit(queue, document(c, engine), @budget)
      :ok = EpisodeQueue.drain(queue)
    end

    job = document(c, good)
    assert {:ok, ["delivery"]} = EpisodeQueue.lookup(EpisodeQueue.cache(queue), job)

    for attr <- [:cost_micros, :time_ms, :tokens] do
      assert {:error, :budget} =
               EpisodeQueue.submit(queue, job, Map.update!(@budget, attr, &(&1 + 1)))
    end

    report = EpisodeQueue.report(queue)
    assert %{calls: 2, unknown_costs: 1, observed_tokens: 6, spent_micros: 13} = report
    assert report.reserved.cost_micros == 60
    assert report.reasons == %{ok: 1, failed: 1, budget: 3}
    refute inspect(report) =~ "credentials"
    refute inspect(report) =~ "delivery"
  end

  test "reported usage beyond a reservation withholds the result and closes admission", c do
    queue = queue(c, meter: fn _, _ -> %{tokens: 5, cost_micros: 31} end)
    job = document(c, extract(fn _ -> {:ok, ["delivery"]} end))
    {:ok, _} = EpisodeQueue.submit(queue, job, @budget)
    :ok = EpisodeQueue.drain(queue)
    assert :miss = EpisodeQueue.lookup(EpisodeQueue.cache(queue), job)
    assert {:error, :budget} = EpisodeQueue.submit(queue, job, @budget)

    assert %{calls: 1, spent_micros: 31, reasons: %{overrun: 1, budget: 1}} =
             EpisodeQueue.report(queue)
  end

  test "changing extraction version, source revision or scope cannot reuse keywords", c do
    queue = queue(c)
    extract = fn _ -> {:ok, ["delivery"]} end
    old = document(c, {:extraction, "one", extract})
    {:ok, _} = EpisodeQueue.submit(queue, old, @budget)
    :ok = EpisodeQueue.drain(queue)
    cache = EpisodeQueue.cache(queue)
    assert {:ok, ["delivery"]} = EpisodeQueue.lookup(cache, old)
    assert :miss = EpisodeQueue.lookup(cache, document(c, {:extraction, "two", extract}))
    different = %{c.grant | scope: "scope-B"}
    Agent.update(c.auth, &%{&1 | grant: different})
    assert :miss = EpisodeQueue.lookup(cache, old)
    assert {:error, :denied} = EpisodeWork.new(c.access, old.engine, {:document, c.pin})
    Agent.update(c.auth, &%{&1 | grant: c.grant})
    changed = Entry.new(:user, %{"text" => c.text})

    assert {:ok, _} =
             Episodes.put(c.grant, %{id: "parcel", supersedes: [c.rev]}, [
               {"source", changed, %{kind: :decision, excerpt: c.text}}
             ])

    {:ok, [new_pin]} = Episodes.search(c.grant, %{id: "parcel"})
    assert :miss = EpisodeQueue.lookup(cache, old)
    assert :miss = EpisodeQueue.lookup(cache, document(%{c | pin: new_pin}, old.engine))
  end

  test "a query with a smaller input allowance never reaches the encoder", c do
    parent = self()

    engine =
      rank(fn _, _ ->
        send(parent, :encoded)
        {:ok, [[1]]}
      end)

    queue = queue(c)
    {:ok, job} = EpisodeWork.new(c.access, engine, {:query, c.text})
    {:ok, _} = EpisodeQueue.submit(queue, job, %{@budget | tokens: 1})
    :ok = EpisodeQueue.drain(queue)
    assert %{calls: 0, unknown_costs: 0, reasons: %{budget: 1}} = EpisodeQueue.report(queue)
    refute_receive :encoded, 30
  end

  defp queue(c, opts \\ []) do
    start_supervised!(
      {EpisodeQueue, opts ++ [tasks: c.tasks, concurrency: 1, waiting: 1, limits: @limits]}
    )
  end

  defp rank(fun, id \\ "v1"), do: {:ranking, Embeddings.new(id, fun)}
  defp extract(fun), do: {:extraction, "v1", fun}

  defp document(c, engine) do
    {:ok, work} = EpisodeWork.new(c.access, engine, {:document, c.pin})
    work
  end

  defp script(:ranking, fun), do: rank(fn _, _ -> fun.() end)
  defp script(:extraction, fun), do: extract(fn _ -> fun.() end)

  defp held(kind, parent) do
    script(kind, fn ->
      send(parent, {:started, self()})

      receive do
        :finish -> if kind == :ranking, do: {:ok, [[1.0]]}, else: {:ok, ["delivery"]}
      after
        :timer.minutes(1) -> :error
      end
    end)
  end
end
