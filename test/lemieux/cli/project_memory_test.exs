defmodule Lemieux.CLI.ProjectMemoryTest do
  # stderr is a named device shared by the VM. An unrelated CLI refusal
  # once landed inside the exact operator fallback warning under test.
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  import LemieuxTest.ContinuityFixtures, only: [say: 2, input: 1, injected: 1]

  alias Lemieux.CLI
  alias Lemieux.CLI.{AgentMemory, Options, ProjectMemory, Runtime}
  alias Lemieux.CLI.ProjectMemory.{Indexer, Vectors}
  alias Lemieux.Conversation.Command.AgentMemory, as: Command
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Embeddings
  alias Lemieux.Entry
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.Continuity
  alias Lemieux.Memory.Episodes
  alias Lemieux.Providers.Scripted
  alias Lemieux.{Session, Store, Tool}
  alias LemieuxTest.ProjectSearchFixtures, as: Fixture

  @moduletag :tmp_dir
  @decision "For parcel labels use letter paper."

  setup %{tmp_dir: tmp} do
    config = Path.join(tmp, "personal.json")
    File.write!(config, JSON.encode!(%{"version" => 1, "capture" => false}))
    File.chmod!(config, 0o600)
    work = Path.join(tmp, "repo")
    File.mkdir_p!(Path.join(work, ".git"))
    supervisor = :"lmx_enrolled_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: supervisor})
    {:ok, options} = Options.parse(["--config", config], command: :tui)
    dir = AgentMemory.directory(options.host.state_dir, work)

    runtime = [
      cwd: work,
      supervisor: supervisor,
      store: Store.JSONL.new(Path.join(tmp, "sessions")),
      personal?: false,
      stdin_terminal?: true,
      learning_replay: false
    ]

    %{config: config, work: work, dir: dir, runtime: runtime}
  end

  defp command(ctx, args) do
    capture_io(fn ->
      assert CLI.run(["agent-memory", "--config", ctx.config, "--json" | args], ctx.runtime) ==
               :ok
    end)
    |> JSON.decode!()
  end

  defp start(ctx, script, extra \\ [], command \\ :tui) do
    provider = Scripted.new(script)
    args = ["--config", ctx.config, "--no-sandbox", "--model", "test:model" | extra]
    assert {:ok, options} = Options.parse(args, command: command)
    opts = Keyword.put(ctx.runtime, :provider, provider)
    assert {:ok, session} = Runtime.start_session(options, opts)
    {session, provider}
  end

  defp names(session), do: Enum.map(Session.tools(session), &Tool.name/1)

  defp slash(session, input) do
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

    [action] = Command.parse(input, nil)
    Dispatch.perform(nil, host, action)
  end

  defmodule Checks do
    @behaviour Lemieux.Extension
    alias Lemieux.Tools.Bash
    @impl true
    def apply(harness, _) do
      runner = fn
        "mix test", _ ->
          {:ok, "do not keep the log\n3 tests, 0 failures\n", 0}

        "mix test bad", _ ->
          {:ok, "7 tests, 0 failures", 1}

        "mix test src", _ ->
          {:ok, "Result: 17 passed (1 doctest, 16 tests), 2 excluded\n", 0}

        "mix test fake", _ ->
          {:ok, "3 tests, 0 failures but this line is from a log", 0}

        "mix test pytest", _ ->
          {:ok, "6 passed in 0.08s", 0}

        "python3 -m pytest", _ ->
          {:ok, "==== 4 passed in 0.35s ====\n", 0}

        "cargo test", _ ->
          {:ok,
           "test result: ok. 2 passed; 0 failed; 1 ignored; 0 measured; 0 filtered out; finished in 0.02s\n",
           0}

        _, _ ->
          {:ok, "9 tests, 0 failures", 0}
      end

      Lemieux.Harness.update_tools(harness, &Enum.map(&1, fn tool -> replace(tool, runner) end))
    end

    defp replace(tool, runner) do
      if Tool.name(tool) == "bash", do: Bash.new(runner: runner), else: tool
    end
  end

  test "only an audited successful check saves its exact total and base commit", c do
    {_, 0} = System.cmd("git", ["init", "-q"], cd: c.work)

    {_, 0} =
      System.cmd(
        "git",
        [
          "-c",
          "user.name=Example",
          "-c",
          "user.email=tests@example.com",
          "-c",
          "commit.gpgsign=false",
          "-c",
          "core.hooksPath=/dev/null",
          "commit",
          "-q",
          "--allow-empty",
          "-m",
          "initial"
        ],
        cd: c.work
      )

    {rev, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: c.work)
    c = %{c | runtime: Keyword.put(c.runtime, :extensions, [Checks])}
    command(c, ["enable"])

    script =
      for cmd <- [
            "echo data",
            "mix test bad",
            "mix test fake",
            "mix test pytest",
            "mix test",
            "mix test src",
            "python3 -m pytest",
            "cargo test"
          ],
          reduce: [] do
        acc ->
          acc ++
            [
              Scripted.tool_call(Lemieux.ID.generate(), "bash", %{"command" => cmd}),
              Scripted.complete("ok")
            ]
      end

    {session, _} = start(c, script, ~w(--permission-mode full_auto))
    for _ <- 1..5, do: say(session, "Verify this change")
    assert [ref] = command(c, ["list"])
    assert ref["event"] == "outcome"
    assert ref["source_workspace"] == String.trim(rev)
    assert ref["locator"] == "mix test"
    assert [result] = command(c, ["search", "mix test"])
    assert Map.delete(result, "excerpt") == ref
    details = slash(session, "show project " <> ref["key"])
    assert details =~ "mix test"
    assert details =~ "base #{String.trim(rev)}"
    assert details =~ ref["occurred_at"]
    refute details =~ "do not keep the log"
    assert %{"excerpt" => "3 tests, 0 failures"} = command(c, ["show", ref["key"]])

    assert {:error, message} =
             Command.manage(
               {:project, c.dir},
               {:agent_memory_set, "project", ref["key"], "invented", ref["entry_id"], nil}
             )

    assert message =~ "forget"
    for _ <- 1..3, do: say(session, "Run the next check")
    results = command(c, ["list"])
    assert length(results) == 4

    assert %{"locator" => "mix test", "excerpt" => "Result: 17 passed"} in Enum.map(
             command(c, ["search", "mix"]),
             &Map.take(&1, ["locator", "excerpt"])
           )

    assert [%{"locator" => "pytest", "excerpt" => "4 passed in 0.35s"}] =
             command(c, ["search", "pytest"])

    assert [%{"locator" => "cargo test", "excerpt" => "test result: ok. 2 passed; 0 failed"} | _] =
             command(c, ["search", "cargo test"])

    configured = configured(c)
    {reader, provider} = start(configured, [Scripted.complete("ok")])
    say(reader, "mix test")
    assert [] = injected(hd(Scripted.requests(provider)))
    assert slash(reader, "search project mix test") =~ "3 tests, 0 failures"
    refute_received {:query, _}
  end

  test "no enrollment material leaks across public directories, tampering or symlinks", c do
    command(c, ["enable"])
    path = Path.join(c.dir, ".project-memory")
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    File.chmod!(path, 0o644)
    assert {:error, _} = ProjectMemory.enrollment(c.dir)
    File.chmod!(path, 0o600)
    alternative = c.dir <> "-moved"
    File.rename!(c.dir, alternative)
    File.ln_s!(alternative, c.dir)
    assert {:error, _} = ProjectMemory.enrollment(c.dir)
    assert {:error, _} = ProjectMemory.configure(c.dir, true)
  end

  test "a source cannot be recorded twice under project and session lifetimes", c do
    command(c, ["enable"])

    args = %{
      "action" => "record",
      "lifetime" => "session",
      "key" => "parcel.labels",
      "excerpt" => @decision
    }

    {session, _} =
      start(c, [Scripted.tool_call("save", "agent_memory", args), Scripted.complete("ok")])

    say(session, "Project decision: " <> @decision)
    assert [_] = command(c, ["list"])
    assert {:ok, []} = Storage.list({:session, session})
  end

  test "the in-session controls explain scope and keep read-only sessions from writing", c do
    {plain, p} = start(c, [])
    assert slash(plain, "") =~ "/agent-memory enable"
    assert slash(plain, "enable") =~ "New interactive sessions"
    assert slash(plain, "") =~ "enabled for new interactive sessions"
    assert Scripted.requests(p) == []
    {reader, _} = start(c, [Scripted.complete("ok")], ~w(--memory-access read-only))
    assert "episode_search" in names(reader)
    assert slash(reader, "disable") =~ "read-only"
    assert slash(reader, "set project press paper") =~ "read-only"
    say(reader, "Project decision: " <> @decision)
    assert [] = command(c, ["list"])
    assert slash(reader, "status project") =~ "enabled true"
    assert slash(plain, "disable") =~ "disabled"
    assert slash(reader, "list project") =~ "disabled"
    assert slash(reader, "") =~ "disabled"
  end

  test "an opt-out on resume withholds the original, quoted answer and saved project source", c do
    command(c, ["enable"])
    {first, _} = start(c, [Scripted.complete(@decision)])
    say(first, "Remember for this project: " <> @decision)
    id = Session.id(first)
    GenServer.stop(first)
    [entry] = command(c, ["list"])
    assert entry["session_id"] == id
    command(c, ["disable"])
    {second, p} = start(c, [Scripted.complete("ok")], ["--resume", id])
    refute "episode_search" in names(second)
    say(second, "Parcel labels paper?")
    [request] = Scripted.requests(p)
    refute input(request) =~ @decision
  end

  test "disabling an open project revokes original messages and their answers without losing unrelated work",
       c do
    command(c, ["enable"])

    {session, p} =
      start(c, [
        Scripted.complete("The unrelated example is ready."),
        Scripted.complete("The selected stock is letter."),
        Scripted.complete("This is separate work."),
        Scripted.complete("Done")
      ])

    say(session, "Inspect unrelated code")
    say(session, "Project decision: " <> @decision)
    command(c, ["disable"])
    say(session, "Continue inspecting that code")
    say(session, "Finish up")
    request = List.last(Scripted.requests(p))
    refute Enum.any?(request.tools, &(Tool.name(&1) in ~w(episode_search episode_fetch)))
    assert input(request) =~ "Inspect unrelated code"
    assert input(request) =~ "The unrelated example is ready."
    assert input(request) =~ "This is separate work."
    refute input(request) =~ @decision
    refute input(request) =~ "The selected stock is letter."
    assert [] = injected(request)
  end

  test "an enrolled source is selectable in its own session only after a real cut", c do
    command(c, ["enable"])
    {session, p} = start(c, List.duplicate(Scripted.complete("ok"), 9))
    say(session, "Project constraint: " <> @decision)
    say(session, "Parcel labels paper?")
    assert injected(List.last(Scripted.requests(p))) == []
    for _ <- 1..3, do: say(session, String.duplicate("Continue editing. ", 120))
    assert {:ok, _} = Session.compact(session)
    say(session, "Parcel labels paper?")
    assert [quote] = injected(List.last(Scripted.requests(p)))
    assert quote =~ @decision
    assert {:ok, _} = Session.clear(session)
    say(session, "Parcel labels paper?")
    refute input(List.last(Scripted.requests(p))) =~ @decision
  end

  test "operator keys and enrolled sources share one planner, and the model cannot expand a project grant",
       c do
    command(c, ["enable"])
    key = command(c, ["set", "labels.paper", @decision])
    {reader, p} = start(c, [Scripted.complete(@decision), Scripted.complete("ok")])
    say(reader, "Parcel labels paper?")
    assert [initial] = Scripted.requests(p)
    assert [quote] = injected(initial)
    assert quote =~ @decision
    assert slash(reader, "why") =~ "labels.paper"
    assert slash(reader, "why") =~ "project key"
    tool = Enum.find(Session.tools(reader), &is_struct(&1, Lemieux.Extensions.AgentMemory.Tool))
    assert Lemieux.Extensions.AgentMemory.Tool.durable(tool).access == :read_only
    command(c, ["forget", "labels.paper", key["entry_id"]])
    say(reader, "Parcel labels paper?")
    refute input(List.last(Scripted.requests(p))) =~ @decision
  end

  test "a visible project decision can block an older key without being inserted again", c do
    command(c, ["enable"])
    {session, provider} = start(c, List.duplicate(Scripted.complete("ok"), 3))
    say(session, "Project decision: " <> @decision)
    old = "Use A4 paper for parcel labels."
    command(c, ["set", "paper.size", old])
    say(session, "Parcel labels paper?")
    current = List.last(Scripted.requests(provider))
    assert [] == injected(current)
    assert input(current) =~ @decision
    refute input(current) =~ old

    assert {:ok, _} = Session.clear(session)
    say(session, "Parcel labels paper?")
    after_clear = List.last(Scripted.requests(provider))
    assert [key] = injected(after_clear)
    assert key =~ old
    refute input(after_clear) =~ @decision
  end

  test "an exact key is still usable when a topic would select conflicting project evidence", c do
    command(c, ["enable"])
    {writer, _} = start(c, [Scripted.complete("ok")])
    say(writer, "Project decision: " <> @decision)
    other = "Use A4 paper for parcel labels."
    key = command(c, ["set", "paper.size", other])
    {reader, provider} = start(c, List.duplicate(Scripted.complete("ok"), 3))

    say(reader, "Parcel labels paper?")
    assert [first] = Scripted.requests(provider)
    assert [] == injected(first)
    assert slash(reader, "why") =~ "conflict"
    assert slash(reader, "why") =~ "search project"
    results = command(c, ["search", "parcel labels"])
    assert Enum.sort(Enum.map(results, & &1["excerpt"])) == Enum.sort([@decision, other])

    say(reader, "paper.size")
    assert [explicit] = injected(List.last(Scripted.requests(provider)))
    assert explicit =~ other
    command(c, ["forget", "paper.size", key["entry_id"]])
    say(reader, "Parcel labels paper?")
    assert [current] = injected(List.last(Scripted.requests(provider)))
    assert current =~ @decision
    refute current =~ other
  end

  test "ambiguous project keys cannot become a miss that falls through to history", c do
    command(c, ["enable"])
    {writer, _} = start(c, [Scripted.complete("ok")])
    say(writer, "Project decision: " <> @decision)
    command(c, ["set", "one", "Use A4 paper for parcel labels."])
    command(c, ["set", "two", "Use A5 paper for parcel labels."])

    {reader, provider} = start(c, [Scripted.complete("ok")])
    say(reader, "Parcel labels paper?")
    assert [request] = Scripted.requests(provider)
    assert [] == injected(request)
  end

  test "a tie inside history cannot leave a conflicting project key as the only match", c do
    command(c, ["enable"])

    for decision <- [@decision, "Use A5 paper for parcel labels."] do
      {writer, _} = start(c, [Scripted.complete("ok")])
      say(writer, "Project decision: " <> decision)
    end

    command(c, ["set", "one", "Use A4 paper for parcel labels."])

    {reader, provider} = start(c, [Scripted.complete("ok")])
    say(reader, "Parcel labels paper?")
    assert [request] = Scripted.requests(provider)
    assert [] == injected(request)
  end

  test "one project grant survives restart, a correction and a withdrawal in another terminal",
       c do
    {old, _} = start(c, [Scripted.complete("ok")])
    refute "episode_search" in names(old)
    say(old, "Project decision: Before enrollment use narrow paper for parcel labels.")
    id = Session.id(old)
    GenServer.stop(old)
    refute File.exists?(c.dir)
    assert %{"enabled" => true} = command(c, ["enable"])
    assert [] = command(c, ["list"])
    {resumed, _} = start(c, [], ["--resume", id])
    refute "episode_search" in names(resumed)
    GenServer.stop(resumed)

    {first, _} = start(c, List.duplicate(Scripted.complete("ok"), 3))
    assert "episode_search" in names(first)
    assert "episode_fetch" in names(first)
    say(first, "What might the parcel label show?")
    say(first, "Project decision: My password is example-test-only")
    source = say(first, "Project decision: " <> @decision)
    writer = Session.id(first)
    GenServer.stop(first)
    assert [ref] = command(c, ["list"])
    assert ref["entry_id"] == source.id
    assert ref["session_id"] == writer
    refute Map.has_key?(ref, "excerpt")
    key = ref["key"]
    assert %{"excerpt" => @decision} = command(c, ["show", key])
    assert [%{"excerpt" => @decision}] = command(c, ["search", "parcel labels"])

    {reader, provider} =
      start(c, [Scripted.complete(@decision), Scripted.complete("ok"), Scripted.complete("ok")])

    say(reader, "Parcel labels paper?")
    assert [initial] = Scripted.requests(provider)
    assert [quote] = injected(initial)
    assert quote =~ @decision
    assert quote =~ source.id
    assert slash(reader, "why") =~ key
    assert slash(reader, "why") =~ writer
    assert slash(reader, "why") =~ "project history"
    refute slash(reader, "why") =~ @decision
    assert slash(reader, "show project " <> key) =~ @decision

    for invalid <- ["  ", String.duplicate("é", 257)] do
      assert {:error, message} =
               Command.manage(
                 {:project, c.dir},
                 {:agent_memory_set, "project", key, invalid, source.id, nil}
               )

      assert message =~ "512"
    end

    assert {:error, message} =
             Command.manage(
               {:project, c.dir},
               {:agent_memory_set, "project", key, "revised", source.id, 60}
             )

    assert message =~ "TTL"
    update = "Use A4 paper for parcel labels."
    corrected = command(c, ["set", key, update, "--if-entry", source.id])
    assert corrected["entry_id"] != source.id
    assert slash(reader, "forget project #{key} #{source.id}") =~ "changed"
    say(reader, "Parcel labels paper?")
    after_correction = List.last(Scripted.requests(provider))
    assert input(after_correction) =~ update
    refute input(after_correction) =~ @decision
    assert %{"forgotten" => ^key} = command(c, ["forget", key, corrected["entry_id"]])
    say(reader, "Parcel labels paper?")
    last = List.last(Scripted.requests(provider))
    refute input(last) =~ update
    refute input(last) =~ @decision
    assert [] == command(c, ["list"])
  end

  test "explicit restrictions, another repository and headless runs do not inherit enrollment",
       c do
    command(c, ["enable"])

    for {options, command} <- [
          {[], :run},
          {~w(--agent-memory off), :tui},
          {~w(--agent-memory session), :tui}
        ] do
      {session, _} = start(c, [], options, command)
      refute "episode_search" in names(session)
      GenServer.stop(session)
    end

    other = Path.join(c.tmp_dir, "other")
    File.mkdir_p!(Path.join(other, ".git"))
    {session, _} = start(%{c | runtime: Keyword.put(c.runtime, :cwd, other)}, [])
    refute "episode_search" in names(session)
  end

  test "explicit session mode and disabled project memory withhold project controls", c do
    command(c, ["enable"])
    {session, _} = start(c, [], ~w(--agent-memory session))
    refute slash(session, "") =~ "/agent-memory enable"
    assert slash(session, "disable") =~ "does not have access"

    File.write!(
      c.config,
      JSON.encode!(%{"version" => 1, "disabled_extensions" => ["project_memory"]})
    )

    {local, _} = start(c, [])
    assert "agent_memory" in names(local)
    refute "episode_search" in names(local)
    refute slash(local, "") =~ "/agent-memory enable"
    assert slash(local, "enable") =~ "does not have access"
    assert {:ok, _} = ProjectMemory.enrollment(c.dir)
  end

  test "enable explains a conflicting personal configuration without silently enrolling", c do
    for config <- [
          %{"agent_memory" => "off"},
          %{"agent_memory" => "session"},
          %{"disabled_extensions" => ["project_memory"]},
          %{"disabled_extensions" => ["agent_memory"]}
        ] do
      File.write!(c.config, JSON.encode!(Map.put(config, "version", 1)))

      assert capture_io(:stderr, fn ->
               assert {:error, 1} =
                        CLI.run(["agent-memory", "enable", "--config", c.config], c.runtime)
             end) =~ "config"

      assert :off = ProjectMemory.enrollment(c.dir)
    end

    assert {:ok, _} = ProjectMemory.configure(c.dir, true)
    assert %{"enabled" => false} = command(c, ["disable"])
  end

  test "an explicit interactive memory budget reaches the shared planner", c do
    for bytes <- [512, 4096] do
      assert {:ok, opt} =
               Options.parse(["--config", c.config, "--memory-max-bytes", to_string(bytes)],
                 command: :tui
               )

      assert {:ok, {Continuity, opts}} =
               AgentMemory.spec(opt, [], %{cwd: c.work, new?: true}, false)

      assert {:ok, %{max_bytes: ^bytes, agent_memory: %{max_bytes: ^bytes}}} =
               Continuity.init(opts)
    end
  end

  defmodule Narrow do
    @behaviour Lemieux.Extension
    @impl true
    def apply(harness, _) do
      Lemieux.Harness.append_hooks(harness,
        prepare_next_turn: fn request, _ ->
          {:ok,
           %{request | tools: Enum.reject(request.tools, &(Tool.name(&1) == "episode_fetch"))}}
        end
      )
    end
  end

  test "a narrower final tool offer prevents new project capture", c do
    command(c, ["enable"])
    c = %{c | runtime: Keyword.put(c.runtime, :extensions, [Narrow])}
    {writer, p} = start(c, [Scripted.complete("ok")])
    say(writer, "Project decision: " <> @decision)
    [request] = Scripted.requests(p)
    refute Enum.any?(request.tools, &(Tool.name(&1) == "episode_fetch"))
    assert [] == command(c, ["list"])
  end

  test "lost storage fails closed, with an independent way to withdraw consent", c do
    command(c, ["enable"])
    assert {:ok, policy} = ProjectMemory.enrollment(c.dir)
    assert {:ok, grant} = ProjectMemory.grant(policy, :read)
    history = Path.join(c.dir, "history")
    File.rename!(history, history <> ".preserved")
    assert {:error, _} = Episodes.search(grant, %{id: "unknown"})
    refute File.exists?(history)
    assert {:error, _} = ProjectMemory.configure(c.dir, true)
    assert %{"enabled" => false} = command(c, ["disable"])
    assert {:error, :unauthorized} = Episodes.search(grant, %{id: "unknown"})
    File.mkdir!(history)
    File.chmod!(history, 0o700)
    assert {:error, _} = ProjectMemory.configure(c.dir, true)
    assert [] == File.ls!(history)
    File.rmdir!(history)
    File.rename!(history <> ".preserved", history)
    manifest = Path.join(history, "episodes.json")
    command(c, ["enable"])
    File.write!(manifest, "broken")
    assert %{"enabled" => false} = command(c, ["disable"])
    assert :off = ProjectMemory.enrollment(c.dir)
    assert {:error, _} = ProjectMemory.configure(c.dir, true)
  end

  test "prune clears only retired prefixes and prevents replay while keeping replacements live",
       c do
    command(c, ["enable"])
    assert {:ok, policy} = ProjectMemory.operator(c.dir)
    assert {:ok, grant} = ProjectMemory.grant(policy, :operator)

    records =
      for n <- 1..3 do
        id = "record-#{n}"
        entry = Entry.new(:user, %{"text" => @decision}, id: id, seq: n)
        sources = [{"author", entry, %{kind: :decision, excerpt: @decision}}]
        {:ok, _} = Episodes.put(grant, %{id: id}, sources)
        sources
      end

    corrected = command(c, ["set", "@record-1", "Use card stock.", "--if-entry", "record-1"])
    command(c, ["forget", "@record-3", "record-3"])

    assert %{"history" => 2, "history_used" => 4, "history_remaining" => 508} =
             command(c, ["status"])

    assert %{"history" => 2, "history_used" => 3, "history_remaining" => 509} =
             command(c, ["prune"])

    assert {:error, :conflict} = Episodes.put(grant, %{id: "record-1"}, hd(records))
    assert {:error, :pruned} = Episodes.put(grant, %{id: "replay"}, hd(records))
    assert {:ok, 1, %{"record-3" => :withheld}} = Episodes.references(grant, "author")
    assert %{"entry_id" => "record-2"} = command(c, ["show", "@record-2"])
    assert %{"entry_id" => id} = command(c, ["show", "@record-1"])
    assert id == corrected["entry_id"]
    command(c, ["forget", "@record-2", "record-2"])
    assert %{"history" => 1} = command(c, ["prune"])
    assert {:ok, 3, refs} = Episodes.references(grant, "author")
    assert refs == %{}
    assert {:error, :pruned} = Episodes.put(grant, %{id: "record-3"}, List.last(records))
  end

  test "a citation lookup rechecks the journal without rebuilding a word index", c do
    alias Lemieux.Memory.Episodes.Catalog
    command(c, ["enable"])
    {:ok, policy} = ProjectMemory.operator(c.dir)
    {:ok, grant} = ProjectMemory.grant(policy, :operator)
    event = Entry.new(:user, %{"text" => @decision})

    {:ok, rev} =
      Episodes.put(grant, %{id: "profile"}, [
        {"author", event, %{kind: :decision, excerpt: @decision}}
      ])

    {:ok, [pin]} = Episodes.search(grant, %{text: "parcel labels"})
    keys = [{pin["key"], pin["revision"]}]
    binding = Episodes.binding_digest(grant)

    check = fn _, catalog ->
      assert is_nil(catalog.postings)
      assert {:error, :read_only} = Catalog.change(catalog, {:forget, rev}, 512)
      Catalog.fetch(catalog, binding, keys, 0)
    end

    assert {:ok, [%{"excerpt" => @decision}]} = ProjectMemory.Store.locked(c.dir, check, :pins)
    assert :ok = Episodes.forget(grant, rev)
    assert {:error, :stale} = ProjectMemory.Store.locked(c.dir, check, :pins)
    [batch] = Path.wildcard(Path.join(c.dir, "history/*.episode"))
    File.write!(batch, "broken")
    assert {:error, :invalid_episode_journal} = ProjectMemory.Store.locked(c.dir, check, :pins)
  end

  test "batch verification rechecks each prior reference and honors the per-source budget", c do
    command(c, ["enable"])
    {:ok, policy} = ProjectMemory.operator(c.dir)
    {:ok, grant} = ProjectMemory.grant(policy, :operator)

    pins =
      for n <- 1..9 do
        id = "row-#{n}"
        entry = Entry.new(:user, %{"text" => @decision}, id: id, seq: n)

        {:ok, _} =
          Episodes.put(grant, %{id: id}, [
            {"writer", entry, %{kind: :decision, excerpt: @decision}}
          ])

        {:ok, [pin]} = Episodes.search(grant, %{id: id})
        pin
      end

    pairs = Enum.map(pins, &Map.take(&1, ~w(key revision)))
    assert Episodes.verified(grant, pairs) == pins
    assert :ok = Episodes.forget(grant, hd(pins)["episode_revision"])

    denied = fn
      :read, %{"entry_id" => "row-2"} -> :deny
      a, p -> grant.authorize.(a, p)
    end

    assert Episodes.verified(%{grant | authorize: denied}, pairs) == Enum.drop(pins, 2)
    assert Episodes.verified(%{grant | max_bytes: 32}, pairs) == []
    assert Episodes.verified(%{grant | ready: fn -> false end}, pairs) == []
    assert Episodes.verified(grant, [hd(pairs) | pairs]) == []
  end

  test "only a reviewed current alias can lead to a quote, and the alias stays out of evidence",
       c do
    command(c, ["enable"])
    {writer, _} = start(c, [Scripted.complete("ok")])
    entry = say(writer, "Project decision: " <> @decision)
    key = "@" <> entry.id
    assert [] = command(c, ["search", "waybill template"])
    {reader, p} = start(c, [Scripted.complete("ok")])
    assert slash(reader, "alias project #{key} stale waybill template") =~ "changed"
    assert %{"key" => ^key} = command(c, ["alias", key, entry.id, "waybill template"])
    assert [%{"excerpt" => @decision}] = command(c, ["search", "waybill template"])
    assert %{"alias" => "waybill template"} = command(c, ["show", key])
    say(reader, "Which waybill template?")
    assert [quote] = injected(hd(Scripted.requests(p)))
    assert quote =~ @decision
    refute quote =~ "waybill"
    assert slash(reader, "alias project #{key} #{entry.id} dispatch receipt") =~ "alias"
    assert [] = command(c, ["search", "waybill template"])
    assert [%{"key" => ^key}] = command(c, ["search", "dispatch receipt"])
    assert slash(reader, "unalias project #{key} #{entry.id}") =~ "Removed"
    assert [] = command(c, ["search", "dispatch receipt"])
    command(c, ["alias", key, entry.id, "waybill template"])
    command(c, ["set", key, "Use A4.", "--if-entry", entry.id])
    assert [] = command(c, ["search", "waybill template"])
    refute Map.has_key?(command(c, ["show", key]), "alias")
  end

  defp configured(c) do
    File.write!(c.config, JSON.encode!(Map.put(Fixture.settings(), "capture", false)))
    %{c | runtime: Keyword.put(c.runtime, :memory_encoder, Fixture.factory(self()))}
  end

  test "configured search works once across the operator, slash and both authorized tools", c do
    command(c, ["enable"])
    command(c, ["set", "label.paper", @decision])
    {writer, _} = start(c, [Scripted.complete("ok")])
    source = say(writer, "Project decision: Use quartz for press exports.")
    GenServer.stop(writer)

    c = configured(c)

    assert %{
             "memory_search" => %{
               "mode" => "auto",
               "effective" => "words",
               "state" => "missing",
               "automatic" => "supported",
               "semantic" => "review_only",
               "model" => "fixture:local"
             }
           } =
             command(c, ["status"])

    refute_received {:document, _}
    assert [%{"entry_id" => id}] = command(c, ["search", "printing color"])
    assert id == source.id
    assert_receive {:document, docs}
    assert Enum.sort(docs) == ["Use quartz for press exports.", "label.paper " <> @decision]
    assert_receive {:query, ["printing color"]}

    script = [
      Scripted.complete("ok"),
      Scripted.tool_call("past", "episode_search", %{"query" => "printing color"}),
      Scripted.tool_call("key", "agent_memory", %{
        "lifetime" => "project",
        "action" => "search",
        "query" => "sheet dimensions"
      }),
      Scripted.complete("ok")
    ]

    {session, provider} = start(c, script, ~w(--permission-mode full_auto))
    assert slash(session, "status project") =~ "fixture:local"
    assert slash(session, "status project") =~ "semantic matches for local review"
    assert slash(session, "search project printing color") =~ "Use quartz"
    assert_receive {:query, ["printing color"]}
    assert slash(session, "search project sheet dimensions") =~ @decision
    assert_receive {:query, ["sheet dimensions"]}
    assert slash(session, "search project label.paper") =~ @decision
    assert slash(session, "search session sheet dimensions") =~ "No matching"
    say(session, "What printing color?")
    assert_received {:query, ["What printing color?"]}
    why = slash(session, "why")
    assert why =~ "0 bytes"
    assert why =~ "/agent-memory search project"
    refute why =~ "printing color"
    refute why =~ "quartz"
    refute_received {:query, _}
    assert [] = injected(hd(Scripted.requests(provider)))
    say(session, "Check the previous choices")
    assert_received {:query, ["Check the previous choices"]}
    [_, _, history, keys] = Scripted.requests(provider)
    assert input(history) =~ source.id
    refute input(history) =~ "Use quartz"
    assert input(keys) =~ @decision
    assert_received {:query, ["printing color"]}
    assert_received {:query, ["sheet dimensions"]}
    refute_received {:document, _}

    command(c, ["disable"])
    assert slash(session, "search project printing color") =~ "disabled"
    assert [] = command(c, ["search", "printing color"])
    assert [%{"entry_id" => ^id}] = command(c, ["search", "quartz"])
    refute_received {:query, _}
  end

  test "personal encoder choices never grant a new lifetime or start implicit searches elsewhere",
       c do
    c = configured(c)
    command(c, ["set", "paper", @decision])
    {original, _} = start(c, [])
    id = Session.id(original)
    GenServer.stop(original)
    assert [] == command(c, ["search", "sheet dimensions"])
    command(c, ["enable"])
    assert [] == command(c, ~w(search sheet dimensions --no-memory-search))

    for {flags, host} <- [
          {~w(--no-memory-search), :tui},
          {~w(--agent-memory session), :tui},
          {~w(--agent-memory project), :tui},
          {~w(--agent-memory off), :tui},
          {["--resume", id], :tui},
          {[], :run},
          {~w(--agent-memory project), :run}
        ] do
      {session, _} = start(c, [], flags, host)
      refute Enum.any?(Session.tools(session), &match?(%{controls: %{encoder: %{}}}, &1))
      GenServer.stop(session)
    end

    {override, _} = start(c, [], ~w(--memory-embedder other))
    tool = Enum.find(Session.tools(override), &(Tool.name(&1) == "agent_memory"))
    assert tool.search[:embedder].id == "local:11434:other"
    refute tool.controls[:encoder]
    GenServer.stop(override)
    refute_received {:query, _}
    refute_received {:document, _}
  end

  test "a replacement catalog, disabled tools and --config none leave no indexing job", c do
    c = configured(c)
    command(c, ["enable"])
    command(c, ["set", "label.paper", @decision])

    for settings <- [:none, :catalog, "project_memory", "agent_memory"] do
      config =
        if is_binary(settings),
          do: Map.put(Fixture.settings(), "disabled_extensions", [settings]),
          else: Fixture.settings()

      File.write!(c.config, JSON.encode!(config))

      ctx =
        case settings do
          :none -> %{c | config: "none"}
          :catalog -> %{c | runtime: Keyword.put(c.runtime, :tools, [])}
          _ -> c
        end

      {session, _} = start(ctx, [])
      refute "episode_search" in names(session)
      assert :none = Indexer.find(c.runtime[:supervisor], session)
      GenServer.stop(session)
    end

    refute_received {:document, _}
    assert :missing = Vectors.read(c.dir)
  end

  test "removing fetch from the final request withholds model queries from the encoder", c do
    c = configured(c)
    command(c, ["enable"])
    assert {:ok, policy} = ProjectMemory.operator(c.dir)
    assert {:ok, grant} = ProjectMemory.grant(policy, :operator, true)

    assert {:ok, _} =
             Episodes.put(grant, %{id: "withheld-press-color"}, [Fixture.source("Use quartz.")])

    c = %{c | runtime: Keyword.put(c.runtime, :extensions, [Narrow])}

    script = [
      Scripted.tool_call("history", "episode_search", %{"query" => "printing color"}),
      Scripted.complete("ok")
    ]

    {session, provider} = start(c, script, ~w(--permission-mode full_auto))
    assert_receive {:document, ["Use quartz."]}
    await_rows(c, 1)
    say(session, "Check my past decisions.")
    [request, result] = Scripted.requests(provider)
    refute Enum.any?(request.tools, &(Tool.name(&1) == "episode_fetch"))
    refute_received {:query, _}
    assert input(result) =~ "[Historical evidence withheld]"
    refute input(result) =~ "withheld-press-color"
  end

  test "search-only mode respects a narrowed catalog and never rewrites automatic matching", c do
    c = configured(c)
    config = put_in(Fixture.settings(), ["memory_search", "mode"], "search")
    File.write!(c.config, JSON.encode!(Map.put(config, "capture", false)))
    command(c, ["enable"])
    command(c, ["set", "label.paper", @decision])
    {session, provider} = start(c, [Scripted.complete("ok")])
    assert_receive {:document, ["label.paper " <> @decision]}
    await_rows(c, 1)

    assert %{"memory_search" => %{"mode" => "search", "automatic" => "words"}} =
             command(c, ["status"])

    assert slash(session, "search project sheet dimensions") =~ @decision
    assert_received {:query, ["sheet dimensions"]}
    say(session, "Which sheet dimensions?")
    assert [] = injected(hd(Scripted.requests(provider)))
    assert {:ok, _} = Session.disable_tools(session, ["episode_fetch"])
    assert slash(session, "status project") =~ "explicit words"
    assert slash(session, "search project sheet dimensions") =~ "word search"
    assert slash(session, "search project parcel") =~ @decision
    refute_received {:query, _}
  end

  test "operator JSON stays an array with a separate redacted fallback notice", c do
    c = configured(c)
    command(c, ["enable"])
    command(c, ["set", "letter", @decision])

    factory = fn _ ->
      {Embeddings.new("broken", fn _, _ -> raise "private text" end),
       fn -> {:error, :offline} end}
    end

    c = %{c | runtime: Keyword.put(c.runtime, :memory_encoder, factory)}

    warning =
      capture_io(:stderr, fn ->
        assert [%{"excerpt" => @decision}] = command(c, ["search", "parcel labels"])
      end)

    assert warning == "lmx: Using word search (unavailable).\n"

    assert "" =
             capture_io(:stderr, fn ->
               assert [%{"excerpt" => @decision}] =
                        command(c, ["search", "parcel", "--no-memory-search"])
             end)

    assert %{"memory_search" => %{"effective" => "words"}} =
             command(c, ["status", "--no-memory-search"])
  end

  test "an enrolled terminal indexes after commit and cancels work on exit without holding the store",
       c do
    c = configured(c)
    owner = self()

    factory = fn model ->
      {base, digest} = Fixture.factory(owner).(model)

      hold =
        Embeddings.new(base.id, fn intent, texts ->
          send(owner, {:encoding, self(), intent, texts})

          receive do
            :resume -> base.encode.(intent, texts)
          after
            :timer.minutes(1) -> {:error, :timeout}
          end
        end)

      {hold, digest}
    end

    c = %{c | runtime: Keyword.put(c.runtime, :memory_encoder, factory)}
    command(c, ["enable"])
    command(c, ["set", "paper", @decision])
    {session, p} = start(c, [Scripted.complete("ok"), Scripted.complete("ok")])
    assert_receive {:encoding, worker, :document, ["paper " <> @decision]}
    assert {:ok, indexer} = Indexer.find(c.runtime[:supervisor], session)
    ref = Process.monitor(indexer)
    text = slash(session, "search project parcel")
    assert text =~ @decision
    assert text =~ "word search"
    say(session, "Continue our work")
    assert injected(hd(Scripted.requests(p))) == []
    send(worker, :resume)
    assert_receive {:document, _}
    await_rows(c, 1)

    say(session, "Project decision: Use quartz for press exports.")
    assert_receive {:encoding, pending, :document, ["Use quartz for press exports."]}
    monitor = Process.monitor(pending)

    assert [%{"excerpt" => "Use quartz for press exports."}] =
             command(c, ~w(search quartz --no-memory-search))

    GenServer.stop(session)
    assert_receive {:DOWN, ^ref, :process, ^indexer, _}
    assert_receive {:DOWN, ^monitor, :process, ^pending, _}
    assert {:ok, %{rows: rows}} = Vectors.read(c.dir)
    assert map_size(rows) == 1

    {next, _} = start(c, [])
    assert_receive {:encoding, resumed, :document, ["Use quartz for press exports."]}
    send(resumed, :resume)
    await_rows(c, 2)
    GenServer.stop(next)
  end

  defp await_rows(c, count, attempts \\ 250)
  defp await_rows(_, _, 0), do: flunk("no complete vector index published")

  defp await_rows(c, count, attempts) do
    case Vectors.read(c.dir) do
      {:ok, %{rows: rows}} when map_size(rows) == count ->
        :ok

      _ ->
        Process.sleep(20)
        await_rows(c, count, attempts - 1)
    end
  end

  test "a configured encoder is available to deliberate searches only in enrolled sessions", c do
    command(c, ["enable"])
    {session, _} = start(c, [], ~w(--memory-embedder demo-local))
    search = Enum.find(Session.tools(session), &(Tool.name(&1) == "episode_search"))
    assert search.config.embedder.id == "local:11434:demo-local"

    assert capture_io(:stderr, fn ->
             assert {:error, 2} =
                      CLI.run(
                        ["agent-memory", "search", "sample", "--memory-embedder", "remote:cloud"],
                        c.runtime
                      )
           end) =~ "agent-memory"
  end

  test "explicit operator search encodes only the current approved project decision", c do
    command(c, ["enable"])
    {session, _} = start(c, [Scripted.complete("ok")])
    say(session, "Project decision: #{@decision}")
    [ref] = command(c, ["list"])
    key = ref["key"]
    corrected = command(c, ["set", key, "Use A4.", "--if-entry", ref["entry_id"]])
    command(c, ["alias", key, corrected["entry_id"], "internal alias"])

    owner = self()

    encoder =
      Embeddings.new("test", fn intent, texts ->
        send(owner, {intent, texts})
        {:ok, Enum.map(texts, fn _ -> [1, 0] end)}
      end)

    query = "shipping dimensions"
    assert [] = command(c, ["search", query])
    action = {:agent_memory_search, "project", query, [embedder: encoder, timeout_ms: 1000]}
    assert {:ok, json} = Command.manage({:project, c.dir}, action, :json)
    assert [%{"key" => ^key, "excerpt" => "Use A4."}] = JSON.decode!(json)
    assert_received {:query, [^query]}
    assert_received {:document, ["Use A4."]}
    command(c, ["forget", key, corrected["entry_id"]])
    assert {:ok, "[]"} = Command.manage({:project, c.dir}, action, :json)
    refute_received {:document, _}
  end

  test "disabling or re-enabling invalidates open readers and writers", c do
    command(c, ["enable"])
    assert {:ok, policy} = ProjectMemory.enrollment(c.dir)
    assert {:ok, writer} = ProjectMemory.grant(policy, :capture)
    source = Entry.new(:user, %{"text" => @decision})
    sources = [{"old", source, %{kind: :decision, excerpt: @decision}}]
    assert {:ok, _} = Episodes.put(writer, %{id: "label"}, sources)
    assert {:ok, reader} = ProjectMemory.grant(policy, :read)
    assert {:ok, [ref]} = Episodes.search(reader, %{id: "label"})
    assert {:error, :unauthorized} = Episodes.forget(reader, ref["episode_revision"])
    assert %{"enabled" => false} = command(c, ["disable"])
    assert {:error, :unauthorized} = Episodes.fetch(reader, [ref])
    command(c, ["enable"])
    assert {:error, :unauthorized} = Episodes.search(reader, %{id: "label"})
    assert {:error, :unauthorized} = Episodes.put(writer, %{id: "late"}, sources)
    assert {:ok, current} = ProjectMemory.enrollment(c.dir)
    assert {:ok, fresh} = ProjectMemory.grant(current, :read)
    assert {:error, :stale} = Episodes.fetch(fresh, [ref])
    assert {:ok, [_]} = Episodes.search(fresh, %{id: "label"})
  end

  test "status counts only current eligible decisions and never asks the model to embed", c do
    assert %{"enabled" => false, "memory_search" => %{"state" => "disabled"}} =
             command(c, ["status"])

    command(c, ["enable"])

    assert %{"memory_search" => %{"mode" => "off", "effective" => "words"}} =
             command(c, ["status"])

    command(c, ["set", "label.paper", @decision])
    command(c, ["set", "private", "An example password is not a public decision."])
    c = configured(c)

    assert %{
             "state" => "missing",
             "effective" => "words",
             "model" => "fixture:local",
             "eligible" => 1,
             "indexed" => 0,
             "pending" => 1
           } = command(c, ["status"])["memory_search"]

    refute_received {:document, _}
    refute_received {:query, _}
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert_received {:document, ["label.paper " <> @decision]}

    assert %{"state" => "ready", "effective" => "search", "indexed" => 1, "pending" => 0} =
             command(c, ["status"])["memory_search"]

    command(c, ["set", "other", "Use quartz for press exports."])

    assert %{"state" => "stale", "eligible" => 2, "indexed" => 1, "pending" => 1} =
             command(c, ["status"])["memory_search"]

    text =
      capture_io(fn ->
        assert :ok = CLI.run(["agent-memory", "--config", c.config, "status"], c.runtime)
      end)

    assert text =~ "1 of 2"
    assert text =~ "reindex"
    refute text =~ @decision
    refute text =~ "label.paper"
    refute text =~ c.dir
    refute text =~ "quartz"
    refute_received {:document, _}
    refute_received {:query, _}
    assert %{"reindexed" => 2} = command(c, ["reindex"])
    assert_received {:document, docs}
    assert Enum.sort(docs) == ["label.paper " <> @decision, "other Use quartz for press exports."]
    assert %{"reindexed" => 2} = command(c, ["reindex"])
    assert_received {:document, again}
    assert Enum.sort(again) == Enum.sort(docs)
  end

  test "changed model identity, unavailable metadata and damaged vectors have separate safe actions",
       c do
    c = configured(c)
    command(c, ["enable"])
    command(c, ["set", "paper", @decision])
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert_received {:document, [_]}
    path = Vectors.path(c.dir)
    published = File.read!(path)

    with_digest = fn result ->
      factory = fn model ->
        {encoder, _} = c.runtime[:memory_encoder].(model)
        {encoder, fn -> result end}
      end

      %{c | runtime: Keyword.put(c.runtime, :memory_encoder, factory)}
    end

    revised = with_digest.({:ok, Lemieux.Contract.sha256("new weights")})

    digest = Lemieux.Contract.sha256("new weights")

    assert %{
             "state" => "stale",
             "fallback" => "model_changed",
             "indexed" => 0,
             "model_digest" => ^digest
           } =
             command(revised, ["status"])["memory_search"]

    offline = with_digest.({:error, {:missing, c.dir, "private cause"}})
    status = command(offline, ["status"])

    assert %{"state" => "unavailable", "effective" => "words", "eligible" => 1} =
             status["memory_search"]

    refute inspect(status) =~ "private cause"
    refute inspect(status) =~ c.dir

    message =
      capture_io(:stderr, fn ->
        assert {:error, 1} =
                 CLI.run(["agent-memory", "reindex", "--config", c.config], offline.runtime)
      end)

    assert message =~ "local model"
    refute message =~ c.dir
    refute message =~ "private cause"
    assert File.read!(path) == published
    refute_received {:document, _}

    File.write!(path, "corrupt vector data")

    assert %{"state" => "invalid", "indexed" => 0, "pending" => 1} =
             command(c, ["status"])["memory_search"]

    assert File.read!(path) == "corrupt vector data"
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert {:ok, _} = Vectors.read(c.dir)
    assert %{"excerpt" => @decision} = command(c, ["show", "paper"])
    command(c, ["disable"])
    assert %{"state" => "disabled", "indexed" => 0} = command(c, ["status"])["memory_search"]
    assert %{"excerpt" => @decision} = command(c, ["show", "paper"])
    refute_received {:query, _}
  end

  test "manual repair runs off the screen, can be cancelled and leaves the previous generation searchable",
       c do
    c = configured(c)
    command(c, ["enable"])
    command(c, ["set", "paper", @decision])
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert_received {:document, [_]}
    saved = File.read!(Vectors.path(c.dir))
    owner = self()

    factory = fn model ->
      {base, digest} = Fixture.factory(owner).(model)

      held =
        Embeddings.new(base.id, fn
          :document, batch ->
            send(owner, {:rebuilding, self()})

            receive do
              :release -> base.encode.(:document, batch)
            after
              :timer.minutes(1) -> {:error, :timeout}
            end

          :query, batch ->
            base.encode.(:query, batch)
        end)

      {held, digest}
    end

    {s, p} = start(%{c | runtime: Keyword.put(c.runtime, :memory_encoder, factory)}, [])
    assert slash(s, "reindex cancel") =~ "No manual rebuild"
    task = Task.async(fn -> slash(s, "reindex") end)
    assert_receive {:rebuilding, worker}
    monitor = Process.monitor(worker)
    assert slash(s, "status project") =~ "indexing"

    assert %{"state" => "indexing", "effective" => "search", "indexed" => 1} =
             command(c, ["status"])["memory_search"]

    assert slash(s, "search project sheet dimensions") =~ @decision
    assert slash(s, "reindex") =~ "already running"
    assert slash(s, "reindex cancel") =~ "cancel"
    assert Task.await(task) =~ "cancel"
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    assert File.read!(Vectors.path(c.dir)) == saved
    assert %{"excerpt" => @decision} = command(c, ["show", "paper"])
    assert [] == Scripted.requests(p)
    GenServer.stop(s)
  end

  test "repair cannot widen a read-only or disabled terminal", c do
    c = configured(c)
    command(c, ["enable"])
    {reader, _} = start(c, [], ["--memory-access", "read-only"])
    assert slash(reader, "reindex") =~ "read-only"
    {plain, _} = start(c, [], ["--no-memory-search"])
    assert slash(plain, "reindex") =~ "configured local model"
    {enrolled, _} = start(c, [])
    command(c, ["disable"])
    assert slash(enrolled, "reindex") =~ "disabled"
    refute_received {:document, _}
    refute_received {:query, _}
  end

  test "why counts the dispatched payload and never reports an unmatched proposal as delivered",
       c do
    command(c, ["enable"])
    key = command(c, ["set", "labels.paper", @decision])
    {reader, provider} = start(c, [Scripted.complete("ok")])
    assert why(reader)["outcome"] == "not_requested"
    say(reader, "Parcel labels paper?")
    [request] = Scripted.requests(provider)

    [body] =
      for %{payload: %{"source" => "source_memory"} = payload} <- request.entries, do: payload

    expected = byte_size(JSON.encode!(%{"type" => "user", "payload" => body})) + 1

    assert %{
             "delivered" => true,
             "outcome" => "selected",
             "added_bytes" => ^expected,
             "sources" => [source]
           } = report = why(reader)

    assert report["why"] =~ "Delivered"
    assert source["key"] == "labels.paper"
    assert source["entry_id"] == key["entry_id"]
    refute JSON.encode!(report) =~ @decision
    refute JSON.encode!(report) =~ c.dir

    stale = %{
      "outcome" => "selected",
      "request_id" => "absent",
      "added_bytes" => 900,
      "sources" => [%{"path" => c.dir, "key" => "private"}]
    }

    put_receipt(reader, stale)

    assert %{"delivered" => false, "outcome" => "withheld", "added_bytes" => 0, "sources" => []} =
             why(reader)

    assert slash(reader, "why") =~ "0 bytes"
    refute slash(reader, "why") =~ "private"

    for {outcome, semantic, hint} <- [
          {"unauthorized", "skipped", "access"},
          {"ambiguous", "conflict", "compare"},
          {"timeout", nil, "deadline"},
          {"miss", "timeout", "timed out"},
          {"miss", "indexing", "status"},
          {"retry_withheld", nil, "retry"},
          {"unsupported", "skipped", "skipped"},
          {c.dir, @decision, "unavailable"}
        ] do
      put_receipt(reader, %{"outcome" => outcome, "semantic" => semantic})
      report = why(reader)
      assert report["why"] =~ hint
      refute report["delivered"]
      assert report["added_bytes"] == 0
      refute JSON.encode!(report) =~ @decision
      refute JSON.encode!(report) =~ c.dir
    end

    assert [^request] = Scripted.requests(provider)
  end

  test "a local suggestion must still name one approved active source, and never approves its own alias",
       c do
    command(c, ["enable"])
    {writer, _} = start(c, [Scripted.complete("ok")])
    entry = say(writer, "Project decision: " <> @decision)
    key = "@" <> entry.id
    row = command(c, ["show", key])
    c = configured(c)
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    {reader, p} = start(c, [])
    assert slash(reader, "suggestion") =~ "No current suggestion"
    put_suggestion(reader, row)
    assert why(reader)["semantic"] == "proposed"
    assert slash(reader, "why") =~ "/agent-memory suggestion"
    refute slash(reader, "why") =~ key
    refute slash(reader, "why") =~ @decision
    shown = slash(reader, "suggestion")
    assert shown =~ key
    assert shown =~ entry.id
    assert shown =~ @decision
    assert shown =~ "alias project"
    refute command(c, ["show", key])["alias"]
    assert slash(reader, "alias project #{key} #{entry.id} waybill size") =~ "Saved"
    assert slash(reader, "suggestion") =~ @decision
    assert slash(reader, "unalias project #{key} #{entry.id}") =~ "Removed"
    assert slash(reader, "replace project #{key} #{entry.id} Use A4 paper.") =~ "Saved"
    assert slash(reader, "suggestion") =~ "No current suggestion"
    assert slash(reader, "alias project #{key} #{entry.id} wrong alias") =~ "changed"
    replacement = command(c, ["show", key])
    refute replacement["alias"]
    put_suggestion(reader, replacement)
    assert slash(reader, "suggestion") =~ "Use A4 paper."
    assert slash(reader, "forget project #{key} #{replacement["entry_id"]}") =~ "Forgot"
    assert slash(reader, "suggestion") =~ "No current suggestion"

    command(c, ["set", "label", @decision])
    {:ok, active} = Storage.recall({:project, c.dir}, "label")
    put_suggestion(reader, active)
    assert slash(reader, "suggestion") =~ @decision
    refute slash(reader, "suggestion") =~ "alias project"
    command(c, ["disable"])
    command(c, ["enable"])
    assert slash(reader, "suggestion") =~ "disabled"
    refute slash(reader, "suggestion") =~ @decision
    assert slash(reader, "forget project label #{active["entry_id"]}") =~ "disabled"
    assert %{"excerpt" => @decision} = command(c, ["show", "label"])
    assert [] == Scripted.requests(p)
    refute_received {:query, _}
  end

  defp put_suggestion(session, row) do
    digest =
      Lemieux.Contract.sha256(
        JSON.encode!([row["entry_id"], row["source_revision"] || row["revision"]])
      )

    put_receipt(session, %{
      "outcome" => "review",
      "semantic" => "proposed",
      "proposal_sha256" => digest
    })
  end

  defp put_receipt(session, value) do
    ns = "continuity.recall"
    {:ok, doc} = Session.document(session, ns)
    assert {:ok, _} = Session.put_document(session, ns, doc.revision, value)
  end

  defp why(session) do
    {:ok, json} = Command.manage({:session, session}, {:agent_memory_why, "session"}, :json)
    JSON.decode!(json)
  end

  test "keyboard navigation on a narrow screen reaches status, why and cancel without running a prompt",
       c do
    alias Lemieux.TUI
    alias Lemieux.TUI.TestSupport, as: UI
    c = configured(c)
    command(c, ["enable"])
    command(c, ["set", "paper", @decision])
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert_received {:document, [_]}
    {s, p} = start(c, [])
    frame = %ExRatatui.Frame{width: 36, height: 16}
    screen = UI.tui(commands: [Command], session: s, test_mode: {36, 16})
    menu = UI.type(screen, "/agent-memory st")
    assert UI.suggestions(menu).items == ["status project", "status session"]
    assert length(TUI.render(menu, frame)) > 3
    selected = menu |> UI.press("down") |> UI.press("up") |> UI.press("tab")
    assert UI.typed(selected) == "/agent-memory status project"
    pending = UI.press(selected, "enter")
    assert_receive {:said, status} = response
    assert status =~ "1 of 1 indexed"
    refute status =~ c.dir
    refute status =~ @decision
    assert {:noreply, active} = TUI.handle_info(response, pending)
    assert UI.screen(active) =~ "1 of 1 indexed"
    assert [{%ExRatatui.Widgets.Paragraph{text: lines}, rect} | _] = TUI.render(active, frame)
    assert rect.width <= frame.width
    visible = Enum.map_join(lines, "\n", fn line -> Enum.map_join(line.spans, & &1.content) end)
    assert visible =~ "1 of 1 indexed"
    refute visible =~ @decision
    stage = UI.type(active, "/agent-memory rei")
    assert UI.suggestions(stage).items == ["reindex", "reindex cancel"]
    cancel = stage |> UI.press("down") |> UI.press("tab")
    assert UI.typed(cancel) == "/agent-memory reindex cancel"
    waiting = UI.press(cancel, "enter")
    assert_receive {:said, "No manual rebuild" <> _} = stopped
    assert {:noreply, next} = TUI.handle_info(stopped, waiting)
    next |> UI.type("/agent-memory wh") |> UI.press("enter")
    assert_receive {:said, "No recall attempted." <> _}
    refute_received {:document, _}
    refute_received {:query, _}
    assert [] == Scripted.requests(p)
    GenServer.stop(s)
  end

  test "a grant rotated between inspection and publication cannot approve a review in the new epoch",
       c do
    command(c, ["enable"])
    {writer, _} = start(c, [Scripted.complete("ok")])
    entry = say(writer, "Project decision: " <> @decision)
    history = "@" <> entry.id
    named = command(c, ["set", "paper", @decision])
    {:ok, policy} = ProjectMemory.enrollment(c.dir)
    command(c, ["disable"])
    command(c, ["enable"])

    actions = [
      {:agent_memory_alias, "project", history, entry.id, "press size"},
      {:agent_memory_show, "project", history},
      {:agent_memory_set, "project", history, "Use A4.", entry.id, nil},
      {:agent_memory_forget, "project", history, entry.id},
      {:agent_memory_set, "project", "paper", "Use A4.", named["entry_id"], nil},
      {:agent_memory_forget, "project", "paper", named["entry_id"]}
    ]

    for action <- actions do
      assert {:error, :unauthorized} = ProjectMemory.edit_current(policy, action)
    end

    assert %{"excerpt" => @decision} = record = command(c, ["show", history])
    refute record["alias"]
    assert %{"excerpt" => @decision} = command(c, ["show", "paper"])
  end

  test "rolling back auto to search, words and disable keeps the reviewed and withdrawn decisions",
       c do
    command(c, ["enable"])
    {writer, _} = start(c, [Scripted.complete("ok"), Scripted.complete("ok")])
    saved = say(writer, "Project decision: " <> @decision)
    retired = say(writer, "Project decision: Use quartz for press exports.")
    GenServer.stop(writer)
    key = "@" <> saved.id
    command(c, ["alias", key, saved.id, "dispatch stationery"])
    command(c, ["forget", "@" <> retired.id, retired.id])
    old = command(c, ["set", "previous", "Use sage."])
    command(c, ["forget", "previous", old["entry_id"]])

    c = configured(c)
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert_received {:document, [@decision]}
    {auto, _} = start(c, [])

    for mode <- ["search", "off"] do
      settings = put_in(Fixture.settings(), ["memory_search", "mode"], mode)
      File.write!(c.config, JSON.encode!(settings))
      assert slash(auto, "status project") =~ "explicit words"

      assert %{"memory_search" => %{"mode" => ^mode}, "history" => 1, "withdrawn" => 1} =
               command(c, ["status"])

      {s, p} = start(c, [Scripted.complete("ok")])
      say(s, "How should we paint the office?")
      assert [] = injected(hd(Scripted.requests(p)))
      assert slash(s, "search project dispatch stationery") =~ @decision
      if mode == "search", do: assert_received({:query, ["dispatch stationery"]})
      GenServer.stop(s)
      assert File.regular?(Vectors.path(c.dir))
      refute_received {:query, _}
      refute_received {:document, _}
    end

    command(c, ["disable"])
    assert :missing = Vectors.read(c.dir)
    assert %{"excerpt" => @decision, "alias" => "dispatch stationery"} = command(c, ["show", key])
    assert [] = command(c, ["search", "quartz"])

    assert %{"enabled" => false, "history" => 1, "history_used" => 2, "withdrawn" => 1} =
             command(c, ["status"])

    command(c, ["enable"])
    c = configured(c)
    assert %{"reindexed" => 1} = command(c, ["reindex"])
    assert_received {:document, [@decision]}
    assert %{"history" => 1, "history_used" => 2, "withdrawn" => 1} = command(c, ["status"])
  end

  test "status and repair errors do not echo arbitrary configuration names", c do
    File.write!(
      c.config,
      JSON.encode!(%{
        "version" => 1,
        "memory_search" => %{
          "provider" => "ollama",
          (c.dir <> "/private-name") => "private value"
        }
      })
    )

    for verb <- ["status", "reindex"] do
      error =
        capture_io(:stderr, fn ->
          assert {:error, 1} = CLI.run(["agent-memory", "--config", c.config, verb], c.runtime)
        end)

      assert error =~ "config"
      refute error =~ "private-name"
      refute error =~ c.dir
      refute error =~ "private value"
    end
  end
end
