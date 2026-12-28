defmodule LemieuxTest.RecallEvaluation do
  @moduledoc false

  alias Lemieux.{Contract, Embeddings}
  alias Lemieux.Conversation.Command.AgentMemory
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.RankingFixtures, as: Corpus
  alias LemieuxTest.RecallFixtures, as: Fixture

  @spec hashed(model :: String.t()) :: tuple()
  def hashed(_) do
    embedder =
      Embeddings.new("hashed", fn _, texts -> {:ok, Enum.map(texts, &Corpus.hashed/1)} end)

    {embedder, fn -> {:ok, Contract.sha256("hashed-v1")} end}
  end

  # Give each question the same empty conversation. An answer copied
  # into the next question's prompt could otherwise count as a fresh hit.
  @spec trial(context :: map(), project :: map(), truth :: map(), question :: list()) :: map()
  def trial(c, project, truth, [id, text, expected]) do
    {_wall, receipt, row} = verified_turn(c, text)
    actual = delivered(row, project, truth)
    proposal = proposed(receipt["proposal_sha256"], truth)
    target = if is_binary(expected), do: identity(truth, expected)

    %{
      id: id,
      question: kind(expected),
      delivery: score(actual, target),
      proposal: if(proposal, do: score(proposal, target), else: :none),
      proposed_entry: proposal && elem(proposal, 0),
      receipt: reference(receipt),
      outcome: receipt["outcome"],
      support: receipt["support"],
      semantic: receipt["semantic"],
      bytes: receipt["added_bytes"],
      us: receipt["latency_us"]
    }
  end

  @doc "Runs one isolated question and verifies its request, explanation and quoted source."
  @spec verified_turn(context :: map(), text :: String.t()) ::
          {non_neg_integer(), map(), map() | nil}
  def verified_turn(c, text) do
    {session, {Scripted, agent} = provider} = Fixture.start(c, [Scripted.complete("ok")])

    try do
      {wall, {blocks, receipt}} = :timer.tc(fn -> Fixture.ask(session, provider, text) end)
      [request] = Scripted.requests(provider)
      true = receipt["request_id"] == request.context.request_id
      :ok = verify_explanation(session, receipt)
      rows = for e <- request.entries, e.payload["source"] == "source_memory", do: e
      {wall, receipt, delivered_row(blocks, receipt, rows)}
    after
      GenServer.stop(session)
      Agent.stop(agent)
    end
  end

  @spec why(session :: pid()) :: map()
  def why(session) do
    {:ok, json} = AgentMemory.manage({:session, session}, {:agent_memory_why, "session"}, :json)
    JSON.decode!(json)
  end

  @spec verify_explanation(session :: pid(), receipt :: map()) :: :ok
  def verify_explanation(session, receipt) do
    report = why(session)
    true = report["delivered"] == receipt["delivered"]
    outcome = receipt["outcome"]
    ^outcome = report["outcome"]
    true = report["semantic"] == receipt["semantic"]
    true = report["support"] == if(receipt["delivered"], do: receipt["support"])
    true = report["added_bytes"] == receipt["added_bytes"]

    true =
      Enum.map(report["sources"], & &1["entry_id"]) ==
        Enum.map(receipt["sources"], & &1["entry_id"])

    :ok
  end

  defp kind(nil), do: :unsupported
  defp kind(keys) when is_list(keys), do: :conflict
  defp kind(_), do: :answerable

  # Only synthetic source references go in the report. Verify the
  # substantive contents against the actual provider request below.
  defp reference(%{"sources" => []}), do: nil

  defp reference(%{"sources" => [row]}),
    do: Map.take(row, ~w(entry_id revision source_revision episode_revision))

  defp delivered_row([], %{"delivered" => false, "added_bytes" => 0, "sources" => []}, []),
    do: nil

  defp delivered_row(
         [text],
         %{"delivered" => true, "sources" => [source], "added_bytes" => bytes},
         [entry]
       ) do
    ^bytes = byte_size(JSON.encode!(%{"type" => "user", "payload" => entry.payload})) + 1
    [_, data] = String.split(text, "\n", parts: 2)
    [row] = JSON.decode!(data)
    ^source = Map.take(row, Map.keys(source))
    row
  end

  defp delivered(nil, _project, _truth), do: nil

  defp delivered(row, project, truth) do
    key = if row["episode_id"], do: "@" <> row["episode_id"], else: row["key"]
    {id, revision, episode} = Map.fetch!(truth, key)
    ^id = row["entry_id"]
    ^revision = row["source_revision"] || row["revision"]
    ^episode = row["episode_revision"]
    [_, excerpt | _] = Enum.find(project.records, &record?(&1, key))
    ^excerpt = row["excerpt"]
    {id, revision}
  end

  defp record?([key, _ | options], name),
    do: key == name or List.first(options, %{})["also"] == name

  defp proposed(nil, _), do: nil

  defp proposed(digest, truth) do
    [result] =
      for {_, {id, revision, _}} <- truth,
          Contract.sha256(JSON.encode!([id, revision])) == digest,
          uniq: true,
          do: {id, revision}

    result
  end

  @spec identity(truth :: map(), key :: String.t()) :: tuple()
  def identity(truth, key) do
    {id, revision, _} = Map.fetch!(truth, key)
    {id, revision}
  end

  defp score(nil, nil), do: :abstain
  defp score(nil, _), do: :miss
  defp score(value, value), do: :correct
  defp score(_, _), do: :wrong
end
