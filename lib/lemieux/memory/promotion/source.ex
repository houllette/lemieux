defmodule Lemieux.Memory.Promotion.Source do
  @moduledoc false

  alias Lemieux.{Contract, Entry}
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.{Event, Evidence}

  # The host's reader and transcript resolver are independent authorities.
  # Neither a cached search result nor an immutable transcript alone proves
  # the span is still approved. Never ask for text before consent.
  @doc "Resolves a pinned source to its recorded decision and transcript entry."
  @spec resolve(policy :: map(), key :: String.t(), pin :: map()) ::
          {:ok, map(), Entry.t()} | {:error, term()}
  def resolve(policy, key, pin) do
    with true <- Evidence.valid_ref?(pin),
         :ok <- consent(policy, key, pin),
         {:ok, %Episodes{} = grant} <- policy.reader.(),
         {:ok, [row]} <- Episodes.fetch(grant, [pin]),
         :ok <- user_span(row),
         {:ok, %Entry{type: :user} = entry} <- policy.source.(row["session_id"], row["entry_id"]),
         true <- original?(entry, row, grant) or {:error, :invalid_source},
         {:ok, %Episodes{} = current} <- policy.reader.(),
         {:ok, [^row]} <- Episodes.fetch(current, [pin]),
         :ok <- consent(policy, key, pin) do
      {:ok, row, entry}
    else
      {:error, reason}
      when reason in [:unauthorized, :reference_only, :invalid_source, :capture_pending] ->
        {:error, reason}

      :deny ->
        {:error, :unauthorized}

      _ ->
        {:error, :stale}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp consent(policy, key, pin) do
    if policy.consent.(policy.scope, key, pin) == :allow, do: :ok, else: {:error, :unauthorized}
  end

  defp user_span(%{"attribution" => "user", "excerpt" => text}) do
    if byte_size(text) <= 512, do: :ok, else: {:error, :reference_only}
  end

  defp user_span(_), do: {:error, :invalid_source}

  defp original?(entry, row, grant) do
    entry.id == row["entry_id"] and entry.meta["origin"] != "operator" and
      Event.eligible?(entry, grant) and
      Contract.sha256(Entry.encode!(entry)) == row["source_revision"] and
      Index.span(row["excerpt"], entry, row["range"]) == row["range"]
  end

  @doc "Determines the source expiry using its recorded time and any lifetime limit."
  @spec expiry(entry :: Entry.t(), row :: map(), ttl :: pos_integer() | nil) ::
          {:ok, integer() | nil} | {:error, term()}
  def expiry(entry, row, ttl) do
    at = DateTime.to_unix(entry.at)

    expires =
      Enum.min(Enum.reject([row["expires_at"], ttl && at + ttl], &is_nil/1), fn -> nil end)

    cond do
      is_nil(expires) -> {:ok, nil}
      expires <= System.system_time(:second) -> {:error, :expired}
      (expires - at) not in 1..315_360_000 -> {:error, :invalid_ttl}
      true -> {:ok, expires}
    end
  end
end
