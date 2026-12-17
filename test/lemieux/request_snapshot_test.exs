defmodule Lemieux.RequestSnapshotTest do
  use ExUnit.Case, async: true

  alias Lemieux.Context.Forecast
  alias Lemieux.Entry
  alias Lemieux.Request
  alias Lemieux.RequestSnapshot

  test "a dispatch measurement is reusable only for the same system, entries and tools" do
    prefix = Entry.new(:tool_result, %{"output" => String.duplicate("long prefix", 30_000)})
    prompt = Entry.new(:user, %{"text" => "task"})
    request = Request.new("test:model", entries: [prefix, prompt])
    measured = Request.measure_input(request)

    for final <- [
          request,
          %{request | system: "changed"},
          %{request | tools: [Lemieux.Tools.Read]},
          %{request | entries: [prefix, %{prompt | payload: %{"text" => "rewritten"}}]}
        ] do
      assert Request.input_bytes(final, measured) == Request.input_bytes(final)

      assert Forecast.input(final, [], measurement: measured) ==
               Forecast.input(final, [])

      assert RequestSnapshot.build(final, id: "dispatch", measurement: measured) ==
               RequestSnapshot.build(final, id: "dispatch")
    end
  end

  test "the dispatch snapshot identifies the final content of marked messages at every evidence level" do
    excerpt = Entry.new(:user, %{"text" => "mounted evidence"})
    transformed = %{excerpt | payload: %{"text" => "withheld by the host"}}
    prompt = Entry.new(:user, %{"text" => "task"})
    request = Request.new("test:model", entries: [prompt, transformed])

    refute Map.has_key?(RequestSnapshot.build(request), "audited_entry_sha256")

    for level <- [:full, :digests, :off] do
      marked = %{request | context: %{audit_entry_ids: [excerpt.id, "removed-message"]}}
      snapshot = RequestSnapshot.build(marked, evidence: level)

      assert snapshot["audited_entry_sha256"] == %{
               excerpt.id => RequestSnapshot.entry_digest(transformed)
             }

      refute snapshot["audited_entry_sha256"][excerpt.id] == RequestSnapshot.entry_digest(excerpt)
      assert :ok = RequestSnapshot.verify(snapshot)
    end
  end

  test "document inputs are auditable inline and omitted at digests level" do
    user = Entry.new(:user, %{"text" => "bounded private excerpt"})
    request = Request.new("test:model", entries: [user])
    full = RequestSnapshot.build(request, auxiliary: true)
    assert full["auxiliary"] == true

    assert [%{"id" => id, "payload" => %{"text" => "bounded private excerpt"}}] =
             full["auxiliary_entries"]

    assert id == user.id
    assert :ok = RequestSnapshot.verify(full)

    minimal = RequestSnapshot.build(request, auxiliary: true, evidence: :digests)
    refute Map.has_key?(minimal, "auxiliary_entries")
    assert minimal["auxiliary"] == true
    assert :ok = RequestSnapshot.verify(minimal)
  end

  test "captures the resolved provider-neutral request and redacts transport secrets" do
    user = Entry.new(:user, %{"text" => "fix it"})

    snapshot =
      RequestSnapshot.build(
        Request.new("test:model",
          system: "be useful",
          entries: [user],
          tools: [Lemieux.Tools.Read],
          params: [temperature: 0.2, api_key: "secret"],
          output_schema: [status: [type: :string, required: true]]
        ),
        id: "r1"
      )

    assert snapshot["id"] == "r1"
    assert snapshot["entry_ids"] == [user.id]
    assert snapshot["params"] == %{"api_key" => "[redacted]", "temperature" => 0.2}

    assert snapshot["output_schema"] == [
             ["status", [["type", "string"], ["required", true]]]
           ]

    assert [%{"name" => "read", "schema" => %{"type" => "object"}}] = snapshot["tools"]
    # The serialized schemas are measured and digested, not stored a third
    # time: they are the `tools` list, encoded.
    serialized = JSON.encode!(snapshot["tools"])
    refute Map.has_key?(snapshot["catalog"], "serialized")
    assert snapshot["catalog"]["bytes"] == byte_size(serialized)

    assert snapshot["catalog"]["sha256"] ==
             :crypto.hash(:sha256, serialized) |> Base.encode16(case: :lower)

    assert snapshot["catalog"]["model"] == "test:model"
    assert snapshot["catalog"]["tokenizer"] == nil
    assert snapshot["catalog"]["token_count"] == nil
    assert byte_size(snapshot["catalog"]["sha256"]) == 64

    assert [catalog_tool] = snapshot["catalog"]["tools"]
    assert catalog_tool["enabled"] == true
    assert catalog_tool["descriptor"]["identity"]["name"] == "read"
    assert byte_size(catalog_tool["descriptor"]["digest"]) == 64
    assert byte_size(snapshot["system_sha256"]) == 64
    assert byte_size(snapshot["sha256"]) == 64
    assert RequestSnapshot.verify(snapshot) == :ok

    assert snapshot |> Map.put("model", "tampered:model") |> RequestSnapshot.verify() ==
             {:error, :digest_mismatch}
  end

  test "the canonical digest stays equal when only the snapshot identity changes" do
    request = Request.new("test:model", entries: [Entry.new(:user, %{"text" => "hi"})])

    first = RequestSnapshot.build(request, id: "one")
    second = RequestSnapshot.build(request, id: "two")

    assert first["sha256"] == second["sha256"]
    assert Map.drop(first, ["id", "sha256"]) == Map.drop(second, ["id", "sha256"])
  end

  test "records enabled and disabled descriptors plus an exact host token measurement" do
    request = Request.new("test:model", tools: [Lemieux.Tools.Read])

    snapshot =
      RequestSnapshot.build(request,
        catalog: [Lemieux.Tools.Read, Lemieux.Tools.Write],
        tool_profile: %{"id" => "shared", "enabled_by" => %{"actor" => "admin"}},
        token_counter: fn "test:model", bytes ->
          assert is_binary(bytes)
          {:ok, "fixture-tokenizer", 123}
        end
      )

    assert snapshot["catalog"]["profile"]["id"] == "shared"
    assert snapshot["catalog"]["tokenizer"] == "fixture-tokenizer"
    assert snapshot["catalog"]["token_count"] == 123

    assert Enum.map(
             snapshot["catalog"]["tools"],
             &{&1["descriptor"]["identity"]["name"], &1["enabled"]}
           ) == [
             {"read", true},
             {"write", false}
           ]
  end
end
