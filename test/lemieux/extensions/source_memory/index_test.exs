defmodule Lemieux.Extensions.SourceMemory.IndexTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Contract, Entry}
  alias Lemieux.Extensions.SourceMemory.Index

  @scope "person/project/agent"
  @key "billing/retry"

  defp user(text), do: Entry.new(:user, %{"text" => text})
  defp claim(text, extra \\ %{}), do: Map.merge(%{key: @key, excerpt: text}, extra)

  @tag :tmp_dir
  test "version 1 records without byte ranges replay with their original pins and withdrawals", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "old-index")
    File.mkdir!(path)
    File.chmod!(path, 0o700)
    source = user("one")
    forgotten = user("two")

    for entry <- [source, forgotten] do
      base = %{"scope" => @scope, "entry_id" => entry.id, "key" => @key, "supersedes" => []}

      row =
        if entry == forgotten do
          Map.put(base, "forgotten", true)
        else
          Map.merge(base, %{
            "session_id" => "s",
            "revision" => Contract.sha256(Entry.encode!(entry)),
            "excerpt" => "one",
            "expires_at" => nil,
            "workspace_revision" => nil,
            "kind" => "decision",
            "tool" => nil
          })
        end

      name = Contract.sha256(JSON.encode!([@scope, entry.id])) <> ".json"
      doc = %{"version" => 1, "row" => row, "sha256" => Contract.digest(row)}
      File.write!(Path.join(path, name), JSON.encode!(doc))
    end

    index = start_supervised!({Index, path: path})
    assert :ok = Index.put(index, @scope, "s", source, claim("one"))
    assert :ok = Index.put(index, @scope, "s", forgotten, claim("two"))
    assert {:ok, [row]} = Index.lookup(index, @scope, [@key], nil)
    assert row["revision"] == Contract.sha256(Entry.encode!(source))
    assert {:ok, [%{"excerpt" => "one"}]} = Index.list(index, @scope)
  end

  test "identical committed sources are idempotent; content and origins are immutable" do
    index = start_supervised!({Index, []})
    entry = user("keep the queue at 4; my private address is elsewhere")
    attrs = claim("keep the queue at 4")

    for _ <- 1..2, do: assert(:ok = Index.put(index, @scope, "s1", entry, attrs))

    assert {:error, :source_changed} = Index.put(index, @scope, "s2", entry, attrs)
    assert {:error, :source_changed} = Index.put(index, @scope, "s1", entry, claim("queue"))
    assert {:error, :not_found} = Index.lookup(index, "different", [@key], nil)
    assert {:ok, [record]} = Index.lookup(index, @scope, [@key], nil)
    assert record["scope"] == @scope
    assert record["session_id"] == "s1"
    assert record["entry_id"] == entry.id
    assert record["revision"] == Contract.sha256(Entry.encode!(entry))
    assert record["excerpt"] == attrs.excerpt
    assert record["kind"] == "decision"
    refute JSON.encode!(record) =~ "address"
  end

  test "only the origin of the quoted evidence can supply its excerpt" do
    index = start_supervised!({Index, []})

    for entry <- [
          Entry.new(:assistant, %{"text" => "echo"}),
          Entry.new(:user, %{"text" => "echo"}, meta: %{"synthetic" => true}),
          Entry.new(:tool_result, %{"name" => "read", "output" => "echo"},
            meta: %{"synthetic" => true}
          ),
          Entry.new(:user, %{"text" => "echo", "source" => "notification"}),
          Entry.new(:user, %{"text" => "echo", "stop_hook" => true}),
          Entry.new(:tool_result, %{"name" => "read", "error" => true, "output" => "echo"})
        ] do
      refute Index.eligible?(entry)
      assert {:error, :ineligible} = Index.put(index, @scope, "s1", entry, claim("echo"))
    end

    assert {:error, :invalid_record} =
             Index.put(index, @scope, "s1", user("real"), claim("fiction"))

    assert {:ok, []} = Index.list(index, @scope)
  end

  @tag :tmp_dir
  test "correction, redelivery and forgetting keep explicit precedence across restart", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "index")
    {:ok, index} = Index.start_link(path: path)
    first = user("four")
    latest = user("nine")
    attrs = claim("nine", %{supersedes: [first.id]})

    # The new source can arrive first after interruption.
    :ok = Index.put(index, @scope, "s2", latest, attrs)
    :ok = Index.put(index, @scope, "s1", first, claim("four"))
    assert {:ok, [%{"excerpt" => "nine"}]} = Index.lookup(index, @scope, [@key], nil)
    assert {:ok, history} = Index.list(index, @scope)
    assert Enum.sort(Enum.map(history, & &1["status"])) == ["current", "superseded"]

    assert :ok = Index.forget(index, @scope, latest.id)
    assert :ok = Index.forget(index, @scope, latest.id)
    :ok = GenServer.stop(index)

    assert {:ok, restored} = Index.start_link(path: path)
    assert :ok = Index.put(restored, @scope, "s2", latest, attrs)
    assert {:error, :not_found} = Index.lookup(restored, @scope, [@key], nil)

    assert {:ok, [%{"excerpt" => "four", "status" => "superseded"}]} =
             Index.list(restored, @scope)

    for file <- Path.wildcard(Path.join(path, "*.json")) do
      refute File.read!(file) =~ "nine"
      assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
    end

    :ok = GenServer.stop(restored)
  end

  test "independent claims require explicit reconciliation; incomplete multi-key lookups abstain" do
    index = start_supervised!({Index, []})
    first = user("alpha")
    second = user("beta")
    merged = user("gamma")
    :ok = Index.put(index, @scope, "s1", first, claim("alpha"))
    :ok = Index.put(index, @scope, "s2", second, claim("beta"))
    assert {:error, :conflict} = Index.lookup(index, @scope, [@key], nil)

    :ok =
      Index.put(index, @scope, "s3", merged, claim("gamma", %{supersedes: [second.id, first.id]}))

    assert {:error, :not_found} = Index.lookup(index, @scope, [@key, "different"], nil)
    assert {:ok, [%{"excerpt" => "gamma"}]} = Index.lookup(index, @scope, [@key], nil)
  end

  test "freshness is checked on each read and refuses tool results without a workspace revision" do
    index = start_supervised!({Index, []})
    tool = Entry.new(:tool_result, %{"output" => "build/cache42", "name" => "read"})
    assert Index.eligible?(tool)

    assert {:error, :invalid_record} =
             Index.put(index, @scope, "s1", tool, claim("build/cache42"))

    :ok =
      Index.put(index, @scope, "s1", tool, claim("build/cache42", %{workspace_revision: "abc"}))

    for revision <- [nil, "def"],
        do: assert({:error, :stale} = Index.lookup(index, @scope, [@key], revision))

    assert {:ok, [%{"kind" => "observation", "tool" => "read"}]} =
             Index.lookup(index, @scope, [@key], "abc")

    assert {:error, :invalid_record} =
             Index.put(index, @scope, "s2", user("never"), claim("never", %{expires_at: 1.5}))

    :ok =
      Index.put(index, @scope, "s2", user("one hour"), %{
        key: "ttl",
        excerpt: "one hour",
        expires_at: 1
      })

    assert {:error, :stale} = Index.lookup(index, @scope, ["ttl", @key], "abc")
  end

  @tag :tmp_dir
  test "a failed write can be retried, and a corrupt document prevents incomplete recovery", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "index")
    index = start_supervised!({Index, path: path})
    original = user("blue")
    correction = user("red")
    attrs = claim("red", %{supersedes: [original.id]})
    :ok = Index.put(index, @scope, "one", original, claim("blue"))

    assert {:error, {{:locked, _holder}, _child}} =
             start_supervised({Index, path: path}, id: :other)

    pending = Path.join(path, ".source-memory.pending")
    File.write!(pending, "interrupted write")
    assert {:error, :eexist} = Index.put(index, @scope, "two", correction, attrs)
    assert {:ok, [%{"excerpt" => "blue"}]} = Index.lookup(index, @scope, [@key], nil)
    File.rm!(pending)
    assert :ok = Index.put(index, @scope, "two", correction, attrs)
    assert {:ok, [%{"excerpt" => "red"}]} = Index.lookup(index, @scope, [@key], nil)
    :ok = stop_supervised(Index)
    [file | _] = Path.wildcard(Path.join(path, "*.json"))
    File.write!(file, "{}")

    assert {:error, {{:invalid_source_document, _name}, _child}} =
             start_supervised({Index, path: path})
  end

  @tag :tmp_dir
  test "a replacement owner drops an abandoned temp file and preserves a committed withdrawal", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "index")
    {:ok, index} = Index.start_link(path: path)
    Process.unlink(index)
    ref = Process.monitor(index)
    entry = user("private")
    :ok = Index.put(index, @scope, "s1", entry, claim("private"))
    :ok = Index.forget(index, @scope, entry.id)
    pending = Path.join(path, ".source-memory.pending")
    File.write!(pending, "abandoned")
    Process.exit(index, :kill)
    assert_receive {:DOWN, ^ref, :process, ^index, :killed}

    replacement = start_supervised!({Index, path: path})
    refute File.exists?(pending)
    assert :ok = Index.put(replacement, @scope, "s1", entry, claim("private"))
    assert {:error, :not_found} = Index.lookup(replacement, @scope, [@key], nil)
  end

  @tag :tmp_dir
  test "opening requires a private directory and leaves shared directory permissions intact", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "shared")
    File.mkdir!(path)
    File.chmod!(path, 0o755)
    assert {:error, {:private_directory_required, _child}} = start_supervised({Index, path: path})
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o755
  end

  @tag :tmp_dir
  test "capacity includes withdrawals, and a limit never blocks forgetting", %{tmp_dir: dir} do
    path = Path.join(dir, "bounded")
    index = start_supervised!({Index, path: path, max_records: 1})
    entry = user("blue")
    assert :ok = Index.put(index, @scope, "s", entry, claim("blue"))
    assert {:error, :capacity} = Index.put(index, @scope, "s", user("red"), claim("red"))
    assert :ok = Index.forget(index, @scope, entry.id)
    assert {:error, :capacity} = Index.put(index, @scope, "s", user("red"), claim("red"))

    assert {:error, :invalid_query} = Index.lookup(index, @scope, [@key, @key], nil)
    assert {:error, :invalid_query} = Index.lookup(index, @scope, [], nil)
    assert {:error, :invalid_scope} = Index.list(index, "")
    assert {:error, :not_found} = Index.forget(index, @scope, "unknown")
  end

  @tag :tmp_dir
  test "one original can supply independent keys, through restart and withdrawal", %{tmp_dir: dir} do
    source = user("amber and ruby")
    {:ok, index} = Index.start_link(path: dir <> "/index")

    for key <- ~w(amber ruby) do
      assert :ok = Index.put(index, @scope, "s", source, %{key: key, excerpt: key})
    end

    GenServer.stop(index)
    {:ok, index} = Index.start_link(path: dir <> "/index")
    assert {:ok, [_, _]} = Index.lookup(index, @scope, ~w(ruby amber), nil)
    assert :ok = Index.forget(index, @scope, source.id)
    assert {:ok, []} = Index.list(index, @scope)
    GenServer.stop(index)
  end

  test "an approval batch is atomic, including on failure and redelivery" do
    index = start_supervised!(Index)
    source = user("amber and ruby")
    claims = for key <- ~w(amber ruby), do: %{key: key, excerpt: key}

    assert {:error, :invalid_record} =
             Index.put(index, @scope, "s", source, claims ++ [%{key: "false", excerpt: "wrong"}])

    assert {:ok, []} = Index.list(index, @scope)
    assert :ok = Index.put(index, @scope, "s", source, claims)
    assert :ok = Index.put(index, @scope, "s", source, Enum.reverse(claims))
    assert {:ok, [_, _]} = Index.lookup(index, @scope, ~w(amber ruby), nil)
    assert :ok = Index.forget(index, @scope, source.id)
    assert :ok = Index.put(index, @scope, "s", source, claims)
    assert {:ok, []} = Index.list(index, @scope)
  end
end
