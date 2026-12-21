defmodule Lemieux.Memory.Promotion do
  @moduledoc """
  Explicit host review of a user-authored episode span for a durable
  `Lemieux.Memory` decision. There is no model tool or automatic approval.

  Use `open/2` once with `initialize: true` for a new private link journal.
  On subsequent opens omit that flag. Protect the journal and the durable store
  together. A missing or damaged journal blocks reads. Use a single journal
  per durable scope on a local Unix filesystem. All readers, writers and
  retention jobs for the scope must use the returned grant. A raw grant or a
  restored older journal bypasses link checks. Keep both out of agent code.

  The returned grant can read and withdraw existing unlinked records.
  It admits new decisions only through `approve/2`. Existing records never
  acquire a link by matching excerpts or entry IDs. `Lemieux.Memory.Review`
  remains the way to review proposed withdrawals.

  The ordinary v1 store and a host's episode collection have independent
  transactions. One scope lock serializes publication. Before recording, a
  durable intent pins the expected predecessor and the exact new citation.
  If the writer disappears, affected reads are withheld until `reconcile/1`
  identifies which revision committed. A link is never sufficient authority.
  Every disclosure rechecks the live episode, consent and original source.
  """
  alias Lemieux.{Contract, Memory}
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Memory.Episodes.Evidence
  alias Lemieux.Memory.Promotion.{Journal, Source}

  @type proposal :: %{
          scope: String.t(),
          key: String.t(),
          source: map(),
          expires_at: integer() | nil,
          previous: map() | nil
        }

  @doc """
  Attaches a host's local promotion journal to a durable grant.

    * `:directory` is an absolute, dedicated directory separate from decision files.
    * `:initialize` creates a new journal on first enrollment only (default false).
    * `:reader` returns `{:ok, current_episode_grant}` or `:deny`.
    * `:consent` receives the opaque durable scope, key and full episode pin.
      Return `:allow` only for an approved binding of the two scopes.
    * `:source` receives origin session and entry IDs and returns
      `{:ok, committed_entry}` from the authoritative transcript or `:error`.

  Keep callbacks local and bounded. They run under the journal lock and
  must never call back into the managed scope or a waiting session.
  """
  @spec open(memory :: Memory.t(), options :: keyword()) :: {:ok, Memory.t()} | {:error, term()}
  def open(%{target: {:session, _}}, _), do: {:error, :durable_grant_required}

  def open(%Memory{promotion: nil} = m, options) do
    with true <- Keyword.keyword?(options),
         {:ok, opts} <-
           Keyword.validate(options, [:directory, :reader, :source, :consent, initialize: false]),
         true <- valid_options?(m, opts) do
      policy = %{
        scope: m.scope,
        path: Path.join(opts[:directory], m.scope),
        reader: opts[:reader],
        source: opts[:source],
        consent: opts[:consent]
      }

      with :ok <- Journal.open(policy, opts[:initialize]), do: {:ok, %{m | promotion: policy}}
    else
      _ -> {:error, :invalid_promotion_grant}
    end
  end

  def open(_, _), do: {:error, :invalid_promotion_grant}

  defp valid_options?(m, opts) do
    dir = opts[:directory]

    is_binary(dir) and Path.type(dir) == :absolute and
      m.target != {:project, Path.join(dir, m.scope)} and
      is_function(opts[:reader], 0) and is_function(opts[:source], 2) and
      is_function(opts[:consent], 3) and is_boolean(opts[:initialize]) and
      (not opts[:initialize] or m.access == :read_write)
  end

  @doc """
  Previews a single full pin from `Lemieux.Memory.Episodes.search/3`. The
  proposal is private. Show its original span, range, scope, expiry, key and
  predecessor to the reviewer. An unavailable linked predecessor exposes only
  its identity for replacement. Decline by discarding the proposal.
  An excerpt over 512 bytes remains an episode (`:reference_only`).
  """
  @spec propose(memory :: Memory.t(), key :: String.t(), pin :: map()) ::
          {:ok, proposal()} | {:error, term()}
  def propose(%{promotion: %{} = policy} = m, key, pin) do
    Journal.run(policy, fn doc ->
      with {:ok, review, _, current} <- prepare(m, doc, key, pin),
           :ok <- distinct(review, current, doc["links"][key]) do
        {:ok, review}
      end
    end)
  end

  def propose(_, _, _), do: {:error, :invalid_promotion_grant}

  defp prepare(%{promotion: policy} = m, doc, key, pin) do
    with :ok <- ready(doc),
         true <- Storage.valid_key?(key),
         {:ok, current} <- head(raw(m), key),
         {:ok, row, entry} <- Source.resolve(policy, key, pin),
         :ok <- Memory.authorize_record(m, key, {row["session_id"], entry}),
         {:ok, expires} <- Source.expiry(entry, row, m.ttl_seconds) do
      previous = preview(policy, doc, current)
      review = %{scope: m.scope, key: key, source: row, previous: previous, expires_at: expires}
      {:ok, review, entry, current}
    else
      false -> {:error, :invalid_key}
      error -> error
    end
  end

  defp head(m, key) do
    case Memory.recall(m, [key]) do
      {:ok, [row]} -> {:ok, row}
      {:error, :not_found} -> {:ok, nil}
      error -> error
    end
  end

  defp preview(_, _, nil), do: nil

  defp preview(policy, doc, row) do
    if readable?(policy, doc, row),
      do: row,
      else: Map.take(row, ~w(entry_id revision)) |> Map.put("state", "withheld")
  end

  defp distinct(%{source: %{"entry_id" => id}}, %{"entry_id" => id}, nil), do: {:error, :unlinked}
  defp distinct(%{source: %{"entry_id" => id}}, %{"entry_id" => id}, _), do: {:error, :conflict}
  defp distinct(_, _, _), do: :ok

  @doc """
  Applies the original host-held proposal under the current grants. Only
  call this after explicit approval. Never accept client-edited fields.
  Retrying the same successful approval returns the current row unchanged.
  """
  @spec approve(memory :: Memory.t(), proposal :: proposal()) :: {:ok, map()} | {:error, term()}
  def approve(
        %{promotion: %{} = policy, scope: scope} = m,
        %{scope: scope, key: _, source: source, expires_at: _, previous: _} = p
      )
      when is_map(source) do
    Journal.run(policy, &apply_review(m, &1, p))
  end

  def approve(_, _), do: {:error, :invalid_proposal}

  defp apply_review(m, doc, p) do
    with {:ok, review, entry, current} <- prepare(m, doc, p.key, Evidence.ref(p.source)) do
      cond do
        retry?(p, review, current, doc["links"][p.key]) -> {:ok, current}
        review != p -> {:error, :conflict}
        true -> publish(m, doc, p, entry, current)
      end
    end
  end

  defp retry?(p, %{previous: row} = review, row, %{"approval" => digest} = link) do
    not is_nil(row) and %{p | previous: row} == review and matches?(row, link) and
      Contract.digest(p) == digest
  end

  defp retry?(_, _, _, _), do: false

  defp publish(m, doc, p, entry, current) do
    link = %{
      "pin" => Evidence.ref(p.source),
      "approval" => Contract.digest(p),
      "expires_at" => p.expires_at,
      "excerpt_sha256" => Contract.sha256(p.source["excerpt"])
    }

    intent = %{"key" => p.key, "before" => current && Contract.digest(current), "link" => link}

    with :ok <- distinct(p, current, doc["links"][p.key]),
         {:ok, links} <- room(m, doc["links"], p.key),
         staged = %{doc | "links" => links, "pending" => intent},
         :ok <- Journal.save(m.promotion, staged) do
      record(m, staged, p, entry, current)
    end
  end

  # A killed prune can reclaim a slot before the obsolete link is
  # dropped. Reclaim such links under the lock before admitting a new
  # key. Never publish a journal the next open would reject as oversized.
  defp room(m, links, key) when map_size(links) >= 128 and not is_map_key(links, key) do
    with {:ok, rows} <- Storage.list(m.target),
         kept = Map.take(links, Enum.map(rows, & &1["key"])),
         true <- map_size(kept) < 128 or {:error, :capacity},
         do: {:ok, kept}
  end

  defp room(_, links, _), do: {:ok, links}

  defp record(m, staged, p, entry, current) do
    ttl = p.expires_at && p.expires_at - DateTime.to_unix(entry.at)

    attrs = %{
      key: p.key,
      excerpt: p.source["excerpt"],
      previous_entry_id: current && current["entry_id"]
    }

    # An authority can change while the durable authorizer is running.
    # Bind the last check to the actual Memory.record/3 call, after the
    # intent is durable and immediately before the predecessor CAS.
    authorize = fn :record, key, source ->
      authorize_commit(m, key, source, p.source)
    end

    grant = %{raw(m) | ttl_seconds: ttl, authorize: authorize}

    case Memory.record(grant, {p.source["session_id"], entry}, attrs) do
      {:ok, row} ->
        with :ok <- finish(m.promotion, staged, row),
             {:ok, [^row]} <- read_after(m, staged, row) do
          {:ok, row}
        end

      {:error, reason} = error
      when reason in [
             :capacity,
             :withdrawn,
             :conflict,
             :expired,
             :read_only,
             :invalid_source,
             :invalid_ttl,
             :unauthorized
           ] ->
        with {:ok, head} <- head(raw(m), p.key),
             :ok <- finish(m.promotion, staged, head),
             do: error

      error ->
        error
    end
  end

  defp authorize_commit(m, key, {_, entry} = source, row) do
    with :ok <- Memory.authorize_record(m, key, source),
         {:ok, ^row, ^entry} <- Source.resolve(m.promotion, key, Evidence.ref(row)) do
      :allow
    else
      _ -> :deny
    end
  end

  defp read_after(m, staged, row) do
    key = row["key"]

    with {:ok, [^row]} <- Memory.recall(raw(m), [key]),
         true <- current?(m.promotion, staged["pending"]["link"], row) do
      {:ok, [row]}
    else
      _ -> {:error, :stale}
    end
  end

  @doc """
  Resolves a lost commit acknowledgement without writing a decision. A
  conflicting third head keeps the scope closed for manual investigation.
  If the episode was withdrawn in the meantime, its link remains unreadable.
  """
  @spec reconcile(memory :: Memory.t()) :: :ok | {:error, term()}
  def reconcile(%{access: :read_only}), do: {:error, :read_only}

  def reconcile(%{promotion: %{} = policy} = m) do
    Journal.run(policy, fn
      %{"pending" => nil} ->
        :ok

      %{"pending" => %{"key" => key}} = doc ->
        with {:ok, row} <- head(raw(m), key), do: finish(policy, doc, row)
    end)
  end

  def reconcile(_), do: {:error, :invalid_promotion_grant}

  defp finish(
         policy,
         %{"pending" => %{"key" => key, "link" => link, "before" => before}} = doc,
         row
       ) do
    cond do
      matches?(row, link) ->
        completed = put_in(doc, ["links", key], link)
        Journal.save(policy, %{completed | "pending" => nil})

      is_nil(row) or Contract.digest(row) == before ->
        Journal.save(policy, %{doc | "pending" => nil})

      true ->
        {:error, :conflict}
    end
  end

  @doc false
  @spec read(memory :: Memory.t(), operation :: :list | {:recall, [String.t()]}) ::
          {:ok, [map()]} | {:error, term()}
  def read(%{promotion: policy} = m, operation) do
    Journal.run(policy, fn doc -> disclose(m, doc, operation) end)
  end

  defp disclose(m, doc, :list) do
    with {:ok, rows} <- Memory.list(raw(m)),
         do: {:ok, Enum.filter(rows, &readable?(m.promotion, doc, &1))}
  end

  defp disclose(m, doc, {:recall, keys}) when is_list(keys) do
    with false <- get_in(doc, ["pending", "key"]) in keys,
         {:ok, rows} <- Memory.recall(raw(m), keys),
         true <- Enum.all?(rows, &readable?(m.promotion, doc, &1)) or {:error, :not_found} do
      {:ok, rows}
    else
      true -> {:error, :reconciliation_required}
      error -> error
    end
  end

  defp disclose(_, _, _), do: {:error, :invalid_key}

  defp readable?(policy, doc, %{"key" => key} = row) do
    case doc["links"][key] do
      nil -> get_in(doc, ["pending", "key"]) != key
      link -> get_in(doc, ["pending", "key"]) != key and current?(policy, link, row)
    end
  end

  defp current?(policy, link, row) do
    with true <- matches?(row, link),
         {:ok, source, _} <- Source.resolve(policy, row["key"], link["pin"]) do
      source["excerpt"] == row["excerpt"]
    else
      _ -> false
    end
  end

  defp matches?(nil, _), do: false

  defp matches?(row, %{"pin" => pin} = link) do
    row["origin"] == "transcript" and row["kind"] == "decision" and
      row["entry_id"] == pin["entry_id"] and row["revision"] == pin["source_revision"] and
      row["session_id"] == pin["session_id"] and row["expires_at"] == link["expires_at"] and
      Contract.sha256(row["excerpt"]) == link["excerpt_sha256"]
  end

  @doc false
  @spec withdraw(memory :: Memory.t(), action :: (Memory.t() -> term()), review :: list()) ::
          :ok | {:error, term()}
  def withdraw(%{promotion: policy} = m, action, review \\ []) do
    Journal.run(policy, &retire(m, &1, action, review))
  end

  defp retire(%{promotion: policy} = m, doc, action, review) do
    with :ok <- ready(doc),
         true <- Enum.all?(review, &valid_review?(policy, doc, &1)),
         :ok <- action.(raw(m)),
         {:ok, rows} <- Storage.list(m.target) do
      kept = Map.take(doc["links"], Enum.map(rows, & &1["key"]))
      if kept == doc["links"], do: :ok, else: Journal.save(policy, %{doc | "links" => kept})
    else
      false -> {:error, :stale}
      error -> error
    end
  end

  defp valid_review?(_, _, nil), do: true
  defp valid_review?(policy, doc, %{"key" => _} = row), do: readable?(policy, doc, row)
  defp valid_review?(_, _, _), do: false

  defp ready(%{"pending" => nil}), do: :ok
  defp ready(_), do: {:error, :reconciliation_required}
  defp raw(m), do: %{m | promotion: nil}
end
