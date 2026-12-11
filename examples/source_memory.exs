# From the repository root: mix run examples/source_memory.exs
alias Lemieux.{Harness, Session, Store}
alias Lemieux.Extensions.SourceMemory
alias Lemieux.Extensions.SourceMemory.Index
alias Lemieux.Providers.Scripted

# This example host has one authenticated project and one registered export form.
{:ok, runtime} = Lemieux.Supervisor.start_link(name: SourceMemoryExample.Agents)
{:ok, store} = Store.Memory.new()
{:ok, index} = Index.start_link()
base = [supervisor: SourceMemoryExample.Agents, store: store, tools: [], model: "test:scripted"]
scope = "workshop/press"
key = "export.format"

try do
  # The writer explicitly saves this form setting. Only its approved span is indexed.
  setting = "Use format quartz for the press export."
  writer = Scripted.new([Scripted.complete("Saved.")])
  {:ok, committed} = Lemieux.run(setting, [provider: writer] ++ base)
  source = Enum.find(committed.entries, &(&1.type == :user))
  :ok = Index.put(index, scope, committed.session_id, source, %{key: key, excerpt: setting})

  # The host maps authenticated workflow events to their inputs. The event's prose
  # and ordinary chat cannot select this key or change its access grant.
  select = fn
    %{type: :user, payload: %{"source" => "notification", "notification_id" => "export-17"}}, _ ->
      {:ok, [key]}

    _, _ ->
      :skip
  end

  {:ok, harness} =
    Harness.assemble(Harness.new(), [
      {SourceMemory, index: index, select: select, authorize: fn _ -> {:ok, scope, "v1", nil} end}
    ])

  provider = Scripted.new(List.duplicate(Scripted.complete("Done."), 2))
  {:ok, reader} = Lemieux.start_session([harness: harness, provider: provider] ++ base)
  {:ok, %{stop_reason: :stop}} = Session.await(reader, "Tell me about quartz.")
  {:ok, %{"outcome" => "unqualified", "added_bytes" => 0}} = SourceMemory.receipt(reader)

  :ok = Session.subscribe(reader, self())
  event = %{"id" => "export-17", "text" => "Prepare the press export."}
  :ok = Session.deliver_notification(reader, event, follow_up: true)
  id = Session.id(reader)

  receive do
    {:lemieux, ^id, {:finished, :stop}} -> :ok
  after
    5_000 -> raise "export did not finish"
  end

  {:ok, %{"outcome" => "selected", "sources" => [ref]} = receipt} = SourceMemory.receipt(reader)
  true = ref["entry_id"] == source.id
  snapshot = Enum.find(Enum.reverse(Session.snapshot(reader).entries), &(&1.type == :request))
  true = SourceMemory.delivered?(receipt, snapshot.payload)
  IO.puts("Chat added zero bytes. The export received its approved setting.")

  :ok = Index.forget(index, scope, source.id)
  {:error, :not_found} = Index.lookup(index, scope, [key], nil)
after
  Supervisor.stop(runtime)
  GenServer.stop(index)
  Store.Memory.close(store)
end
