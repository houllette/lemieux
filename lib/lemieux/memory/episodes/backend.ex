defmodule Lemieux.Memory.Episodes.Backend do
  @moduledoc """
  A trusted host's store for `Lemieux.Memory.Episodes`. Keep a separate
  commit order per opaque scope. The host supplies the state and owns
  connections, retention, recovery and any processes.

  * `apply_event/3` atomically installs all approved spans, a withdrawal,
    a derived search hint or a replay cutoff. Acknowledge only a committed
    change or identical replay. Preserve supersession even for an unknown
    predecessor. Never replace a failed read with an empty store.
  * `search/3` narrows the bound scope by the validated query. Call
    `access.permit.(reference)` **before** scoring each candidate and every
    contributor to a derived hint. Return at most `query.limit` ordered
    references. An empty list means no match.
  * `fetch/4` resolves the exact ordered key and revision pairs against
    current authority. A radius expands a single pin within its episode.
    Recheck each neighbor. Return all the requested evidence or an error.
  * `references/3` supplies the local origin's projection for compaction.
    Include opaque refusals for retired or inaccessible entries and the
    durable cutoff. Omitting them would make a withdrawn message look like
    untracked dialogue.

  * Optional `candidates/3` enumerates up to 128 current references for
    explicitly approved embedding, most recent first. Apply every supplied
    filter and permission before limiting. Never send text to an encoder
    here. Without this callback searches use word matches alone.
  * Optional `verify/3` checks up to 128 earlier citations together during
    projection. Resolve each as a separate radius-zero fetch, omitting
    any that are no longer authorized. The fallback uses `fetch/4`.

  The read callbacks receive a scope, its epoch-bound digest and a source
  permission predicate. Run policy outside the writer's critical section.
  A reference carries no excerpt. Add only `"excerpt"` to it on fetch.
  `Lemieux.Memory.Episodes.Local` implements both reference stores.
  """
  @type access :: %{scope: String.t(), binding: String.t(), permit: (map() -> boolean())}
  @type event :: {:put, map()} | {:forget, String.t()} | {:prune, map()} | {:summary, map()}
  @type result :: {:ok, [map()]} | {:error, term()}
  @type pins :: [{String.t(), String.t()}]
  @callback apply_event(state :: term(), scope :: String.t(), event :: event()) ::
              :ok | {:error, term()}
  @callback search(state :: term(), access :: access(), query :: map()) :: result()
  @callback fetch(
              state :: term(),
              access :: access(),
              pins :: pins(),
              radius :: non_neg_integer()
            ) ::
              result()
  @callback verify(state :: term(), access :: access(), pins :: pins()) :: result()
  @callback candidates(state :: term(), access :: access(), query :: map()) :: result()
  @optional_callbacks verify: 3, candidates: 3

  @callback references(state :: term(), access :: access(), origin :: String.t()) ::
              {:ok, integer(), %{String.t() => [map()] | :withheld}} | {:error, term()}
end
