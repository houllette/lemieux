Code.require_file("../review-chat/host.exs", __DIR__)

defmodule Standing do
  @moduledoc """
  The scheduler passes a trusted route and a verified inbox reference. Each
  mention starts an independent definition. A reply requires only the project
  policy. Workers serialize each job and reconcile uncertain receipts.
  """
  alias Lemieux.Agent.Definition
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.{Contract, Memory, Store}
  alias ReviewChat.{Outbox, Slack}

  @keys %{
    "mention" => [agent: "build.check", project: "build.target", principal: "report.style"],
    "thread_reply" => [project: "build.target"]
  }

  @spec wake(host :: map(), job :: term()) :: {:ok, map()} | {:error, term()}
  def wake(host, job) do
    with {:ok, event} <- verified(host, job),
         {:ok, inputs} <- resolve(host, event),
         {:ok, definition} <- Definition.load(__DIR__),
         id =
           Contract.sha256(
             JSON.encode!([host.team, host.workspace, host.agent, event.message.id])
           ),
         binding = %{"job_id" => id, "inputs" => Contract.digest(%{event: event, inputs: inputs})},
         {:ok, session} <- once(host, definition, binding, event, inputs, job),
         {:ok, result} <-
           Definition.read_result(definition, host.store, session, correlation_ids: binding),
         {:ok, audit} <- audit(host.store, session, inputs),
         :ok <- check(host, job, event, inputs) do
      reply = %{
        id: id,
        address: event.address,
        text: result.structured_result["value"]["summary"]
      }

      receipt = %{job: id, session: session, audit: audit, reply: reply}

      case Outbox.deliver(Path.join(host.root, "outbox"), reply, host.post) do
        {:ok, ts} -> {:ok, Map.put(receipt, :sent, ts)}
        {:error, reason} -> {:error, {reason, receipt}}
      end
    end
  end

  defp verified(host, job) do
    with {:ok, record} <- host.access.fetch.(job),
         {:ok, message} <- Slack.decode(host.access, record),
         true <-
           is_binary(message.id) and message.id != "" and Map.has_key?(@keys, message.trigger),
         address = %{
           installation: host.team,
           conversation: message.conversation,
           adapter: "slack"
         },
         input = %{address: address, message: message},
         {:ok, actor} when is_binary(actor) and actor != "" <-
           Slack.authorize(host.access, :input, input, job),
         :allow <- host.allow.(actor, host.agent, host.workspace, message.trigger) do
      {:ok, Map.put(input, :actor, actor)}
    else
      _ -> {:error, :unauthorized}
    end
  end

  @spec grant(host :: map(), actor :: String.t(), kind :: atom(), opts :: keyword()) ::
          {:ok, Memory.t()} | {:error, term()}
  def grant(host, actor, kind, opts \\ []) do
    parts =
      case kind do
        :agent -> [host.team, host.workspace, actor, host.agent]
        :project -> [host.team, host.workspace]
        :principal -> [host.team, actor]
      end

    Memory.new(
      [directory: Path.join(host.root, "memory"), scope: {kind, JSON.encode!(parts)}] ++ opts
    )
  end

  defp resolve(host, event) do
    Enum.reduce_while(Map.fetch!(@keys, event.message.trigger), {:ok, %{}}, fn {kind, key},
                                                                               {:ok, inputs} ->
      with {:ok, m} <- grant(host, event.actor, kind, access: :read_only),
           {:ok, [row]} <- Memory.recall(m, [key]) do
        {:cont, {:ok, Map.put(inputs, kind, row)}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp check(host, job, event, inputs) do
    with {:ok, ^event} <- verified(host, job),
         {:ok, ^inputs} <- resolve(host, event) do
      :ok
    else
      _ -> {:error, :stale_grant}
    end
  end

  defp once(host, definition, binding, event, inputs, job) do
    path = Path.join(host.root, binding["job_id"])

    with :ok <- File.write(path, "pending", [:exclusive, :sync]) do
      hooks =
        Enum.map(inputs, fn {kind, row} ->
          {:prepare_next_turn, policy(host, job, event, inputs, kind, row)}
        end)

      opts = [
        supervisor: host.runtime,
        store: host.store,
        provider: host.provider,
        hooks: hooks,
        max_requests: 1,
        run_deadline_ms: 10_000,
        correlation_ids: binding
      ]

      with {:ok, run} <- Definition.run(definition, event.message.text, opts),
           :ok <- File.write(path, JSON.encode!(%{"session" => run.session_id}), [:sync]),
           do: {:ok, run.session_id}
    else
      {:error, :eexist} -> saved(path)
      error -> error
    end
  end

  defp saved(path) do
    with {:ok, bytes} <- File.read(path),
         {:ok, %{"session" => id}} when is_binary(id) <- JSON.decode(bytes) do
      {:ok, id}
    else
      _ -> {:error, :uncertain_run}
    end
  end

  defp policy(host, job, event, inputs, kind, row) do
    fn request, ctx ->
      SourceMemory.prepare(request, ctx,
        namespace: "standing.#{kind}",
        trigger: :input,
        required: true,
        timeout_ms: 500,
        select: fn _, _ -> {:ok, [row["key"]]} end,
        authorize: fn _ ->
          if check(host, job, event, inputs) == :ok,
            do: {:ok, row["scope"], "v1", nil},
            else: :deny
        end,
        lookup: fn _, _, _ -> {:ok, [row]} end
      )
    end
  end

  defp audit(store, id, inputs) do
    with {:ok, entries} <- Store.read(store, id) do
      snapshots = for %{type: :request, payload: p} <- entries, into: %{}, do: {p["id"], p}

      rows =
        for %{
              type: :extension_state,
              payload: %{"namespace" => "standing." <> name, "value" => r}
            } <- entries,
            snapshot = snapshots[r["request_id"]],
            SourceMemory.delivered?(r, snapshot),
            into: %{},
            do: {name, r}

      if map_size(rows) == map_size(inputs), do: {:ok, rows}, else: {:error, :missing_receipt}
    end
  end
end
