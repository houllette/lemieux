defmodule Lemieux.Agent.Team.WorkspaceTest do
  # Serialize the Git-heavy fixtures. Writers and cancellation still race within each case.
  use ExUnit.Case, async: true, group: :team_worktrees

  alias Lemieux.Agent.Team.Workspace
  alias Lemieux.Environment
  alias Lemieux.Environment.Sandbox
  alias Lemieux.Extensions.Team.Tool
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tools
  alias LemieuxTest.GitFixture
  alias LemieuxTest.Sync
  alias LemieuxTest.TeamIntegrationJournal

  @moduletag :tmp_dir
  setup_all do
    GitFixture.seed(%{"original.txt" => "original\n"})
  end

  setup {LemieuxTest.WriterFixtures, :workspace}

  test "retained writers share one snapshot, preserve context and integrate only reviewed changes",
       ctx do
    other = Path.join(ctx.root, "other.txt")
    File.write!(other, "work in progress\n")
    server = start(ctx)

    {:ok, one} =
      Workspace.open(
        server,
        "one",
        ["lib/"],
        options(ctx, [
          write("lib/file.ex", "defmodule Example do\nend\n"),
          Scripted.complete("first version"),
          Scripted.tool_call("refine", "edit", %{
            "path" => "lib/file.ex",
            "old" => "Example",
            "new" => "Example.Final"
          }),
          Scripted.complete("revised")
        ])
      )

    id = Session.id(one)
    cwd = Session.info(one).cwd
    assert cwd != ctx.root
    assert File.read!(Path.join(cwd, "other.txt")) == "work in progress\n"
    assert {:ok, %{stop_reason: :stop}} = Session.await(one, "implement the first version")
    assert {:ok, %{"digest" => first_digest, "patch" => first}} = Workspace.review(server, "one")
    assert first =~ "+defmodule Example do"
    File.write!(other, "new unrelated edits\n")

    assert {:ok, two} =
             Workspace.open(
               server,
               "two",
               ["data.json"],
               options(ctx, [
                 write("data.json", "[1,2]"),
                 Scripted.complete("saved data")
               ])
             )

    assert File.read!(Path.join(Session.info(two).cwd, "other.txt")) == "work in progress\n"
    assert {:ok, %{stop_reason: :stop}} = Session.await(two, "write data")
    assert {:ok, %{session_id: ^id}} = Session.await(one, "refine name")

    assert {:error, :stale_review} =
             Workspace.integrate(server, %{"one" => first_digest}, &approve/1)

    assert {:ok, %{"digest" => digest, "summary" => "revised", "next_offset" => nil} = page} =
             Workspace.review(server, "one")

    assert page["patch"] =~ "+defmodule Example.Final do"
    assert page["paths"] == ["lib/file.ex"]
    refute JSON.encode!(page) =~ ctx.tmp_dir
    assert digest != first_digest
    assert {:ok, %{"digest" => second_digest}} = Workspace.review(server, "two")
    accepted = %{"one" => digest, "two" => second_digest}

    assert {:error, :denied} =
             Workspace.integrate(server, accepted, fn _paths -> {:error, :denied} end)

    refute File.exists?(Path.join(ctx.root, "lib/file.ex"))
    owner = self()

    assert {:ok,
            %{
              "status" => "integrated",
              "accepted" => ^accepted,
              "checks" => %{"status" => "passed"}
            }} =
             Workspace.integrate(server, accepted, fn paths ->
               send(owner, {:approved, paths})
               :ok
             end)

    assert_receive {:approved, ["data.json", "lib/file.ex"]}
    assert File.read!(Path.join(ctx.root, "lib/file.ex")) == "defmodule Example.Final do\nend\n"
    assert File.read!(Path.join(ctx.root, "data.json")) == "[1,2]"
    assert File.read!(other) == "new unrelated edits\n"
    assert Session.budget(ctx.parent).job.requests == 6

    assert {:error, :sealed_workspace} =
             Environment.write_file(
               Session.delegation_context(one).environment,
               cwd,
               "lib/file.ex",
               "late"
             )

    assert {:error, :already_integrated} = Workspace.integrate(server, accepted, &approve/1)
    assert :ok = Workspace.release(server, "one")
    refute Process.alive?(one)
    refute File.exists?(cwd)
    assert :ok = Workspace.close(server)
    refute Process.alive?(two)
  end

  test "opening a retired writer transcript in the lead's checkout restores no file tools", ctx do
    server = start(ctx)
    {session, _} = reviewed(ctx, server, [])
    id = Session.id(session)
    assert :ok = Workspace.close(server)

    assert {:ok, archived} =
             Lemieux.resume_session(
               supervisor: ctx.runtime,
               store: ctx.store,
               resume: id,
               cwd: ctx.root,
               provider: Scripted.new([])
             )

    assert Session.tools(archived) == []
    GenServer.stop(archived)
  end

  test "admission checks identity, allowance, tool grants and overlapping scopes before spending",
       ctx do
    assert {:error, :invalid_workspace_options} = Workspace.start(parent: ctx.parent)

    assert {:error, :invalid_checks} =
             Workspace.start(owner: self(), parent: ctx.parent, checks: fn -> :ok end)

    opts = options(ctx, [Scripted.complete("no changes")])
    in_tree = start(ctx, directory: Path.join(ctx.root, "leases"))

    assert {:error, :writer_workspace_unavailable} =
             Workspace.open(in_tree, "one", ["one.txt"], opts)

    assert :ok = Workspace.close(in_tree)
    assert {:error, :workspace_unavailable} = Workspace.release(in_tree, "one")

    server = start(ctx)

    for paths <- [[], [".GiT/config"], ["../outside"], ["/"], ["lib//x"]] do
      assert {:error, :invalid_writer_scope} = Workspace.open(server, "one", paths, opts)
    end

    for {key, value, error} <- [
          {:job_budget, self(), :shared_allowance_required},
          {:job_budget, nil, :shared_allowance_required},
          {:tools, [Tools.Bash], :tool_permissions_not_granted},
          {:tools, [%Tool{role: :lead}], :tool_permissions_not_granted},
          {:tools, [%Tool{role: :writer}], :tool_permissions_not_granted},
          {:tools, [Tool.peer(ctx.parent, false)], :tool_permissions_not_granted},
          {:tools, nil, :tool_permissions_not_granted},
          {:provider, nil, :invalid_writer_options},
          {:model, nil, :invalid_writer_options},
          {:evidence, :off, :invalid_writer_options},
          {:root_session_id, "other", :invalid_writer_identity},
          {:id, Session.id(ctx.parent), :invalid_writer_identity}
        ] do
      assert {:error, ^error} =
               Workspace.open(server, "one", ["lib/"], Keyword.put(opts, key, value))
    end

    assert {:error, :unknown_writer} = Workspace.review(server, "one")
    assert {:error, :unknown_writer} = Workspace.release(server, "one")
    assert {:error, :invalid_request} = Workspace.integrate(server, %{}, &approve/1)
    assert {:error, :unknown_writer} = Workspace.integrate(server, %{"one" => "x"}, &approve/1)
    refute File.exists?(Path.join(ctx.tmp_dir, "team"))

    assert {:ok, one} = Workspace.open(server, "one", ["lib/"], opts)
    assert {:error, :duplicate_writer} = Workspace.open(server, "one", ["test/"], opts)
    assert {:error, :overlapping_scopes} = Workspace.open(server, "other", ["LIB/x.ex"], opts)
    assert {:error, :delegated_parent} = Workspace.start(owner: self(), parent: one)
    assert {:error, :unfinished_writer} = Workspace.review(server, "one")
    assert Session.budget(ctx.parent).job.requests == 0
    assert {:ok, _} = Session.await(one, "do nothing")
    assert {:error, :missing_patch} = Workspace.review(server, "one")
    assert :ok = Workspace.release(server, "one")

    assert {:error, :stale_resume} = Workspace.open(server, "one", ["lib/"], opts)
    File.write!(Path.join(ctx.root, "note.txt"), "later")
    assert {:ok, two} = Workspace.open(server, "two", ["lib/"], options(ctx, []))
    assert File.read!(Path.join(Session.info(two).cwd, "note.txt")) == "later"
    assert :ok = Workspace.close(server)
  end

  test "read-only or non-local parents cannot allocate writer storage", ctx do
    restricted = sandbox(read_only: true, active: fn -> false end)
    parent = parent(ctx, sandbox(inner: restricted))
    dir = Path.join(ctx.tmp_dir, "team")

    assert {:error, :read_only_workspace} =
             Workspace.start(owner: self(), parent: parent, directory: dir)

    remote = parent(ctx, {__MODULE__, nil})

    assert {:error, :local_workspace_required} =
             Workspace.start(owner: self(), parent: remote, directory: dir)

    refute File.exists?(dir)
  end

  test "a lead's protected paths stay hidden through relative paths, aliases and child absolute paths",
       ctx do
    dir = Path.join(ctx.root, "data/private")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "config"), "confidential")
    File.ln_s!("data/private/config", Path.join(ctx.root, "alias"))
    hidden = [Sandbox.real(dir), Sandbox.real(Path.join(ctx.tmp_dir, "team"))]
    ctx = %{ctx | parent: parent(ctx, sandbox(hidden: hidden))}
    server = start(ctx)

    opts =
      options(ctx, [
        Scripted.tool_call("inspect", "read", %{"path" => "data/private/config"}),
        write("data/file.txt", "allowed"),
        Scripted.complete("saved")
      ])

    assert {:error, :eacces} = Workspace.open(server, "hidden", ["data/private/config"], opts)
    assert {:ok, session} = Workspace.open(server, "one", ["data/"], opts)
    %{cwd: cwd, environment: env} = Session.delegation_context(session)
    assert {:ok, "original\n"} = Environment.read_file(env, cwd, "original.txt")
    assert {:error, _reason} = Tools.ReadOnlyBash.environment(env)
    assert {:error, :eacces} = Environment.list_dir(env, cwd, "data/private")
    assert {:error, :eacces} = Environment.stream_file(env, cwd, "data/private/config")

    assert {:error, :eacces} =
             Environment.read_file(env, cwd, Path.join(cwd, "data/private/config"))

    assert {:error, :eacces} = Environment.read_file(env, cwd, "alias")
    # The child still holds the snapshot's symlink if the lead deletes its alias.
    File.rm!(Path.join(ctx.root, "alias"))
    assert {:error, :eacces} = Environment.read_file(env, cwd, "alias")
    assert {:error, :eacces} = Environment.write_file(env, cwd, "data/private/config", "no")
    assert {:error, :eacces} = Environment.delete_file(env, cwd, "data/private/config")
    assert {:error, :outside_worktree} = Environment.read_file(env, ctx.root, "original.txt")
    # A new link on the lead must not unhide the old bytes held in the snapshot.
    File.rename!(dir, dir <> "-moved")
    File.ln_s!("../public", dir)
    assert {:ok, result} = Session.await(session, "inspect then save")
    read = Enum.find(result.entries, &(&1.type == :tool_result and &1.payload["name"] == "read"))
    assert read.payload["error"]
    refute read.payload["output"] =~ "confidential"
    assert {:ok, %{"paths" => ["data/file.txt"]}} = Workspace.review(server, "one")
    assert :ok = Workspace.close(server)
  end

  test "a newly activated sandbox withholds the reviewed patch and stops application", ctx do
    flag = :atomics.new(1, [])

    env =
      sandbox(
        hidden: [Sandbox.real(Path.join(ctx.root, "one.txt"))],
        active: fn -> :atomics.get(flag, 1) == 1 end
      )

    ctx = %{ctx | parent: parent(ctx, env)}
    server = start(ctx)
    {_session, accepted} = reviewed(ctx, server, [])

    :atomics.put(flag, 1, 1)
    assert {:error, :eacces} = Workspace.review(server, "one")
    assert {:error, :eacces} = Workspace.integrate(server, accepted, &approve/1)

    :atomics.put(flag, 1, 0)

    assert {:error, :stale_review} =
             Workspace.integrate(server, accepted, fn _paths -> :atomics.put(flag, 1, 1) end)

    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert :ok = Workspace.close(server)
  end

  test "a lost peer claim is independent of the patch, and owner loss drains the lease", ctx do
    observer = self()

    coordinator =
      Task.async(fn ->
        receive do
          {:"$gen_call", from, {:command, session, %{"action" => "claim"}, false}} ->
            send(observer, {:claim, session})
            GenServer.reply(from, {:error, :already_claimed})
        after
          60_000 -> raise "peer did not attempt its claim"
        end

        receive do
          :retire -> :ok
        after
          60_000 -> raise "coordinator left running"
        end
      end)

    server = start(ctx, owner: coordinator.pid)

    opts =
      options(ctx, [
        Scripted.tool_call("claim", "team", %{"action" => "claim", "task_id" => "other"}),
        write("one.txt", "independent contribution"),
        Scripted.complete("completed original task")
      ])

    opts = Keyword.update!(opts, :tools, &[Tool.peer(coordinator.pid, false) | &1])
    assert {:ok, writer} = Workspace.open(server, "one", ["one.txt"], opts)
    assert {:ok, _} = Session.await(writer, "try the open work and complete your original task")
    assert_receive {:claim, ^writer}
    assert {:ok, %{"paths" => ["one.txt"]}} = Workspace.review(server, "one")

    cwd = Session.info(writer).cwd
    ref = Sync.monitor(server)
    send(coordinator.pid, :retire)
    assert :ok = Task.await(coordinator)
    assert_receive {:DOWN, ^ref, :process, ^server, :normal}
    refute Process.alive?(writer)
    refute File.exists?(cwd)
  end

  test "an out-of-scope write fails closed even when the same session made other changes", ctx do
    server = start(ctx)

    opts =
      options(ctx, [
        write("own.txt", "allowed"),
        Scripted.tool_call("outside", "write", %{"path" => "other.txt", "content" => "no"}),
        Scripted.complete("ready")
      ])

    assert {:ok, one} = Workspace.open(server, "one", ["own.txt"], opts)
    assert {:ok, _} = Session.await(one, "write")
    assert File.read!(Path.join(Session.info(one).cwd, "own.txt")) == "allowed"
    refute File.exists?(Path.join(Session.info(one).cwd, "other.txt"))
    assert {:error, :failed_effect} = Workspace.review(server, "one")
    assert {:error, :scope_violation} = Workspace.integrate(server, %{"one" => "x"}, &approve/1)
    assert :ok = Workspace.close(server)
    refute File.exists?(Path.join(ctx.root, "own.txt"))
  end

  test "a complete report and patch require contiguous UTF-8 pages and remain sealed", ctx do
    server = start(ctx)
    summary = String.duplicate("犬", 3_001)
    body = String.duplicate("🍕", 2_111)
    opts = options(ctx, [write("one.txt", body), Scripted.complete(summary)])
    assert {:ok, one} = Workspace.open(server, "one", ["one.txt"], opts)
    assert {:ok, _} = Session.await(one, "write")

    assert {:ok, %{"next_offset" => offset} = page} = Workspace.review(server, "one")
    refute Map.has_key?(page, "digest")
    [manifest] = artifacts(ctx, "*.manifest.json")
    %{"digest" => digest} = manifest |> File.read!() |> JSON.decode!()

    assert page["patch"] == ""
    assert is_integer(offset)
    assert String.valid?(page["summary"])

    assert {:error, :review_pages_must_be_contiguous} =
             Workspace.review(server, "one", offset + 1)

    assert {:error, :complete_review_required} =
             Workspace.integrate(server, %{"one" => digest}, &approve/1)

    assert {:error, :review_page_too_large} = Workspace.review(server, "one", offset, 10)

    assert {:ok, %{"next_offset" => next} = second} =
             Workspace.review(server, "one", offset)

    refute Map.has_key?(second, "digest")
    assert is_integer(next)
    assert String.valid?(second["patch"])
    assert page["summary"] <> second["summary"] == summary

    assert {:ok, %{"next_offset" => more} = limited} = Workspace.review(server, "one", next, 512)
    assert byte_size(JSON.encode!(limited)) <= 512
    assert is_integer(more) and more > next
    refute Map.has_key?(limited, "digest")
    assert {:error, :review_page_too_large} = Workspace.review(server, "one", more, 12)

    assert {:error, :complete_review_required} =
             Workspace.integrate(server, %{"one" => digest}, &approve/1)

    assert {:ok, %{"digest" => ^digest, "next_offset" => nil} = last} =
             Workspace.review(server, "one", more)

    assert second["patch"] <> limited["patch"] <> last["patch"] =~ body
    assert last["bytes"] == more + byte_size(last["patch"])

    assert {:error, :complete_review_required} =
             Workspace.integrate(server, %{"one" => "wrong digest"}, &approve/1)

    [patch] = artifacts(ctx, "*.patch")
    original = File.read!(patch)
    File.write!(patch, original <> "unexpected")

    assert {:error, :artifact_changed} =
             Workspace.integrate(server, %{"one" => digest}, &approve/1)

    File.write!(patch, original)
    assert :ok = Workspace.close(server)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
  end

  test "rejects binary output before invoking any host integration checks", ctx do
    server = start(ctx)
    opts = options(ctx, [write("zero.txt", "binary" <> <<0>>), Scripted.complete("ready")])
    assert {:ok, one} = Workspace.open(server, "one", ["zero.txt"], opts)
    assert {:ok, _} = Session.await(one, "write")
    assert {:error, {:invalid_text, "zero.txt"}} = Workspace.review(server, "one")
    assert :ok = Workspace.close(server)
    refute File.exists?(Path.join(ctx.root, "zero.txt"))
  end

  test "the same session can repair invalid Elixir and JSON before review", ctx do
    server = start(ctx)

    opts =
      options(ctx, [
        write("file.ex", "defmodule Example do"),
        Scripted.complete("trying"),
        edit("file.ex", "do", "do\nend"),
        Scripted.tool_call("second", "write", %{"path" => "z.json", "content" => "[1,"}),
        Scripted.complete("more"),
        edit("z.json", "[1,", "[1]"),
        Scripted.complete("ready")
      ])

    assert {:ok, session} =
             Workspace.open(server, "one", ["file.ex", "z.json", "extra.txt"], opts)

    assert {:ok, _} = Session.await(session, "create file")
    assert {:error, {:invalid_elixir, "file.ex", _}} = Workspace.review(server, "one")
    assert {:ok, _} = Session.await(session, "fix and write data")
    assert {:error, {:invalid_json, "z.json"}} = Workspace.review(server, "one")
    assert {:ok, _} = Session.await(session, "fix data")
    assert {:ok, %{"paths" => ["file.ex", "z.json"]}} = Workspace.review(server, "one")
    file = Path.join(Session.info(session).cwd, "file.ex")
    written = File.read!(file)
    File.write!(file, "# unexpected change")
    assert {:error, :unrecorded_writer_change} = Workspace.review(server, "one")
    File.write!(file, written)
    File.write!(Path.join(Session.info(session).cwd, "extra.txt"), "unrecorded")
    assert {:error, :unrecorded_writer_change} = Workspace.review(server, "one")
    assert :ok = Workspace.close(server)
  end

  test "primary edits and failed primary checks preserve the lead's files", ctx do
    server =
      start(ctx,
        checks: fn cwd ->
          if cwd == ctx.root,
            do: {:error, :failed_primary_check},
            else: {:ok, %{"status" => "passed", "check" => "combined"}}
        end
      )

    {_session, accepted} = reviewed(ctx, server, [])
    path = Path.join(ctx.root, "one.txt")
    File.write!(path, "new lead work")

    assert {:error, {:dirty_paths, ["one.txt"]}} =
             Workspace.integrate(server, accepted, &approve/1)

    assert File.read!(path) == "new lead work"
    File.rm!(path)

    assert {:error, :failed_primary_check} =
             Workspace.integrate(server, accepted, &approve/1)

    refute File.exists?(path)
    assert :ok = Workspace.close(server)
  end

  test "authorization cannot race a lead edit or a worker going away", ctx do
    server = start(ctx)
    {session, accepted} = reviewed(ctx, server, [])
    path = Path.join(ctx.root, "one.txt")

    assert {:error, {:dirty_paths, ["one.txt"]}} =
             Workspace.integrate(server, accepted, fn _paths ->
               File.write!(path, "while awaiting approval")
               :ok
             end)

    assert File.read!(path) == "while awaiting approval"
    File.rm!(path)

    assert {:error, :stale_review} =
             Workspace.integrate(server, accepted, fn _paths ->
               Sync.kill_and_wait(session)
               :ok
             end)

    refute File.exists?(path)
    assert :ok = Workspace.close(server)
  end

  test "a busy, cancelled or dead member cannot contribute an earlier review", ctx do
    server = start(ctx)
    {session, accepted} = reviewed(ctx, server, [held(self())])
    assert :ok = Session.prompt(session, "keep working")
    assert_receive {:held, provider}
    monitor = Sync.monitor(provider)
    assert {:error, :writer_busy} = Workspace.review(server, "one")
    assert {:error, :writer_busy} = Workspace.integrate(server, accepted, &approve/1)
    assert :ok = Session.cancel(session)
    assert_receive {:DOWN, ^monitor, :process, ^provider, _reason}
    assert {:error, :unfinished_writer} = Workspace.integrate(server, accepted, &approve/1)
    Sync.kill_and_wait(session)
    assert {:error, :writer_unavailable} = Workspace.integrate(server, accepted, &approve/1)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert :ok = Workspace.close(server)
  end

  test "loss of the manager stops a held provider and captures its unverified patch", ctx do
    server = start(ctx)
    opts = options(ctx, [write("one.txt", "draft"), held(self())])
    assert {:ok, session} = Workspace.open(server, "one", ["one.txt"], opts)
    cwd = Session.info(session).cwd
    assert :ok = Session.prompt(session, "create draft")
    assert_receive {:held, provider}
    monitor = Sync.monitor(provider)
    custody = :sys.get_state(server).custody
    cleanup = Sync.monitor(custody)
    Sync.kill_and_wait(server)
    assert_receive {:DOWN, ^monitor, :process, ^provider, _reason}
    assert_receive {:DOWN, ^cleanup, :process, ^custody, _reason}
    refute File.exists?(cwd)
    refute Process.alive?(session)
    [manifest] = artifacts(ctx, "*.manifest.json")
    saved = manifest |> File.read!() |> JSON.decode!()
    assert saved["verification"]["status"] == "unverified"
    assert File.read!(saved["patch_path"]) =~ "+draft"
    refute File.exists?(Path.join(ctx.root, "one.txt"))
  end

  test "closure cancels a held integration and waits for recovery before returning", ctx do
    {server, session, accepted} = held_checks(ctx)
    {integration, worker} = held_integration(ctx, server, accepted)
    assert {:error, :unknown_writer} = Workspace.release(server, "unknown")
    assert {:error, :integration_in_progress} = Workspace.review(server, "one")
    assert :ok = Workspace.close(server)
    assert {:error, :cancelled} = Task.await(integration, :infinity)
    refute Process.alive?(worker)
    refute Process.alive?(session)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
  end

  test "a lost integration worker cannot leave applied files after reporting interruption", ctx do
    {server, _session, accepted} = held_checks(ctx)
    {integration, worker} = held_integration(ctx, server, accepted)
    Sync.kill_and_wait(worker)
    assert {:error, :integration_interrupted} = Task.await(integration, :infinity)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert :ok = Workspace.close(server)
  end

  test "a cancel queued before an already committed receipt cannot unseal the writer", ctx do
    {server, _session, accepted} = held_checks(ctx)
    {integration, worker} = held_integration(ctx, server, accepted)
    monitor = Sync.monitor(worker)

    # Process the cancellation first, after the worker has finished. The
    # durable commit wins even when its reply sits behind another message.
    :ok = :sys.suspend(server)

    cancel =
      try do
        request = :gen_server.send_request(server, :cancel)
        send(worker, :approve)
        assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
        request
      after
        :sys.resume(server)
      end

    assert {:reply, :ok} = :gen_server.receive_response(cancel, :infinity)

    assert {:ok, %{"status" => "integrated", "accepted" => ^accepted}} =
             Task.await(integration, :infinity)

    assert File.read!(Path.join(ctx.root, "one.txt")) == "one"
    assert {:error, :already_integrated} = Workspace.integrate(server, accepted, &approve/1)
    assert :ok = Workspace.close(server)
  end

  test "a cancelled primary check preserves a blocked rollback's transaction id", ctx do
    {server, _session, accepted} = held_checks(ctx)
    {integration, _worker} = held_integration(ctx, server, accepted)
    path = Path.join(ctx.root, "one.txt")
    File.write!(path, "independent change")
    assert :ok = Workspace.cancel(server)

    assert {:error, {:unresolved_integration, "transaction-" <> _ = id}} =
             Task.await(integration, :infinity)

    assert File.read!(path) == "independent change"

    assert {:error, {:unresolved_integration, ^id}} =
             Workspace.integrate(server, accepted, &approve/1)

    assert :ok = Workspace.close(server)
  end

  test "caller death and explicit cancellation each roll back and unseal the writer", ctx do
    {server, session, accepted} = held_checks(ctx)
    {integration, worker} = held_integration(ctx, server, accepted)
    Task.shutdown(integration, :brutal_kill)
    Sync.state(server, &is_nil(&1.transaction))
    refute Process.alive?(worker)
    refute File.exists?(Path.join(ctx.root, "one.txt"))

    {retry, _worker} = held_integration(ctx, server, accepted)
    assert :ok = Workspace.cancel(server)
    assert {:error, :cancelled} = Task.await(retry, :infinity)
    refute File.exists?(Path.join(ctx.root, "one.txt"))
    assert :ok = Workspace.cancel(server)
    assert Process.alive?(session)
    assert :ok = Workspace.close(server)
  end

  defp sandbox(opts) do
    # File operations never launch a command. Exercise the file policy on
    # every platform without requiring the optional operating-system runner.
    sandbox = %Sandbox{
      backend: :seatbelt,
      executable: "unused",
      inner: Environment.local(),
      shell: "unused"
    }

    {Sandbox, struct!(sandbox, opts)}
  end

  defp parent(ctx, environment) do
    {:ok, parent} =
      Lemieux.start_session(
        supervisor: ctx.runtime,
        store: ctx.store,
        cwd: ctx.root,
        provider: Scripted.new([]),
        model: "test:parent",
        tools: [],
        job_limits: [max_requests: 20],
        environment: environment
      )

    parent
  end

  defp held_checks(ctx) do
    owner = self()

    checks = fn cwd ->
      if cwd == ctx.root do
        send(owner, {:applied, self()})

        receive do
          :approve -> {:ok, %{"status" => "passed", "check" => "primary"}}
        after
          60_000 -> {:error, :expired}
        end
      else
        send(owner, {:candidate_ready, self()})
        {:ok, %{"status" => "passed", "check" => "combined"}}
      end
    end

    server = start(ctx, checks: checks)
    {session, accepted} = reviewed(ctx, server, [])
    :ok = TeamIntegrationJournal.observe(server)
    {server, session, accepted}
  end

  defp held_integration(ctx, server, accepted) do
    owner = self()

    authorize = fn ["one.txt"] ->
      send(owner, {:approved, self()})
      :ok
    end

    integration = Task.async(fn -> Workspace.integrate(server, accepted, authorize) end)
    worker = TeamIntegrationJournal.candidate(map_size(accepted))
    assert_receive {:candidate_ready, ^worker}
    assert_receive {:approved, ^worker}
    assert_receive {:prepared, ^worker}
    assert_receive {:applied, ^worker}
    assert File.read!(Path.join(ctx.root, "one.txt")) == "one"
    {integration, worker}
  end

  defp held(owner) do
    fn _request ->
      send(owner, {:held, self()})

      receive do
        :finish -> Scripted.complete("finished")
      after
        60_000 -> raise "held provider timed out"
      end
    end
  end

  defp artifacts(ctx, pattern),
    do: Path.wildcard(Path.join([ctx.tmp_dir, "team", "artifacts", pattern]))

  defp reviewed(ctx, server, later) do
    opts = options(ctx, [write("one.txt", "one"), Scripted.complete("ready") | later])
    assert {:ok, session} = Workspace.open(server, "one", ["one.txt"], opts)
    assert {:ok, _} = Session.await(session, "write")
    assert {:ok, %{"digest" => digest}} = Workspace.review(server, "one")
    {session, %{"one" => digest}}
  end

  defp edit(path, old, new),
    do: Scripted.tool_call("edit-" <> path, "edit", %{"path" => path, "old" => old, "new" => new})

  defp start(ctx, opts \\ []) do
    {:ok, workspace} =
      Workspace.start(
        Keyword.merge(
          [
            owner: self(),
            parent: ctx.parent,
            supervisor: ctx.runtime,
            store: ctx.store,
            cwd: ctx.root,
            directory: Path.join(ctx.tmp_dir, "team")
          ],
          opts
        )
      )

    workspace
  end

  defp options(ctx, script) do
    [
      id: Lemieux.ID.generate(),
      root_session_id: Session.id(ctx.parent),
      job_budget: Session.delegation_context(ctx.parent).job_budget,
      provider: Scripted.new(script),
      model: "test:member",
      tools: [Tools.Read, Tools.Write, Tools.Edit]
    ]
  end

  defp write(path, content),
    do: Scripted.tool_call("create", "write", %{"path" => path, "content" => content})

  defp approve(_paths), do: :ok
end
