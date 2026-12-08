defmodule Lemieux.CLI.RexTabTest do
  use ExUnit.Case, async: true
  alias Lemieux.CLI.RexTab

  @block "block:12345678-0000-0000-0000-000000000001"
  @session "session:12345678-0000-0000-0000-000000000002"
  @window "window:12345678-0000-0000-0000-000000000003"
  @other "window:12345678-0000-0000-0000-000000000004"

  setup do
    %{tasks: start_supervised!(Task.Supervisor)}
  end

  test "only a Rex pane with its full ID can start reporting", %{tasks: tasks} do
    env = %{"REX_BLOCK" => @block, "TERM_PROGRAM" => "rex"}
    assert RexTab.block(env) == @block

    for inactive <- [
          %{},
          %{"REX_BLOCK" => "active"},
          %{"REX_BLOCK" => "block:00000001"},
          Map.put(env, "TMUX", "yes"),
          Map.put(env, "TERM_PROGRAM", "iTerm.app")
        ] do
      refute RexTab.block(inactive)
      assert RexTab.with_reporter(tasks, nil, &is_nil/1)
    end
  end

  test "a background pane gets its own literal, bounded label", ctx do
    with_rex(ctx, fn report ->
      report.(nil, "vic-hadfield", "/src/project")
      worker = inspect_pane(view())
      renamed(worker, "project · vic-hadfield")

      caption = "--Q4 $(literal) | " <> String.duplicate("e\u0301", 85)
      report.(caption, caption, "/src/project")
      ^worker = inspect_pane(view("project · vic-hadfield"))
      renamed(worker, caption |> String.to_charlist() |> Enum.take(128) |> List.to_string())
    end)
  end

  test "a pre-named, split or unverifiable pane is never adopted", ctx do
    for initial <- [view("Window 00000004"), split(view()), %{}, view() |> Map.put("windows", [])] do
      with_rex(ctx, fn report ->
        report.(nil, "one", nil)
        {worker, ref} = pending_inspection()
        send(worker, {:result, {:ok, JSON.encode!(initial)}})
        assert_receive {:DOWN, ^ref, :process, ^worker, :normal}
        refute_received {:rex, ^worker, ["window", "rename" | _]}
      end)
    end
  end

  test "a manual rename, new split, moved or stale pane permanently releases the tab", ctx do
    for changed <- [
          view("Manual"),
          split(view("one")),
          view("one", @other),
          Map.put(view("one"), "session_id", "session:12345678-0000-0000-0000-000000000099"),
          Map.put(view("one"), "windows", [])
        ] do
      with_rex(ctx, fn report ->
        report.(nil, "one", nil)
        worker = inspect_pane(view())
        renamed(worker, "one")

        report.(nil, "two", nil)
        {^worker, ref} = pending_inspection()
        send(worker, {:result, {:ok, JSON.encode!(changed)}})
        assert_receive {:DOWN, ^ref, :process, ^worker, :normal}
        report.(nil, "three", nil)
        refute_received {:rex, ^worker, _}
      end)
    end
  end

  test "a slow or missing CLI never holds the caller and a failed write cannot claim a tab",
       ctx do
    for stage <- [:inspect, :rename] do
      with_rex(ctx, fn report ->
        report.(nil, "one", nil)
        {worker, ref} = pending_inspection()

        if stage == :rename do
          send(worker, {:result, {:ok, JSON.encode!(view())}})

          assert_receive {:rex, ^worker,
                          ["window", "rename", "-s", @session, "--", @window, "one"]}
        end

        report.(nil, "two", nil)
        send(worker, {:result, :error})
        assert_receive {:DOWN, ^ref, :process, ^worker, :normal}
        refute_received {:rex, ^worker, _}
      end)
    end
  end

  defp with_rex(ctx, screen) do
    parent = self()

    run = fn args ->
      send(parent, {:rex, self(), args})

      receive do
        {:result, result} -> result
      after
        60_000 -> :error
      end
    end

    RexTab.with_reporter(ctx.tasks, @block, screen, run)
  end

  defp pending_inspection do
    assert_receive {:rex, worker, ["session", "inspect", @block, "--json"]}
    {worker, Process.monitor(worker)}
  end

  defp inspect_pane(view) do
    {worker, ref} = pending_inspection()
    Process.demonitor(ref, [:flush])
    send(worker, {:result, {:ok, JSON.encode!(view)}})
    worker
  end

  defp renamed(worker, label) do
    assert_receive {:rex, ^worker, ["window", "rename", "-s", @session, "--", @window, ^label]}
    send(worker, {:result, {:ok, ""}})
  end

  defp view(label \\ "Window 00000003", window \\ @window) do
    layer = %{
      "kind" => "tiled",
      "layout" => %{"block_id" => @block},
      "blocks" => [%{"block_id" => @block}]
    }

    %{
      "session_id" => @session,
      "active_window_id" => @other,
      "windows" => [
        %{"window_id" => @other, "label" => "Focused"},
        %{"window_id" => window, "label" => label, "layers" => [layer]}
      ]
    }
  end

  defp split(view) do
    update_in(
      view,
      ["windows", Access.at!(1), "layers", Access.at!(0), "blocks"],
      &[%{"block_id" => "another pane"} | &1]
    )
  end
end
