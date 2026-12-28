defmodule Lemieux.A2A.Content do
  @moduledoc """
  Host choices at the A2A message boundary. A server can set
  `:prepare_message` to a fast local function of the validated initial
  Message and a context map. The map has `:principal`, `:tenant`, active
  `:extensions`, request `:metadata` and `:accepted_output_modes`. It never
  contains push credentials. Declare the corresponding `:input_modes` and
  `:output_modes` on the server.

  Return one of the following.

    * `{:prompt, text}` to run a bounded session and stream text.
    * `{:prompt, text, render}` to turn the completed model text into a list
      of A2A artifacts. Intermediate text stays private in this mode.
    * `{:auth_required, reason, {:prompt, text}}` to require out-of-band
      authorization before releasing a prompt. The prompt can include a
      renderer. Explain the secure action in `reason`. The optional
      `:authorization_message` callback receives the task and a follow-up
      Message and can return `:deny` or `{:wait, public_explanation}`.
      Only `Lemieux.A2A.Server.resolve_authorization/3` can grant approval.
    * `{:message, agent_message}` for a direct answer with no task or model call.
    * `{:reject, reason}` for a terminal rejected task.
    * `:unsupported` to decline an unsupported media type.

  Keep these transformations pure. They run inside admission and completion.
  User-supplied parts and metadata are untrusted. No URL is dereferenced by
  Lemieux. The default accepts text and the server handles questionnaire
  continuations separately.
  """
  alias Lemieux.A2A.{Message, Task}

  @type render :: (String.t() -> [map()])
  @type result ::
          {:prompt, String.t()}
          | {:prompt, String.t(), render()}
          | {:auth_required, String.t(), {:prompt, String.t()} | {:prompt, String.t(), render()}}
          | {:message, map()}
          | {:reject, String.t()}
          | :unsupported
  @type prepare :: (map(), map() -> result())

  @doc false
  @spec accepts?(message :: map(), opts :: keyword()) :: boolean()
  def accepts?(message, opts) do
    modes = Keyword.get(opts, :input_modes, ["text/plain", "application/json"])
    Enum.all?(message["parts"], &matches?(media(&1), modes))
  end

  defp media(%{"mediaType" => type}) when type != "", do: type
  defp media(%{"text" => _}), do: "text/plain"
  defp media(%{"data" => _}), do: "application/json"
  defp media(_), do: "application/octet-stream"

  defp matches?(media, modes) do
    type = normalize(media)
    [group | _] = String.split(type, "/")
    Enum.any?(modes, &(normalize(&1) in [type, group <> "/*", "*/*"]))
  end

  defp normalize(media),
    do: media |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase(:ascii)

  defp allowed?(part, opts) do
    accepted = opts[:accepted_output_modes]
    type = media(part)

    matches?(type, Keyword.get(opts, :output_modes, ["text/plain"])) and
      (accepted in [nil, []] or matches?(type, accepted))
  end

  @doc false
  @spec supports?(modes :: [String.t()] | nil, opts :: keyword()) :: boolean()
  def supports?(modes, _opts) when modes in [nil, []], do: true

  def supports?(modes, opts) do
    Enum.any?(Keyword.get(opts, :output_modes, ["text/plain"]), &matches?(&1, modes))
  end

  @doc false
  @spec prepare(message :: map(), context :: map(), opts :: keyword()) :: tuple()
  def prepare(message, context, opts) do
    prepare = Keyword.get(opts, :prepare_message, &text/2)
    choice = prepare.(Message.project(message), context)

    validate(
      choice,
      message,
      Keyword.put(opts, :accepted_output_modes, context.accepted_output_modes)
    )
  catch
    _, _ -> invalid()
  end

  defp text(message, _) do
    if Message.text_only?(message) and
         Enum.all?(message["parts"], &(normalize(media(&1)) == "text/plain")),
       do: {:prompt, Message.text(message)},
       else: :unsupported
  end

  @doc false
  @spec discuss(task :: Task.t(), message :: map(), opts :: keyword()) :: tuple()
  def discuss(task, message, opts) do
    reply =
      Keyword.get(opts, :authorization_message, fn current, _ -> {:wait, current.message} end)

    case reply.(task, Message.project(message)) do
      :deny ->
        {:ok, :deny}

      {:wait, text} when is_binary(text) and text != "" ->
        if within_limit?(text, opts), do: {:ok, {:wait, text}}, else: invalid()

      _ ->
        invalid()
    end
  catch
    _, _ -> invalid()
  end

  defp validate({:auth_required, reason, prompt}, message, opts)
       when is_binary(reason) and reason != "" and elem(prompt, 0) == :prompt do
    with true <- within_limit?(reason, opts),
         {:prompt, text, render, nil} <- validate(prompt, message, opts) do
      {:prompt, text, render, reason}
    else
      _ -> invalid()
    end
  end

  defp validate({:prompt, text}, message, opts),
    do: validate({:prompt, text, nil}, message, opts)

  defp validate({:prompt, text, render}, _msg, opts)
       when is_binary(text) and (is_nil(render) or is_function(render, 1)) do
    cond do
      byte_size(text) > Keyword.get(opts, :max_input_bytes, 64_000) or not String.valid?(text) ->
        {:error, "InvalidParams", "prompt exceeds input limit"}

      is_nil(render) and not allowed?(%{"text" => ""}, opts) ->
        {:error, "ContentTypeNotSupported", "text output not accepted"}

      true ->
        {:prompt, text, render, nil}
    end
  end

  defp validate({:message, %{"role" => "ROLE_AGENT"} = response}, message, opts) do
    context = message["contextId"] || response["contextId"] || Lemieux.ID.generate()
    response = Map.put_new(response, "contextId", context)

    if Message.validate(response) == :ok and response["contextId"] == context and
         Enum.all?(response["parts"], &allowed?(&1, opts)) and
         not Map.has_key?(response, "taskId") and within_limit?(response, opts),
       do: {:message, Message.project(response)},
       else: invalid()
  end

  defp validate({:reject, reason}, _message, opts) when is_binary(reason) do
    if within_limit?(reason, opts), do: {:reject, reason}, else: invalid()
  end

  defp validate(:unsupported, _, _),
    do: {:error, "ContentTypeNotSupported", "unsupported content; files and URLs are not fetched"}

  defp validate(_, _, _), do: invalid()
  defp invalid, do: {:error, "InvalidAgentResponse", "invalid host response"}

  defp within_limit?(value, opts),
    do: byte_size(JSON.encode!(value)) <= Keyword.get(opts, :max_output_bytes, 256_000)

  @doc false
  @spec render(
          tracked :: map(),
          ending :: Task.state(),
          reason :: String.t() | nil,
          opts :: keyword()
        ) :: tuple()
  def render(%{render: render} = tracked, :completed, _reason, opts)
      when is_function(render, 1) do
    artifacts = render.(tracked.output)
    opts = Keyword.put(opts, :accepted_output_modes, tracked.accepted_modes)

    if is_list(artifacts) and artifacts != [] and Enum.all?(artifacts, &valid_artifact?(&1, opts)) and
         within_limit?(artifacts, opts),
       do: {%{tracked.task | artifacts: artifacts}, :completed, nil},
       else: {tracked.task, :failed, "Invalid or oversized task artifacts"}
  catch
    _, _ -> {tracked.task, :failed, "Could not render task artifacts"}
  end

  def render(tracked, ending, reason, _opts), do: {tracked.task, ending, reason}

  defp valid_artifact?(artifact, opts),
    do: Task.valid_artifact?(artifact) and Enum.all?(artifact["parts"], &allowed?(&1, opts))
end
