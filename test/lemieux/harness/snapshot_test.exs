defmodule Lemieux.Harness.SnapshotTest do
  use ExUnit.Case, async: true

  alias Lemieux.Harness.Snapshot
  alias Lemieux.Request

  test "semantic identity excludes opaque correlations but complete integrity does not" do
    request = Request.new("test:model", system: "be useful", tools: [Lemieux.Tools.Read])

    left = Snapshot.build(request, id: "same", correlations: %{"run_id" => "left"})
    right = Snapshot.build(request, id: "same", correlations: %{"run_id" => "right"})

    assert left.semantic_sha256 == right.semantic_sha256
    refute left.manifest_sha256 == right.manifest_sha256
    assert Snapshot.verify(left) == :ok
    assert {:ok, ^left} = left |> Snapshot.encode!() |> Snapshot.decode()
  end

  test "every behavior-bearing field changes the semantic digest" do
    request =
      Request.new("test:model",
        system: "one",
        tools: [Lemieux.Tools.Read],
        params: [temperature: 0.1]
      )

    opts = [
      resolved_assets: [%{"id" => "prompt", "sha256" => String.duplicate("a", 64)}],
      hooks: %{"id" => "hooks-v1"},
      workflow: %{"id" => "workflow-v1"},
      context_limits: %{"context_window" => 1_000},
      sandbox_profile: %{"id" => "sandbox-v1"}
    ]

    base = Snapshot.build(request, opts)

    # Effort normally also changes request_params. Vary it in isolation.
    manifest = base |> Snapshot.to_map() |> Map.drop(~w(semantic_sha256 manifest_sha256))

    {:ok, runtime} =
      Snapshot.new(put_in(manifest, ["runtime", "lemieux_version"], "different-runtime"))

    {:ok, effort} = Snapshot.new(Map.put(manifest, "effort", "high"))

    for variant <- [
          Snapshot.build(%{request | system: "two"}, opts),
          Snapshot.build(%{request | model: "test:other"}, opts),
          Snapshot.build(%{request | params: [temperature: 0.2]}, opts),
          Snapshot.build(%{request | tools: [Lemieux.Tools.Write]}, opts),
          runtime,
          effort
        ] do
      refute variant.semantic_sha256 == base.semantic_sha256
    end

    for {key, value} <- [
          resolved_assets: [%{"id" => "prompt", "sha256" => String.duplicate("b", 64)}],
          hooks: %{"id" => "hooks-v2"},
          workflow: %{"id" => "workflow-v2"},
          context_limits: %{"context_window" => 2_000},
          sandbox_profile: %{"id" => "sandbox-v2"},
          tool_profile: %{"id" => "different-profile"},
          environment_context: %{"cwd" => "/work"},
          compaction: %{"keep" => 0.2}
        ] do
      variant = Snapshot.build(request, Keyword.put(opts, key, value))
      refute variant.semantic_sha256 == base.semantic_sha256, "digest ignored #{key}"
    end
  end

  test "credentials and unsafe transports never enter the snapshot" do
    request =
      Request.new("test:model",
        params: [
          temperature: 0.2,
          api_key: "secret",
          headers: %{authorization: "bearer"},
          provider_options: %{
            "access_token" => "nested-token",
            "client-secret" => "nested-secret",
            "max_tokens" => 500
          }
        ]
      )

    encoded = request |> Snapshot.build() |> Snapshot.encode!()

    assert encoded =~ "temperature"
    refute encoded =~ "secret"
    refute encoded =~ "bearer"
    refute encoded =~ "api_key"
    refute encoded =~ "headers"
    refute encoded =~ "nested-token"
    assert encoded =~ "max_tokens"
  end

  test "unknown versions and tampering are rejected" do
    snapshot = Snapshot.build(Request.new("test:model"))
    map = Snapshot.to_map(snapshot)

    assert {:error, {:unsupported_version, 2}} =
             map |> Map.put("schema_version", 2) |> JSON.encode!() |> Snapshot.decode()

    assert {:error, :semantic_digest_mismatch} =
             map |> Map.put("model", "test:tampered") |> Snapshot.verify()

    assert {:error, :digest_mismatch} =
             map |> put_in(["correlations", "run_id"], "tampered") |> Snapshot.verify()
  end
end
