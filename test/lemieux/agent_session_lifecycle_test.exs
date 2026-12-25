defmodule Lemieux.AgentSessionLifecycleTest do
  use ExUnit.Case, async: true

  alias LemieuxTest.AgentSessionLifecycle

  @moduletag :tmp_dir

  # Only the first caller mounts each convenience supervisor. They have
  # different names, so one fresh VM can exercise both defaults. The stdio
  # connection needs neither a distributed node nor epmd.
  setup_all do
    options = %{connection: :standard_io, args: [~c"-pa" | :code.get_path()]}
    peer = start_supervised!(%{id: :peer, start: {:peer, :start_link, [options]}})
    {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:elixir])
    %{peer: peer}
  end

  test "one default-runtime caller finishing does not terminate another caller's session", ctx do
    check_callers(ctx, :agent)
  end

  test "native benchmark convenience runtime outlives its first worker", ctx do
    check_callers(ctx, :native)
  end

  defp check_callers(%{peer: peer, tmp_dir: root}, adapter) do
    assert {{:ok, %{"answer" => "fast"}}, {:ok, %{"answer" => "slow"}}} =
             :peer.call(peer, AgentSessionLifecycle, :run, [root, adapter], :infinity)
  end
end
