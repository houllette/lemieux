defmodule Lemieux.A2A.Transport.HTTP do
  @moduledoc """
  Bounded client for A2A 1.0. `:binding` selects `:jsonrpc` (default),
  `:http_json` or `:grpc`. The last uses HTTP/2 and the optional protobuf
  dependency. Set `:tenant` and `:extensions` per interface, or use
  `Lemieux.A2A.negotiate/2` and check the selected endpoint before sending
  credentials. Pass `:verify_card` with a trusted `Lemieux.A2A.Signature` key map
  to require a valid signature on every fetched public or extended card.

  `:stream` selects streaming and receives snapshots, statuses and deltas.
  Sending also accepts `:metadata`, `:history_length`, `:accepted_output_modes`,
  `:push_config` and `:return_immediately`. All operations accept `:headers`,
  `:auth` (Req authentication), `:timeout`, `:max_response_bytes` and
  `:max_frame_bytes`. Redirects and automatic retries are disabled.
  For private CAs and mutual TLS, `:tls` accepts `:cacerts` or `:cacertfile`
  and client `:certfile` and `:keyfile` on HTTPS endpoints. Peer verification
  stays enabled. Use a dedicated `:finch` pool instead for host-managed
  configuration. The pool must support HTTP/2 for gRPC.
  """

  @behaviour Lemieux.A2A.Transport
  alias Lemieux.A2A.{Card, Error, Message, Push, Signature, Task}
  alias Lemieux.A2A.Transport.{Exchange, StreamResponse}

  @impl Lemieux.A2A.Transport
  def handles?(url), do: valid_url?(url)

  @doc "Accepts HTTP(S) URLs with a host and no userinfo, query or fragment."
  @spec valid_url?(url :: term()) :: boolean()
  defdelegate valid_url?(url), to: Exchange

  @impl Lemieux.A2A.Transport
  def send_message(url, message, opts \\ []) do
    message = Message.new(message)
    params = metadata(%{"message" => message, "configuration" => configuration(opts)}, opts)

    if is_pid(opts[:stream]) do
      Exchange.call(url, :send_streaming_message, params, opts)
    else
      with {:ok, result} <- Exchange.call(url, :send_message, params, opts),
           {:ok, response} <- Error.check(send_result(result), opts),
           :ok <-
             Error.check(
               StreamResponse.matches(response, %{
                 operation: :send_message,
                 task_id: message["taskId"],
                 context_id: message["contextId"]
               }),
               opts
             ) do
        {:ok, response}
      end
    end
  end

  @impl Lemieux.A2A.Transport
  def get_task(url, id), do: get_task(url, id, [])

  @spec get_task(url :: String.t(), id :: String.t(), opts :: keyword()) :: tuple()
  @impl Lemieux.A2A.Transport
  def get_task(url, id, opts) do
    params = Map.take(configuration(opts), ["historyLength"]) |> Map.put("id", id)
    task(url, :get_task, params, opts)
  end

  @impl Lemieux.A2A.Transport
  def cancel_task(url, id), do: cancel_task(url, id, [])

  @spec cancel_task(url :: String.t(), id :: String.t(), opts :: keyword()) :: tuple()
  @impl Lemieux.A2A.Transport
  def cancel_task(url, id, opts),
    do: task(url, :cancel_task, metadata(%{"id" => id}, opts), opts)

  defp task(url, method, params, opts) do
    with {:ok, json} <- Exchange.call(url, method, params, opts),
         {:ok, task} <- Error.check(Task.from_json(json), opts),
         :ok <-
           Error.check(
             StreamResponse.matches(task, %{task_id: params["id"], context_id: nil}),
             opts
           ) do
      {:ok, task}
    end
  end

  @impl Lemieux.A2A.Transport
  def card(url), do: card(url, [])

  @spec card(url :: String.t(), opts :: keyword()) :: tuple()
  @impl Lemieux.A2A.Transport
  def card(url, opts), do: operation(url, :card, %{}, opts)

  @doc """
  Returns the public card and its JSON-RPC URL. For negotiated calls including
  tenant routing and alternative bindings use `Lemieux.A2A.negotiate/2`.
  """
  @spec discover(url :: String.t(), opts :: keyword()) ::
          {:ok, Card.t(), String.t()} | {:error, String.t() | Error.t()}
  def discover(url, opts \\ []) do
    with {:ok, card} <- card(url, opts),
         {:ok, endpoint} <- Card.reachable(card, :jsonrpc),
         true <- valid_url?(endpoint) do
      {:ok, card, endpoint}
    else
      :error ->
        Error.fail(opts, :invalid_response, "card offers no compatible JSONRPC 1.0 interface")

      false ->
        Error.fail(opts, :invalid_response, "card offers an invalid endpoint")

      {:error, _} = error ->
        error
    end
  end

  @spec list_tasks(url :: String.t(), params :: map(), opts :: keyword()) :: tuple()
  @impl Lemieux.A2A.Transport
  def list_tasks(url, params, opts \\ []), do: operation(url, :list_tasks, params, opts)

  @spec subscribe(url :: String.t(), id :: String.t(), opts :: keyword()) :: tuple()
  @impl Lemieux.A2A.Transport
  def subscribe(url, id, opts \\ []),
    do: Exchange.call(url, :subscribe_to_task, %{"id" => id}, opts)

  @impl Lemieux.A2A.Transport
  def operation(url, method, params, opts) do
    opts = Keyword.put(opts, :sensitive, method == :create_task_push_notification_config)

    with {:ok, result} <- Exchange.call(url, method, params, opts),
         :ok <- Error.check(check_card(method, result, opts), opts),
         do: Error.check(validate(method, result, params), opts)
  end

  defp check_card(method, json, opts) when method in [:card, :get_extended_agent_card],
    do: Signature.check(json, opts)

  defp check_card(_, _, _), do: :ok

  defp validate(op, json, _) when op in [:card, :get_extended_agent_card],
    do: Card.from_json(json)

  defp validate(
         :list_tasks,
         %{"tasks" => tasks, "nextPageToken" => token, "pageSize" => size, "totalSize" => total} =
           page,
         _
       )
       when is_list(tasks) and is_binary(token) and is_integer(size) and size in 1..100 and
              is_integer(total) and total >= 0 do
    if length(tasks) <= size and Enum.all?(tasks, &match?({:ok, _}, Task.from_json(&1))),
      do: {:ok, page},
      else: invalid()
  end

  defp validate(:list_task_push_notification_configs, %{"configs" => configs} = page, params)
       when is_list(configs) do
    if is_binary(Map.get(page, "nextPageToken", "")) and Enum.all?(configs, &config?(&1, params)),
      do: {:ok, page},
      else: invalid()
  end

  defp validate(:delete_task_push_notification_config, result, _) when result in [nil, %{}],
    do: {:ok, %{}}

  defp validate(op, config, params)
       when op in [:create_task_push_notification_config, :get_task_push_notification_config] do
    if config?(config, params) and params["id"] in [nil, config["id"]],
      do: {:ok, config},
      else: invalid()
  end

  defp validate(_, _, _), do: invalid()
  defp invalid, do: {:error, "invalid agent response"}

  defp config?(config, params),
    do: Push.valid?(config) and is_binary(config["id"]) and config["taskId"] == params["taskId"]

  defp send_result(result) when is_map(result) do
    case Map.take(result, ["task", "message"]) do
      %{"task" => task} = union when map_size(union) == 1 ->
        Task.from_json(task)

      %{"message" => message} = union when map_size(union) == 1 ->
        with :ok <- Message.validate(message), do: {:ok, message}

      _ ->
        {:error, "invalid SendMessage task/message union"}
    end
  end

  defp send_result(_), do: invalid()

  defp configuration(opts) do
    mapping = [
      return_immediately: "returnImmediately",
      history_length: "historyLength",
      accepted_output_modes: "acceptedOutputModes",
      push_config: "taskPushNotificationConfig"
    ]

    for {key, field} <- mapping, Keyword.has_key?(opts, key), into: %{}, do: {field, opts[key]}
  end

  defp metadata(params, opts) do
    if Keyword.has_key?(opts, :metadata),
      do: Map.put(params, "metadata", opts[:metadata]),
      else: params
  end
end
