defmodule LemieuxTest.TeamIntegrationJournal do
  @moduledoc """
  Observes the real lease journal while a writer integration runs.

  Revalidating each patch, checking the primary Git snapshot and populating
  a candidate can together take longer than one event deadline on busy CI
  hosts. Assert the separate durability boundaries from the same worker.
  A selected write can also pause *after* commit to exercise cancellation.
  """

  @behaviour Lemieux.Jobs.Journal
  import ExUnit.Assertions, only: [assert_receive: 1]

  alias Lemieux.Jobs.Journal
  alias Lemieux.Writers.Worktree

  @spec observe(server :: pid(), pause :: String.t() | nil) :: :ok
  def observe(server, pause \\ nil) do
    owner = self()

    :sys.replace_state(server, fn state ->
      {Worktree, adapter} = state.adapter
      journal = {__MODULE__, %{owner: owner, inner: adapter.journal, pause: pause}}
      %{state | adapter: {Worktree, %{adapter | journal: journal}}}
    end)

    :ok
  end

  @spec candidate(count :: pos_integer()) :: pid()
  def candidate(count) do
    assert_receive {:captured, worker}

    for _ <- 2..count//1 do
      assert_receive {:captured, ^worker}
    end

    assert_receive {:candidate, ^worker, "preparing"}
    assert_receive {:candidate, ^worker, "allocated"}
    worker
  end

  @impl true
  def read(state, key), do: Journal.read(state.inner, key)
  @impl true
  def scan(state, prefix, cursor, limit), do: Journal.scan(state.inner, prefix, cursor, limit)
  @impl true
  def lock(state, key), do: Journal.lock(state.inner, key)
  @impl true
  def unlock(state, key, lock), do: Journal.unlock(state.inner, key, lock)

  @impl true
  def write(state, key, revision, value) do
    with {:ok, _} = result <- Journal.write(state.inner, key, revision, value) do
      recorded(state, key, value)
      result
    end
  end

  defp recorded(state, "lease-review-integration-" <> _ = key, %{"status" => status} = value)
       when status in ["preparing", "allocated"] do
    send(state.owner, {:candidate, self(), status})
    pause(state, key, value)
  end

  defp recorded(state, "lease-" <> _, %{"status" => "allocated", "artifact" => _}),
    do: send(state.owner, {:captured, self()})

  defp recorded(state, "transaction-" <> _ = key, %{"status" => status} = value) do
    if status == "prepared", do: send(state.owner, {:prepared, self()})
    pause(state, key, value)
  end

  defp recorded(_, _, _), do: :ok

  defp pause(%{pause: phase, owner: owner}, key, %{"status" => phase} = value) do
    send(owner, {:recorded, self(), key, value})
    Process.sleep(:timer.minutes(1))
    exit(:worker_not_cancelled)
  end

  defp pause(_, _, _), do: :ok
end
