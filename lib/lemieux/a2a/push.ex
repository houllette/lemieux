defmodule Lemieux.A2A.Push do
  @moduledoc """
  Opt-in task notifications. Set the server's `:push_target` to a fast
  function of the authenticated principal and URL. Deny with `:error`, or
  return `{:ok, deliver}` where `deliver.(headers, body)` posts to a trusted
  destination. `https/1` builds a bounded sender for an **already approved**
  URL. Restrict destinations per caller and enforce egress policy at the host.

  Each live configuration has a serial worker. It receives snapshots on state
  changes, including artifacts available at each change. A new registration
  on an existing task also gets its current snapshot. Delivery never blocks
  the agent loop. A POST has one attempt and a 30 second limit. Hosts can provide a
  delivery queue and retry policy. Credentials stay in the worker, outside
  task histories, the journal and configuration responses. Terminal snapshots
  end the worker. Configurations are scoped to the lifetime of this server.
  """

  alias Lemieux.A2A.{Message, Page, Task}

  @type deliver :: (map(), binary() -> term())
  @type target :: (String.t(), String.t() -> {:ok, deliver()} | :error)
  @type prepared :: {map(), deliver()} | nil

  @max_configs 8
  @token_header "x-a2a-notification-token"

  @doc """
  Builds a POST callback for a host-selected HTTPS URL. Never pass an
  unchecked peer URL. Redirects and automatic retries are disabled.
  """
  @spec https(url :: String.t()) :: {:ok, deliver()} | :error
  def https(url) do
    if valid_url?(url) and URI.parse(url).scheme == "https" do
      {:ok,
       fn headers, body ->
         Req.post(url,
           headers: headers,
           body: body,
           redirect: false,
           retry: false,
           decode_body: false,
           receive_timeout: 10_000,
           connect_options: [timeout: 5_000],
           into: fn {:data, _bytes}, pair -> {:halt, pair} end
         )
       end}
    else
      :error
    end
  end

  @doc """
  Checks a decoded webhook against the recipient's private configuration.
  Requires an expected task ID and a nonempty secret. Pass lowercase header
  names and reject duplicates at the HTTP boundary. Acknowledge valid events
  with a 2xx response and handle duplicate deliveries idempotently.
  """
  @spec verify(config :: map(), headers :: map(), payload :: term()) ::
          {:ok, map()} | {:error, :invalid_notification}
  def verify(config, headers, payload) do
    with true <- valid?(config),
         true <- identifier?(config["taskId"]),
         true <- authenticated?(config, headers),
         true <- valid_payload?(payload, config["taskId"]) do
      {:ok, payload}
    else
      _ -> {:error, :invalid_notification}
    end
  end

  defp authenticated?(config, headers) do
    expected = Map.delete(headers(config), "content-type")
    secret = config["token"] || get_in(config, ["authentication", "credentials"])

    header?(secret) and is_map(headers) and
      Enum.all?(expected, fn {key, value} ->
        supplied = headers[key]

        is_binary(supplied) and byte_size(supplied) == byte_size(value) and
          :crypto.hash_equals(supplied, value)
      end)
  end

  defp valid_payload?(%{"task" => %{"id" => id} = task} = payload, id)
       when map_size(payload) == 1,
       do: match?({:ok, _}, Task.from_json(task))

  defp valid_payload?(%{"message" => %{"taskId" => id} = msg} = payload, id)
       when map_size(payload) == 1,
       do: Message.validate(msg) == :ok

  defp valid_payload?(payload, id) when is_map(payload) and map_size(payload) == 1 do
    with [{type, %{"taskId" => ^id, "contextId" => context} = event}] <- Map.to_list(payload),
         true <- identifier?(context) and Message.optional?(event, "metadata", &is_map/1),
         {:ok, _} <- validate_update(type, event) do
      true
    else
      _ -> false
    end
  end

  defp valid_payload?(_, _), do: false

  defp validate_update("statusUpdate", event),
    do: Task.from_json(%{"id" => event["taskId"], "status" => event["status"]})

  defp validate_update("artifactUpdate", event) do
    with true <- Message.fields?(event, [{"append", &is_boolean/1}, {"lastChunk", &is_boolean/1}]) do
      Task.from_json(%{
        "id" => event["taskId"],
        "status" => %{"state" => "TASK_STATE_WORKING"},
        "artifacts" => [event["artifact"]]
      })
    end
  end

  defp validate_update(_, _), do: :error

  @doc false
  @spec valid?(config :: term()) :: boolean()
  def valid?(%{"url" => url} = config) do
    valid_url?(url) and
      Message.fields?(config, [
        {"tenant", &identifier?/1},
        {"id", &identifier?/1},
        {"taskId", &identifier?/1},
        {"token", &header?/1},
        {"authentication", &auth?/1}
      ])
  end

  def valid?(_), do: false

  defp valid_url?(url) when is_binary(url) and byte_size(url) <= 4096 do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, fragment: nil, userinfo: nil}} ->
        scheme in ["https", "http"] and identifier?(host)

      _ ->
        false
    end
  end

  defp valid_url?(_), do: false

  defp auth?(%{"scheme" => scheme} = auth),
    do:
      identifier?(scheme) and Regex.match?(~r/^[a-zA-Z][a-zA-Z0-9.+_-]*\z/, scheme) and
        Message.optional?(auth, "credentials", &header?/1)

  defp auth?(_), do: false
  defp identifier?(s), do: is_binary(s) and byte_size(s) in 1..512

  defp header?(s),
    do: is_binary(s) and byte_size(s) in 1..8192 and Regex.match?(~r/^[\x20-\x7e]+\z/, s)

  defp headers(config) do
    headers = %{"content-type" => "application/a2a+json"}

    headers =
      if config["token"], do: Map.put(headers, @token_header, config["token"]), else: headers

    case config["authentication"] do
      %{"scheme" => scheme, "credentials" => credentials} ->
        Map.put(headers, "authorization", scheme <> " " <> credentials)

      _ ->
        headers
    end
  end

  @doc false
  @spec inline(config :: map() | nil, message :: map(), owner :: String.t(), opts :: keyword()) ::
          {:ok, prepared()} | {:error, String.t(), String.t()}
  def inline(nil, _, _, _), do: {:ok, nil}

  def inline(config, message, owner, opts) do
    # Replaying a send after losing its reply must not register a second
    # destination or exhaust the per-task configuration limit.
    config =
      Map.put_new_lazy(config, "id", fn -> Lemieux.Contract.sha256(message["messageId"]) end)

    prepare(config, message["taskId"], owner, opts)
  end

  defp prepare(config, id, owner, opts) do
    with true <- is_nil(config["taskId"]) or config["taskId"] == id,
         true <- is_nil(config["tenant"]) or config["tenant"] == opts[:tenant],
         {:ok, deliver} when is_function(deliver, 2) <-
           target(opts[:push_target], owner, config["url"]) do
      {:ok, {Map.put_new_lazy(config, "id", &Lemieux.ID.generate/0), deliver}}
    else
      _ -> {:error, "InvalidParams", "unapproved webhook or mismatched notification routing"}
    end
  end

  defp target(resolve, owner, url) do
    resolve.(owner, url)
  catch
    _, _ -> :error
  end

  @doc false
  @spec available?(configs :: map(), prepared :: prepared()) :: boolean()
  def available?(_, nil), do: true

  def available?(configs, {config, _}),
    do: map_size(configs) < @max_configs or Map.has_key?(configs, config["id"])

  @doc false
  @spec attach(tracked :: map(), prepared :: prepared(), when_to_notify :: :snapshot | :on_change) ::
          map()
  def attach(tracked, prepared, when_to_notify \\ :on_change)
  def attach(tracked, nil, _), do: tracked

  def attach(tracked, {config, deliver}, when_to_notify) do
    id = config["id"]

    public =
      config |> Map.take(~w(tenant id url authentication)) |> Map.put("taskId", tracked.task.id)

    public =
      if public["authentication"],
        do: Map.update!(public, "authentication", &Map.take(&1, ["scheme"])),
        else: public

    previous = remove(tracked, id)

    owner = self()
    headers = headers(config)

    pid =
      spawn(fn ->
        Process.flag(:trap_exit, true)
        worker(Process.monitor(owner), deliver, headers)
      end)

    if when_to_notify == :snapshot, do: notify(%{id => {public, pid}}, tracked.task)
    put_in(previous.push[id], {public, pid})
  end

  defp worker(ref, deliver, headers) do
    receive do
      {:DOWN, ^ref, :process, _pid, _reason} ->
        :ok

      {:snapshot, body, terminal} ->
        active = post(ref, deliver, headers, body)
        if active and not terminal, do: worker(ref, deliver, headers)
    end
  end

  # Keep watching for server shutdown while a host callback is blocked.
  # The link also cancels an in-flight delivery when its config is removed.
  defp post(ref, deliver, headers, body) do
    job = spawn_link(fn -> attempt(deliver, headers, body) end)

    receive do
      {:EXIT, ^job, _} ->
        true

      {:DOWN, ^ref, :process, _, _} ->
        Process.exit(job, :kill)
        false
    after
      30_000 ->
        Process.unlink(job)
        Process.exit(job, :kill)
        true
    end
  end

  # The destination and HTTP implementation are a host boundary. Never log
  # the exception since its message can include the request's credentials.
  defp attempt(deliver, headers, body) do
    deliver.(headers, body)
  catch
    _, _ -> :delivery_failed
  end

  @doc false
  @spec notify(configs :: map(), task :: Task.t()) :: :ok
  def notify(configs, task) when map_size(configs) > 0 do
    snapshot = {:snapshot, JSON.encode!(%{"task" => Task.to_json(task)}), Task.terminal?(task)}

    Enum.each(configs, fn
      {_, {_, pid}} when is_pid(pid) -> send(pid, snapshot)
      _ -> :ok
    end)
  end

  def notify(_, _), do: :ok

  defp remove(tracked, id) do
    case Map.pop(tracked.push, id) do
      {nil, _} ->
        tracked

      {{_, pid}, remaining} ->
        if pid, do: Process.exit(pid, :kill)
        %{tracked | push: remaining}
    end
  end

  @doc false
  @spec request(operation :: atom(), params :: map(), tracked :: map(), opts :: keyword()) ::
          {:ok, map(), map()} | {:error, String.t(), String.t()}
  def request(:create_task_push_notification_config, params, tracked, opts) do
    with {:ok, {config, _} = prepared} <- prepare(params, tracked.task.id, tracked.owner, opts),
         true <- available?(tracked.push, prepared) do
      updated = attach(tracked, prepared, :snapshot)
      {:ok, elem(updated.push[config["id"]], 0), updated}
    else
      false -> {:error, "UnsupportedOperation", "task webhook limit reached"}
      error -> error
    end
  end

  def request(:get_task_push_notification_config, params, tracked, _opts) do
    case tracked.push[params["id"]] do
      nil -> {:error, "TaskNotFound", "no such notification configuration"}
      {public, _} -> {:ok, public, tracked}
    end
  end

  def request(:delete_task_push_notification_config, params, tracked, _opts),
    do: {:ok, %{}, remove(tracked, params["id"])}

  def request(:list_task_push_notification_configs, params, tracked, _opts) do
    configs = for {_, {public, _}} <- tracked.push, do: public

    case Page.fetch(configs, params, &{0, &1["id"]}) do
      {:ok, page, token} -> {:ok, %{"configs" => page, "nextPageToken" => token}, tracked}
      {:error, reason} -> {:error, "InvalidParams", reason}
    end
  end
end
