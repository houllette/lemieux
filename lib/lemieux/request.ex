defmodule Lemieux.Request do
  @moduledoc """
  One model request, described in lemieux's own terms.

  ## Why the messages are entries

  The obvious design is a list of provider-shaped messages built up as the
  conversation goes. This carries the transcript instead — the same
  `Lemieux.Entry` structs that are on disk — and leaves the translation into
  provider messages to the provider implementation.

  That choice is what makes resume and replay honest rather than approximate.
  A resumed session builds its request from entries read back out of the
  store; a live session builds its request from entries it just wrote. If the
  request were assembled from some other in-memory conversation state, those
  two paths would be different code, and "resume continues exactly where it
  left off" would be a claim nobody could check. Here it is one function of
  one list, and the check is that the lists are equal.

  It also keeps the loop free of provider vocabulary: `Lemieux.Turn` and
  `Lemieux.Session` never mention a message format, so a test double at this
  seam is a few lines rather than a mock of somebody else's struct.

  ## Fields

    * `model` — a `req_llm` model specification, like
      `"anthropic:claude-sonnet-4-5"`, or `"ixway:ID"` with the optional
      Ixway integration. A string rather than a struct so it
      survives a config file, a CLI flag and a database column unchanged.
    * `system` — the system prompt, or `nil`.
    * `entries` — the transcript to send, oldest first. Entries that carry no
      message (a cancellation, say) are dropped by the provider.
    * `tools` — the tools the model may call.
    * `context` — ephemeral host metadata, kept out of generation params.
      A host can set `:audit_entry_ids` to a list of request-local message IDs.
      The dispatch snapshot hashes the final role and payload of each such
      message that survived all request transforms. A preparation hook
      can also set :required_entry_digests to a map of those IDs to
      RequestSnapshot.entry_digest/1 values. If a later hook drops or changes
      a required audited message, the session refuses the request.
    * `params` — provider-neutral generation parameters (`:temperature`,
      `:max_tokens`, …) passed through to `req_llm`.
    * `output_schema` — an optional req_llm structured-output schema. It uses
      the same provider seam as text and tool requests; no provider-specific
      response mode enters the loop.
  """

  alias Lemieux.Entry
  alias Lemieux.Reference

  @type t :: %__MODULE__{
          model: String.t(),
          system: String.t() | nil,
          entries: [Entry.t()],
          tools: [Lemieux.Tool.t()],
          context: map(),
          params: keyword(),
          output_schema: term() | nil
        }

  @enforce_keys [:model]
  defstruct context: %{},
            model: nil,
            system: nil,
            entries: [],
            tools: [],
            params: [],
            output_schema: nil

  @doc """
  Builds a request.
  """
  @spec new(model :: String.t(), opts :: keyword()) :: t()
  def new(model, opts \\ []) when is_binary(model) do
    struct!(%__MODULE__{model: model}, opts)
  end

  # The entry types a provider turns into messages. `entries` also carries the
  # session's own records — every earlier request's snapshot among them, each
  # holding the whole system prompt and tool catalog — which the provider
  # drops. Counted, they made the compaction forecast grow with the number of
  # requests rather than with the conversation: thirty one-line tool calls
  # forecast 120k tokens, and a local model compacted away files it had just
  # read at a third of its fallback window.
  @sent_types [:user, :system, :assistant, :tool_result]

  @doc "Returns the encoded size of the provider-neutral input used for forecasting."
  @spec input_bytes(request :: t()) :: pos_integer()
  def input_bytes(%__MODULE__{} = request) do
    # Count the encoder's output without copying long tool results into
    # a second contiguous binary just to ask for its length.
    request
    |> input(&Reference.estimable/1)
    |> JSON.encode_to_iodata!()
    |> IO.iodata_length()
  end

  # Only the dispatch stack holds this measurement. Keeping it off the
  # request prevents a hook or a retry from inheriting it, and avoids
  # copying the transcript to the provider twice. Context-only annotations
  # can change between preflight and recording.
  @opaque measurement :: {term(), list(), list(), pos_integer()}

  @doc false
  @spec measure_input(request :: t()) :: measurement()
  def measure_input(request),
    do: {request.system, request.entries, request.tools, input_bytes(request)}

  @doc false
  @spec input_bytes(request :: t(), measurement :: measurement() | nil) :: pos_integer()
  def input_bytes(%__MODULE__{system: s, entries: e, tools: t}, {s, e, t, bytes}), do: bytes
  def input_bytes(request, _measurement), do: input_bytes(request)

  # The adapter sends the result and its attachments. Arguments already
  # appear in the assistant's call. Receipts, structured copies of the output
  # and timing data stay available to hooks and to the transcript audit.
  @doc false
  @spec message_payload(entry :: Entry.t()) :: map()
  def message_payload(%Entry{type: :tool_result, payload: payload}),
    do: Map.take(payload, ~w(name call_id output error attachments))

  def message_payload(%Entry{type: type, payload: payload}) when type in @sent_types, do: payload
  def message_payload(%Entry{}), do: %{}

  @doc false
  @spec reusable_prefix(request :: t()) :: t()
  def reusable_prefix(%__MODULE__{context: %{request_local_tail: count}} = request)
      when is_integer(count) and count > 0 do
    sent = Enum.filter(request.entries, &(&1.type in @sent_types))
    %{request | entries: Enum.drop(sent, -count)}
  end

  def reusable_prefix(%__MODULE__{} = request), do: request

  # Hash the real media. The constant-size stand-in is only for sizing:
  # two unrelated screenshots must never identify the same prefix.
  @doc false
  @spec input(request :: t()) :: map()
  def input(%__MODULE__{} = request), do: input(request, &Function.identity/1)

  defp input(request, transform) do
    %{
      "system" => request.system,
      "entries" =>
        for(
          entry <- request.entries,
          entry.type in @sent_types,
          do: %{"type" => entry.type, "payload" => transform.(message_payload(entry))}
        ),
      "tools" => Enum.map(request.tools, &model_descriptor/1)
    }
  end

  @doc false
  @spec model_descriptor(tool :: Lemieux.Tool.t()) :: map()
  def model_descriptor(tool) do
    %{
      "name" => Lemieux.Tool.name(tool),
      "description" => Lemieux.Tool.description(tool),
      "schema" => Lemieux.Tool.schema(tool)
    }
  end

  @doc "Returns a pessimistic, provider-neutral token weight for admission."
  @spec estimated_tokens(request :: t()) :: pos_integer()
  def estimated_tokens(%__MODULE__{} = request),
    do: admission_weight(input_bytes(request), request.params)

  @doc false
  @spec admission_weight(input_bytes :: pos_integer(), params :: keyword()) :: pos_integer()
  def admission_weight(input_bytes, params),
    do: max(input_bytes + Keyword.get(params, :max_tokens, 0), 1)
end
