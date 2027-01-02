defmodule Lemieux.TUI.AccountUsageTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport

  alias Lemieux.TUI

  test "one Enter starts reporting, delivers its result and permits cached reads and refresh" do
    owner = self()
    report = %{fetched_at: System.system_time(:second), accounts: []}
    session = fake_session(snapshot("01SESSION"))

    state =
      TUI.new(
        id: "01SESSION",
        session: session,
        test_mode: {80, 24},
        account_usage: fn ->
          send(owner, :reporting)
          report
        end
      )

    state = put_in(state.conversation.busy?, true)
    pending = state |> type("/usage") |> press("enter")
    assert typed(pending) == ""
    assert hd(pending.history.entries) == "/usage"
    assert screen(pending) =~ "Fetching provider account usage"
    assert_receive :reporting
    assert_receive {:account_usage_result, id, {:ok, ^report, _}} = result
    assert pending.conversation.usage_request_id == id
    assert {:noreply, done} = TUI.handle_info(result, pending)
    assert done.conversation.usage_request_id == nil
    assert done.conversation.account_usage == report
    assert done.conversation.busy?
    assert screen(done) =~ "Provider account usage"

    assert done.lines == []
    cached = done |> press("esc") |> type("/usage") |> press("enter")
    assert screen(cached) =~ "cached"
    refute_receive :reporting, 20

    refreshed = cached |> press("esc") |> type("/usage refresh") |> press("enter")
    assert_receive :reporting
    assert_receive {:account_usage_result, refresh_id, _} = result
    assert refresh_id != id
    assert {:noreply, refreshed} = TUI.handle_info(result, refreshed)
    assert refreshed.conversation.usage_request_id == nil
    refute_receive {:prompted, _}, 20
    refute_receive {:steered, _}, 20
  end

  test "reporter failures clear pending work, allow retry and ignore a previous session's reply" do
    state =
      TUI.new(
        test_mode: {80, 24},
        account_usage: fn -> raise "fixture failed" end
      )
      |> type("/usage")
      |> press("enter")

    assert_receive {:account_usage_result, id, {:error, _}} = failure
    assert {:noreply, failed} = TUI.handle_info(failure, state)
    assert failed.conversation.usage_request_id == nil
    assert screen(failed) =~ "reporter failed"

    retried = failed |> type("/usage refresh") |> press("enter")
    assert retried.conversation.usage_request_id != id
    assert_receive {:account_usage_result, _, {:error, _}} = retry_failure
    assert {:noreply, retried} = TUI.handle_info(retry_failure, retried)
    assert retried.conversation.usage_request_id == nil

    switched = %{retried | conversation: Lemieux.Conversation.new()}
    assert {:noreply, ignored} = TUI.handle_info(failure, switched)
    assert ignored.lines == switched.lines
    assert ignored.conversation == switched.conversation
  end

  test "an unsupported host gives an immediate explanation and clears its pending request" do
    state = TUI.new(test_mode: {80, 24}) |> type("/usage") |> press("enter")
    assert state.conversation.usage_request_id == nil
    assert screen(state) =~ "no provider account usage reporter"
  end

  test "denied reports cannot be fetched or revealed from cache and do not strand the prompt" do
    parent = self()

    state =
      TUI.new(
        test_mode: {80, 24},
        account_usage: fn -> send(parent, :called) end,
        command_policy: fn
          {:account_usage, _, _} -> {:deny, "Reports locked"}
          _ -> :allow
        end
      )

    previous = %{
      fetched_at: System.system_time(:second),
      accounts: [%{provider: "test", status: :error, message: "private status"}]
    }

    denied =
      state
      |> put_in([Access.key!(:conversation), Access.key!(:account_usage)], previous)
      |> command("/usage")

    assert screen(denied) =~ "Reports locked"
    refute screen(denied) =~ "private status"
    blocked = command(denied, "/usage refresh")
    assert blocked.conversation.usage_request_id == nil
    assert blocked.modal == nil
    refute_receive :called, 20
  end

  test "a dismissed request fills the cache without replacing another panel" do
    report = %{fetched_at: System.system_time(:second), accounts: []}
    waiting = command(TUI.new(test_mode: {80, 24}, account_usage: fn -> report end), "/usage")
    assert waiting.modal.kind == :inspector
    assert_receive {:account_usage_result, _, {:ok, _, _}} = result
    other = waiting |> press("esc") |> command("/help")
    assert {:noreply, done} = TUI.handle_info(result, other)
    assert done.modal == other.modal
    assert done.conversation.account_usage == report
    assert done.lines == []
  end

  test "account windows show provider units, an honest gauge and stale data beside failures" do
    now = System.system_time(:second)

    window = %{
      label: "Weekly",
      used: 32,
      remaining: 68,
      unit: "percent",
      start_at: now - 3600,
      end_at: now + 60,
      reset_at: nil
    }

    spend = %{window | label: "Cost", used: 7.8, remaining: nil, unit: "USD"}

    report = %{
      fetched_at: now,
      accounts: [
        %{
          provider: "local",
          status: :ok,
          scope: "account for testing",
          fetched_at: now - 45,
          scope_key: "never display",
          stale?: true,
          message: "Timed out",
          windows: [window, spend]
        },
        %{provider: "other", status: :error, message: "Reporting unavailable"}
      ]
    }

    waiting = command(TUI.new(test_mode: {80, 24}, account_usage: fn -> report end), "/usage")
    assert_receive {:account_usage_result, _, {:ok, _, _}} = result
    assert {:noreply, shown} = TUI.handle_info(result, waiting)
    assert shown.modal.kind == :inspector
    focused = type(shown, "local")
    assert screen(focused) =~ "STALE"
    assert screen(focused) =~ "32%"
    assert screen(focused) =~ "7.80 USD"
    assert screen(focused) =~ "unknown"
    refute screen(focused) =~ "never display"
    widgets = TUI.render(focused, %ExRatatui.Frame{width: 80, height: 24})
    assert [0.32] == for({%ExRatatui.Widgets.LineGauge{ratio: ratio}, _} <- widgets, do: ratio)
    assert screen(type(shown, "other")) =~ "Reporting unavailable"
    assert screen(press(shown, "tab")) =~ "STALE"
  end

  test "timeout reports are displayed and another refresh can start" do
    report = %{
      fetched_at: System.system_time(:second),
      accounts: [%{provider: "test", status: :error, message: "Reporting timed out"}]
    }

    state =
      TUI.new(test_mode: {80, 24}, account_usage: fn -> report end)
      |> type("/usage")
      |> press("enter")

    assert_receive {:account_usage_result, _, {:ok, ^report, _}} = result
    assert {:noreply, done} = TUI.handle_info(result, state)
    assert done.conversation.usage_request_id == nil
    assert screen(done) =~ "Reporting timed out"
    retried = done |> press("esc") |> type("/usage refresh") |> press("enter")
    assert_receive {:account_usage_result, id, _} = result
    assert retried.conversation.usage_request_id == id
    assert {:noreply, done} = TUI.handle_info(result, retried)
    assert done.conversation.usage_request_id == nil
  end
end
