defmodule Lemieux.Conversation.DispatchTest do
  @moduledoc """
  The effects both front ends perform the same way, performed against a real
  session by a host that only records what it was asked to do.

  The host here is the smallest thing that satisfies `Lemieux.Conversation.Dispatch.t/0`:
  its state is a conversation plus a list of calls, newest first. Work that
  may block is run inline by default, and one test hands
  over a recorder instead to check the TUI's shape, where the answer comes
  back later through `answer/3`.
  """

  use ExUnit.Case, async: true

  import LemieuxTest.SessionFixtures, only: [start_session: 2, start_session: 3]

  alias Lemieux.Checkpoint
  alias Lemieux.Conversation
  alias Lemieux.Conversation.Command.Builtin
  alias Lemieux.Conversation.Command.Deny
  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Environment.Local
  alias Lemieux.Eval.Attach
  alias Lemieux.Eval.Sandbox
  alias Lemieux.Extensions.Delegation
  alias Lemieux.Extensions.Verify
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Subagent.Delegate, as: SubagentTool
  alias Lemieux.TUITest.{Echo, Wave}
  alias LemieuxTest.Paths
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir

  defmodule Ledger do
    @moduledoc false

    def anchors(%{entries: entries}), do: Enum.map(entries, & &1.id)

    def capture(submission, opts) do
      send(Keyword.fetch!(opts, :test), {:captured, submission})
      {:ok, %{id: "fb-1"}}
    end

    def harvest(%{id: id}, _opts), do: {:ok, ["opportunity-for-#{id}"]}
  end

  setup {SessionFixtures, :runtime}

  # One answered turn, so there is a transcript to copy, clear and anchor to.
  defp answered(context) do
    {session, provider} = start_session(context, [Scripted.complete("hi back")])
    :ok = Session.prompt(session, "hello")
    SessionFixtures.await_stop(session)

    {session, provider}
  end

  defp acc, do: %{conversation: Conversation.new(model: "test:model"), calls: []}

  defp record(acc, call), do: %{acc | calls: [call | acc.calls]}

  defp calls(acc), do: Enum.reverse(acc.calls)

  defp said(acc), do: for({:say, text} <- calls(acc), do: text)

  # Built on every use rather than once, because the callbacks that run work
  # inline need a host to hand the answer to, and that host is this one.
  defp host(session, opts \\ []) do
    test = self()

    Dispatch.new(
      [
        session: session,
        id: session && Session.id(session),
        say: fn acc, text -> record(acc, {:say, text}) end,
        write: fn acc, text -> record(acc, {:write, text}) end,
        fold: fn acc, event -> fold(acc, event, session, opts) end,
        run:
          Keyword.get(opts, :run, fn acc, work ->
            Dispatch.answer(acc, host(session, opts), work.())
          end),
        react: fn acc, reaction -> record(acc, {:react, reaction}) end,
        clipboard:
          Keyword.get(opts, :clipboard, fn text ->
            send(test, {:clipboard, text})
            :ok
          end),
        discovered: Keyword.get(opts, :discovered, []),
        feedback: Ledger,
        feedback_opts: [test: test]
      ] ++
        Keyword.take(opts, [
          :commands,
          :result,
          :environment,
          :cwd,
          :permissions,
          :checkpoints,
          :export_dir,
          :personal_dir
        ])
    )
  end

  test "a structured command answer keeps the plain host contract and a deferred fallback" do
    plain = host(nil)
    rich = host(nil, result: fn acc, value, hint -> record(acc, {:result, value, hint}) end)
    text = "verify on · run the check"
    assert Dispatch.said(plain, text, "On", "run the check") == {:said, text}
    assert calls(Dispatch.say(acc(), plain, text, "On")) == [{:say, text}]

    reply = Dispatch.said(rich, text, "On", "run the check")
    assert calls(Dispatch.answer(acc(), rich, reply)) == [{:result, "On", "run the check"}]
    assert calls(Dispatch.answer(acc(), plain, reply)) == [{:say, text}]
    assert calls(Dispatch.say(acc(), rich, text, "On")) == [{:result, "On", nil}]
  end

  # What every real host does with an answer: fold it through the conversation
  # and perform what comes back, through the same dispatcher.
  defp fold(acc, event, session, opts) do
    {conversation, effects} = Conversation.event(acc.conversation, event)
    acc = record(%{acc | conversation: conversation}, {:fold, event})

    Enum.reduce(effects, acc, &Dispatch.perform(&2, host(session, opts), &1))
  end

  # A host that does not run work, only keeps it — the TUI's shape, where a
  # task runs it and the answer arrives later as a message.
  defp deferring(session, opts \\ []) do
    host(session, [run: fn acc, work -> record(acc, {:run, work}) end] ++ opts)
  end

  defp deferred(acc) do
    case Enum.find(calls(acc), &match?({:run, _work}, &1)) do
      {:run, work} -> work.()
      nil -> flunk("no work was handed to the host")
    end
  end

  defp held_turn(context, following \\ []) do
    owner = self()

    hold = fn _request ->
      send(owner, {:turn, self()})

      receive do
        :release -> [{:done, :stop}]
      after
        60_000 -> raise "turn was not released"
      end
    end

    {session, _provider} = start_session(context, [hold | following])
    :ok = Session.prompt(session, "take your time")
    assert_receive {:turn, turn}
    {session, turn}
  end

  describe "text" do
    test "say and write go to the host's own callbacks", context do
      {session, _provider} = start_session(context, [])

      acc =
        acc()
        |> Dispatch.perform(host(session), {:say, "a line"})
        |> Dispatch.perform(host(session), {:write, "a frag"})

      assert calls(acc) == [{:say, "a line"}, {:write, "a frag"}]
    end

    test "what a terminal does with :ready, :idle and a question is the host's business",
         context do
      {session, _provider} = start_session(context, [])
      before = acc()

      for effect <- [:ready, :idle, {:asked, %{call_id: "q", question: "?"}}] do
        assert Dispatch.perform(before, host(session), effect) == before
      end
    end
  end

  describe "the turn" do
    test "a prompt reaches the session and the host hears that a turn started", context do
      {session, provider} = start_session(context, [Scripted.complete("hi back")])

      acc = Dispatch.perform(acc(), host(session), {:prompt, "hello"})

      assert calls(acc) == [{:react, :turn_started}]
      SessionFixtures.await_stop(session)
      assert [request] = Scripted.requests(provider)

      assert for(entry <- request.entries, entry.type == :user, do: entry.payload["text"]) == [
               "hello"
             ]
    end

    test "a steer reaches the running turn and the host hears that it landed", context do
      {session, turn} = held_turn(context, [[{:done, :stop}]])

      acc = Dispatch.perform(acc(), host(session), {:steer, "faster"})

      assert calls(acc) == [{:react, :steered}]
      assert Session.info(session).queued_steers == ["faster"]
      send(turn, :release)

      # To the end of the turn: one that outlived the test lost its scripted
      # provider mid-request, and logged the crash where nothing captured it.
      SessionFixtures.await_stop(session)
    end

    test "cancel stops the turn without a word of its own", context do
      {session, _turn} = held_turn(context)

      acc = Dispatch.perform(acc(), host(session), :cancel)

      assert calls(acc) == []
      id = Session.id(session)
      assert_receive {:lemieux, ^id, {:finished, :cancelled}}
    end

    test "an accepted retry is a turn starting; a refused one is only a line", context do
      {session, _provider} = start_session(context, [])

      refused = Dispatch.perform(acc(), host(session), :retry)

      assert said(refused) == ["nothing failed, so there is nothing to retry"]
      refute {:react, :turn_started} in calls(refused)

      accepted = Dispatch.answer(acc(), host(session), {:retry_result, :ok})

      assert accepted.conversation.busy?
      assert {:react, :turn_started} in calls(accepted)
    end
  end

  describe "work that may block" do
    test "compaction is run and its answer folded back through the conversation", context do
      {session, _provider} = start_session(context, [])

      acc = Dispatch.perform(acc(), host(session), :compact)

      assert {:fold, {:compaction_result, {:error, :nothing_to_do}}} in calls(acc)
      assert said(acc) == ["nothing worth summarising yet"]
    end

    test "a host that defers the work gets the same answer later", context do
      {session, _provider} = start_session(context, [])

      started = Dispatch.perform(acc(), deferring(session), :compact)
      assert said(started) == []

      answer = deferred(started)
      assert {:compaction_result, {:error, :nothing_to_do}} = answer

      done = Dispatch.answer(started, deferring(session), answer)
      assert said(done) == ["nothing worth summarising yet"]
    end

    test "refresh answers through the same path", context do
      {session, _provider} = start_session(context, [])

      acc = Dispatch.perform(acc(), host(session), :refresh)

      assert said(acc) == ["every attached file is current"]
    end

    test "reflecting marks the conversation busy before the model is asked", context do
      {session, _provider} = start_session(context, [Scripted.complete("Consider a test.")])

      acc = Dispatch.perform(acc(), deferring(session), {:reflect, :assessment})

      assert acc.conversation.busy?
      assert {:fold, {:reflection_started, :assessment}} in calls(acc)
      assert {:react, {:reflecting, :assessment}} in calls(acc)
      assert deferred(acc) == {:reflection_result, :ok}

      # The reflection runs on as a turn of its own; see the steer test above.
      id = Session.id(session)
      assert_receive {:lemieux, ^id, {:finished, _reason}}
    end
  end

  describe "model, provider and effort" do
    test "a model switch is reported to the host, and a refused one to the person", context do
      {session, _provider} = start_session(context, [])

      switched = Dispatch.perform(acc(), host(session), {:set_model, "test:other"})
      assert calls(switched) == [{:react, {:model_set, "test:other"}}]
    end

    test "a switch the session refuses is said, not reacted to", context do
      {session, turn} = held_turn(context)

      refused = Dispatch.perform(acc(), host(session), {:set_model, "test:other"})

      assert [line] = said(refused)
      assert line =~ "could not switch model"
      refute Enum.any?(calls(refused), &match?({:react, _}, &1))
      send(turn, :release)

      SessionFixtures.await_stop(session)
    end

    test "a provider is normalised for session and discovered models", context do
      {session, _provider} = start_session(context, [])
      known = Dispatch.perform(acc(), host(session), {:set_provider, " TEST "})
      assert [{:react, {:provider_set, "test:" <> _model}}] = calls(known)

      acc =
        Dispatch.perform(
          acc(),
          host(session, discovered: ["ghost:local"]),
          {:set_provider, " GHOST "}
        )

      assert calls(acc) == [{:react, {:provider_set, "ghost:local"}}]
    end

    test "a provider the session cannot reach falls back to what the host discovered",
         context do
      {session, _provider} = start_session(context, [])

      unknown = Dispatch.perform(acc(), host(session), {:set_provider, "ghost"})

      assert said(unknown) == [
               "could not switch provider: ghost has no available models for this session"
             ]

      found =
        Dispatch.perform(
          acc(),
          host(session, discovered: ["other:model", "ghost:local"]),
          {:set_provider, "ghost"}
        )

      assert calls(found) == [{:react, {:provider_set, "ghost:local"}}]
    end

    test "an unsupported reasoning effort is explained", context do
      {session, _provider} = start_session(context, [])

      acc = Dispatch.perform(acc(), host(session), {:set_reasoning_effort, "extreme"})

      assert [line] = said(acc)
      assert line =~ "could not set reasoning effort"
    end
  end

  describe "tools and MCP" do
    test "the tool listing goes to the host's catalog and to the conversation", context do
      {session, _provider} = start_session(context, [])

      acc = Dispatch.perform(acc(), host(session), :tools_status)

      assert [
               {:react, {:tool_statuses, statuses}},
               {:fold, {:tools_status, statuses}},
               {:say, listing}
             ] =
               calls(acc)

      assert Enum.any?(statuses, &(&1.name == "read"))
      assert listing =~ "read · local · enabled"
    end

    test "changing tool access tells the host its catalog is stale", context do
      {session, _provider} = start_session(context, [])

      changed = Dispatch.perform(acc(), host(session), {:disable_tools, ["read"]})
      assert calls(changed) == [{:react, :tools_changed}]

      refused = Dispatch.perform(acc(), host(session), {:enable_tools, ["ghost"]})
      assert [line] = said(refused)
      assert line =~ "could not change tools"
    end

    test "the MCP listing goes to the host's catalog and to the conversation", context do
      {session, _provider} = start_session(context, [])

      acc = Dispatch.perform(acc(), host(session), :mcp_status)

      assert {:react, {:mcp_statuses, []}} in calls(acc)
      assert said(acc) == ["no MCP servers configured · /mcp add PATH"]
    end

    test "an MCP change is announced to the host, run, and its failure reported", context do
      {session, _provider} = start_session(context, [])
      missing = Path.join(context.tmp_dir, "no-such-servers.json")

      acc = Dispatch.perform(acc(), host(session), {:mcp_add, missing})

      assert List.first(calls(acc)) == {:react, {:mcp_started, "add"}}
      assert [line] = said(acc)
      assert line =~ "MCP:"
      refute Enum.any?(calls(acc), &match?({:react, {:mcp_statuses, _}}, &1))
    end

    test "an MCP import keeps the existing success event for text hosts", context do
      {session, _provider} = start_session(context, [])
      path = Path.join(context.tmp_dir, "empty.json")
      File.write!(path, ~s({"mcpServers":{}}))

      imported = Dispatch.perform(acc(), host(session), {:mcp_add, path})

      assert {:fold, {:mcp_result, "add", :ok}} in calls(imported)
      assert {:react, {:mcp_statuses, []}} in calls(imported)
      assert "MCP add complete" in said(imported)
    end

    test "a successful MCP change is followed by a fresh listing for the host and the person",
         context do
      {session, _provider} = start_session(context, [])
      statuses = [%{name: "github", transport: :stdio, tool_count: 3}]

      acc = Dispatch.answer(acc(), host(session), {:mcp_result, "add", :ok, statuses})

      assert calls(acc) == [
               {:fold, {:mcp_result, "add", :ok}},
               {:say, "MCP add complete"},
               {:react, {:mcp_statuses, statuses}},
               {:react, :tools_changed},
               {:fold, {:mcp_status, statuses}},
               {:say, "github · stdio · 3 tools"}
             ]
    end
  end

  describe "feedback" do
    test "anchors are read from the session and handed back as an answer", context do
      {session, _provider} = answered(context)

      acc = Dispatch.perform(acc(), deferring(session), :feedback)

      assert {:feedback_anchors, anchors} = deferred(acc)
      assert [_ | _] = anchors
      assert anchors == Enum.map(Session.snapshot(session).entries, & &1.id)
    end

    test "a submission is written under this session's id", context do
      {session, _provider} = start_session(context, [])
      id = Session.id(session)

      acc = Dispatch.perform(acc(), deferring(session), {:feedback, %{raw_text: "slower"}})

      assert deferred(acc) == {:feedback_result, {:ok, "fb-1"}}
      assert_receive {:captured, %{raw_text: "slower", session_id: ^id}}
    end

    test "mining reads the snapshot now and harvests later", context do
      {session, _provider} = start_session(context, [])
      id = Session.id(session)

      acc = Dispatch.perform(acc(), deferring(session), :mine_opportunities)
      GenServer.stop(session)
      assert deferred(acc) == {:opportunities_result, {:ok, ["opportunity-for-#{id}"]}}
    end
  end

  describe "copy" do
    test "the latest answer goes to the host's clipboard", context do
      {session, _provider} = answered(context)

      acc = Dispatch.perform(acc(), host(session), :copy)

      assert_receive {:clipboard, "hi back"}
      assert said(acc) == ["copied the latest agent response"]
    end

    test "nothing to copy, and no clipboard to copy to, are both said", context do
      {session, _provider} = start_session(context, [])

      assert said(Dispatch.perform(acc(), host(session), :copy)) == ["no agent response to copy"]
      assert said(Dispatch.perform(acc(), host(nil), :copy)) == ["no agent response to copy"]

      {answered, _provider} = answered(context)
      unsupported = host(answered, clipboard: fn _text -> {:error, :unsupported_transport} end)

      assert said(Dispatch.perform(acc(), unsupported, :copy)) ==
               ["clipboard copy is unavailable for this terminal transport"]

      broken = host(answered, clipboard: fn _text -> {:error, :closed} end)

      assert said(Dispatch.perform(acc(), broken, :copy)) ==
               ["could not copy the latest agent response: :closed"]
    end
  end

  describe "attaching" do
    test "with no target it offers rather than picks", context do
      {session, _provider} = start_session(context, [])

      acc = Dispatch.perform(acc(), host(session, commands: Builtin.elixir()), {:attach, nil})

      assert said(acc) == [Attach.offer()]
    end

    # Reached through the session's own evaluation node, which the session
    # itself knows nothing about: only the runtime it is mounted in.
    test "detaching goes back to the session's own node", context do
      {session, _provider} = start_session(context, [])

      # Point the sandbox at this VM so the test starts attached without
      # booting a peer or connecting to an external node.
      id = Session.id(session)

      name =
        {:via, Registry, {Lemieux.Supervisor.registry(context.runtime), {:elixir_sandbox, id}}}

      sandbox = start_supervised!({Sandbox, name: name, session_id: id, boot: false})
      target = node()
      assert {:ok, ^target} = GenServer.call(sandbox, {:attached, target})
      assert Lemieux.Eval.attached(session) == target

      acc = Dispatch.perform(acc(), host(session, commands: Builtin.elixir()), :detach)

      assert said(acc) == ["back on this session's own node"]
      assert Lemieux.Eval.attached(session) == nil
    end

    # `/attach` belongs to the Elixir tooling: a host that did not offer it
    # does not perform it.
    test "are not performed by a host whose registry does not offer them", context do
      {session, _provider} = start_session(context, [])

      assert calls(Dispatch.perform(acc(), host(session), {:attach, nil})) == []
    end
  end

  describe "a tool call waiting for approval" do
    defp parked(context) do
      script = [
        Scripted.tool_call("t1", "echo", %{"say" => "hello"}),
        Scripted.complete("done")
      ]

      {session, provider} =
        start_session(context, script,
          tools: [Echo],
          hooks: [before_tool_call: fn _call, _context -> :pending end]
        )

      :ok = Session.prompt(session, "use the tool")
      id = Session.id(session)
      assert_receive {:lemieux, ^id, {:tool_approval, _call}}

      {session, provider, id}
    end

    test "approving runs it, and the session's answer is folded back", context do
      {session, provider, id} = parked(context)

      acc = Dispatch.perform(acc(), host(session), {:approve, "t1"})

      assert_receive {:lemieux, ^id, {:finished, :stop}}

      assert %{"output" => "echo: hello", "error" => false} =
               SessionFixtures.tool_result(provider)

      assert {:fold, {:approval_result, "t1", :ok}} in calls(acc)
      assert said(acc) == []
    end

    test "denying refuses it, and the reason is what the model reads", context do
      {session, provider, id} = parked(context)

      Dispatch.perform(acc(), host(session), {:deny, "t1", "not on my watch"})

      assert_receive {:lemieux, ^id, {:finished, :stop}}
      assert %{"output" => output, "error" => true} = SessionFixtures.tool_result(provider)
      assert output =~ "not on my watch"
    end

    test "denying without a reason gives the model the stock one", context do
      {session, provider, id} = parked(context)

      Dispatch.perform(acc(), host(session), {:deny, "t1", nil})

      assert_receive {:lemieux, ^id, {:finished, :stop}}
      assert %{"output" => output, "error" => true} = SessionFixtures.tool_result(provider)
      assert output =~ Deny.default_reason()
    end

    test "a call nobody is holding is said, not believed approved", context do
      {session, _provider, id} = parked(context)

      acc = Dispatch.perform(acc(), host(session), {:approve, "nope"})

      assert said(acc) == [
               "nope is not waiting any more · it was answered elsewhere, or timed out"
             ]

      assert [%{call_id: "t1", kind: :approval}] = Session.snapshot(session).pending
      SessionFixtures.cancel_turn(session, id)
    end
  end

  describe "a host's own command" do
    test "is performed through the dispatcher when the host passes its registry", context do
      {session, _provider} = start_session(context, [])
      conversation = Conversation.new(model: "test:model", commands: [Wave])
      acc = %{acc() | conversation: conversation}

      acc =
        Dispatch.perform(acc, host(session, commands: conversation.commands), {:wave, "alice"})

      assert said(acc) == ["waved at alice"]
    end

    test "is left alone by a dispatcher that was not given it", context do
      {session, _provider} = start_session(context, [])

      assert calls(Dispatch.perform(acc(), host(session), {:wave, "alice"})) == []
    end

    test "the dispatcher's default registry is the built-ins" do
      host = Dispatch.new(say: & &1, write: & &1, fold: & &1, run: & &1, react: & &1)

      assert host.commands == Builtin.all()
    end
  end

  describe "a person's own command" do
    test "runs in the session's working directory and is held for the next message",
         context do
      {session, _provider} = start_session(context, [])

      acc = Dispatch.perform(acc(), host(session, cwd: context.tmp_dir), {:shell, "pwd"})

      assert [shown, "  · shared with your next message"] = said(acc)
      assert shown =~ "$ pwd\n"
      assert shown =~ Path.basename(context.tmp_dir)
      assert shown =~ "(exit 0)"
      assert [note] = acc.conversation.pending_context
      assert note =~ "You did not run it"
    end

    # The side door this closes: a session that withholds credentials from its
    # tools must withhold them from the person's `!` too.
    test "runs under the session environment's credential policy", context do
      {session, _provider} = start_session(context, [])
      name = "LMX_DISPATCH_TEST_TOKEN_#{System.unique_integer([:positive])}"
      System.put_env(name, "secret-value")
      on_exit(fn -> System.delete_env(name) end)

      environment = Local.new(credentials: {:scrub, []})

      acc =
        Dispatch.perform(
          acc(),
          host(session, cwd: context.tmp_dir, environment: environment),
          {:shell, "printenv #{name} || echo withheld"}
        )

      [shown | _rest] = said(acc)
      assert String.ends_with?(shown, "\nwithheld\n(exit 0)")
      refute shown =~ "secret-value"
    end
  end

  describe "/diff" do
    defp git!(dir, args) do
      {_output, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    end

    # Beside the session's own store, which writes into `tmp_dir`: its files
    # would otherwise be the repository's untracked ones.
    test "shows the working tree's changes and untracked files", context do
      dir = Paths.directory!(context.tmp_dir, "repo")
      git!(dir, ["init", "-q"])
      git!(dir, ["config", "user.email", "test@example.com"])
      git!(dir, ["config", "user.name", "Test"])
      File.write!(Path.join(dir, "a.txt"), "one\n")
      git!(dir, ["add", "a.txt"])
      git!(dir, ["commit", "-q", "-m", "first"])
      File.write!(Path.join(dir, "a.txt"), "two\n")
      File.write!(Path.join(dir, "new.txt"), "fresh\n")

      {session, _provider} = start_session(context, [])
      acc = Dispatch.perform(acc(), host(session, cwd: dir), :diff)

      [text] = said(acc)
      assert text =~ "changes since the last commit"
      assert text =~ "-one"
      assert text =~ "+two"
      assert text =~ "untracked:\n  new.txt"
    end

    # Outside the checkout this suite runs in: `tmp_dir` is inside it, and git
    # answers for the nearest repository above a directory.
    test "in a repository with no commit yet, and outside one", context do
      {session, _provider} = start_session(context, [])
      plain = Path.join(System.tmp_dir!(), "lmx-diff-#{System.unique_integer([:positive])}")
      File.mkdir_p!(plain)
      on_exit(fn -> File.rm_rf(plain) end)

      assert said(Dispatch.perform(acc(), host(session, cwd: plain), :diff)) == [
               "not a git repository · /diff shows a git working tree's changes"
             ]

      fresh = Paths.directory!(context.tmp_dir, "fresh")
      git!(fresh, ["init", "-q"])

      assert said(Dispatch.perform(acc(), host(session, cwd: fresh), :diff)) == [
               "no changes in the working tree"
             ]
    end
  end

  describe "/export" do
    test "writes the conversation as Markdown and names the file", context do
      {session, _provider} = answered(context)
      exports = Path.join(context.tmp_dir, "exports")

      acc = Dispatch.perform(acc(), host(session, export_dir: exports), {:export, nil})

      assert ["exported this conversation to " <> path] = said(acc)
      assert Path.dirname(path) == exports
      markdown = File.read!(path)
      assert markdown =~ "## You\n\nhello"
      assert markdown =~ "## lmx\n\nhi back"
    end

    test "never replaces an existing file", context do
      {session, _provider} = answered(context)
      target = Paths.file!(context.tmp_dir, "notes.md", "mine")

      acc = Dispatch.perform(acc(), host(session, cwd: context.tmp_dir), {:export, "notes.md"})

      assert [line] = said(acc)
      assert line =~ "already exists"
      assert File.read!(target) == "mine"
    end
  end

  describe "/doctor" do
    test "reports the session, permissions, checkpoints and the machine", context do
      {session, _provider} = start_session(context, [])

      [report] = said(Dispatch.perform(acc(), host(session), :doctor))

      assert report =~ "lmx doctor"
      assert report =~ "test:model"
      assert report =~ "permissions  off"
      assert report =~ "checkpoints  off"
      assert report =~ "platform"
    end
  end

  describe "/permissions" do
    alias Lemieux.Extensions.Permissions

    test "without a policy, says how to turn one on", context do
      {session, _provider} = start_session(context, [])

      [line] = said(Dispatch.perform(acc(), host(session), :permissions_status))
      assert line =~ "permissions are off"
    end

    test "switches the handle's mode and remembers rules", context do
      {session, _provider} = start_session(context, [])
      store = Path.join(context.tmp_dir, "permissions.json")
      {:ok, handle} = Permissions.new(mode: :ask, store: store)
      host = host(session, permissions: handle)

      assert ["permissions: accept edits, from the next tool call · commands are not sandboxed"] =
               said(Dispatch.perform(acc(), host, {:set_permission_mode, "accept_edits"}))

      assert Permissions.mode(handle) == :accept_edits

      Dispatch.perform(acc(), host, {:remember_permission, "Bash(mix test:*)"})
      assert "Bash(mix test:*)" in Permissions.remembered(handle)

      [status] = said(Dispatch.perform(acc(), host, :permissions_status))
      assert status =~ "[accept-edits]"
      assert status =~ "Bash(mix test:*)"

      Dispatch.perform(acc(), host, {:forget_permission, "Bash(mix test:*)"})
      refute "Bash(mix test:*)" in Permissions.remembered(handle)

      assert [refused] = said(Dispatch.perform(acc(), host, {:set_permission_mode, "sideways"}))
      assert refused =~ "usage: /permissions"
    end
  end

  describe "/undo" do
    test "without checkpoints, says there is nothing to put back", context do
      {session, _provider} = start_session(context, [])

      [line] = said(Dispatch.perform(acc(), host(session), {:undo, false}))
      assert line =~ "no checkpoints are recorded"
    end

    test "puts back what the agent changed and tells the model", context do
      {session, _provider} = start_session(context, [])
      id = Session.id(session)
      store = Path.join(context.tmp_dir, "checkpoints")
      work = Paths.directory!(context.tmp_dir, "work")
      file = Paths.file!(work, "a.txt", "before\n")

      checkpoint = %{cwd: work, session_id: id}
      {:ok, _turn} = Checkpoint.begin_turn(store, id)
      :ok = Checkpoint.capture(store, checkpoint, "a.txt")
      File.write!(file, "after\n")
      :ok = Checkpoint.record_after(store, checkpoint, "a.txt")

      acc = Dispatch.perform(acc(), host(session, checkpoints: store, cwd: work), {:undo, false})

      assert File.read!(file) == "before\n"
      assert [line] = said(acc)
      assert line =~ "undid turn 1"
      assert line =~ "restored a.txt"
      assert [note] = acc.conversation.pending_context
      assert note =~ "The person undid your file changes"

      again = Dispatch.perform(acc(), host(session, checkpoints: store), {:undo, false})
      assert [nothing] = said(again)
      assert nothing =~ "nothing to undo"
    end
  end

  describe "/verify and /delegate" do
    test "a session the verify extension shaped switches it and says how it stands", context do
      {:ok, harness} =
        Lemieux.Harness.assemble(Lemieux.Harness.new(), [
          {Verify, command: "true"}
        ])

      {session, _provider} = start_session(context, [], harness: harness)

      assert ["verify off · the agent's edits are not checked automatically"] =
               said(Dispatch.perform(acc(), host(session), {:set_verify, false}))

      assert ["verify: off · nothing checked yet"] =
               said(Dispatch.perform(acc(), host(session), :verify_status))

      [report] = said(Dispatch.perform(acc(), host(session), :doctor))
      assert report =~ "extensions   Verify"
    end

    test "disabled by configuration is still off before the first session toggle", context do
      {:ok, harness} = Lemieux.Harness.assemble(Lemieux.Harness.new(), [{Verify, enabled: false}])
      {session, _provider} = start_session(context, [], harness: harness)

      assert ["verify: off · nothing checked yet"] =
               said(Dispatch.perform(acc(), host(session), :verify_status))
    end

    test "browser build and evidence stay visible after a turn with no edits", context do
      {:ok, harness} =
        Lemieux.Harness.assemble(Lemieux.Harness.new(), [
          {Verify, command: "true"}
        ])

      {session, _} = start_session(context, [], harness: harness)
      namespace = Verify.namespace()
      {:ok, doc} = Session.document(session, namespace)

      last = %{
        "command" => "browser shipping",
        "status" => "passed",
        "browser" => %{
          "build" => "Blood/1",
          "artifacts" => [%{"locator" => "/private/trace.json"}]
        }
      }

      {:ok, updated} = Session.put_document(session, namespace, doc.revision, %{"last" => last})
      [line] = said(Dispatch.perform(acc(), host(session), :verify_status))
      assert line =~ "browser shipping passed"
      assert line =~ "Blood/1"
      assert line =~ "/private/trace.json"
      skipped = %{"last" => %{"status" => "skipped", "reason" => "no edits"}}
      assert {:ok, _} = Session.put_document(session, namespace, updated.revision, skipped)
      [summary] = said(Dispatch.perform(acc(), host(session), :verify_status))
      assert summary =~ "no edits"
      assert summary =~ "Last browser check"
      assert summary =~ "/private/trace.json"
    end

    test "a session without the verify extension says so", context do
      {session, _provider} = start_session(context, [])

      [line] = said(Dispatch.perform(acc(), host(session), {:set_verify, true}))
      assert line =~ "verify is not part of this session"
    end

    defmodule Delegate do
      @moduledoc false
      @behaviour Lemieux.Tool

      @impl Lemieux.Tool
      def name, do: "delegate"
      @impl Lemieux.Tool
      def description, do: "Stands in for delegation."
      @impl Lemieux.Tool
      def schema, do: %{"type" => "object", "properties" => %{}}
      @impl Lemieux.Tool
      def run(_args, _context), do: {:ok, "done"}
    end

    test "/delegate switches the delegate tool", context do
      {session, _provider} = start_session(context, [], tools: [Echo, Delegate])

      off = Dispatch.perform(acc(), host(session), {:set_delegate, false})
      assert "subagents off" in said(off)
      assert {:react, :tools_changed} in calls(off)
      refute delegate_enabled?(session)

      on = Dispatch.perform(acc(), host(session), {:set_delegate, true})
      assert "subagents on" in said(on)
      assert delegate_enabled?(session)
    end

    defp delegate_enabled?(session),
      do: Enum.find(Session.tool_status(session), &(&1.name == "delegate")).enabled?

    test "the subagents command switches the tool under its lmx name", context do
      tool =
        SubagentTool.new([Delegation.repository_scout("test:model", false)],
          name: "subagents",
          max_cost_usd: 1.0,
          snapshot: %{"version" => 1}
        )

      {session, _provider} = start_session(context, [], tools: [Echo, tool])

      for enabled? <- [false, true] do
        result = Dispatch.perform(acc(), host(session), {:set_delegate, enabled?})
        assert if(enabled?, do: "subagents on", else: "subagents off") in said(result)

        assert Enum.find(Session.tool_status(session), &(&1.name == "subagents")).enabled? ==
                 enabled?
      end
    end

    test "a session with no delegate tool says so rather than enabling nothing", context do
      {session, _provider} = start_session(context, [], tools: [Echo])

      [line] = said(Dispatch.perform(acc(), host(session), {:set_delegate, true}))
      assert line =~ "no subagents tool"
    end
  end

  describe "/init and /memory" do
    test "/init sends the AGENTS.md brief as a turn", context do
      {session, provider} = start_session(context, [Scripted.complete("I wrote it")])

      acc = Dispatch.perform(acc(), host(session, cwd: context.tmp_dir), :init)

      assert Enum.any?(said(acc), &(&1 =~ "asking the agent to write"))
      assert {:react, :turn_started} in calls(acc)
      assert acc.conversation.busy?

      SessionFixtures.await_stop(session)
      assert [request] = Scripted.requests(provider)

      assert [brief] =
               for(entry <- request.entries, entry.type == :user, do: entry.payload["text"])

      assert brief =~ "Write it to AGENTS.md at the repository root"
      assert brief =~ "Do not commit it"
    end

    test "/memory appends to the personal file and tells this session now", context do
      {session, _provider} = start_session(context, [])
      personal = Path.join(context.tmp_dir, "home")

      acc =
        Dispatch.perform(
          acc(),
          host(session, personal_dir: personal),
          {:memory, :personal, "we use tabs"}
        )

      assert File.read!(Path.join(personal, "MEMORY.md")) =~ "we use tabs"
      assert [line] = said(acc)
      assert line =~ "remembered in"
      assert [note] = acc.conversation.pending_context
      assert note =~ "we use tabs"
    end
  end

  describe "MCP" do
    test "the listing is fetched as work, not on the host's own process", context do
      {session, _provider} = start_session(context, [])

      acc = Dispatch.perform(acc(), deferring(session), :mcp_status)
      assert {:mcp_listing, []} = deferred(acc)
    end

    test "a session with no servers has no prompts", context do
      {session, _provider} = start_session(context, [])

      assert ["no connected MCP server offers prompts"] =
               said(Dispatch.perform(acc(), host(session), :mcp_prompts))
    end

    test "a prompt no server offers says so", context do
      {session, _provider} = start_session(context, [])

      [line] = said(Dispatch.perform(acc(), host(session), {:mcp_prompt, "mcp__x__y", ""}))
      assert line =~ "no connected MCP server offers this prompt"
    end
  end
end
