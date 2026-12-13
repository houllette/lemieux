# Run with mix run examples/knowledge.exs. No database, network or API keys.
defmodule Example.Handbook do
  @behaviour Lemieux.Extensions.Knowledge.Source

  @impl true
  def search(book, query, limit) do
    matches =
      Enum.filter(book, &String.contains?(String.downcase(&1.excerpt), String.downcase(query)))

    {:ok, Enum.take(matches, limit)}
  end

  @impl true
  def fetch(book, keys) do
    {:ok, for(key <- keys, row <- book, row.key == key, do: row)}
  end
end

alias Lemieux.{Harness, Store}
alias Lemieux.Extensions.Knowledge
alias Lemieux.Providers.Scripted

# The caller has access to this entire handbook. A multi-user application
# binds an authenticated corpus and checks current permissions at each read.
book = [
  %{
    key: "retry",
    document_id: "delivery.md",
    locator: "Retries, paragraph 1",
    excerpt: "Use exponential backoff with jitter. Limit delivery to seven attempts."
  }
]

{:ok, harness} =
  Harness.assemble(Harness.new(tools: []), [
    {Knowledge,
     source: {Example.Handbook, book}, scope: "public", epoch: "v1", authorize: fn _ -> :allow end}
  ])

# The next request carries the key and revision from the actual search.
fetch = fn request ->
  entry = Enum.find(request.entries, &(&1.type == :tool_result))
  [row] = entry.payload["structured_content"]["matches"]
  Scripted.tool_call("fetch", "knowledge_fetch", Map.take(row, ["key", "revision"]))
end

cite = fn request ->
  entry = Enum.find(Enum.reverse(request.entries), &(&1.type == :tool_result))
  row = entry.payload["structured_content"]["passage"]
  Scripted.complete(~s(#{row["excerpt"]} [#{row["document_id"]}, #{row["locator"]}]))
end

provider =
  Scripted.new([
    Scripted.tool_call("find", "knowledge_search", %{"query" => "delivery"}),
    fetch,
    cite
  ])

{:ok, supervisor} = Lemieux.Supervisor.start_link(name: Example.Agents)
{:ok, store} = Store.Memory.new()

try do
  {:ok, %{stop_reason: :stop, text: answer}} =
    Lemieux.run("How often should I resend a failed delivery?",
      supervisor: Example.Agents,
      store: store,
      harness: harness,
      model: "test:scripted",
      provider: provider
    )

  IO.puts(answer)
after
  Supervisor.stop(supervisor)
  Store.Memory.close(store)
end
