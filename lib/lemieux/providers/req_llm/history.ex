defmodule Lemieux.Providers.ReqLLM.History do
  @moduledoc false

  alias Lemieux.Entry
  alias Lemieux.ModelSpec
  alias Lemieux.Providers.ReqLLM.Connection
  alias Lemieux.Providers.ReqLLM.Wire
  alias Lemieux.Request
  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails

  @doc "Reconstructs the request history in the message format accepted by the target model."
  @spec context(request :: Request.t(), target_model :: String.t() | LLMDB.Model.t()) ::
          Context.t()
  def context(%Request{} = request, %{provider: provider, id: id}),
    do: context(request, ModelSpec.join(Atom.to_string(provider), id))

  def context(%Request{} = request, target_model) when is_binary(target_model) do
    system = if request.system, do: [Context.system(request.system)], else: []
    thinking = thinking_policy(request.model, target_model)

    policy = %{
      mode: media_mode(target_model),
      accepts: catalog_modalities(target_model),
      replay:
        if(request.model == target_model and Wire.persistent?(request.params), do: target_model)
    }

    messages =
      request.entries
      |> without_abandoned_attempts()
      |> Enum.flat_map(&messages(&1, thinking, policy))
      |> settle_follow_ups()
      |> tool_error_metadata(target_model)

    Context.new(system ++ messages)
  end

  @doc "Returns published input types or an unknown result for an unavailable catalog."
  @spec catalog_modalities(spec :: String.t()) :: [atom()] | :unknown
  def catalog_modalities(spec) do
    case Connection.model(spec) do
      {:ok, %{modalities: %{input: [_ | _] = input}}} -> input
      _unknown -> :unknown
    end
  rescue
    # The catalog lives behind an application a low-level caller may not have
    # started; not knowing is the honest answer then too.
    _error -> :unknown
  end

  # Where an image or a document from a tool result goes. Claude, Gemini and
  # Bedrock's Converse take them inside the tool result itself, which is where
  # the model looks for what its call returned. OpenAI-compatible chat wires
  # accept images only in a user message — a tool message carrying one is
  # refused — so for every other wire they follow the run of tool results in
  # one user message, the standard workaround, labelled with the call they
  # came from.
  defp media_mode(target_model) do
    cond do
      Wire.claude_wire?(target_model) -> :nest
      Wire.wire_provider(target_model) in ~w(google google_vertex amazon_bedrock) -> :nest
      true -> :follow
    end
  end

  # Collects each run of tool messages' follow-up attachments into one user
  # message after the run. Tool results must answer the assistant's calls
  # immediately and together, so nothing may come between them.
  defp settle_follow_ups(items), do: settle(items, [], [])

  defp settle([], settled, pending), do: Enum.reverse(follow_up(pending, settled))

  defp settle([{:follow_up, parts} | rest], settled, pending),
    do: settle(rest, settled, pending ++ parts)

  defp settle([%Message{role: :tool} = message | rest], settled, pending),
    do: settle(rest, [message | settled], pending)

  defp settle([message | rest], settled, pending),
    do: settle(rest, [message | follow_up(pending, settled)], [])

  defp follow_up([], settled), do: settled
  defp follow_up(parts, settled), do: [Context.user(parts) | settled]

  # What happens to an assistant turn's thinking content: `:drop` for a model
  # that does not think, `:signed` for a Claude wire (kept only beside signed
  # Anthropic details), `:keep` otherwise. Reasoning follows the logical model;
  # signatures follow the wire, which is what validates them.
  defp thinking_policy(model, target_model) do
    cond do
      not thinks?(model) -> :drop
      Wire.claude_wire?(target_model) -> :signed
      true -> :keep
    end
  end

  defp without_abandoned_attempts(entries) do
    {kept, _state} =
      entries
      |> Enum.reverse()
      |> Enum.reduce({[], %{next: :end, failed?: false}}, &abandoned/2)

    kept
  end

  # Read from the end, so each entry knows what follows it: the next
  # conversation entry (`:end` when there is none) and whether a provider
  # failure lies in between. A dropped attempt leaves `next` as it was — what
  # follows it follows the attempt before it too.
  defp abandoned(%Entry{type: :assistant} = entry, {kept, state}) do
    if abandoned_attempt?(entry, state),
      do: {kept, %{state | failed?: false}},
      else: {[entry | kept], %{next: :assistant, failed?: false}}
  end

  defp abandoned(%Entry{type: type} = entry, {kept, _state}) when type in [:user, :tool_result],
    do: {[entry | kept], %{next: type, failed?: false}}

  # A provider failure writes its category beside its reason. A budget or loop
  # stop writes an `:error` too, but ends work rather than abandoning an answer.
  defp abandoned(
         %Entry{type: :error, payload: %{"category" => _category}} = entry,
         {kept, state}
       ),
       do: {[entry | kept], %{state | failed?: true}}

  defp abandoned(entry, {kept, state}), do: {[entry | kept], state}

  defp abandoned_attempt?(%Entry{payload: payload}, %{next: next, failed?: failed?}) do
    next in [:end, :assistant] and not match?(%{"tool_calls" => [_ | _]}, payload) and
      (failed? or match?(%{"partial" => true}, payload))
  end

  defp tool_error_metadata(messages, target_model) do
    # req_llm consumes `:is_error` for Anthropic and its cloud hosts, while its
    # OpenAI-style encoder copies metadata verbatim onto the wire. ZAI rejects that
    # field with HTTP 400 after every denied or failed tool, so only transports that
    # consume the annotation receive it. The textual failure and the durable
    # transcript status remain available everywhere.
    if Wire.claude_wire?(target_model) or
         ModelSpec.provider(target_model) in ~w(amazon_bedrock google_vertex) do
      messages
    else
      Enum.map(messages, fn
        %Message{role: :tool} = message ->
          %{message | metadata: Map.delete(message.metadata, :is_error)}

        message ->
          message
      end)
    end
  end

  # A transcript outlives the model that produced it: `lmx --resume ID --model
  # openai:gpt-4o-mini` replays a conversation Claude thought its way through. The
  # thinking stays in the transcript because it happened, and is not sent to a
  # model that has no concept of it. Unknown models keep everything — absent
  # capability data is not evidence of an absent capability, and sending too much
  # is a clear provider error while sending too little is a confident wrong answer.
  defp thinks?(spec) do
    case Connection.model(spec) do
      {:ok, model} ->
        Connection.described?(model) == false or ReqLLM.ModelHelpers.reasoning_enabled?(model)

      _otherwise ->
        true
    end
  rescue
    _error -> true
  end

  defp messages(entry, thinking, media)

  # An attachment-bearing turn is one user message with several content parts, and
  # `req_llm` turns each into whatever the selected provider calls it. Doing that
  # translation here would be the hand-rolled provider adapter this module exists
  # not to be. Matched above the plain clause on purpose: `%{"text" => text}` is a
  # subset match and would shadow this one, dropping every attachment silently.
  defp messages(
         %Entry{type: :user, payload: %{"text" => text, "attachments" => [_ | _] = attachments}},
         _thinking,
         media
       ),
       do: [
         Context.user([
           ContentPart.text(text) | Enum.flat_map(attachments, &attachment(&1, media))
         ])
       ]

  defp messages(%Entry{type: :user, payload: %{"text" => text}}, _thinking, _media),
    do: [Context.user(text)]

  defp messages(%Entry{type: :system, payload: %{"text" => text}}, _thinking, _media),
    do: [Context.system(text)]

  defp messages(
         %Entry{type: :assistant, payload: %{"content" => parts} = payload},
         thinking,
         policy
       ) do
    # The reasoning details have to come along for a model that thinks: they
    # are what the next request replays, and a provider that receives an
    # assistant turn whose thinking has gone missing rejects the whole
    # conversation.
    assistant(sendable_thinking(parts, payload, thinking), payload, thinking != :drop)
    |> restore_replay(payload, policy.replay)
  end

  defp messages(%Entry{type: :tool_result, payload: payload}, _thinking, media) do
    # Anthropic has a first-class `is_error` bit on tool results. Dropping the
    # transcript's error status here made a failed call indistinguishable from
    # a successful one after resume, and made a blank failure look exactly like
    # an empty success even in the request immediately following the call.
    metadata = if payload["error"] == true, do: %{is_error: true}, else: %{}

    # An attachment this model cannot take comes back as a sentence saying so,
    # which belongs with the result's text rather than in a message of its own.
    {notes, parts} =
      payload
      |> Map.get("attachments", [])
      |> Enum.flat_map(&attachment(&1, media))
      |> Enum.split_with(&(&1.type == :text))

    output = Enum.join([tool_result_output(payload) | Enum.map(notes, & &1.text)], "\n")

    tool_result(payload, output, metadata, parts, media.mode)
  end

  defp messages(%Entry{}, _thinking, _media), do: []

  defp tool_result(payload, output, metadata, [], _mode),
    do: [Context.tool_result_message(payload["name"], payload["call_id"], output, metadata)]

  defp tool_result(payload, output, metadata, parts, :nest) do
    content = [ContentPart.text(output) | parts]
    [Context.tool_result_message(payload["name"], payload["call_id"], content, metadata)]
  end

  defp tool_result(payload, output, metadata, parts, :follow) do
    label =
      ContentPart.text("[attached by the #{payload["name"]} call above (#{payload["call_id"]})]")

    [
      Context.tool_result_message(payload["name"], payload["call_id"], output, metadata),
      {:follow_up, [label | parts]}
    ]
  end

  defp sendable_thinking(parts, _payload, :keep), do: parts
  defp sendable_thinking(parts, _payload, :drop), do: Enum.reject(parts, &thinking_part?/1)

  defp sendable_thinking(parts, payload, :signed) do
    if signed_anthropic_thinking?(payload),
      do: parts,
      else: Enum.reject(parts, &thinking_part?/1)
  end

  defp thinking_part?(part), do: part["type"] == "thinking"

  # What req_llm's Anthropic encoder will turn into thinking blocks: a detail
  # from Anthropic carrying its signature, or its redacted form. Details from
  # any other provider are skipped by that encoder, which then falls back to
  # the thinking content — unsigned, and refused.
  defp signed_anthropic_thinking?(%{"reasoning_details" => details}) when is_list(details) do
    Enum.any?(details, fn detail ->
      is_map(detail) and detail["provider"] in ["anthropic", :anthropic] and
        (signed?(detail["signature"]) or redacted?(detail))
    end)
  end

  defp signed_anthropic_thinking?(_payload), do: false

  defp signed?(signature), do: is_binary(signature) and signature != ""

  defp redacted?(%{"encrypted?" => true, "provider_data" => %{"data" => data}}),
    do: is_binary(data) and data != ""

  defp redacted?(_detail), do: false

  defp tool_result_output(%{"error" => true} = payload) do
    case payload["output"] do
      output when is_binary(output) ->
        if String.trim(output) == "",
          do: "[tool failed without an error message]",
          else: output

      _missing ->
        "[tool failed without an error message]"
    end
  end

  defp tool_result_output(payload), do: payload["output"]

  # An assistant turn stripped down to nothing is dropped rather than sent
  # empty: providers reject a contentless assistant message as readily as they
  # reject thinking they do not understand, and a turn that was only thinking
  # said nothing the conversation needs — nor can it be a request's last
  # message, whose final block carries Anthropic's cache breakpoint and a
  # thinking block may not.
  defp assistant(parts, payload, thinks?) do
    calls = tool_calls(payload)

    cond do
      is_nil(calls) and Enum.all?(parts, &thinking_part?/1) ->
        []

      parts == [] ->
        [Context.assistant([], tool_calls: calls)]

      true ->
        message = Context.assistant(Enum.map(parts, &content_part/1), tool_calls: calls)
        [%{message | reasoning_details: if(thinks?, do: reasoning_details(payload))}]
    end
  end

  # The ordered output includes hosted clock events and encrypted reasoning.
  # Reconstructing it from rendered text and local calls loses both. Restore
  # only for the same model in persistent mode, including tool-only messages.
  defp restore_replay(
         [message],
         %{"responses_replay" => %{"model" => model, "items" => items}},
         "openai:" <> _ = model
       )
       when is_list(items) do
    replay = %{provider: :openai, items: items}
    [%{message | metadata: Map.put(message.metadata, :responses_replay, replay)}]
  end

  defp restore_replay(messages, _payload, _model), do: messages

  defp tool_calls(%{"tool_calls" => calls}) when is_list(calls) do
    Enum.map(calls, &{&1["name"], &1["arguments"] || %{}, [id: &1["id"]]})
  end

  defp tool_calls(_payload), do: nil

  # An attachment whose shape this build does not recognise is dropped rather than
  # sent. Transcripts are forward-compatible within a schema version, so a newer
  # lemieux may have written a kind this one has no part type for, and a message
  # assembled out of `nil` is a provider 400 on a turn whose text was fine.
  # An image for a model the catalog says cannot view images is a refusal of the
  # whole request, and of every later one, since the transcript keeps it: a
  # `/model` switch from Claude to a text-only model would otherwise end the
  # session. So it is described instead. Only a known absence counts — a model
  # the catalog has no data for keeps receiving what the person attached, as it
  # always did. Documents are left alone: the catalog is patchier about PDFs
  # than images, and one wrongly withheld is a file the person asked about.
  defp attachment(%{"kind" => "image"} = attachment, %{accepts: [_ | _] = accepts}) do
    if :image in accepts,
      do: attachment(attachment),
      else: [ContentPart.text(unsent(attachment))]
  end

  defp attachment(attachment, _media), do: attachment(attachment)

  defp unsent(%{"path" => path}) when is_binary(path) and path != "",
    do: "[the image #{path} is not shown: the current model cannot view images]"

  defp unsent(_attachment), do: "[an image is not shown: the current model cannot view images]"

  defp attachment(%{"kind" => "image", "data" => data, "media_type" => media_type}),
    do: decoded(data, &ContentPart.image(&1, media_type))

  defp attachment(%{"kind" => "document", "data" => data} = binary),
    do: decoded(data, &ContentPart.file(&1, file_name(binary), binary["media_type"]))

  defp attachment(%{"text" => text}) when is_binary(text), do: [ContentPart.text(text)]
  defp attachment(_unknown), do: []

  # A provider that takes a document by name (OpenAI's `input_file`) wants one;
  # an MCP server's embedded resource may not have given it any.
  defp file_name(%{"path" => path}) when is_binary(path) and path != "", do: Path.basename(path)
  defp file_name(%{"media_type" => "application/pdf"}), do: "document.pdf"
  defp file_name(_binary), do: "document"

  # Base64 in the transcript, raw in the content part: every provider encoder
  # in `req_llm` calls `Base.encode64/1` on `:data` itself, so handing it
  # already-encoded bytes would send a base64 of a base64. A blob that will
  # not decode is dropped for the same reason an unknown kind is.
  defp decoded(data, build) when is_binary(data) do
    case Base.decode64(data) do
      {:ok, bytes} -> [build.(bytes)]
      :error -> []
    end
  end

  defp decoded(_data, _build), do: []

  defp content_part(%{"type" => "text", "text" => text}), do: ContentPart.text(text)
  defp content_part(%{"type" => "thinking", "text" => text}), do: ContentPart.thinking(text)

  defp reasoning_details(%{"reasoning_details" => details}) when is_list(details) do
    Enum.map(details, fn detail ->
      %ReasoningDetails{
        text: detail["text"],
        signature: detail["signature"],
        encrypted?: detail["encrypted?"] == true,
        provider: Connection.provider_atom(detail["provider"]),
        format: detail["format"],
        index: detail["index"] || 0,
        provider_data: detail["provider_data"] || %{}
      }
    end)
  end

  defp reasoning_details(_payload), do: nil
end
