defmodule Lemieux.TUI.UpdatesTest do
  use ExUnit.Case, async: true
  alias Lemieux.TUI
  alias Lemieux.TUI.Notices
  alias Lemieux.TUI.QuestionFlow
  alias Lemieux.TUI.Submission
  alias Lemieux.TUI.Updates

  # Update notices are news about lmx, so they go to the notice box rather
  # than the transcript; the newest is the one a step just said.
  defp newest_notice(state), do: state |> Notices.items() |> List.last()

  test "startup and session changes arm one recurring check, without overlapping work" do
    owner = self()
    tasks = start_supervised!(Task.Supervisor)

    host = %{
      tasks: tasks,
      auto?: false,
      check?: true,
      check: fn ->
        send(owner, {:checking, self()})

        receive do
          :finish -> :current
        end
      end
    }

    state =
      TUI.new(test_mode: {80, 24}, id: "checks", model: "test:model", updates: host)
      |> Updates.start()

    assert_receive :check_update
    assert {token, timer} = state.status.update.timer
    assert Process.read_timer(timer) in 1..3_600_000
    {:noreply, checking} = TUI.handle_info(:check_update, state)
    assert_receive {:checking, task}
    {:noreply, periodic} = TUI.handle_info({:update_check, token}, checking)
    assert periodic.status.update.task == checking.status.update.task
    refute_receive {:checking, _}, 20
    send(task, :finish)
    ready = await_result(periodic)
    assert {next_token, next_timer} = ready.status.update.timer
    refute next_token == token
    {:noreply, polling} = TUI.handle_info({:update_check, next_token}, ready)
    refute Process.read_timer(next_timer)
    assert_receive {:checking, next_task}
    send(next_task, :finish)
    ref = polling.status.update.task.ref
    assert_receive {^ref, result}
    state = Updates.result(polling, result)
    assert {_, active_timer} = state.status.update.timer
    assert Process.read_timer(active_timer) in 1..3_600_000
    restarted = Updates.start(state)
    assert_receive :check_update
    refute Process.read_timer(active_timer)
    assert {:noreply, ^restarted} = TUI.handle_info({:update_check, token}, restarted)
    Updates.stop(restarted)
  end

  test "periodic notices are deduplicated and disabled checks create no timer" do
    tasks = start_supervised!(Task.Supervisor)

    host = %{
      tasks: tasks,
      auto?: false,
      check?: true,
      check: fn -> {:ok, %{"version" => "0.2.0"}} end
    }

    state = TUI.new(test_mode: {80, 24}, id: "notices", model: "test:model", updates: host)
    first = check_result(state)
    second = check_result(first)
    assert [%{kind: :info, text: "Lemieux v0.2.0 is available · /update"}] = Notices.items(first)
    assert Notices.items(second) == Notices.items(first)
    assert second.lines == first.lines
    assert second.status.update.phase == :available

    disabled =
      TUI.new(
        test_mode: {80, 24},
        id: "off",
        model: "test:model",
        updates: Map.put(host, :check?, false)
      )
      |> Updates.start()

    assert disabled.status.update.timer == nil
    refute_receive :check_update, 20
    assert Updates.request(disabled).status.update.phase == :check
  end

  defp check_result(state), do: state |> Updates.check() |> await_result()

  defp await_result(checking) do
    ref = checking.status.update.task.ref
    assert_receive {^ref, result}
    assert {:noreply, checked} = TUI.handle_info({ref, result}, checking)
    checked
  end

  test "staging completes during a turn, but activation waits for idle and pauses input" do
    caller = self()
    tasks = start_supervised!(Task.Supervisor)

    host = %{
      tasks: tasks,
      auto?: true,
      check: fn -> {:ok, %{"version" => "0.2.0"}} end,
      stage: fn info -> {:ok, %{version: info["version"]}} end,
      apply: fn staged, app ->
        send(caller, {:activated, staged, app})
        {:ok, :restart}
      end
    }

    state = TUI.new(test_mode: {80, 24}, id: "update", model: "test:model", updates: host)
    state = put_in(state.conversation.busy?, true)
    {:noreply, state} = TUI.handle_info(:check_update, state)
    state = state |> await_result() |> await_result()
    assert state.status.update.phase == :staged
    refute_receive {:activated, _, _}
    state = put_in(state.conversation.busy?, false)
    {:noreply, state} = TUI.handle_info(:update_idle, state)
    assert state.status.update.phase == :apply

    assert {:noreply, state} =
             TUI.handle_event(%ExRatatui.Event.Paste{content: "new prompt"}, state)

    assert state.status.update.interacted?
    assert ExRatatui.textarea_get_value(state.input) == ""

    assert_receive {:activated, %{version: "0.2.0"}, app}
    assert app == self()
    state = await_result(state)
    assert state.status.update.phase == :restart
    assert %{kind: :info, text: notice} = newest_notice(state)
    assert notice =~ "restart lmx"
  end

  test "hosts can decline installation, and an opt-out waits for /update" do
    state = TUI.new(test_mode: {80, 24}, id: "source", model: "test:model") |> Updates.request()
    assert %{kind: :warning, text: notice} = newest_notice(state)
    assert notice =~ "does not provide update installation callbacks"
    tasks = start_supervised!(Task.Supervisor)

    host = %{
      tasks: tasks,
      auto?: false,
      check: fn -> {:ok, %{"version" => "0.2.0"}} end,
      stage: fn _ -> {:error, :offline} end,
      apply: fn _, _ -> flunk("must not activate") end
    }

    state =
      TUI.new(test_mode: {80, 24}, id: "manual", model: "test:model", updates: host)
      |> Updates.check()

    ref = state.status.update.task.ref
    assert_receive {^ref, result}
    state = Updates.result(state, result)
    assert state.status.update.phase == :available
    assert state.status.update.task == nil
    state = state |> Updates.request() |> await_result()
    assert state.status.update.phase == :idle
    assert %{kind: :error, text: notice} = newest_notice(state)
    assert notice =~ "could not be completed"
  end

  test "restart reminders survive resume, offline checks and later release checks" do
    tasks = start_supervised!(Task.Supervisor)
    host = %{tasks: tasks, auto?: false, check?: true, check: fn -> :current end}
    state = TUI.new(test_mode: {80, 24}, id: "restart", model: "test:model", updates: host)
    state = put_in(state.status.update.phase, :apply)
    state = put_in(state.status.update.pending, %{info: %{"version" => "0.2.0"}})
    state = Updates.result(state, {:ok, :restart})
    assert {_, timer} = state.status.update.timer
    assert Process.read_timer(timer) in 1..3_600_000
    restarted = Updates.start(Notices.dismiss(state))
    assert_receive :check_update
    assert Enum.any?(Notices.items(restarted), &(&1.text =~ "restart"))
    checked = check_result(restarted)
    assert checked.status.update.phase == :restart
    assert checked.status.update.installed == "0.2.0"
    checking = Updates.check(checked)
    ref = checking.status.update.task.ref
    assert_receive {^ref, _}
    checked = Updates.result(checking, {:error, :offline})
    assert checked.status.update.phase == :restart
    checking = Updates.check(checked)
    ref = checking.status.update.task.ref
    assert_receive {^ref, _}
    newer = Updates.result(checking, {:ok, %{"version" => "0.3.0"}})
    assert newer.status.update.phase == :available
    assert newer.status.update.pending["version"] == "0.3.0"
    Updates.stop(newer)
  end

  test "invalid callback results and a failed rollback produce honest notices" do
    tasks = start_supervised!(Task.Supervisor)
    host = %{tasks: tasks, auto?: false, check: fn -> {:ok, :invalid} end}

    checked =
      TUI.new(test_mode: {80, 24}, id: "invalid", model: "test:model", updates: host)
      |> check_result()

    assert checked.status.update.phase == :idle
    applying = put_in(checked.status.update.phase, :apply)
    failed = Updates.result(applying, {:error, {:rollback_failed, :example}})
    assert %{kind: :error, text: notice} = newest_notice(failed)
    assert notice =~ "restart"
    refute notice =~ "session is still open"
  end

  test "an unverified release is said once per version, again on request, and never staged" do
    tasks = start_supervised!(Task.Supervisor)
    owner = self()

    host = %{
      tasks: tasks,
      auto?: true,
      check?: true,
      check: fn -> {:unverified, "0.2.0", :signature_invalid} end,
      stage: fn _ -> send(owner, :staged) end,
      apply: fn _, _ -> send(owner, :applied) end,
      unverified_notice: fn version, reason -> "v#{version} was not installed (#{reason})" end
    }

    first =
      TUI.new(test_mode: {80, 24}, id: "unverified", model: "test:model", updates: host)
      |> check_result()

    assert [%{kind: :warning, text: "v0.2.0 was not installed (signature_invalid)"}] =
             Notices.items(first)

    assert %{phase: :idle, task: nil, pending: nil} = first.status.update
    second = check_result(Notices.dismiss(first))
    assert Notices.items(second) == []

    requested = Updates.request(second)
    assert requested.status.update.phase == :check
    answered = await_result(requested)
    assert [%{kind: :warning, text: "v0.2.0 was not installed" <> _}] = Notices.items(answered)
    refute_received :staged
    refute_received :applied

    # A newer version is news even unasked, and a host without its own wording
    # still says that nothing was installed.
    generic = %{host | check: fn -> {:unverified, "0.3.0", :signature_missing} end}

    newer =
      put_in(answered.status.update.host, Map.delete(generic, :unverified_notice))
      |> Notices.dismiss()
      |> check_result()

    assert [%{kind: :warning, text: notice}] = Notices.items(newer)
    assert notice =~ "v0.3.0"
    assert notice =~ "not installed"
  end

  test "a changed verdict about one release is news: verifying later is announced, failing again warns" do
    tasks = start_supervised!(Task.Supervisor)
    owner = self()

    host = %{
      tasks: tasks,
      auto?: false,
      check?: true,
      check: fn -> {:unverified, "0.2.0", :signature_missing} end,
      stage: fn _ -> send(owner, :staged) end,
      apply: fn _, _ -> send(owner, :applied) end,
      unverified_notice: fn version, reason -> "v#{version} not verified (#{reason})" end
    }

    unsigned =
      TUI.new(test_mode: {80, 24}, id: "verdicts", model: "test:model", updates: host)
      |> check_result()

    assert [%{kind: :warning, text: "v0.2.0 not verified (signature_missing)"}] =
             Notices.items(unsigned)

    assert unsigned |> Notices.dismiss() |> check_result() |> Notices.items() == []

    # The signature is published: with automatic installation off, this
    # notice is the only way anybody hears about the update.
    signed = put_in(unsigned.status.update.host.check, fn -> {:ok, %{"version" => "0.2.0"}} end)
    available = signed |> Notices.dismiss() |> check_result()

    assert [%{kind: :info, text: "Lemieux v0.2.0 is available · /update"}] =
             Notices.items(available)

    assert available.status.update.phase == :available
    assert available |> Notices.dismiss() |> check_result() |> Notices.items() == []

    tampered =
      put_in(available.status.update.host.check, fn ->
        {:unverified, "0.2.0", :signature_invalid}
      end)

    warned = tampered |> Notices.dismiss() |> check_result()

    assert [%{kind: :warning, text: "v0.2.0 not verified (signature_invalid)"}] =
             Notices.items(warned)

    assert %{phase: :idle, pending: nil} = warned.status.update
    refute_received :staged
    refute_received :applied
  end

  test "a host's error wording can defer to the default notice" do
    tasks = start_supervised!(Task.Supervisor)

    host = %{
      tasks: tasks,
      auto?: false,
      check: fn -> {:ok, %{"version" => "0.2.0"}} end,
      stage: fn info -> {:error, info["reason"]} end,
      apply: fn _, _ -> flunk("must not activate") end,
      error_notice: fn
        :signature_invalid -> "The signature did not verify."
        _other -> nil
      end
    }

    state = TUI.new(test_mode: {80, 24}, id: "errors", model: "test:model", updates: host)

    for {reason, expected} <- [
          signature_invalid: "The signature did not verify.",
          download_failed: "The update could not be completed · /update to retry."
        ] do
      staging =
        state
        |> put_in([Access.key!(:status), :update, :phase], :available)
        |> put_in([Access.key!(:status), :update, :pending], %{
          "version" => "0.2.0",
          "reason" => reason
        })
        |> Updates.request()

      failed = await_result(staging)
      assert %{kind: :error, text: text} = newest_notice(failed)
      assert String.starts_with?(text, expected)
      assert failed.status.update.phase == :idle
    end
  end

  defp restart_screen(id, host) do
    TUI.new(test_mode: {80, 24}, id: id, session: self(), model: "test:model", updates: host)
  end

  defp config_host(tasks) do
    owner = self()

    %{
      tasks: tasks,
      auto?: false,
      config_status: fn ^owner -> :pending end,
      check: fn -> send(owner, :unexpected_check) end,
      restart: fn receipt ->
        send(owner, {:prepared, receipt})
        :ok
      end
    }
  end

  test "config alone bypasses checks, including a stalled automatic check" do
    host = config_host(start_supervised!(Task.Supervisor))
    state = restart_screen("current", host)
    state = put_in(state.references.cwd, "/my work")
    assert Updates.request(state).status.update.phase == :restarting
    assert_receive {:prepared, %{id: "current", cwd: "/my work"}}
    assert_receive :restart_update
    refute_received :unexpected_check

    owner = self()

    hold = fn ->
      send(owner, {:checking, self()})

      receive do
        :finish -> :current
      end
    end

    checking = restart_screen("exact", %{host | check: hold}) |> Updates.check()
    assert_receive {:checking, pid}
    ref = Process.monitor(pid)
    assert Updates.request(checking).status.update.phase == :restarting
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    assert_receive {:prepared, %{id: "exact"}}
    assert_receive :restart_update
  end

  test "already installed software can restart while a periodic check is stalled" do
    owner = self()

    host = %{
      config_host(start_supervised!(Task.Supervisor))
      | config_status: fn ^owner -> :current end,
        check: fn ->
          send(owner, {:checking, self()})

          receive do
            :finish -> :current
          end
        end
    }

    checking =
      restart_screen("installed", host)
      |> put_in([Access.key!(:status), :update, :phase], :check)
      |> Updates.result({:installed, "2.0.0"})
      |> Updates.check()

    assert_receive {:checking, pid}
    ref = Process.monitor(pid)
    assert Updates.request(checking).status.update.phase == :restarting
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    assert_receive {:prepared, %{id: "installed"}}
    assert_receive :restart_update
  end

  test "one explicit request handles a verified release and pending config after either activation" do
    tasks = start_supervised!(Task.Supervisor)
    owner = self()

    for kind <- [:hot, :restart] do
      host =
        Map.merge(config_host(tasks), %{
          stage: fn info -> {:ok, %{info: info}} end,
          apply: fn %{info: %{"version" => "2.0.0"}}, ^owner ->
            send(owner, {:applied, kind})
            {:ok, kind}
          end
        })

      offered =
        restart_screen("both", host)
        |> put_in([Access.key!(:status), :update, :phase], :check)
        |> Updates.result({:ok, %{"version" => "2.0.0"}})

      assert offered.status.update.phase == :available
      applied = offered |> Updates.request() |> await_result() |> await_result()
      assert applied.status.update.phase == :restarting
      assert_receive {:applied, ^kind}
      assert_receive {:prepared, %{id: "both"}}
      assert_receive :restart_update
      refute_received {:prepared, _}
      refute_received :unexpected_check
    end
  end

  test "the combined request cannot restart past a new draft, changed file or session switch" do
    host = config_host(start_supervised!(Task.Supervisor))

    stage =
      restart_screen("installing", host)
      |> put_in([Access.key!(:status), :update, :phase], :stage)

    stage = Updates.request(stage)
    assert stage.status.update.restart_session == self()
    applying = put_in(stage.status.update.phase, :apply)
    switched = %{applying | id: "other", session: host.tasks}
    assert Updates.result(switched, {:ok, :restart}).status.update.phase == :restart

    invalid =
      put_in(applying.status.update.host.config_status, fn _ -> {:error, :invalid_config} end)

    assert Updates.result(invalid, {:ok, :restart}).status.update.phase == :restart
    reverted = put_in(applying.status.update.host.config_status, fn _ -> :current end)
    assert Updates.result(reverted, {:ok, :hot}).status.update.phase == :idle

    browsing = put_in(applying.history.draft, "hidden by history")
    deferred = Updates.result(browsing, {:ok, :restart})
    assert deferred.status.update.phase == :restart
    assert newest_notice(deferred).text =~ "draft"

    :ok = ExRatatui.textarea_set_value(applying.input, "new work")
    guarded = Updates.result(applying, {:ok, :restart})
    assert guarded.status.update.phase == :restart
    assert newest_notice(guarded).text =~ "draft"
    assert ExRatatui.textarea_get_value(guarded.input) == "new work"
    refute_received {:prepared, _}
    refute_received :restart_update
  end

  test "pending config with installed software shares one restart, guarded by live work and drafts" do
    host = config_host(start_supervised!(Task.Supervisor))
    state = restart_screen("combined", host)
    state = put_in(state.status.update.phase, :restart)
    state = put_in(state.status.update.installed, "2.0.0")

    for held <- [
          put_in(state.history.queued, ["later"]),
          put_in(state.conversation.busy?, true),
          put_in(state.resume.busy?, true),
          put_in(state.turn.compacting, %{}),
          put_in(state.session_view[:tasks], %{rows: [%{running?: true, watching?: false}]}),
          put_in(state.history[:dispatch], %{waiting: true}),
          put_in(state.status.update.host.config_status, fn _ -> {:error, :invalid_config} end)
        ] do
      assert Updates.request(held).status.update.phase == :restart
    end

    :ok = ExRatatui.textarea_set_value(state.input, "keep me")
    assert Updates.request(state).status.update.phase == :restart

    assert {:noreply, queued} =
             state
             |> put_in([Access.key!(:history), :queued], ["/update"])
             |> Submission.continue_queued()

    assert queued.status.update.phase == :restart
    assert ExRatatui.textarea_get_value(queued.input) == "keep me"
    refute_received {:prepared, _}
    :ok = ExRatatui.textarea_set_value(state.input, "")
    assert Updates.request(state).status.update.phase == :restarting
    assert_receive {:prepared, %{id: "combined"}}
    assert_receive :restart_update
    refute_received {:prepared, _}
    refute_received :unexpected_check
  end

  test "a pristine screen automatically restarts an installed update, but interaction opts out" do
    caller = self()

    host = %{
      auto?: true,
      restart: fn receipt ->
        send(caller, {:restart, receipt})
        :ok
      end
    }

    fresh = restart_screen("fresh", host)

    fresh = put_in(fresh.status.update.phase, :apply)
    fresh = put_in(fresh.status.update.pending, %{info: %{"version" => "0.2.0"}})

    restarted = Updates.result(fresh, {:ok, :restart})
    assert_receive {:restart, %{id: "fresh"}}
    assert_receive :restart_update
    assert restarted.status.update.phase == :restarting

    used = Updates.interact(fresh, %ExRatatui.Event.Paste{content: "draft"})
    installed = Updates.result(used, {:ok, :restart})
    assert installed.status.update.phase == :restart
    refute_received {:restart, _}
    manual = Updates.request(installed)
    assert manual.status.update.phase == :restarting
    assert_receive {:restart, %{id: "fresh"}}
    assert_receive :restart_update
  end

  test "automatic restart excludes opted-out, resumed, busy and modal screens" do
    host = %{auto?: true, restart: fn _ -> flunk("unsafe automatic restart") end}

    fresh = restart_screen("fresh", host)

    fresh = put_in(fresh.status.update.phase, :apply)

    for state <- [
          put_in(fresh.status.update.host.auto?, false),
          put_in(fresh.history.entries, ["previous work"]),
          %{fresh | lines: [{:user, "previous work"}]},
          put_in(fresh.conversation.busy?, true),
          put_in(fresh.resume.busy?, true),
          put_in(fresh.resume.startup_status, :loading),
          put_in(fresh.history.queued, ["pending work"]),
          put_in(fresh.turn.started_at, 1),
          %{fresh | modal: %{kind: :tools}},
          %{fresh | overlay: %{}},
          put_in(
            fresh.tools.question_flow,
            QuestionFlow.new(%{question: "Continue?", options: []}, "")
          ),
          put_in(fresh.tools.mcp_flow, %{}),
          put_in(fresh.tools.approvals, %{"call" => %{}}),
          put_in(fresh.tools.calls, %{"call" => %{}})
        ] do
      installed = Updates.result(state, {:ok, :restart})
      assert installed.status.update.phase == :restart
      refute_received :restart_update
    end
  end

  test "only actual input opts out, including input suppressed during installation" do
    state = TUI.new(test_mode: {80, 24}, id: "input", model: "test:model")
    {:noreply, resized} = TUI.handle_event(%ExRatatui.Event.Resize{width: 80, height: 24}, state)
    refute resized.status.update.interacted?

    {:noreply, released} =
      TUI.handle_event(%ExRatatui.Event.Key{code: "a", kind: "release"}, resized)

    refute released.status.update.interacted?
    applying = put_in(released.status.update.phase, :apply)
    {:noreply, typed} = TUI.handle_event(%ExRatatui.Event.Paste{content: "draft"}, applying)
    assert typed.status.update.interacted?
    assert ExRatatui.textarea_get_value(typed.input) == ""
  end

  test "a failed restart preparation leaves the session open for retry" do
    host = %{restart: fn _ -> {:error, :eacces} end}

    state = restart_screen("retry", host)

    state = put_in(state.status.update.phase, :restart)
    failed = Updates.request(state)
    assert failed.status.update.phase == :restart
    assert newest_notice(failed).text =~ "Your session is still open"
    assert failed.id == state.id
    assert failed.session == state.session
    refute_received :restart_update
  end

  test "restart refuses to lose a draft or interrupt queued work" do
    host = %{restart: fn _ -> flunk("unsafe restart") end}

    state = restart_screen("draft", host)

    state = put_in(state.status.update.phase, :restart)
    :ok = ExRatatui.textarea_set_value(state.input, "unsent")
    assert Updates.request(state).status.update.phase == :restart
    assert newest_notice(Updates.request(state)).text =~ "draft"
    :ok = ExRatatui.textarea_set_value(state.input, "")
    queued = put_in(state.history.queued, ["next task"])
    assert Updates.request(queued).status.update.phase == :restart
  end

  test "another screen's installed update produces one restart reminder" do
    tasks = start_supervised!(Task.Supervisor)
    host = %{tasks: tasks, auto?: false, check: fn -> {:installed, "0.2.0"} end}

    first =
      TUI.new(test_mode: {80, 24}, id: "other-screen", model: "test:model", updates: host)
      |> check_result()

    assert first.status.update.phase == :restart
    assert first.status.update.installed == "0.2.0"
    assert [%{kind: :info, text: notice}] = Notices.items(first)
    assert notice =~ "restart"
    second = check_result(first)
    assert Notices.items(second) == Notices.items(first)
  end
end
