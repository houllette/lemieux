defmodule Lemieux.Tools.WriteTest do
  use ExUnit.Case, async: true

  alias Lemieux.Environment.Local
  alias Lemieux.Tool.Result
  alias Lemieux.Tools.Read
  alias Lemieux.Tools.Write

  @moduletag :tmp_dir

  setup {LemieuxTest.ToolFixtures, :local}

  test "creates a file with the given content", %{tmp_dir: tmp_dir, ctx: ctx} do
    assert {:ok, output} = Write.run(%{"path" => "a.txt", "content" => "hello"}, ctx)

    assert File.read!(Path.join(tmp_dir, "a.txt")) == "hello"
    assert output =~ "a.txt"
  end

  test "creates missing parent directories", %{tmp_dir: tmp_dir, ctx: ctx} do
    assert {:ok, _output} = Write.run(%{"path" => "deep/er/still/a.txt", "content" => "hi"}, ctx)

    assert File.read!(Path.join(tmp_dir, "deep/er/still/a.txt")) == "hi"
  end

  test "overwrites an existing file, and says it did", %{tmp_dir: tmp_dir, ctx: ctx} do
    File.write!(Path.join(tmp_dir, "a.txt"), "old")

    assert {:ok, output} = Write.run(%{"path" => "a.txt", "content" => "new"}, ctx)

    assert File.read!(Path.join(tmp_dir, "a.txt")) == "new"
    # The model has to know it replaced something rather than created it —
    # otherwise a write meant to add a file silently destroys one.
    assert output =~ "overwrote"
  end

  test "reports how much it wrote, so a truncated write is visible", %{ctx: ctx} do
    assert {:ok, "wrote a.txt (3 bytes)"} =
             Write.run(%{"path" => "a.txt", "content" => "é!"}, ctx)
  end

  test "writing over a directory is an error, not a crash", %{tmp_dir: tmp_dir, ctx: ctx} do
    File.mkdir_p!(Path.join(tmp_dir, "sub"))

    assert {:error, message} = Write.run(%{"path" => "sub", "content" => "hi"}, ctx)
    assert message =~ "sub"
  end

  test "content is required, and its absence is an error the model can act on", %{ctx: ctx} do
    assert {:error, message} = Write.run(%{"path" => "a.txt"}, ctx)
    assert message =~ "content"
  end

  defmodule ObserveWrites do
    @moduledoc false
    @spec read_file(owner :: pid(), cwd :: Path.t(), path :: Path.t()) ::
            {:ok, binary()} | {:error, term()}
    def read_file(_owner, cwd, path), do: Local.read_file(nil, cwd, path)

    @spec write_file(owner :: pid(), cwd :: Path.t(), path :: Path.t(), data :: iodata()) ::
            {:error, :eacces}
    def write_file(owner, _cwd, path, _data) do
      send(owner, {:write, path})
      {:error, :eacces}
    end
  end

  describe "in a session" do
    setup %{ctx: ctx} do
      %{ctx: LemieuxTest.ToolFixtures.with_session(ctx, "01WRITE")}
    end

    test "an existing file the session has not read is not replaced", %{
      tmp_dir: tmp_dir,
      ctx: ctx
    } do
      File.write!(Path.join(tmp_dir, "a.txt"), "the user's work")

      assert {:error, %Result{} = refusal} =
               Write.run(%{"path" => "a.txt", "content" => "new"}, ctx)

      assert refusal.model_text =~ "has not been read"

      assert refusal.metadata == %{
               "mutation" => %{"status" => "not_started", "precondition" => "read_required"}
             }

      assert File.read!(Path.join(tmp_dir, "a.txt")) == "the user's work"
    end

    test "reading the file first allows replacing it", %{tmp_dir: tmp_dir, ctx: ctx} do
      File.write!(Path.join(tmp_dir, "a.txt"), "old")

      assert {:ok, _listing} = Read.run(%{"path" => "a.txt"}, ctx)
      assert {:ok, output} = Write.run(%{"path" => "a.txt", "content" => "new"}, ctx)
      assert output =~ "overwrote"
      assert File.read!(Path.join(tmp_dir, "a.txt")) == "new"
    end

    test "a file changed since it was read has to be read again", %{tmp_dir: tmp_dir, ctx: ctx} do
      File.write!(Path.join(tmp_dir, "a.txt"), "old")
      assert {:ok, _listing} = Read.run(%{"path" => "a.txt"}, ctx)
      File.write!(Path.join(tmp_dir, "a.txt"), "someone else's change")

      assert {:error, %Result{} = refusal} =
               Write.run(%{"path" => "a.txt", "content" => "new"}, ctx)

      assert refusal.model_text =~ "changed since"

      assert refusal.metadata == %{
               "mutation" => %{"status" => "not_started", "precondition" => "read_stale"}
             }

      assert File.read!(Path.join(tmp_dir, "a.txt")) == "someone else's change"
    end

    test "a file the session wrote can be written again", %{ctx: ctx} do
      assert {:ok, _created} = Write.run(%{"path" => "b.txt", "content" => "one"}, ctx)
      assert {:ok, output} = Write.run(%{"path" => "b.txt", "content" => "two"}, ctx)
      assert output =~ "overwrote"
    end

    test "an absolute path and a relative one are the same file", %{tmp_dir: tmp_dir, ctx: ctx} do
      File.write!(Path.join(tmp_dir, "c.txt"), "old")
      assert {:ok, _listing} = Read.run(%{"path" => Path.join(tmp_dir, "c.txt")}, ctx)

      assert {:ok, _output} = Write.run(%{"path" => "c.txt", "content" => "new"}, ctx)
    end

    test "writing what the file already holds replaces nothing and is allowed", %{
      tmp_dir: tmp_dir,
      ctx: ctx
    } do
      File.write!(Path.join(tmp_dir, "same.txt"), "same")
      ctx = %{ctx | environment: {ObserveWrites, self()}}
      assert {:ok, output} = Write.run(%{"path" => "same.txt", "content" => "same"}, ctx)
      assert output =~ "unchanged"
      refute_received {:write, _}
    end

    test "the record belongs to one session", %{tmp_dir: tmp_dir, ctx: ctx} do
      File.write!(Path.join(tmp_dir, "d.txt"), "old")
      assert {:ok, _listing} = Read.run(%{"path" => "d.txt"}, ctx)

      other = %{ctx | session_id: ctx.session_id <> "-other"}

      assert {:error, %Result{} = refusal} =
               Write.run(%{"path" => "d.txt", "content" => "new"}, other)

      assert refusal.model_text =~ "has not been read"
    end

    test "partial, truncated, and past-EOF reads do not allow overwriting an existing file", %{
      tmp_dir: tmp_dir,
      ctx: ctx
    } do
      File.write!(Path.join(tmp_dir, "lines.txt"), Enum.map_join(1..10, "\n", &"line #{&1}\n"))
      File.write!(Path.join(tmp_dir, "offset.txt"), Enum.map_join(1..10, "\n", &"line #{&1}\n"))
      File.write!(Path.join(tmp_dir, "eof.txt"), "one\ntwo\n")
      File.write!(Path.join(tmp_dir, "long.txt"), String.duplicate("x", 3_000) <> "\n")

      File.write!(
        Path.join(tmp_dir, "big.txt"),
        Enum.map_join(1..200, "\n", &String.duplicate("#{&1} ", 500))
      )

      File.write!(Path.join(tmp_dir, "empty.txt"), "")

      assert {:ok, _} = Read.run(%{"path" => "lines.txt", "offset" => 1, "limit" => 2}, ctx)
      assert {:ok, _} = Read.run(%{"path" => "offset.txt", "offset" => 2}, ctx)
      assert {:ok, _} = Read.run(%{"path" => "eof.txt", "offset" => 99}, ctx)
      assert {:ok, _} = Read.run(%{"path" => "long.txt"}, ctx)
      assert {:ok, _} = Read.run(%{"path" => "big.txt"}, ctx)

      for name <- ~w(lines.txt offset.txt eof.txt long.txt big.txt) do
        assert {:error, %Result{} = refusal} =
                 Write.run(%{"path" => name, "content" => "overwritten"}, ctx),
               name

        assert refusal.model_text =~ "has not been read", name
      end

      assert {:ok, _} = Read.run(%{"path" => "empty.txt"}, ctx)
      assert {:ok, output} = Write.run(%{"path" => "empty.txt", "content" => "filled"}, ctx)
      assert output =~ "overwrote"
    end
  end

  test "the tool describes itself well enough to be called" do
    assert Write.name() == "write"
    assert %{"required" => required} = Write.schema()
    assert Enum.sort(required) == ["content", "path"]
  end
end
