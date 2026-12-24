defmodule Lemieux.Memory.Episodes.GrantTest do
  use ExUnit.Case, async: true

  alias Lemieux.Entry
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.Local

  defmodule Adapter do
    @behaviour Episodes.Backend
    @impl true
    def apply_event(_state, _scope, _event), do: raise("read only")
    @impl true
    def search(result, _access, _query), do: result.()
    @impl true
    def fetch(result, _access, _pins, _radius), do: result.()
    @impl true
    def references(result, _access, _origin), do: result.()
  end

  setup do
    server = start_supervised!({Local, scope: "one"})
    opts = [backend: {Local, server}, scope: "one", epoch: "v1", authorize: fn _, _ -> :allow end]
    {:ok, grant} = Episodes.new(opts)

    sources =
      for n <- 1..3 do
        text = "quote #{n}"
        {"source", Entry.new(:user, %{"text" => text}, seq: n), %{kind: :decision, excerpt: text}}
      end

    {:ok, _} = Episodes.put(grant, %{id: "sample"}, sources)
    {:ok, pins} = Episodes.search(grant, %{id: "sample"})
    {:ok, rows} = Episodes.fetch(grant, pins)
    %{grant: grant, pins: pins, rows: rows, opts: opts}
  end

  test "nonsensical grants are rejected at construction", c do
    for changed <- [
          [backend: {String, nil}],
          [max_results: 9],
          [max_bytes: -1],
          [epoch: nil],
          [ready: true],
          [authorize: nil],
          [scope: " "],
          [tools: ["a", "a"]]
        ] do
      assert {:error, :invalid_episode_grant} = Episodes.new(Keyword.merge(c.opts, changed))
    end

    assert {:error, _} = Episodes.new(nil)
  end

  test "inspecting a grant reveals its read limits and keeps host policy private", %{grant: grant} do
    text = inspect(grant)
    assert text =~ "max_results: #{grant.max_results}"
    assert text =~ "max_bytes: #{grant.max_bytes}"

    for key <- ~w(backend scope epoch authorize ready external tools) do
      refute text =~ "#{key}:"
    end
  end

  test "an unavailable adapter never counts as an empty collection", c do
    for failure <- [
          fn -> {:error, :offline} end,
          fn -> raise "private" end,
          fn -> exit(:offline) end,
          fn -> nil end
        ] do
      grant = %{c.grant | backend: {Adapter, failure}}
      assert {:error, _} = Episodes.search(grant, %{id: "sample"})
      assert {:error, _} = Episodes.fetch(grant, c.pins)
      assert {:error, _} = Episodes.references(grant, "source")
      assert {:error, :unavailable} = Episodes.forget(grant, hd(c.pins)["episode_revision"])
    end

    assert {:ok, [_ | _]} = Episodes.search(c.grant, %{id: "sample"})
  end

  test "every pin and all evidence must agree with the request", c do
    [a, b, d] = c.rows

    for invalid <- [
          [],
          [a],
          [b, a, d],
          [a, b, b],
          [nil],
          [Map.put(a, "excerpt", "altered"), b, d],
          [Map.put(a, "event", "dialogue"), b, d],
          c.pins
        ] do
      grant = %{c.grant | backend: {Adapter, fn -> {:ok, invalid} end}}
      assert {:error, _} = Episodes.fetch(grant, c.pins)
    end

    [first, center, _] = c.pins
    assert {:error, :stale} = Episodes.fetch(c.grant, [Map.put(first, "session_id", "other")])
    assert {:ok, [^a, ^b, ^d]} = Episodes.fetch(c.grant, [center], radius: 1)
    incomplete = %{c.grant | backend: {Adapter, fn -> {:ok, [b, d]} end}}
    assert {:error, :stale} = Episodes.fetch(incomplete, [center], radius: 1)
  end

  test "untrusted rows cannot add fields, change collection or bypass policy", c do
    pin = hd(c.pins)

    for rows <- [
          [pin, pin],
          c.rows,
          [Map.put(pin, "scope", "other")],
          [Map.put(pin, "offset", 9)],
          [Map.put(pin, "occurred_at", "no")],
          [Map.put(pin, "attribution", "assistant")],
          [Map.put(pin, "collection", String.duplicate("0", 64))]
        ] do
      grant = %{c.grant | backend: {Adapter, fn -> {:ok, rows} end}}
      assert {:error, _} = Episodes.search(grant, %{id: "sample"})
    end

    unauthorized = %{
      c.grant
      | backend: {Adapter, fn -> {:ok, c.pins} end},
        authorize: fn
          :read, _ -> :deny
          _, _ -> :allow
        end
    }

    assert {:error, :unauthorized} = Episodes.search(unauthorized, %{id: "sample"})
    wrong = %{c.grant | backend: {Adapter, fn -> {:ok, -1, %{"other" => [pin]}} end}}
    assert {:error, :invalid_evidence} = Episodes.references(wrong, "source")
  end
end
