defmodule Lemieux.Providers.ModelListTest do
  use ExUnit.Case, async: true

  test "a stalled metadata response cannot hold up startup indefinitely" do
    owner = self()

    get = fn _url, _opts ->
      send(owner, {:fetching, self()})
      Process.sleep(:timer.minutes(1))
    end

    task =
      Task.async(fn -> Lemieux.Providers.ModelList.entries("http://localhost", nil, get: get) end)

    assert_receive {:fetching, pid}
    assert [] = Task.await(task)
    refute Process.alive?(pid)
  end
end
