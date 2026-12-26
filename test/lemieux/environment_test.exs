defmodule Lemieux.EnvironmentTest do
  # The first-call test adds a private directory to the VM code path.
  use ExUnit.Case, async: false

  alias Lemieux.Environment

  describe "from_context/1" do
    test "returns the environment the session put in the context" do
      environment = {LemieuxTest.ScriptedEnvironment, []}
      assert Environment.from_context(%{cwd: "/tmp", environment: environment}) == environment
      assert Environment.from_context(%{environment: Environment.local()}) == Environment.Local
    end

    # A context without one used to get `Environment.local/0`, so a host that
    # forgot the option ran the model's commands unconfined on its own
    # machine and nothing said so.
    test "a context built without one raises and says what to pass" do
      error =
        assert_raise ArgumentError, fn ->
          Environment.from_context(%{cwd: "/tmp", session_id: "s1", call_id: "c1"})
        end

      assert error.message =~ ":environment"
      assert error.message =~ "Lemieux.Environment.local()"
    end
  end

  defmodule StatefulListing do
    def list_dir(owner, cwd, path) do
      send(owner, {:listed, cwd, path})
      {:ok, []}
    end
  end

  describe "list_dir/3, which the behaviour makes optional" do
    @tag :tmp_dir
    test "asks a module the VM has not loaded yet, rather than assuming it cannot", %{
      tmp_dir: dir
    } do
      # Unloading a module from test/support discards the coverage server's
      # instrumented code. Give the dispatcher a real, private BEAM instead.
      {:module, listing, beam, _} =
        defmodule FreshListing do
          def list_dir(nil, "/tmp", path), do: {:ok, [%{name: path, type: :directory}]}
        end

      File.write!(Path.join(dir, "#{listing}.beam"), beam)
      true = :code.delete(listing)
      :code.purge(listing)
      true = Code.append_path(dir)

      on_exit(fn ->
        Code.delete_path(dir)
        :code.delete(listing)
        :code.purge(listing)
      end)

      refute :erlang.module_loaded(listing)

      assert Environment.list_dir(listing, "/tmp", "lib") ==
               {:ok, [%{name: "lib", type: :directory}]}
    end

    test "carries host state through to the callback" do
      assert Environment.list_dir({StatefulListing, self()}, "/tmp", "src") == {:ok, []}
      assert_received {:listed, "/tmp", "src"}
    end

    test "an environment without the callback says so" do
      assert Environment.list_dir(LemieuxTest.HTTPAgent, "/tmp", "lib") ==
               {:error, :unsupported}
    end
  end
end
