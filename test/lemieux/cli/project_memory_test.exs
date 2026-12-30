defmodule Lemieux.CLI.ProjectMemoryTest do
  # Run alone while capturing enrollment errors on the VM’s shared stderr.
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  import LemieuxTest.ContinuityFixtures,
    only: [say: 2, input: 1, injected: 1, requests_after: 3, last_request_after: 3]

  import LemieuxTest.ProjectMemoryFixtures

  alias Lemieux.Agent.Team
  alias Lemieux.CLI
  alias Lemieux.CLI.AgentMemory
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.Conversation.Command.AgentMemory, as: Command
  alias Lemieux.Entry
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.Continuity
  alias Lemieux.Memory.Episodes
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tool
  alias LemieuxTest.ProjectMemoryFixtures.Narrow
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @decision "For parcel labels use letter paper."

  setup {LemieuxTest.ProjectMemoryFixtures, :project}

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

  test "team mail in the same turn preserves the audit of an actual check", c do
    settings = %{
      "version" => 1,
      "capture" => false,
      "disabled_extensions" => ["environment_context"]
    }

    File.write!(c.config, JSON.encode!(settings))
    command(c, ["enable"])
    c = %{c | runtime: Keyword.put(c.runtime, :extensions, [Checks])}
    worker = Scripted.new([Scripted.complete("A teammate's report")])

    before_check = fn request ->
      {:ok, lead} = Lemieux.session(c.runtime[:supervisor], request.context.agent_id)
      attrs = %{"action" => "spawn", "name" => "qa", "task" => "Check a related issue"}
      {:ok, _} = Team.command(lead, attrs, providers: %{"researcher" => worker})
      {:ok, _} = Team.command(lead, %{"action" => "wait"})
      Scripted.tool_call("check", "bash", %{"command" => "mix test"})
    end

    {session, provider} =
      start(c, [before_check, Scripted.complete("OK")], ~w(--team --permission-mode full_auto))

    say(session, "Verify this change")
    assert [_, checked] = Scripted.requests(provider)
    assert List.last(checked.entries).payload["source"] == "team"

    assert [%{type: :user}, %{type: :tool_result, payload: %{"name" => "bash"}}] =
             Session.audited_input_entries(session)

    assert :ok = Team.stop(session)
    GenServer.stop(session)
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

  @tag :disk_transcript
  test "an opt-out on resume withholds the original, quoted answer and saved project source", c do
    command(c, ["enable"])
    {first, _} = start(c, [Scripted.complete(@decision)])
    say(first, "Remember for this project: " <> @decision)
    id = SessionFixtures.stop_and_return_id(first)
    [entry] = command(c, ["list"])
    assert entry["session_id"] == id
    command(c, ["disable"])
    {second, p} = start(c, [Scripted.complete("ok")], ["--resume", id])
    refute "episode_search" in names(second)
    [request] = requests_after(second, p, "Parcel labels paper?")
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
    request = last_request_after(session, p, "Finish up")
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
    assert injected(last_request_after(session, p, "Parcel labels paper?")) == []
    for _ <- 1..3, do: say(session, String.duplicate("Continue editing. ", 120))
    assert {:ok, _} = Session.compact(session)
    assert [quote] = injected(last_request_after(session, p, "Parcel labels paper?"))
    assert quote =~ @decision
    assert {:ok, _} = Session.clear(session)
    refute input(last_request_after(session, p, "Parcel labels paper?")) =~ @decision
  end

  test "operator keys and enrolled sources share one planner, and the model cannot expand a project grant",
       c do
    command(c, ["enable"])
    key = command(c, ["set", "labels.paper", @decision])
    {reader, p} = start(c, [Scripted.complete(@decision), Scripted.complete("ok")])
    assert [initial] = requests_after(reader, p, "Parcel labels paper?")
    assert [quote] = injected(initial)
    assert quote =~ @decision
    assert slash(reader, "why") =~ "labels.paper"
    assert slash(reader, "why") =~ "project key"
    tool = Enum.find(Session.tools(reader), &is_struct(&1, Lemieux.Extensions.AgentMemory.Tool))
    assert Lemieux.Extensions.AgentMemory.Tool.durable(tool).access == :read_only
    command(c, ["forget", "labels.paper", key["entry_id"]])
    refute input(last_request_after(reader, p, "Parcel labels paper?")) =~ @decision
  end

  test "a visible project decision can block an older key without being inserted again", c do
    command(c, ["enable"])
    {session, provider} = start(c, List.duplicate(Scripted.complete("ok"), 3))
    say(session, "Project decision: " <> @decision)
    old = "Use A4 paper for parcel labels."
    command(c, ["set", "paper.size", old])
    current = last_request_after(session, provider, "Parcel labels paper?")
    assert [] == injected(current)
    assert input(current) =~ @decision
    refute input(current) =~ old

    assert {:ok, _} = Session.clear(session)
    after_clear = last_request_after(session, provider, "Parcel labels paper?")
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

    assert [first] = requests_after(reader, provider, "Parcel labels paper?")
    assert [] == injected(first)
    assert slash(reader, "why") =~ "conflict"
    assert slash(reader, "why") =~ "search project"
    results = command(c, ["search", "parcel labels"])
    assert Enum.sort(Enum.map(results, & &1["excerpt"])) == Enum.sort([@decision, other])

    assert [explicit] = injected(last_request_after(reader, provider, "paper.size"))
    assert explicit =~ other
    command(c, ["forget", "paper.size", key["entry_id"]])
    assert [current] = injected(last_request_after(reader, provider, "Parcel labels paper?"))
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
    assert [request] = requests_after(reader, provider, "Parcel labels paper?")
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
    assert [request] = requests_after(reader, provider, "Parcel labels paper?")
    assert [] == injected(request)
  end

  @tag :disk_transcript
  test "one project grant survives restart, a correction and a withdrawal in another terminal",
       c do
    {old, _} = start(c, [Scripted.complete("ok")])
    refute "episode_search" in names(old)
    say(old, "Project decision: Before enrollment use narrow paper for parcel labels.")
    id = SessionFixtures.stop_and_return_id(old)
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
    writer = SessionFixtures.stop_and_return_id(first)
    assert [ref] = command(c, ["list"])
    assert ref["entry_id"] == source.id
    assert ref["session_id"] == writer
    refute Map.has_key?(ref, "excerpt")
    key = ref["key"]
    assert %{"excerpt" => @decision} = command(c, ["show", key])
    assert [%{"excerpt" => @decision}] = command(c, ["search", "parcel labels"])

    {reader, provider} =
      start(c, [Scripted.complete(@decision), Scripted.complete("ok"), Scripted.complete("ok")])

    assert [initial] = requests_after(reader, provider, "Parcel labels paper?")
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
    after_correction = last_request_after(reader, provider, "Parcel labels paper?")
    assert input(after_correction) =~ update
    refute input(after_correction) =~ @decision
    assert %{"forgotten" => ^key} = command(c, ["forget", key, corrected["entry_id"]])
    last = last_request_after(reader, provider, "Parcel labels paper?")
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

    other = LemieuxTest.Paths.git_root!(c.tmp_dir, "other")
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
      JSON.encode!(%{
        "version" => 1,
        "capture" => false,
        "disabled_extensions" => ["project_memory"]
      })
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
    for bytes <- [512, 4096], do: assert_budget(c, bytes, [], 150)

    assert {:ok, _} = ProjectMemory.configure(c.dir, true)
    assert_budget(c, 512, [], 500)
    assert_budget(c, 4096, ~w(--memory-timeout-ms 75), 75)
  end

  defp assert_budget(c, bytes, flags, timeout) do
    args = ["--config", c.config, "--memory-max-bytes", to_string(bytes) | flags]
    assert {:ok, opt} = Options.parse(args, command: :tui)

    assert {:ok, {Continuity, opts}} =
             AgentMemory.spec(opt, [], %{cwd: c.work, new?: true}, false)

    assert {:ok,
            %{
              max_bytes: ^bytes,
              timeout_ms: ^timeout,
              agent_memory: %{max_bytes: ^bytes, timeout_ms: ^timeout}
            }} = Continuity.init(opts)
  end

  test "a narrower final tool offer prevents new project capture", c do
    command(c, ["enable"])
    c = %{c | runtime: Keyword.put(c.runtime, :extensions, [Narrow])}
    {writer, p} = start(c, [Scripted.complete("ok")])
    [request] = requests_after(writer, p, "Project decision: " <> @decision)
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
end
