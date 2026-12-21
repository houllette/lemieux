defmodule Lemieux.Extensions.SourceMemory.Index do
  @moduledoc """
  A host-owned projection of approved, committed source entries.

  Start one child in the host's supervision tree. An index in memory is
  ephemeral. With `:path`, use a dedicated private directory on a POSIX
  filesystem. Native Windows supports the in-memory index. Updates replace
  one source document atomically and reopening reconstructs the key index.
  This covers process restarts. The store does not sync the directory after
  rename, so power-loss durability depends on the host filesystem.
  A second writer cannot open the same directory. The host supplies its own
  authorized scope on every operation. Use separate scopes for principals,
  projects and sharing boundaries such as a session or a persistent agent.

  Deliver the **originating** session's committed `{:entry, entry}` events
  to `put/5` after policy approval. For recovery, read durable transcripts
  under their original grants. Only the suffix after the last fork marker
  belongs to a fork. Ordinary lookups neither open nor replay transcripts.
  A host with asynchronous capture must withhold recall while required
  corrections or revocations are pending.

  A key identifies one question the host knows how to ask. Independent
  sources for the same key conflict until a new approved entry explicitly
  supersedes them. Supersession is independent of delivery order. The index
  accepts a contiguous excerpt of the original text so a model paraphrase
  cannot silently replace source evidence. Hosts can omit sensitive portions
  by selecting only an approved span, or decline to capture the entry.

  Forgetting replaces the indexed excerpt with a tombstone. This preserves
  withdrawal across crash recovery and prevents a forgotten correction from
  reviving its predecessor. The original transcript, dispatched transcripts
  and backups have their own host retention policies. An ephemeral index's
  host must retain withdrawals separately before rebuilding it.
  """

  use GenServer

  alias Lemieux.{Contract, Entry}
  alias Lemieux.Extensions.SourceMemory.Index.Disk

  @max_keys 8
  @max_bytes 4096
  @unix_seconds -(2 ** 63)..(2 ** 63 - 1)
  @type server :: GenServer.server()
  @type attributes :: %{
          required(:key) => String.t(),
          required(:excerpt) => String.t(),
          optional(:range) => [non_neg_integer()],
          optional(:supersedes) => [String.t()],
          optional(:workspace_revision) => String.t() | nil,
          optional(:expires_at) => integer() | nil
        }
  @type evidence :: %{String.t() => term()}
  @type result :: :ok | {:error, term()}

  @doc "Starts a private index. Options are `:name`, `:path` and `:max_records` (default 4096, including tombstones)."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {server_opts, config} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, config, server_opts)
  end

  @doc "Whether this platform supports the private, atomically replaced records used by disk-backed memory."
  @spec disk_supported?(os :: {atom(), atom()}) :: boolean()
  def disk_supported?(os \\ :os.type()), do: Disk.supported?(os)

  @doc "Whether this type of committed entry can provide original evidence. The host still approves the specific source."
  @spec eligible?(entry :: Entry.t()) :: boolean()
  def eligible?(%Entry{meta: %{"synthetic" => flag}}) when flag not in [nil, false], do: false
  def eligible?(%Entry{meta: %{"canonical" => canonical}}) when canonical != true, do: false

  def eligible?(%Entry{type: :user, meta: %{"attribution" => role}}) when role != "user",
    do: false

  def eligible?(%Entry{type: :tool_result, meta: %{"attribution" => role}}) when role != "tool",
    do: false

  def eligible?(%Entry{meta: %{"authored_ranges" => []}}), do: false

  def eligible?(%Entry{type: :tool_result, payload: %{"name" => name}})
      when name in ["agent_memory", "episode_search", "episode_fetch"], do: false

  def eligible?(%Entry{
        type: :tool_result,
        payload: %{"metadata" => %{"evidence_origin" => "derived"}}
      }),
      do: false

  def eligible?(%Entry{type: :user, payload: %{"text" => text} = payload}),
    do: is_binary(text) and is_nil(payload["source"]) and !payload["stop_hook"]

  def eligible?(%Entry{
        type: :tool_result,
        payload: %{"name" => name, "output" => text} = payload
      }),
      do: id?(name) and is_binary(text) and payload["error"] in [nil, false]

  def eligible?(_entry), do: false

  @doc """
  Records an approved source or acknowledges identical redelivery. A tool
  observation needs a workspace revision. A decision may also supply one.
  Expiry is an absolute Unix time in seconds. `:supersedes` names original
  entry IDs for this key within the same scope. Supply a list of up to
  eight claims for one atomic approval. Withdrawal covers the whole source.
  Pass `:range` as `[offset, length]` in UTF-8 bytes to distinguish identical
  occurrences. By default the first match within an authored range wins.
  """
  @spec put(
          index :: server(),
          scope :: String.t(),
          session_id :: String.t(),
          entry :: Entry.t(),
          attrs :: attributes() | [attributes()]
        ) :: result()
  def put(index, scope, session_id, entry, attrs),
    do: project(index, scope, session_id, entry, attrs, entry.seq)

  # The physical offset also orders older, unlinked transcripts where every
  # entry has seq=0. Changing the entry to carry the offset would break its pin.
  @doc false
  @spec project(
          index :: server(),
          scope :: String.t(),
          session_id :: String.t(),
          entry :: Entry.t(),
          attrs :: attributes() | [attributes()],
          position :: non_neg_integer()
        ) :: result()
  def project(index, scope, session_id, entry, attrs, position) do
    batch = List.wrap(attrs)

    if length(batch) in 1..@max_keys do
      case Enum.map(batch, &prepare(scope, session_id, entry, &1, position))
           |> Enum.split_with(&match?({:ok, _}, &1)) do
        {results, []} -> GenServer.call(index, {:put, Enum.map(results, &elem(&1, 1))})
        {_, [error | _]} -> error
      end
    else
      {:error, :invalid_record}
    end
  end

  @doc "Resolves up to eight exact keys in order. Any missing, expired, wrong-revision or conflicting key withholds the batch."
  @spec lookup(
          index :: server(),
          scope :: String.t(),
          keys :: [String.t()],
          workspace_revision :: String.t() | nil
        ) ::
          {:ok, [evidence()]} | {:error, atom()}
  def lookup(index, scope, keys, workspace_revision) do
    if id?(scope) and keys?(keys) and keys != [] and optional_id?(workspace_revision) do
      GenServer.call(index, {:lookup, scope, keys, workspace_revision})
    else
      {:error, :invalid_query}
    end
  end

  @doc "Inspects this scope's retained excerpts, including superseded revisions. Status describes structural precedence."
  @spec list(index :: server(), scope :: String.t()) ::
          {:ok, [evidence()]} | {:error, :invalid_scope}
  def list(index, scope) do
    if id?(scope), do: GenServer.call(index, {:list, scope}), else: {:error, :invalid_scope}
  end

  @doc false
  @spec references(
          index :: server(),
          origin :: String.t(),
          scope :: String.t(),
          revision :: String.t() | nil
        ) :: {:ok, map()} | {:error, :invalid_query}
  def references(index, origin, scope, revision) do
    if id?(origin) and id?(scope) and optional_id?(revision),
      do: GenServer.call(index, {:references, origin, scope, revision}),
      else: {:error, :invalid_query}
  end

  @doc """
  Withdraws one indexed source in its grant. A successful call survives
  identical redelivery. A missing source returns `{:error, :not_found}`.
  If capture is queued, revoke read access, wait for capture to acknowledge
  the source position, and retry withdrawal before restoring the grant.
  """
  @spec forget(index :: server(), scope :: String.t(), entry_id :: String.t()) :: result()
  def forget(index, scope, entry_id), do: GenServer.call(index, {:forget, scope, entry_id})

  @impl true
  def init(opts) do
    with {:ok, config} <- Keyword.validate(opts, [:path, max_records: 4096]),
         limit when is_integer(limit) and limit > 0 <- config[:max_records],
         {:ok, disk, rows} <- Disk.open(config[:path], limit) do
      empty = %{disk: disk, rows: %{}, sources: %{}, heads: %{}, retired: %{}, limit: limit}
      {:ok, Enum.reduce(rows, empty, &install/2)}
    else
      {:error, reason} -> {:stop, reason}
      _invalid -> {:stop, :invalid_configuration}
    end
  end

  @impl true
  def terminate(_reason, state), do: Disk.close(state.disk)

  @impl true
  def handle_call({:put, [first | _] = batch}, _from, state) do
    current = source_rows(state, first["scope"], first["entry_id"])
    pending = Enum.reject(batch, fn row -> Enum.any?(current, &same_claim?(&1, row)) end)
    merged = current ++ pending

    cond do
      Enum.any?(current, &changed?(&1, first)) ->
        {:reply, {:error, :source_changed}, state}

      pending == [] or Enum.any?(current, & &1["forgotten"]) ->
        {:reply, :ok, state}

      not compatible?(merged) ->
        {:reply, {:error, :source_changed}, state}

      length(merged) > @max_keys or map_size(state.rows) + length(pending) > state.limit ->
        {:reply, {:error, :capacity}, state}

      true ->
        write(merged, state)
    end
  end

  def handle_call({:forget, scope, id}, _from, state) do
    case source_rows(state, scope, id) do
      [] ->
        {:reply, {:error, :not_found}, state}

      [%{"forgotten" => true} | _] ->
        {:reply, :ok, state}

      rows ->
        withdrawn =
          Enum.map(rows, fn row ->
            row
            |> Map.take(~w(scope key session_id entry_id revision supersedes))
            |> Map.put("forgotten", true)
          end)

        write(withdrawn, state)
    end
  end

  def handle_call({:lookup, scope, keys, revision}, _from, state) do
    now = System.system_time(:second)

    result =
      Enum.reduce_while(keys, {:ok, []}, fn key, {:ok, acc} ->
        case select(state, scope, key, revision, now) do
          {:ok, row} -> {:cont, {:ok, [public(row) | acc]}}
          error -> {:halt, error}
        end
      end)

    {:reply, with({:ok, rows} <- result, do: {:ok, Enum.reverse(rows)}), state}
  end

  def handle_call({:list, scope}, _from, state) do
    rows =
      for {{^scope, _, id}, row} <- state.rows, !row["forgotten"] do
        heads = state.heads[{scope, row["key"]}]

        status =
          cond do
            !MapSet.member?(heads, id) -> "superseded"
            MapSet.size(heads) > 1 -> "conflict"
            true -> "current"
          end

        row |> Map.delete("scope") |> Map.put("status", status)
      end

    {:reply, {:ok, Enum.sort_by(rows, &{&1["key"], &1["entry_id"]})}, state}
  end

  # A summary depends on the original entries it could read. Returning only
  # live heads would make a withdrawn entry indistinguishable from an ordinary
  # message. Return opaque refusals for those IDs, never another grant's data.
  def handle_call({:references, origin, scope, revision}, _from, state) do
    now = System.system_time(:second)

    current =
      for {^scope, key} <- Map.keys(state.heads),
          {:ok, row} <- [select(state, scope, key, revision, now)],
          into: %{},
          do: {key, row["entry_id"]}

    references =
      Enum.reduce(state.rows, %{}, fn {{grant, key, id}, row}, acc ->
        cond do
          row["session_id"] != origin and not (grant == scope and is_nil(row["session_id"])) ->
            acc

          grant != scope or current[key] != id ->
            Map.put(acc, id, :withheld)

          true ->
            ref = Map.take(row, ~w(key entry_id revision))

            Map.update(acc, id, [ref], &add_reference(&1, ref))
        end
      end)

    {:reply, {:ok, references}, state}
  end

  defp add_reference(:withheld, _), do: :withheld
  defp add_reference(refs, ref), do: [ref | refs]

  defp select(state, scope, key, revision, now) do
    heads = Map.get(state.heads, {scope, key}, MapSet.new())

    candidates =
      for id <- heads,
          row = Map.fetch!(state.rows, {scope, key, id}),
          row["workspace_revision"] in [nil, revision],
          is_nil(row["expires_at"]) or row["expires_at"] > now,
          do: row

    case candidates do
      [only] -> {:ok, only}
      [] -> if MapSet.size(heads) == 0, do: {:error, :not_found}, else: {:error, :stale}
      _conflicting -> {:error, :conflict}
    end
  end

  defp public(record), do: Map.delete(record, "supersedes")

  # Version 1 documents written before capture recorded locators can be
  # replayed without rewriting them. Older tombstones have no source digest.
  defp same_claim?(%{"range" => _} = current, row), do: current == row

  defp same_claim?(current, row),
    do: current == Map.drop(row, ~w(range position occurred_at attribution))

  defp changed?(%{"revision" => revision, "session_id" => origin}, row),
    do: row["revision"] != revision or row["session_id"] != origin

  defp changed?(_legacy, _row), do: false

  defp compatible?(rows) do
    keys = Enum.map(rows, & &1["key"])

    Enum.uniq(keys) == keys and
      length(Enum.uniq_by(rows, &{&1["session_id"], &1["revision"]})) == 1
  end

  defp source_rows(state, scope, id) do
    for key <- Map.get(state.sources, {scope, id}, []),
        do: Map.fetch!(state.rows, {scope, key, id})
  end

  defp write(rows, state) do
    case Disk.write(state.disk, rows) do
      :ok -> {:reply, :ok, Enum.reduce(rows, state, &install/2)}
      error -> {:reply, error, state}
    end
  end

  defp install(row, state) do
    scope = row["scope"]
    id = row["entry_id"]
    key = {scope, row["key"]}
    parents = MapSet.new(row["supersedes"])
    retired = Map.update(state.retired, key, parents, &MapSet.union(&1, parents))

    heads =
      state.heads
      |> Map.get(key, MapSet.new())
      |> MapSet.put(id)
      |> MapSet.difference(parents)

    live =
      if row["forgotten"] || MapSet.member?(retired[key], id),
        do: MapSet.delete(heads, id),
        else: heads

    %{
      state
      | heads: Map.put(state.heads, key, live),
        retired: retired,
        sources:
          Map.update(state.sources, {scope, id}, [row["key"]], &Enum.uniq([row["key"] | &1])),
        rows: Map.put(state.rows, {scope, row["key"], id}, row)
    }
  end

  defp prepare(scope, session_id, entry, attrs, position) do
    with true <- eligible?(entry) or {:error, :ineligible},
         true <- id?(scope) and id?(session_id) and id?(entry.id),
         %{excerpt: text, key: key} <- attrs,
         true <- id?(key),
         [_, _] = range <- locate(text, entry, attrs[:range]),
         parents = Map.get(attrs, :supersedes, []),
         true <- keys?(parents) and entry.id not in parents,
         revision = attrs[:workspace_revision],
         true <- valid_revision?(entry.type, revision),
         expires = attrs[:expires_at],
         true <- is_nil(expires) or expires in @unix_seconds do
      {:ok,
       %{
         "scope" => scope,
         "key" => key,
         "session_id" => session_id,
         "entry_id" => entry.id,
         "revision" => Contract.sha256(Entry.encode!(entry)),
         "position" => position,
         "occurred_at" => DateTime.to_iso8601(entry.at),
         "attribution" => if(entry.type == :user, do: "user", else: "tool"),
         "range" => range,
         "excerpt" => text,
         "supersedes" => Enum.sort(parents),
         "expires_at" => expires,
         "workspace_revision" => revision,
         "kind" => if(entry.type == :user, do: "decision", else: "observation"),
         "tool" => if(entry.type == :tool_result, do: entry.payload["name"])
       }}
    else
      {:error, :ineligible} = error -> error
      _invalid -> {:error, :invalid_record}
    end
  end

  @doc "Checks a quote against the original parts of an eligible transcript message."
  @spec valid_excerpt?(text :: term(), entry :: Entry.t()) :: boolean()
  def valid_excerpt?(text, entry), do: eligible?(entry) and not is_nil(locate(text, entry, nil))

  @doc false
  @spec span(text :: term(), entry :: Entry.t(), range :: term()) :: [non_neg_integer()] | nil
  def span(
        text,
        %Entry{type: :assistant, payload: %{"content" => [%{"type" => "text", "text" => body}]}} =
          entry,
        range
      ),
      do: locate_in(text, body, entry.meta, range)

  def span(text, entry, range), do: if(eligible?(entry), do: locate(text, entry, range))

  defp locate(text, entry, wanted) do
    field = if entry.type == :user, do: "text", else: "output"
    locate_in(text, entry.payload[field], entry.meta, wanted)
  end

  defp locate_in(text, source, meta, wanted)
       when is_binary(source) and is_binary(text) and byte_size(text) in 1..@max_bytes do
    ranges = Map.get(meta, "authored_ranges", [[0, byte_size(source)]])

    if String.valid?(text) and is_list(ranges) do
      Enum.find_value(ranges, &match_range(&1, source, text, wanted))
    end
  end

  defp locate_in(_text, _source, _meta, _wanted), do: nil

  defp match_range([offset, size], source, text, wanted)
       when is_integer(offset) and is_integer(size) and offset >= 0 and size > 0 and
              offset + size <= byte_size(source) do
    find_span(wanted, source, text, offset, size)
  end

  defp match_range(_, _, _, _), do: nil

  defp find_span(nil, source, text, offset, size) do
    case :binary.match(source, text, scope: {offset, size}) do
      :nomatch -> nil
      {start, len} -> [start, len]
    end
  end

  defp find_span([start, len] = wanted, source, text, offset, size)
       when is_integer(start) and start >= offset and len === byte_size(text) and
              start + len <= offset + size do
    if binary_part(source, start, len) == text, do: wanted
  end

  defp find_span(_, _, _, _, _), do: nil
  defp valid_revision?(:tool_result, revision), do: id?(revision)
  defp valid_revision?(_user, revision), do: optional_id?(revision)
  defp optional_id?(nil), do: true
  defp optional_id?(value), do: id?(value)

  defp keys?(values) when is_list(values) and length(values) <= @max_keys,
    do: Enum.all?(values, &id?/1) and Enum.uniq(values) == values

  defp keys?(_invalid), do: false
  defp id?(value), do: is_binary(value) and byte_size(value) in 1..256 and String.valid?(value)
end
