defmodule Lemieux.Agent.Channel.Turn do
  @moduledoc false
  alias Lemieux.Agent.Channel
  alias Lemieux.Agent.Definition
  alias Lemieux.Contract
  alias Lemieux.Extension.Profile
  alias Lemieux.Session
  alias Lemieux.Session.Document
  alias Lemieux.Store
  alias Lemieux.Transcript

  @identity "lemieux.channel"

  @doc "Runs one inbound channel turn in the bound agent context."
  @spec run(binding :: Channel.t(), id :: String.t(), context :: map(), actor :: String.t()) ::
          {:ok, Channel.reply()} | :ignore | {:error, term()}
  def run(binding, id, %{message: message, address: address}, actor) do
    definition = binding.definition
    spec = definition.channels[binding.name]
    key = Contract.digest(%{session: id, event: message.id})

    event = %{
      namespace: @identity <> "." <> key,
      fingerprint: Contract.digest(%{actor: actor, text: message.text, trigger: message.trigger}),
      identity: %{
        "session_id" => id,
        "profile" => Contract.digest(definition.profile),
        "channel" => Contract.digest(spec)
      },
      reply: %{address: address, id: key, session_id: id},
      message: message,
      actor: actor
    }

    with {:ok, entries} <- history(binding.opts[:store], id),
         reversed = Enum.reverse(entries),
         :ok <- same_binding(reversed, event.identity),
         {:ok, receipt} <- Document.read(reversed, event.namespace) do
      case receipt do
        %{revision: 0} ->
          admit(binding, spec, entries, event)

        %{value: %{"fingerprint" => fingerprint}} when fingerprint != event.fingerprint ->
          {:error, :event_conflict}

        %{revision: 2, value: %{"entry_id" => entry_id, "fingerprint" => _}} ->
          project(event, Enum.find(entries, &(&1.id == entry_id)))

        %{revision: 2, value: %{"failed" => true}} ->
          {:error, :incomplete_turn}

        _interrupted ->
          {:error, :outcome_unknown}
      end
    end
  end

  defp history(store, id) do
    case Store.read(store, id) do
      {:error, :not_found} -> {:ok, []}
      other -> other
    end
  end

  # A deployment must deliberately migrate or version an existing binding.
  # Never silently continue a thread with a changed profile or another agent.
  defp same_binding([], _identity), do: :ok

  defp same_binding(entries, identity) do
    case Document.read(entries, @identity) do
      {:ok, %{revision: 1, value: ^identity}} -> :ok
      _other -> {:error, :binding_changed}
    end
  end

  defp admit(binding, spec, entries, event) do
    started? = Enum.any?(entries, &(&1.type == :user and not Transcript.stop_hook?(&1)))
    triggers = if started?, do: spec["continue_on"], else: spec["start_on"]
    if event.message.trigger in triggers, do: start(binding, entries, event), else: :ignore
  end

  defp start(binding, entries, event) do
    token = make_ref()

    ingress = %{
      owner: self(),
      token: token,
      actor: event.actor,
      adapter: binding.adapter,
      address: event.reply.address
    }

    opts =
      Keyword.take(binding.opts, [
        :provider,
        :store,
        :supervisor,
        :cwd,
        :environment,
        :approval_ttl_ms
      ])

    session_opts =
      [
        id: event.reply.session_id,
        entries: entries,
        harness: binding.harness,
        model: Profile.model(binding.definition.profile),
        lifetime_owner: self(),
        approval_mode: :scoped,
        ingress: {Channel, ingress}
      ] ++ opts

    deadline = System.monotonic_time(:millisecond) + binding.opts[:run_deadline_ms]

    Definition.with_session(session_opts, fn session ->
      # Reserve before any provider or tool work. Losing the worker between
      # this and the final receipt must never silently repeat an effect.
      with :ok <- identify(session, entries, event),
           {:ok, _} <-
             Session.put_document(session, event.namespace, 0, %{
               "fingerprint" => event.fingerprint
             }) do
        await(session, binding.opts, event, token, deadline)
      end
    end)
  end

  defp identify(session, [], event) do
    with {:ok, _} <- Session.put_document(session, @identity, 0, event.identity), do: :ok
  end

  defp identify(_session, _entries, _event), do: :ok

  defp await(session, opts, event, token, deadline) do
    input = [literal: true, attestation: token, on_event: approvals(opts[:on_approval], session)]

    case Session.Await.run(session, event.message.text, input, deadline) do
      {:ok, %{stop_reason: reason, error: nil, entries: entries}}
      when reason in [:stop, :end_turn] ->
        entry = entries |> Enum.reverse() |> Enum.find(&(&1.type == :assistant))
        complete(session, event, entry)

      {:ok, _failed} ->
        failed(session, event)

      {:error, :deadline_exceeded} = error ->
        Session.cancel(session, :deadline_exceeded)
        error

      {:error, _} = error ->
        error
    end
  end

  defp approvals(nil, _session), do: nil

  defp approvals(callback, session) do
    fn
      {:tool_approval, %{id: id} = call} ->
        with {:ok, request} <- Session.approval_request(session, id), do: callback.(request, call)

      _other ->
        :ok
    end
  end

  defp complete(session, event, entry) do
    case project(event, entry) do
      {:ok, _reply} = result ->
        receipt = %{"fingerprint" => event.fingerprint, "entry_id" => entry.id}
        with {:ok, _} <- Session.put_document(session, event.namespace, 1, receipt), do: result

      {:error, _} ->
        failed(session, event)
    end
  end

  defp failed(session, event) do
    receipt = %{"fingerprint" => event.fingerprint, "failed" => true}

    with {:ok, _} <- Session.put_document(session, event.namespace, 1, receipt),
         do: {:error, :incomplete_turn}
  end

  # A receipt points to exactly one committed assistant entry. Never walk
  # backwards looking for an older visible answer if the final one is empty.
  defp project(event, %{type: :assistant} = entry) do
    with false <- entry.payload["partial"] == true,
         {:ok, text} <- Transcript.latest_assistant_text([entry]),
         false <- String.trim(text) == "" do
      {:ok, Map.merge(event.reply, %{entry_id: entry.id, text: text})}
    else
      _other -> {:error, :incomplete_turn}
    end
  end

  defp project(_event, _entry), do: {:error, :incomplete_turn}
end
