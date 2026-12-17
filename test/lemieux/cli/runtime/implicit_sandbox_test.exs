defmodule Lemieux.CLI.Runtime.ImplicitSandboxTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.Runtime.ImplicitSandbox
  alias Lemieux.Contract
  alias Lemieux.Environment.{Local, Sandbox}
  alias Lemieux.Extensions.Permissions

  test "only the session reference may differ between stock sandboxes" do
    {:ok, first} = Permissions.new(mode: :auto, store: "/rules")
    {:ok, next} = Permissions.new(mode: :auto, store: "/rules")
    {:ok, elsewhere} = Permissions.new(mode: :auto, store: "/other")
    refute first.mode == next.mode
    key = digest(first)
    assert digest(next) == key
    refute digest(elsewhere) == key

    for change <- [
          [network: true],
          [read_only: true],
          [localhost: false],
          [writable: ["/cache"]],
          [hidden: ["/private"]],
          [inner: Local.new(credentials: {:scrub, []})]
        ] do
      refute digest(next, change) == key
    end

    refute ImplicitSandbox.digest(sandbox(next), {Permissions, handle: next, deny: ["bash"]}) ==
             key

    assert :ok = Permissions.set_mode(next, :full_auto)
    refute digest(next) == key
    assert :ok = Permissions.set_mode(next, :auto)
    assert digest(next) == key
  end

  @tag :tmp_dir
  test "parent access keeps an equivalent recall identity and avoids broad roots", %{tmp_dir: dir} do
    {:ok, handle} = Permissions.new(mode: :full_auto)
    {:ok, other} = Permissions.new(mode: :full_auto)

    for path <- [
          "/",
          "/project",
          "/tmp/project",
          System.user_home!(),
          Path.join(System.user_home!(), "project")
        ] do
      assert ImplicitSandbox.parent_access(handle, path) == nil
    end

    local = fn h -> Local.new(parent_access: ImplicitSandbox.parent_access(h, dir)) end
    assert {Local, %{parent_access: {^dir, _}}} = local.(handle)
    identity = fn h -> ImplicitSandbox.digest(local.(h), {Permissions, handle: h}) end
    assert identity.(handle) == identity.(other)
    assert digest(handle, inner: local.(handle)) == digest(other, inner: local.(other))
    :ok = Permissions.set_mode(other, :ask)
    refute identity.(handle) == identity.(other)
  end

  test "unmatched activation callbacks and explicit policies keep their complete identity" do
    {:ok, first} = Permissions.new(mode: :auto)
    {:ok, other} = Permissions.new(mode: :auto)
    assert ImplicitSandbox.activation(nil) == []

    for {environment, spec} <- [
          {sandbox(first), nil},
          {sandbox(first), {Permissions, handle: other}},
          {sandbox(first, active: nil), {Permissions, handle: first}},
          {sandbox(first, active: fn -> Permissions.mode(first) != :full_auto end),
           {Permissions, handle: first}},
          {Local.new(), nil}
        ] do
      assert ImplicitSandbox.digest(environment, spec) ==
               Contract.sha256(:erlang.term_to_binary(environment, [:deterministic]))
    end
  end

  defp digest(handle, change \\ []) do
    ImplicitSandbox.digest(sandbox(handle, change), {Permissions, handle: handle})
  end

  defp sandbox(handle, change \\ []) do
    sandbox = %Sandbox{
      backend: :seatbelt,
      executable: "/usr/bin/sandbox-exec",
      shell: "/bin/sh",
      inner: Local.new(),
      active: Keyword.fetch!(ImplicitSandbox.activation(handle), :active)
    }

    {Sandbox, struct!(sandbox, change)}
  end
end
