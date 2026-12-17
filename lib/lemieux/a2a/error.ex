defmodule Lemieux.A2A.Error do
  @moduledoc """
  A bounded HTTP client failure for `error_format: :structured`.
  Correlated JSON-RPC errors carry a numeric `code`. HTTP and gRPC errors
  carry their respective `status`. Recognized A2A errors include `reason`. Peer text, request headers and endpoints are omitted.
  No error implies that a write is safe to retry.
  """
  @type kind ::
          :rpc
          | :grpc
          | :http
          | :deadline
          | :transport
          | :invalid_request
          | :invalid_response
          | :incomplete_response
  @type t :: %__MODULE__{
          kind: kind(),
          code: integer() | nil,
          status: integer() | nil,
          reason: String.t() | nil
        }
  @enforce_keys [:kind]
  defstruct [:kind, :code, :status, :reason]

  @doc false
  @spec fail(opts :: keyword(), kind :: kind(), message :: String.t(), attrs :: keyword()) ::
          {:error, t() | String.t()}
  def fail(opts, kind, message, attrs \\ []) do
    if opts[:error_format] == :structured,
      do: {:error, struct!(%__MODULE__{kind: kind}, attrs)},
      else: {:error, message}
  end

  @doc false
  @spec check(result :: :ok | tuple(), opts :: keyword(), kind :: kind()) :: :ok | tuple()
  def check(result, opts, kind \\ :invalid_response)
  def check({:error, text}, opts, kind) when is_binary(text), do: fail(opts, kind, text)
  def check(result, _opts, _kind), do: result
end
