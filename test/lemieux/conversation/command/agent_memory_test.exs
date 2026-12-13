defmodule Lemieux.Conversation.Command.AgentMemoryTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  alias Lemieux.{CLI, Conversation, Entry, Harness, Store}
  alias Lemieux.CLI.AgentMemory, as: Workspace
  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Options
  alias Lemieux.Conversation.Command.AgentMemory, as: Command
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Extensions.AgentMemory
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Providers.Scripted

  @moduletag :tmp_dir

  test "a person can list, inspect and withdraw the exact project revision without inference", %{
    tmp_dir: dir
  } do
    cwd = Path.join(dir, "project")
    File.mkdir_p!(Path.join(cwd, ".git"))
    config = Path.join(dir, "config.json")
    File.write!(config, ~s({"version":1,"agent_memory":"off"}))
    command = fn args -> ["agent-memory" | args] ++ ["--config", config, "-C", cwd] end
    {:ok, settings} = Config.load(config)
    state = Options.state_dir(settings)
    target = {:project, Workspace.directory(state, cwd)}
    entry = Entry.new(:user, %{"text" => "Use quartz.\e[31m"})

    assert capture_io(fn -> assert :ok = CLI.run(command.(["list"])) end) ==
             "No saved project memories.\n"

    assert {:ok, _} = Storage.put(target, "writer", entry, "export.format", entry.payload["text"])
    listing = capture_io(fn -> assert :ok = CLI.run(command.(["list"])) end)
    assert listing =~ entry.id
    refute listing =~ "quartz"

    miss = capture_io(fn -> assert :ok = CLI.run(command.(["search", "missing"])) end)
    assert miss =~ "No matching"
    assert {:ok, _} = Storage.set(target, "output.copy", entry.payload["text"])
    review = capture_io(fn -> assert :ok = CLI.run(command.(["review"])) end)
    assert review =~ "duplicate"
    assert review =~ "output.copy"
    assert review =~ "export.format"
    refute review =~ "\e"

    assert [%{"reason" => "duplicate", "records" => [_, _]}] =
             capture_io(fn -> assert :ok = CLI.run(command.(["review", "--json"])) end)
             |> JSON.decode!()

    assert {:ok, [_, _]} = Storage.list(target)
    assert [{:agent_memory_review, "project"}] = Command.parse("review project", nil)
    assert {:ok, row} = Storage.recall(target, "output.copy")
    assert :ok = Storage.forget(target, "output.copy", row["entry_id"])
    assert capture_io(fn -> assert :ok = CLI.run(command.(["review"])) end) =~ "No duplicate"

    detail = capture_io(fn -> assert :ok = CLI.run(command.(["show", "export.format"])) end)
    assert detail =~ "Use quartz."
    refute detail =~ "\e"

    message =
      capture_io(:stderr, fn ->
        assert {:error, 1} = CLI.run(command.(["forget", "export.format", "old-id"]))
      end)

    assert message =~ "changed"

    assert capture_io(fn ->
             assert :ok = CLI.run(command.(["forget", "export.format", entry.id]))
           end) =~ "Forgot project memory export.format"

    assert {:ok, []} = Storage.list(target)
    assert capture_io(fn -> CLI.run(["agent-memory", "--help"]) end) =~ "forget KEY ENTRY_ID"
  end

  test "the slash command respects the live session ceiling and sends no provider request", %{
    tmp_dir: dir
  } do
    runtime = :"agent_memory_operator_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    provider = Scripted.new([])

    {:ok, harness} =
      Harness.assemble(Harness.new(), [{AgentMemory, mode: :session, commands: [Command]}])

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        model: "test:scripted",
        provider: provider,
        store: Store.JSONL.new(dir),
        harness: harness
      )

    on_exit(fn -> if Process.alive?(session), do: GenServer.stop(session) end)

    host =
      Dispatch.new(
        session: session,
        commands: [Command],
        say: fn _, text -> text end,
        run: fn _, work ->
          {:said, text} = work.()
          text
        end,
        write: fn acc, _ -> acc end,
        fold: fn acc, _ -> acc end,
        react: fn acc, _ -> acc end
      )

    conversation = Conversation.new(commands: [Command])

    [effect] = Command.parse("list session", conversation)
    assert Dispatch.perform(nil, host, effect) == "No saved session memories."
    [effect] = Command.parse("list project", conversation)
    assert Dispatch.perform(nil, host, effect) =~ "does not have access"
    assert [{:say, _usage}] = Command.parse("forget project export.format", conversation)
    [effect] = Command.parse("set session export.format use  JSON Lines", conversation)
    assert Dispatch.perform(nil, host, effect) =~ "export.format"
    [effect] = Command.parse("search session JSON Lines", conversation)
    assert Dispatch.perform(nil, host, effect) =~ "export.format"
    [effect] = Command.parse("show session export.format", conversation)
    assert Dispatch.perform(nil, host, effect) =~ "use  JSON Lines"
    [effect] = Command.parse("status session", conversation)
    assert Dispatch.perform(nil, host, effect) =~ "active"
    assert Scripted.requests(provider) == []
  end

  test "JSON operator commands create and conditionally correct an explicit decision", %{
    tmp_dir: dir
  } do
    config = Path.join(dir, "private.json")
    File.write!(config, ~s({"version":1}))

    run = fn args ->
      capture_io(fn ->
        assert :ok = CLI.run(["agent-memory", "--config", config, "-C", dir, "--json" | args])
      end)
      |> JSON.decode!()
    end

    assert %{"entry_id" => id, "origin" => "operator"} = run.(["set", "format", "Use quartz."])
    assert %{"active" => 1} = run.(["status"])

    assert %{"entry_id" => next} =
             run.(["set", "format", "Use amber.", "--if-entry", id, "--ttl", "600"])

    assert next != id
    assert %{"excerpt" => "Use amber.", "expires_at" => expires} = run.(["show", "format"])
    assert expires > System.os_time(:second)
    assert [%{"key" => "format", "excerpt" => "Use amber."}] = run.(["search", "amber"])
    assert [] = run.(["search", "quartz"])
    assert %{"forgotten" => "format"} = run.(["forget", "format", next])
    assert %{"withdrawn" => 0, "available" => 128} = run.(["prune"])
  end
end
