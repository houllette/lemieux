defmodule Lemieux.Transcript.DedupTest do
  use ExUnit.Case, async: true

  alias Lemieux.Entry
  alias Lemieux.Transcript.Dedup

  @system String.duplicate("You are a careful agent. ", 200)
  @tools Enum.map(
           1..20,
           &%{"name" => "tool_#{&1}", "description" => "Does one thing well.", "schema" => %{}}
         )

  defp request(system \\ @system, tools \\ @tools),
    do:
      Entry.new(:request, %{"id" => Lemieux.ID.generate(), "system" => system, "tools" => tools})

  test "a repeated large field is written as a reference, the first time in full" do
    [first, second] = Dedup.compact_all([request(), request()])

    assert first.payload["system"] == @system
    assert first.v == 2
    assert %{"$sha256" => digest} = second.payload["system"]
    assert byte_size(digest) == 64
    assert %{"$sha256" => _digest} = second.payload["tools"]
    assert second.v == Entry.compacted_version()
  end

  test "equal bytes in different types stay inline even across a resumed writer" do
    system = JSON.encode!(@tools)
    first = request(system)
    second = request(system)
    [stored, repeated] = Dedup.compact_all([first, second])
    assert stored == first
    assert repeated == second
    assert {^second, _} = Dedup.compact(second, Dedup.seen([first]))

    # Also protect the other order, where the original tools predate a
    # system prompt that quotes their JSON verbatim.
    initial = request("short")
    [_, quoted] = Dedup.compact_all([initial, first])
    assert quoted.payload["system"] == system
    assert [initial, first] == [initial, quoted] |> round_trip() |> Dedup.expand()
  end

  test "existing v5 cross-type references recover the target type in either direction" do
    system = JSON.encode!(@tools)
    reference = %{"$sha256" => Lemieux.Contract.sha256(system)}
    base = request(system)
    from_text = %{base | v: 5, payload: Map.put(base.payload, "tools", reference)}
    assert {:ok, [^base]} = Dedup.expand_checked(round_trip([from_text]))

    prior = request("short")
    from_tools = %{base | v: 5, payload: Map.put(base.payload, "system", reference)}
    assert {:ok, [^prior, ^base]} = Dedup.expand_checked(round_trip([prior, from_tools]))
  end

  test "only v5 references have special meaning in a mixed history" do
    [first, second] = Dedup.compact_all([request(), request()])
    literal = request("short", %{"$sha256" => second.payload["system"]["$sha256"]})
    assert {:ok, [^first, ^literal, _]} = Dedup.expand_checked([first, literal, second])
  end

  test "a canonical request containing the JSON text of its tools still verifies" do
    base = Lemieux.Request.new("test:memory", tools: Lemieux.Tools.default())
    system = base |> Lemieux.RequestSnapshot.build() |> Map.fetch!("tools") |> JSON.encode!()
    payload = Lemieux.RequestSnapshot.build(%{base | system: system})
    entry = Entry.new(:request, payload)
    [expanded] = [entry] |> Dedup.compact_all() |> round_trip() |> Dedup.expand()
    assert expanded == entry
    assert :ok = Lemieux.RequestSnapshot.verify(expanded.payload)
  end

  test "a live writer shares repeated fields without changing the stored bytes or the reader's view" do
    first = request()
    copy = request(@system, JSON.decode!(JSON.encode!(@tools)))
    refute :erts_debug.same(first.payload["tools"], copy.payload["tools"])
    harness = Entry.new(:harness_snapshot, %{"tools" => %{"descriptors" => @tools}})
    previous = [first, harness]
    {live, stored, writer} = Dedup.append(copy, Dedup.writer(previous))
    assert :erts_debug.same(first.payload["tools"], live.payload["tools"])
    assert live == copy
    assert {expected, _} = Dedup.compact(copy, Dedup.seen(previous))
    assert Entry.encode!(stored) == Entry.encode!(expected)

    changed = request(@system, [%{"name" => "extra"} | @tools])
    {^changed, different, writer} = Dedup.append(changed, writer)
    assert different.payload["tools"] == changed.payload["tools"]
    {^copy, returned, _writer} = Dedup.append(copy, writer)
    assert returned == stored
    assert {:ok, restored} = Dedup.expand_checked(previous ++ [stored, different, returned])
    assert restored == previous ++ [copy, changed, copy]
  end

  test "cached keys distinguish integer and floating point values" do
    first = request(@system, [%{"n" => 1} | @tools])
    next = request(@system, [%{"n" => 1.0} | @tools])
    {live, stored, _writer} = Dedup.append(next, Dedup.writer([first]))
    assert live === next
    assert stored.payload["tools"] === next.payload["tools"]
  end

  test "a changed value is written in full again" do
    [_first, second] =
      Dedup.compact_all([request(), request(@system <> " And one more rule.")])

    assert is_binary(second.payload["system"])
    assert %{"$sha256" => _digest} = second.payload["tools"]
  end

  test "small values are never referenced" do
    [_first, second] = Dedup.compact_all([request("short", []), request("short", [])])

    assert second.payload["system"] == "short"
    assert second.v == 2
  end

  test "expanding restores exactly what was built, and reads back at version 2" do
    built = [request(), request(), Entry.new(:user, %{"text" => "hi"}), request()]

    expanded = built |> Dedup.compact_all() |> round_trip() |> Dedup.expand()

    assert Enum.map(expanded, & &1.payload) == Enum.map(built, & &1.payload)
    assert Enum.all?(expanded, &(&1.v == 2))
  end

  test "a reference whose value never appeared is kept, not replaced with nothing" do
    [_first, second] = Dedup.compact_all([request(), request()])

    [orphan] = Dedup.expand([second])

    assert %{"$sha256" => _digest} = orphan.payload["system"]
    id = second.id
    assert {:error, {:unresolved_reference, ^id, "system"}} = Dedup.expand_checked([second])

    assert {:error, {:unresolved_reference, ^id, "system"}} =
             Lemieux.Transcript.replay_request([orphan], second.payload["id"])
  end

  test "seen/1 lets a resumed writer keep referring to values already on disk" do
    [first] = Dedup.compact_all([request()])
    seen = Dedup.seen([first])

    {next, _seen} = Dedup.compact(request(), seen)

    assert %{"$sha256" => _digest} = next.payload["system"]
  end

  test "a compacted line carries its own version, so a build without it refuses the line" do
    [_first, second] = Dedup.compact_all([request(), request()])
    line = Entry.encode!(second)

    assert JSON.decode!(line)["v"] == Entry.compacted_version()
    assert %Entry{v: 5} = Entry.decode!(line)
  end

  defp round_trip(entries), do: Enum.map(entries, &(&1 |> Entry.encode!() |> Entry.decode!()))
end
