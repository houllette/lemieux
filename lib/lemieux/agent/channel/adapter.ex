defmodule Lemieux.Agent.Channel.Adapter do
  @moduledoc """
  **Experimental.** Not part of the stable public API.

  The host side of a named agent channel.

  Decode one event into a stable external ID, conversation path (for example
  a room and root message), trigger name and plain text. Filter bot traffic
  and unrelated events with `:ignore`. A decoded message has no authority.

  The host authenticates network requests before dispatch. `authorize/4`
  checks the evidence against the address and exact message on every input,
  including retries. Return a bounded opaque actor reference. A separate
  `:approval` check receives the live request audit and decision kind. It
  runs inside session ingress and must be local and bounded. An application
  without approvals should refuse this operation.

  No transport credentials, raw envelope or proof enter the transcript.
  The host publishes the returned reply using its own delivery policy.
  """

  @type message :: %{
          id: String.t(),
          conversation: [String.t()],
          trigger: String.t(),
          text: String.t()
        }
  @type address :: %{
          scope: String.t(),
          agent: String.t(),
          name: String.t(),
          adapter: String.t(),
          installation: String.t(),
          conversation: [String.t()]
        }
  @type context ::
          %{address: address(), message: message()}
          | %{address: address(), request: map(), decision: atom()}

  @callback name() :: String.t()
  @callback decode(state :: term(), event :: term()) ::
              {:ok, message()} | :ignore | {:error, term()}
  @callback authorize(
              state :: term(),
              operation :: :input | :approval,
              context :: context(),
              evidence :: term()
            ) :: {:ok, actor :: String.t()} | {:error, term()}
end
