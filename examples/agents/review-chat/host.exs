defmodule ReviewChat.ReadBuild do
  @moduledoc "The application picks one build artifact. The model supplies no path."
  @behaviour Lemieux.Tool

  def name, do: "read_build"
  def description, do: "Read the recorded inventory build result."
  def schema, do: %{"type" => "object", "properties" => %{}, "additionalProperties" => false}

  def run(_args, _context) do
    case File.read(Path.join(__DIR__, "build.json")) do
      {:ok, result} -> {:ok, result}
      {:error, _} -> {:error, "Build record unavailable"}
    end
  end
end

defmodule ReviewChat do
  @moduledoc "A worker in the embedding application supplies policy, tools and routing."
  alias Lemieux.Agent.Channel
  alias Lemieux.Agent.Definition

  @spec bind(name :: String.t(), opts :: keyword()) :: {:ok, Channel.t()} | {:error, term()}
  def bind(name, opts) do
    registry = [ReviewChat.ReadBuild]
    opts = Keyword.merge(opts, tool_registry: registry, allow_tools: ["read_build"])

    with {:ok, definition} <- Definition.load(__DIR__, tool_registry: registry),
         do: Channel.bind(definition, name, opts)
  end
end

defmodule ReviewChat.Slack do
  @moduledoc "Normalize Events API records already authenticated and saved by the host."
  @behaviour Lemieux.Agent.Channel.Adapter

  alias Lemieux.Agent.Channel

  def name, do: "slack"

  def decode(state, %{
        "type" => "event_callback",
        "event_id" => id,
        "event" => %{"user" => user, "channel" => room, "ts" => ts, "text" => text} = event
      })
      when is_binary(text) do
    mention = "<@" <> state.bot <> ">"
    thread = event["thread_ts"]

    cond do
      user == state.bot or room != state.room or event["bot_id"] != nil or
          event["subtype"] != nil ->
        :ignore

      event["type"] == "app_mention" ->
        message(id, room, thread || ts, "mention", String.replace(text, mention, ""))

      event["type"] == "message" and is_binary(thread) and not String.contains?(text, mention) ->
        message(id, room, thread, "thread_reply", text)

      true ->
        :ignore
    end
  end

  def decode(_, _), do: :ignore

  defp message(id, room, root, trigger, text) do
    {:ok, %{id: id, conversation: [room, root], trigger: trigger, text: String.trim(text)}}
  end

  # Obtain the actor from the verified record. A worker cannot substitute
  # another prompt, team or destination under an existing job reference.
  def authorize(state, :input, %{address: address, message: message}, job) do
    with {:ok, %{"team_id" => team, "event" => %{"user" => user}} = record} <- state.fetch.(job),
         true <- team == address.installation,
         {:ok, ^message} <- decode(state, record),
         {:ok, actor} <- state.actor.(user) do
      {:ok, actor}
    else
      _other -> {:error, :unauthorized}
    end
  end

  def authorize(%{approve: check}, :approval, context, proof), do: check.(context, proof)
  def authorize(_, :approval, _, _), do: {:error, :unauthorized}

  @doc "Construct the chat.postMessage request for this thread from final text alone."
  @spec body(reply :: Channel.reply()) :: map()
  def body(%{address: %{adapter: "slack", conversation: [room, root]}, text: text}) do
    plain =
      text
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")

    %{
      "channel" => room,
      "thread_ts" => root,
      "text" => plain,
      "mrkdwn" => false,
      "unfurl_links" => false,
      "unfurl_media" => false,
      "parse" => "none"
    }
  end
end

defmodule ReviewChat.Inbox do
  @moduledoc "An application's own task view can reuse the reviewer with a distinct policy."
  @behaviour Lemieux.Agent.Channel.Adapter

  def name, do: "inbox"

  def decode(_policy, %{id: id, thread: thread, text: text}),
    do: {:ok, %{id: id, conversation: [thread], trigger: "message", text: text}}

  def decode(_, _), do: :ignore

  def authorize(policy, operation, context, evidence), do: policy.(operation, context, evidence)
end

defmodule ReviewChat.Outbox do
  @moduledoc """
  A local host receipt per reply. Production workers can use a unique row
  in their existing outbox. Only a confirmed absence permits a second send.
  Reconcile after the original worker stops and the transport is checked.
  """
  alias Lemieux.Agent.Channel
  alias ReviewChat.Slack

  @type transport :: (String.t(), map() -> {:ok, String.t()} | {:error, term()})

  @spec deliver(dir :: Path.t(), reply :: Channel.reply(), post :: transport()) ::
          {:ok, String.t()} | {:error, term()}
  def deliver(dir, reply, post) do
    path = path(dir, reply)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(path, "pending", [:exclusive, :sync]) do
      publish(path, reply, post)
    else
      {:error, :eexist} -> receipt(path)
      error -> error
    end
  end

  defp path(dir, reply), do: Path.join(dir, Lemieux.Contract.sha256(reply.id))

  defp publish(path, reply, post) do
    with {:ok, ts} when is_binary(ts) and ts != "" <-
           post.(reply.address.installation, Slack.body(reply)),
         :ok <- confirm(path, ts) do
      {:ok, ts}
    else
      _ambiguous -> {:error, :uncertain}
    end
  end

  defp receipt(path) do
    with {:ok, bytes} <- File.read(path),
         {:ok, %{"ts" => ts}} <- JSON.decode(bytes) do
      {:ok, ts}
    else
      _ambiguous -> {:error, :uncertain}
    end
  end

  @spec reconcile(
          dir :: Path.t(),
          reply :: Channel.reply(),
          outcome :: :absent | {:sent, String.t()}
        ) ::
          :ok | {:error, term()}
  def reconcile(dir, reply, outcome) do
    path = path(dir, reply)

    case File.read(path) do
      {:ok, "pending"} -> reconcile_pending(path, outcome)
      {:ok, _receipt} -> {:error, :check_receipt}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reconcile_pending(path, :absent), do: File.rm(path)
  defp reconcile_pending(path, {:sent, ts}) when is_binary(ts) and ts != "", do: confirm(path, ts)

  defp confirm(path, ts), do: File.write(path, JSON.encode!(%{"ts" => ts}), [:sync])
end
