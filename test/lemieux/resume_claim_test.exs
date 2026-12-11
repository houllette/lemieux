defmodule Lemieux.ResumeClaimTest do
  use ExUnit.Case, async: true

  alias Lemieux.Entry
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store
  alias Lemieux.Transcript

  @moduletag :tmp_dir

  defmodule Barrier do
    def read({store, parent}, id) do
      result = Store.read(store, id)
      send(parent, {:read, self()})

      receive do
        :continue -> result
      after
        :timer.minutes(1) -> raise "resume was never released"
      end
    end

    def lock({store, _}, id), do: Store.lock(store, id)
    def unlock({store, _}, id, token), do: Store.unlock(store, id, token)
    def append({store, _}, id, entries), do: Store.append(store, id, entries)
  end

  defmodule Lockless do
    def read(store, id), do: Store.read(store, id)
    def append(store, id, entries), do: Store.append(store, id, entries)
  end

  setup %{tmp_dir: dir} do
    runtime = :"resume_claim_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    store = Store.JSONL.new(dir)
    first = Entry.new(:session, %{"model" => "test:resume", "system" => "first"})
    :ok = Store.append(store, "current", [first])

    %{
      first: first,
      store: store,
      opts: [supervisor: runtime, provider: Scripted.new([]), store: store, resume: "current"]
    }
  end

  test "the writer itself holds the claim from its first read until shutdown", ctx do
    opts = Keyword.put(ctx.opts, :store, {Barrier, {ctx.store, self()}})
    task = Task.async(fn -> Lemieux.resume_session(opts) end)
    assert_receive {:read, reader}
    result = Store.lock(ctx.store, "current")
    send(reader, :continue)
    assert {:error, {:locked, _}} = result
    assert {:ok, ^reader} = Task.await(task)
    assert %{status: :idle} = Session.info(reader)
    assert {:error, {:locked, _}} = Store.lock(ctx.store, "current")
    :ok = GenServer.stop(reader)
    assert {:ok, entries} = Store.read(ctx.store, "current")
    assert :ok = Transcript.validate(entries)
    assert {:ok, token} = Store.lock(ctx.store, "current")
    assert :ok = Store.unlock(ctx.store, "current", token)
  end

  test "a changed revision refuses prepared options without appending or leaking a claim", ctx do
    next = Entry.new(:session, %{"model" => "test:new"}, parent: ctx.first, seq: 1)
    :ok = Store.append(ctx.store, "current", [next])
    expected = {1, ctx.first.id}

    assert {:error, :stale_resume} =
             Lemieux.resume_session([expected_revision: expected, system: "stale"] ++ ctx.opts)

    assert {:ok, [first, ^next]} = Store.read(ctx.store, "current")
    refute File.exists?(Path.join(ctx.tmp_dir, "current.lock"))
    revision = Transcript.revision([first, next])
    assert {:ok, session} = Lemieux.resume_session([expected_revision: revision] ++ ctx.opts)
    assert Session.info(session).model == "test:new"
    assert :ok = GenServer.stop(session)
  end

  test "a job prepared without history must still be the first writer", ctx do
    opts =
      ctx.opts
      |> Keyword.delete(:resume)
      |> Keyword.merge(id: "job", model: "test:job", expected_revision: Transcript.revision([]))

    assert {:ok, session} = Lemieux.start_session(opts)
    assert Session.info(session).model == "test:job"
    assert :ok = GenServer.stop(session)
    assert {:error, :stale_resume} = Lemieux.start_session(Keyword.put(opts, :system, "stale"))
    assert {:ok, [%Entry{type: :session}]} = Store.read(ctx.store, "job")
    refute File.exists?(Path.join(ctx.tmp_dir, "job.lock"))
  end

  test "read failures and invalid initialization leave no claim behind", ctx do
    assert {:error, :not_found} =
             Lemieux.resume_session(Keyword.put(ctx.opts, :resume, "missing"))

    refute File.exists?(Path.join(ctx.tmp_dir, "missing.lock"))

    assert {:error, {%ArgumentError{}, _}} =
             Lemieux.resume_session(Keyword.put(ctx.opts, :max_cost_usd, -1))

    refute File.exists?(Path.join(ctx.tmp_dir, "current.lock"))
  end

  test "resume still accepts stores without lock callbacks", ctx do
    assert {:ok, session} =
             Lemieux.resume_session(Keyword.put(ctx.opts, :store, {Lockless, ctx.store}))

    assert Session.info(session).model == "test:resume"
    assert :ok = GenServer.stop(session)
  end
end
