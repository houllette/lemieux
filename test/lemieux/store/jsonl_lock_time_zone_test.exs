defmodule Lemieux.Store.JSONLLockTimeZoneTest do
  # Two lmx processes need not agree on the time zone — a script with `TZ`
  # set, a laptop that changed zones while lmx was open — and `ps` prints a
  # process's start in local time. Read that way, one live holder's start was
  # two different strings, and the second lmx took over its lock: two writers
  # in one transcript.
  #
  # `TZ` is read by every command this VM starts, so this module sets it for
  # the whole VM and does not run beside other tests.
  use ExUnit.Case, async: false

  import LemieuxTest.JSONLLock, only: [other_process: 0, write_lock: 3]

  alias Lemieux.Store
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir

  unless match?({:unix, _}, :os.type()) do
    @moduletag skip: "process start times are read from /proc or ps"
  end

  setup do
    LemieuxTest.GlobalState.preserve_env(["TZ"])
  end

  test "a live holder keeps its lock whichever zone each lmx runs in", %{tmp_dir: tmp_dir} do
    holder = other_process()

    System.put_env("TZ", "JST-9")
    recorded = JSONL.os_started(holder)
    assert is_binary(recorded)

    write_lock(tmp_dir, "s1", %{
      "os_pid" => holder,
      "os_started" => recorded,
      "since" => DateTime.to_iso8601(DateTime.utc_now())
    })

    System.put_env("TZ", "EST5EDT")

    assert JSONL.os_started(holder) == recorded
    assert {:error, {:locked, %{"os_pid" => ^holder}}} = Store.lock(JSONL.new(tmp_dir), "s1")
  end
end
