defmodule Lemieux.Memory.PromotionTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Contract, Entry, Memory}
  alias Lemieux.Memory.{Episodes, Promotion, Review}
  alias Lemieux.Memory.Episodes.Local

  @moduletag :tmp_dir
  @origin "committed"
  @key "job.print"

  # Mimic a backend losing the acknowledgement after it committed exactly
  # the bytes returned by the library. The second store cannot assume either
  # outcome when the caller dies.
  defmodule Store do
    @behaviour Memory.Backend

    @impl true
    def transact(pid, scope, change) do
      {reply, mode} =
        Agent.get_and_update(pid, fn state ->
          before = state[scope]

          case change.(before) do
            {:ok, ^before, result} ->
              {{result, :read}, state}

            {:ok, after_bytes, result} ->
              mode = state.mode
              next = commit(mode, state, scope, after_bytes)
              {{result, mode}, %{next | mode: :normal}}

            error ->
              {{error, :read}, state}
          end
        end)

      case mode do
        {:pause, pid} ->
          send(pid, {:stored, self()})

          receive do
            :continue -> reply
          end

        m when m in [:reject, :uncertain] ->
          {:error, :offline}

        _ ->
          reply
      end
    end

    defp commit(:reject, state, _, _), do: state
    defp commit(_, state, scope, bytes), do: Map.put(state, scope, bytes)
  end

  setup c do
    pid = start_supervised!({Local, scope: "workspace"})

    {:ok, grant} =
      Episodes.new(
        backend: {Local, pid},
        scope: "workspace",
        epoch: "one",
        tools: ["verify"],
        authorize: fn _, _ -> :allow end
      )

    state =
      start_supervised!(
        {Agent, fn -> %{consent: :allow, grant: grant, sources: %{}, access: :allow} end}
      )

    backend =
      start_supervised!(Supervisor.child_spec({Agent, fn -> %{mode: :normal} end}, id: :backend))

    authorize = fn _, _, _ -> Agent.get(state, & &1.access) end

    {:ok, raw} =
      Memory.new(scope: {:principal, "customer"}, backend: {Store, backend}, authorize: authorize)

    opts = [
      directory: Path.join(c.tmp_dir, "links"),
      reader: fn -> {:ok, Agent.get(state, & &1.grant)} end,
      source: fn origin, id -> Agent.get(state, &Map.fetch(&1.sources, {origin, id})) end,
      consent: fn scope, key, pin ->
        if scope == Memory.scope(raw) and key in [@key, "copy"] and
             pin["collection"] == Episodes.binding_digest(grant),
           do: Agent.get(state, & &1.consent),
           else: :deny
      end
    ]

    {:ok, memory} = Promotion.open(raw, [initialize: true] ++ opts)
    %{state: state, raw: raw, grant: grant, backend: backend, opts: opts, memory: memory}
  end

  test "review exposes an original range, expiry and predecessor, and has no side effects", c do
    at = System.system_time(:second) + 1000
    text = "Use quartz labels"
    entry = Entry.new(:user, %{"text" => "See other instructions. " <> text})
    pin = publish(c, entry, %{expires_at: at}, %{excerpt: text})
    assert {:ok, proposal} = Promotion.propose(c.memory, @key, pin)
    assert proposal.key == @key
    assert proposal.scope == Memory.scope(c.raw)
    assert proposal.previous == nil
    assert proposal.source["excerpt"] == text
    assert proposal.source["range"] == [24, byte_size(text)]
    assert proposal.source["source_revision"] == Contract.sha256(Entry.encode!(entry))
    assert proposal.expires_at == at
    assert {:ok, []} = Memory.list(c.memory)
    assert bytes(c) == nil

    assert {:error, :promotion_required} =
             Memory.record(c.memory, {@origin, entry}, %{key: @key, excerpt: text})

    assert {:ok, row} = Promotion.approve(c.memory, proposal)
    assert row["origin"] == "transcript"
    assert row["entry_id"] == entry.id
    assert row["session_id"] == @origin
    assert row["revision"] == pin["source_revision"]
    assert row["expires_at"] == at
    before = bytes(c)
    assert {:ok, ^row} = Promotion.approve(c.memory, proposal)
    assert bytes(c) == before

    assert {:ok,
            %{"version" => 1, "slots" => %{@key => %{"active" => ^row, "retired" => []}}} = doc} =
             Contract.decode(before)

    assert :ok = Contract.verify_digest(doc, "sha256")
    assert Enum.sort(Map.keys(doc)) == ~w(floor scope sha256 slots version)
    assert {:ok, reopened} = Promotion.open(c.raw, c.opts)
    assert {:ok, [^row]} = Memory.recall(reopened, [@key])
    assert {:ok, [^row]} = Memory.search(reopened, "quartz", timeout_ms: 5000)
    assert {:ok, [^row]} = Memory.list(reopened)
    refute File.read!(journal(c)) =~ text
  end

  test "approval and reads reauthorize both grants, consent and the committed source", c do
    entry = user("Use citrus")
    pin = publish(c, entry)
    assert {:ok, p} = Promotion.propose(c.memory, @key, pin)
    assert {:error, :unauthorized} = Promotion.propose(c.memory, "forbidden", pin)

    for invalid <- [
          %{p | scope: "other"},
          %{p | source: Map.put(p.source, "excerpt", "fabricated")},
          %{p | expires_at: 1}
        ] do
      assert {:error, _} = Promotion.approve(c.memory, invalid)
    end

    assert {:error, :read_only} = Promotion.approve(%{c.memory | access: :read_only}, p)
    original = Agent.get(c.state, & &1)

    changes = [
      %{consent: :deny},
      %{access: :deny},
      %{grant: %{c.grant | epoch: "two"}},
      %{grant: %{c.grant | ready: fn -> false end}},
      %{sources: %{}},
      %{sources: %{{@origin, entry.id} => %{entry | payload: %{"text" => "Use lime"}}}}
    ]

    for change <- changes do
      Agent.update(c.state, fn _ -> Map.merge(original, change) end)
      assert {:error, _} = Promotion.approve(c.memory, p)
      assert bytes(c) == nil
    end

    Agent.update(c.state, fn _ -> original end)
    assert {:ok, row} = Promotion.approve(c.memory, p)

    for change <- changes do
      Agent.update(c.state, fn _ -> Map.merge(original, change) end)
      assert {:error, _} = Memory.recall(c.memory, [@key])
      refute Memory.list(c.memory) == {:ok, [row]}
      refute Memory.search(c.memory, "citrus", timeout_ms: 5000) == {:ok, [row]}
    end

    Agent.update(c.state, fn _ -> original end)
    assert {:ok, [^row]} = Memory.recall(c.memory, [@key])
  end

  test "a competing correction wins, withdrawn replacements never restore their parent", c do
    a = publish(c, user("Use amber"))
    assert {:ok, first} = Promotion.propose(c.memory, @key, a)
    assert {:ok, original} = Promotion.approve(c.memory, first)
    b = publish(c, user("Use quartz"))
    assert {:ok, second} = Promotion.propose(c.memory, @key, b)
    assert second.previous == original
    d = publish(c, user("Use indigo"))
    assert {:ok, competing} = Promotion.propose(c.memory, @key, d)
    assert {:ok, replacement} = Promotion.approve(c.memory, second)
    assert {:error, :conflict} = Promotion.approve(c.memory, competing)
    assert {:ok, [^replacement]} = Memory.recall(c.memory, [@key])
    assert :ok = Episodes.forget(c.grant, b["episode_revision"])
    assert {:error, :not_found} = Memory.recall(c.memory, [@key])
    assert {:ok, []} = Memory.list(c.memory)
    assert {:ok, []} = Memory.search(c.memory, "quartz", timeout_ms: 5000)
    assert {:ok, third} = Promotion.propose(c.memory, @key, d)
    refute inspect(third.previous) =~ "quartz"
    assert third.previous["entry_id"] == replacement["entry_id"]
    assert {:ok, latest} = Promotion.approve(c.memory, third)
    assert :ok = Memory.forget(c.memory, @key, latest["entry_id"])
    assert :ok = Memory.prune(c.memory)
    assert {:ok, reopened} = Promotion.open(c.raw, c.opts)
    assert {:ok, []} = Memory.list(reopened)
    assert {:error, :withdrawn} = Promotion.approve(reopened, first)
    assert {:ok, []} = Memory.list(reopened)
  end

  test "concurrent writers can never publish both replacements for one predecessor", c do
    {:ok, first} = Promotion.propose(c.memory, @key, publish(c, user("Use blue")))
    {:ok, _} = Promotion.approve(c.memory, first)
    {:ok, a} = Promotion.propose(c.memory, @key, publish(c, user("Use green")))
    {:ok, b} = Promotion.propose(c.memory, @key, publish(c, user("Use yellow")))
    parent = self()
    Agent.update(c.backend, &%{&1 | mode: {:pause, parent}})
    winner = Task.async(fn -> Promotion.approve(c.memory, a) end)
    assert_receive {:stored, writer}
    assert {:error, :busy} = Promotion.approve(c.memory, b)
    send(writer, :continue)
    assert {:ok, row} = Task.await(winner)
    assert {:error, :conflict} = Promotion.approve(c.memory, b)
    assert {:ok, [^row]} = Memory.recall(c.memory, [@key])
  end

  test "supersession between review and approval rejects the stale source", c do
    pin = publish(c, user("Use amber"))
    {:ok, p} = Promotion.propose(c.memory, @key, pin)

    publish(c, user("Use quartz"), %{id: pin["episode_id"], supersedes: [pin["episode_revision"]]})

    assert {:error, _} = Promotion.approve(c.memory, p)
    assert bytes(c) == nil
  end

  test "identical unlinked text stays independent and Review still checks the surviving row", c do
    entry = user("Use gold")

    assert {:ok, old} =
             Memory.record(c.raw, {@origin, entry}, %{key: "copy", excerpt: "Use gold"})

    pin = publish(c, entry)
    assert {:error, :unlinked} = Promotion.propose(c.memory, "copy", pin)
    assert {:ok, p} = Promotion.propose(c.memory, @key, pin)
    assert {:ok, row} = Promotion.approve(c.memory, p)
    assert {:ok, [proposal]} = Review.propose(c.memory, timeout_ms: 5000)
    assert :ok = Episodes.forget(c.grant, pin["episode_revision"])
    assert {:error, _} = Review.approve(c.memory, proposal)
    assert {:ok, [^old]} = Memory.list(c.memory)
    assert {:error, :not_found} = Memory.recall(c.memory, ["copy", row["key"]])
    assert {:ok, [^old]} = Memory.recall(c.memory, ["copy"])
  end

  test "only a committed original user span of at most 512 bytes is eligible", c do
    tool = Entry.new(:tool_result, %{"name" => "verify", "output" => "green"})
    assistant = Entry.new(:assistant, %{"content" => [%{"type" => "text", "text" => "green"}]})

    pins = [
      publish(c, tool, %{}, %{kind: :outcome, excerpt: "green", workspace_revision: "xyz"}),
      publish(c, assistant, %{}, %{kind: :dialogue, excerpt: "green"}),
      publish(c, Entry.new(:user, %{"text" => "operator"}, meta: %{"origin" => "operator"}))
    ]

    for pin <- pins,
        do: assert({:error, :invalid_source} = Promotion.propose(c.memory, @key, pin))

    long = publish(c, user(String.duplicate("é", 257)))
    assert {:error, :reference_only} = Promotion.propose(c.memory, @key, long)
    assert {:ok, [_]} = Episodes.fetch(c.grant, [long])
    assert bytes(c) == nil
    fitting = publish(c, user(String.duplicate("é", 256)))
    assert {:ok, p} = Promotion.propose(c.memory, @key, fitting)
    assert {:ok, _} = Promotion.approve(c.memory, p)
  end

  test "an expired source cannot be promoted, and a shorter durable TTL wins", c do
    old = Entry.new(:user, %{"text" => "Use quartz"}, at: DateTime.add(DateTime.utc_now(), -3600))
    pin = publish(c, old)
    m = %{c.memory | ttl_seconds: 60}
    assert {:error, :expired} = Promotion.propose(m, @key, pin)
    assert {:ok, p} = Promotion.propose(c.memory, @key, pin)
    assert {:error, :expired} = Promotion.approve(m, p)
    assert bytes(c) == nil
    assert {:ok, p} = Promotion.propose(%{m | ttl_seconds: 7200}, @key, pin)
    assert p.expires_at == DateTime.to_unix(old.at) + 7200
    assert {:ok, row} = Promotion.approve(%{m | ttl_seconds: 7200}, p)
    assert row["expires_at"] == p.expires_at
  end

  test "an interrupted commit withholds reads until reconciliation and checks live authority",
       c do
    pin = publish(c, user("Use cobalt"))
    {:ok, p} = Promotion.propose(c.memory, @key, pin)
    parent = self()
    Agent.update(c.backend, &%{&1 | mode: {:pause, parent}})
    {pid, monitor} = spawn_monitor(fn -> Promotion.approve(c.memory, p) end)
    assert_receive {:stored, ^pid}
    assert {:error, _} = Memory.recall(c.memory, [@key])
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert {:ok, restored} = Promotion.open(c.raw, c.opts)
    assert {:error, :reconciliation_required} = Memory.recall(restored, [@key])
    assert {:ok, []} = Memory.list(restored)
    assert :ok = Promotion.reconcile(restored)
    assert {:ok, [_]} = Memory.recall(restored, [@key])
    assert :ok = Promotion.reconcile(restored)
    assert :ok = Episodes.forget(c.grant, pin["episode_revision"])
    assert {:error, :not_found} = Memory.recall(restored, [@key])
  end

  test "lost confirmations and writes that never landed have distinct recoveries", c do
    pin = publish(c, user("Use ochre"))
    {:ok, p} = Promotion.propose(c.memory, @key, pin)
    Agent.update(c.backend, &%{&1 | mode: :reject})
    assert {:error, :offline} = Promotion.approve(c.memory, p)
    assert {:error, :reconciliation_required} = Memory.recall(c.memory, [@key])
    assert :ok = Promotion.reconcile(c.memory)
    assert {:error, :not_found} = Memory.recall(c.memory, [@key])
    Agent.update(c.backend, &%{&1 | mode: :uncertain})
    assert {:error, :offline} = Promotion.approve(c.memory, p)
    assert {:error, :reconciliation_required} = Memory.recall(c.memory, [@key])
    assert :ok = Episodes.forget(c.grant, pin["episode_revision"])
    assert :ok = Promotion.reconcile(c.memory)
    assert {:error, :not_found} = Memory.recall(c.memory, [@key])
  end

  test "a missing or corrupt journal cannot expose unlinked decisions by mistake", c do
    pin = publish(c, user("Use bronze"))
    {:ok, p} = Promotion.propose(c.memory, @key, pin)
    {:ok, _} = Promotion.approve(c.memory, p)
    file = journal(c)
    File.write!(file, "broken")
    assert {:error, _} = Memory.list(c.memory)
    assert {:error, _} = Promotion.open(c.raw, c.opts)
    File.rm!(file)
    assert {:error, _} = Memory.recall(c.memory, [@key])
    assert {:error, _} = Promotion.open(c.raw, c.opts)
    assert {:error, :already_initialized} = Promotion.open(c.raw, [initialize: true] ++ c.opts)
  end

  test "new grants require a dedicated private location and explicit host callbacks", c do
    assert {:error, :invalid_promotion_grant} =
             Promotion.open(c.raw, Keyword.delete(c.opts, :consent))

    assert {:error, :invalid_promotion_grant} =
             Promotion.open(c.raw, Keyword.put(c.opts, :directory, "relative"))

    assert {:error, :invalid_promotion_grant} = Promotion.open(c.memory, c.opts)

    assert {:error, :invalid_promotion_grant} =
             Promotion.open(%{c.raw | access: :read_only}, [initialize: true] ++ c.opts)

    assert {:ok, read_only} = Promotion.open(%{c.raw | access: :read_only}, c.opts)
    assert {:error, :read_only} = Promotion.reconcile(read_only)
    assert {:error, :read_only} = Promotion.propose(read_only, @key, publish(c, user("Use navy")))
    assert {:error, :invalid_key} = Promotion.propose(c.memory, "Upper", %{})
    File.chmod!(Path.dirname(journal(c)), 0o755)
    assert {:error, :unsafe_memory_directory} = Memory.list(c.memory)
  end

  test "a revoked or replaced source at the end of the transcript read cannot escape", c do
    pin = publish(c, user("Use ochre"))
    {:ok, review} = Promotion.propose(c.memory, @key, pin)
    original = c.opts[:source]

    revoke = fn session, id ->
      :ok = Episodes.forget(c.grant, pin["episode_revision"])
      original.(session, id)
    end

    {:ok, m} = Promotion.open(c.raw, Keyword.put(c.opts, :source, revoke))
    assert {:error, :stale} = Promotion.approve(m, review)
    assert bytes(c) == nil
  end

  test "losing a source during durable authorization cannot commit the old span", c do
    pin = publish(c, user("Use copper"))
    {:ok, p} = Promotion.propose(c.memory, @key, pin)

    grant = %{
      c.memory
      | authorize: fn
          :record, _, _ ->
            :ok = Episodes.forget(c.grant, pin["episode_revision"])
            :allow

          _, _, _ ->
            :allow
        end
    }

    assert {:error, _} = Promotion.approve(grant, p)
    assert bytes(c) == nil
    assert {:ok, []} = Memory.list(c.memory)
  end

  test "the journal never bypasses consent, even when a host callback fails", c do
    pin = publish(c, user("Use vermilion"))
    {:ok, p} = Promotion.propose(c.memory, @key, pin)
    {:ok, _} = Promotion.approve(c.memory, p)
    parent = self()

    source = fn _, _ ->
      send(parent, :read)
      :error
    end

    opts =
      Keyword.merge(c.opts, source: source, consent: fn _, _, _ -> raise "host-private error" end)

    {:ok, closed} = Promotion.open(c.raw, opts)
    assert {:error, :not_found} = Memory.recall(closed, [@key])
    assert {:error, :unavailable} = Promotion.propose(closed, @key, pin)
    refute_receive :read, 30
  end

  test "synthetic input, recalled material and derived interpretations are ineligible at capture",
       c do
    for entry <- [
          Entry.new(:user, %{"text" => "test"}, meta: %{"synthetic" => true}),
          Entry.new(:user, %{"text" => "test", "source" => "source_memory"}),
          Entry.new(:user, %{"text" => "test", "metadata" => %{"evidence_origin" => "derived"}})
        ] do
      assert {:error, :invalid_episode} =
               Episodes.put(c.grant, %{id: entry.id}, [
                 {@origin, entry, %{kind: :decision, excerpt: "test"}}
               ])
    end

    assert {:ok, []} = Memory.list(c.memory)
  end

  test "Review withdraws a linked duplicate while both exact records are current", c do
    first =
      Entry.new(:user, %{"text" => "Retain copies"}, at: DateTime.add(DateTime.utc_now(), -60))

    a = publish(c, first)
    b = publish(c, user("Retain copies"))
    {:ok, one} = Promotion.propose(c.memory, @key, a)
    {:ok, two} = Promotion.propose(c.memory, "copy", b)
    {:ok, _} = Promotion.approve(c.memory, one)
    {:ok, survivor} = Promotion.approve(c.memory, two)
    assert {:ok, [p]} = Review.propose(c.memory, timeout_ms: 5000)
    assert :ok = Review.approve(c.memory, p)
    assert :ok = Review.approve(c.memory, p)
    assert {:ok, [^survivor]} = Memory.list(c.memory)
    assert {:error, :withdrawn} = Promotion.approve(c.memory, one)
  end

  test "an independent third head during recovery never inherits a pending link", c do
    a = publish(c, user("Use purple"))
    {:ok, p} = Promotion.propose(c.memory, @key, a)
    Agent.update(c.backend, &%{&1 | mode: :uncertain})
    assert {:error, :offline} = Promotion.approve(c.memory, p)
    # Simulate a misconfigured external writer bypassing the managed grant.
    assert {:ok, _} =
             Memory.record(c.raw, {@origin, user("Use brown")}, %{
               key: @key,
               excerpt: "Use brown",
               previous_entry_id: a["entry_id"]
             })

    assert {:error, :conflict} = Promotion.reconcile(c.memory)
    assert {:error, :reconciliation_required} = Memory.prune(c.memory)
    assert {:error, :reconciliation_required} = Memory.recall(c.memory, [@key])
    assert {:ok, []} = Memory.list(c.memory)
  end

  test "a v1 backend admits 128 keys including linked decisions, then requires pruning", c do
    entry = user("approved")

    for i <- 1..127 do
      assert {:ok, _} =
               Memory.record(c.raw, {@origin, entry}, %{key: "key.#{i}", excerpt: "approved"})
    end

    pin = publish(c, user("Use charcoal"))
    {:ok, p} = Promotion.propose(c.memory, @key, pin)
    assert {:ok, final} = Promotion.approve(c.memory, p)

    assert {:ok, %{"capacity" => 128, "active" => 128, "available" => 0}} =
             Memory.status(c.memory)

    more = publish(c, user("Use black"))
    {:ok, extra} = Promotion.propose(c.memory, "copy", more)
    before = bytes(c)
    assert {:error, :capacity} = Promotion.approve(c.memory, extra)
    assert bytes(c) == before
    assert :ok = Memory.forget(c.memory, @key, final["entry_id"])
    assert {:error, :capacity} = Promotion.approve(c.memory, extra)
    assert :ok = Memory.prune(c.memory)
    assert {:ok, %{"available" => 1}} = Memory.status(c.memory)
    assert {:error, :withdrawn} = Promotion.approve(c.memory, extra)
  end

  @tag timeout: :timer.minutes(3)
  test "a prune interrupted after freeing a slot cannot overflow the link journal", c do
    opts = Keyword.put(c.opts, :consent, fn _, _, _ -> :allow end)
    {:ok, m} = Promotion.open(c.raw, opts)

    [first | _] =
      for n <- 1..128 do
        key = "decision.#{n}"
        pin = publish(c, user("Use sample #{n}"))
        {:ok, p} = Promotion.propose(m, key, pin)
        assert {:ok, row} = Promotion.approve(m, p)
        row
      end

    extra = publish(c, user("Overflow"))
    {:ok, p} = Promotion.propose(m, "extra", extra)
    assert {:error, :capacity} = Promotion.approve(m, p)
    # Simulate the durable store having committed its retirement before
    # the process updated the journal.
    assert :ok = Memory.forget(c.raw, first["key"], first["entry_id"])
    assert :ok = Memory.prune(c.raw)
    new = publish(c, user("Reclaimed"))
    {:ok, p} = Promotion.propose(m, "new", new)
    assert {:ok, row} = Promotion.approve(m, p)
    assert {:ok, reopened} = Promotion.open(c.raw, opts)
    assert {:ok, [^row]} = Memory.recall(reopened, ["new"])
    assert {:error, :not_found} = Memory.recall(reopened, [first["key"]])
    assert {:ok, %{"active" => 128}} = Memory.status(reopened)
  end

  test "the 64th revision may be promoted and a 65th cannot displace it", c do
    Enum.reduce(1..63, nil, fn i, previous ->
      text = "Decision number #{i}"

      assert {:ok, row} =
               Memory.record(c.raw, {@origin, user(text)}, %{
                 key: @key,
                 excerpt: text,
                 previous_entry_id: previous
               })

      row["entry_id"]
    end)

    pin = publish(c, user("Use crimson"))
    {:ok, p} = Promotion.propose(c.memory, @key, pin)
    {:ok, last} = Promotion.approve(c.memory, p)
    assert {:ok, %{"max_revisions" => 64, "retired_revisions" => 63}} = Memory.status(c.memory)
    extra = publish(c, user("Use scarlet"))
    {:ok, p} = Promotion.propose(c.memory, @key, extra)
    assert {:error, :capacity} = Promotion.approve(c.memory, p)
    assert {:ok, [^last]} = Memory.recall(c.memory, [@key])
    assert :ok = Memory.forget(c.memory, @key, last["entry_id"])
    assert {:ok, []} = Memory.list(c.memory)
  end

  test "session checkpoints retain their independent 32 key limit and cannot host promotions",
       c do
    host = LemieuxTest.ContinuityFixtures.setup_host(c)

    {session, _} =
      LemieuxTest.ContinuityFixtures.open(host, LemieuxTest.ContinuityFixtures.answers(1))

    e = LemieuxTest.ContinuityFixtures.say(session, "Use mauve")
    grant = LemieuxTest.ContinuityFixtures.grant(session)
    assert {:error, :durable_grant_required} = Promotion.open(grant, c.opts)

    for i <- 1..32 do
      assert {:ok, _} =
               Memory.record(grant, {host.id, e}, %{key: "key.#{i}", excerpt: "Use mauve"})
    end

    assert {:error, :capacity} =
             Memory.record(grant, {host.id, e}, %{key: "extra", excerpt: "Use mauve"})

    assert {:ok, %{"capacity" => 32, "active" => 32, "available" => 0}} = Memory.status(grant)
    assert {:ok, %{"active" => 0, "available" => 128}} = Memory.status(c.memory)
    GenServer.stop(session)
  end

  test "a killed promotion worker releases its lockfile via the claim guardian", c do
    pin = publish(c, user("Use slate"))
    {:ok, proposal} = Promotion.propose(c.memory, @key, pin)
    parent = self()
    Agent.update(c.backend, &%{&1 | mode: {:pause, parent}})
    {pid, monitor} = spawn_monitor(fn -> Promotion.approve(c.memory, proposal) end)
    assert_receive {:stored, ^pid}

    lock_path = Path.join(Path.dirname(journal(c)), "promotion.lock")
    assert File.exists?(lock_path)
    holder = lock_path |> File.read!() |> JSON.decode!()
    guard = holder["process"] |> String.to_charlist() |> :erlang.list_to_pid()
    assert guard != pid
    guard_monitor = Process.monitor(guard)

    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert_receive {:DOWN, ^guard_monitor, :process, ^guard, :normal}
    refute File.exists?(lock_path)
    assert :ok = Promotion.reconcile(c.memory)
  end

  defp user(text), do: Entry.new(:user, %{"text" => text})
  defp bytes(c), do: Agent.get(c.backend, &Map.get(&1, Memory.scope(c.raw)))
  defp journal(c), do: Path.join([c.opts[:directory], Memory.scope(c.raw), "links.json"])

  defp publish(c, e, attrs \\ %{}, span \\ %{}) do
    Agent.update(c.state, &put_in(&1, [:sources, {@origin, e.id}], e))
    span = Map.merge(%{kind: :decision, excerpt: e.payload["text"]}, span)
    attrs = Map.put_new(attrs, :id, e.id)
    assert {:ok, _} = Episodes.put(c.grant, attrs, [{@origin, e, span}])
    assert {:ok, [pin]} = Episodes.search(c.grant, %{id: attrs.id})
    pin
  end
end
