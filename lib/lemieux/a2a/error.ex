defmodule Lemieux.A2A.Error do
  @moduledoc """
  A bounded HTTP client failure for `error_format: :structured`.
  Only correlated JSON-RPC errors carry a numeric `code`. HTTP errors
  carry `status`. Peer text, request headers and endpoints are omitted.
  No error implies that a write is safe to retry.
  """
  @type kind ::
          :rpc
          | :http
          | :deadline
          | :transport
          | :invalid_request
          | :invalid_response
          | :incomplete_response
  @type t :: %__MODULE__{kind: kind(), code: integer() | nil, status: integer() | nil}
  @enforce_keys [:kind]
  defstruct [:kind, :code, :status]
end
