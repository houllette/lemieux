defmodule Lemieux.Extensions.Browser.Driver do
  @moduledoc """
  The trusted browser boundary for an embedding host.

  All callbacks for one browser run in the same short-lived worker. Keep
  resources linked to or monitoring that process. Cancellation may kill it
  during any callback, including start and close. Enforce `config.origins`
  on all traffic, including redirects, subresources and sockets. Its value
  is `:public` for public destinations or a list of exact origins. The host
  supplies the environment and any authorized identity out of band.

  Return the actual engine build at startup. A snapshot contains string keys
  url, title, text and actions. Each action has a unique ref prefixed with
  the supplied nonce and a dash, an operation (click, fill, select or
  scroll) and a label. A link can also include its absolute HTTP(S) `href`.
  Mark any incomplete list with actions_truncated: true
  so plans cannot infer uniqueness from a partial result.
  Save identity and form guards privately. Recheck them
  immediately before input. Return :stale only when no input was sent. Other
  failures during input are treated as potentially committed and never replayed.

  Supply a complete PNG of the configured viewport (up to 6,000,000 bytes)
  for each screenshot. A missing or mismatched screenshot fails the check.

  An optional document projection is used only for separately approved
  public rendering. It returns bounded HTML, final URL, readiness and
  truncation, never a live handle. Callback error details stay private.
  """

  alias Lemieux.Extensions.Browser

  @callback start(state :: term(), config :: Browser.t(), context :: map()) ::
              {:ok, handle :: term(), build :: String.t()} | {:error, term()}
  @callback navigate(handle :: term(), url :: String.t()) :: :ok | {:error, term()}
  @callback snapshot(handle :: term(), nonce :: String.t()) :: {:ok, map()} | {:error, term()}
  @callback act(handle :: term(), args :: map()) :: :ok | :stale | {:error, term()}
  @callback screenshot(handle :: term()) :: {:ok, binary()} | {:error, term()}
  @callback document(handle :: term()) :: {:ok, map()} | {:error, term()}
  @callback close(handle :: term()) :: term()
  @optional_callbacks document: 1
end
