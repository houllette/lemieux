defmodule Lemieux.CLI.ProjectMemory.CorroborationTest do
  # Keep the real status deadline clear of the full journal rebuild.
  # A timed-out status also reports review_only, even for a verified model.
  use ExUnit.Case, async: true, group: :project_memory_index

  import LemieuxTest.RecallFixtures
  import LemieuxTest.ContinuityFixtures, only: [answers: 1, say: 2]

  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.{Corroboration, Encoder, Index, Status}
  alias Lemieux.{Contract, Embeddings, Session}
  alias Lemieux.Conversation.Command.AgentMemory, as: Command
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Memory.{Episodes, Terms}
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.MemoryQualification.Candidate
  alias LemieuxTest.ProjectSearchFixtures, as: Source
  alias LemieuxTest.RankingFixtures, as: Corpus
  alias LemieuxTest.RecallEvaluation

  @moduletag :tmp_dir
  @model "nomic-embed-text:v1.5"
  @digest "0a109f422b47e3a30ba2b10eca18548e944e8a23073ee3f3e947efcf3c45e59f"
  @command "Run bin/seal to sign delivery receipts."
  @prompt "Which command signs delivery receipts?"
  @retry [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]

  # Perfect cosine for every record, including the wrong ones. This
  # exercises the dispatch contract offline. It measures no model quality.
  setup %{tmp_dir: dir} do
    runtime = :"lmx_corroboration_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    %{root: dir, runtime: runtime}
  end

  defp local(ctx, label, model \\ @model, digest \\ @digest) do
    owner = self()

    factory = fn name ->
      encoder =
        Embeddings.new("local:11434:" <> name, fn role, texts ->
          send(owner, {role, texts})
          {:ok, List.duplicate([1, 0, 0], length(texts))}
        end)

      {encoder, fn -> {:ok, digest} end}
    end

    offline_workspace(Path.join(ctx.root, label), ctx.runtime,
      model: model,
      factory: Candidate.factory(factory)
    )
  end

  defp seeded(ctx) do
    c = local(ctx, "signed")
    {:ok, revision} = Episodes.put(c.grant, %{id: "sign"}, [Source.source(@command)])
    assert {:ok, 1} = Index.reconcile(c.encoder)
    {c, revision}
  end

  test "a corroborated paraphrase delivers one verified original from either store", ctx do
    for key <- ["sign", "@sign"] do
      c = local(ctx, key)
      project = %{records: [[key, @command]]}
      truth = Corpus.seed(c, project, true)
      assert {:ok, 1} = Index.reconcile(c.encoder)
      trial = RecallEvaluation.trial(c, project, truth, ["command", @prompt, key])
      assert trial.delivery == :correct
      assert trial.support == "corroborated"
      assert trial.bytes > 0
      assert trial.proposal == :none
      assert_received {:query, [@prompt]}
      assert %{"state" => "ready", "semantic" => "corroborated"} = Status.report(c.encoder, true)
    end
  end

  test "a different digest or model can suggest the same match only for review", ctx do
    for {label, model, digest} <- [
          {"tag", "other:latest", @digest},
          {"weights", @model, Contract.sha256("other")}
        ] do
      c = local(ctx, label, model, digest)
      project = %{records: [["@sign", @command]]}
      truth = Corpus.seed(c, project, true)
      assert {:ok, 1} = Index.reconcile(c.encoder)
      trial = RecallEvaluation.trial(c, project, truth, ["command", @prompt, "@sign"])
      assert %{delivery: :miss, semantic: "proposed", proposal: :correct, bytes: 0} = trial
      assert %{"state" => "ready", "semantic" => "review_only"} = Status.report(c.encoder, true)
    end
  end

  test "a perfect cosine cannot grant a different attribute, scope, flag or qualifier", ctx do
    {c, _} = seeded(ctx)

    questions = [
      "Which command signs only damaged delivery receipts?",
      "What does bin/seal --dry-run print?",
      "Which command signs delivery receipts offline?",
      "Which command should not sign delivery receipts?",
      "Which command used to sign delivery receipts?",
      "Which command signs delivery receipts for project lemons?",
      "When do we sign delivery receipts?",
      "Which command signs delivery receipts without a seal?",
      "Where does bin/seal store signed delivery receipts?",
      "Does bin/seal rotate the signing key?"
    ]

    {s, p} = start(c, answers(length(questions)))
    for text <- questions, do: withheld(ask(s, p, text), s)
  end

  test "a competing source across stores vetoes automatic selection", ctx do
    {c, _} = seeded(ctx)

    {:ok, _} =
      Storage.set({:project, c.dir}, "receipt", "Run bin/check to sign delivery receipts.")

    assert {:ok, 2} = Index.reconcile(c.encoder)
    {s, p} = start(c, answers(1))
    withheld(ask(s, p, @prompt), s)
  end

  test "a retry rechecks the same pin and exact bytes, never a replacement", ctx do
    {c, revision} = seeded(ctx)

    replace = fn _ ->
      :ok = Episodes.forget(c.grant, revision)
      {:ok, _} = Storage.set({:project, c.dir}, "next", "Use bin/new to sign delivery receipts.")
      {:ok, 1} = Index.reconcile(c.encoder)
      Scripted.stream_timeout()
    end

    script = [
      Scripted.stream_timeout(),
      Scripted.complete("ok"),
      replace,
      Scripted.complete("ok")
    ]

    {s, p} = start(c, script, provider_retry: @retry)
    result = ask(s, p, @prompt)
    [first, second] = Scripted.requests(p)
    previous = verified(s, first, revision)
    assert %{"outcome" => "selected", "support" => "corroborated"} = previous
    assert {[text], %{"outcome" => "reused"} = last} = result
    assert text =~ @command
    assert %{"delivered" => true, "support" => "corroborated"} = why(s)
    assert last["sources"] == previous["sources"]
    assert last["added_bytes"] == previous["added_bytes"]
    assert last == verified(s, second, revision)
    withheld(ask(s, p, @prompt), s)
    [_, _, initial, retried] = Scripted.requests(p)
    verified(s, initial, revision)
    assert {[], %{"outcome" => "stale"}} = evidence(s, retried)
  end

  test "compaction and resume resolve the current revision, then honor withdrawal", ctx do
    {c, revision} = seeded(ctx)
    {s, p} = start(c, answers(5) ++ [Scripted.complete("Earlier work")])
    assert {[_], _} = ask(s, p, @prompt)
    [first] = Scripted.requests(p)
    verified(s, first, revision)
    for _ <- 1..4, do: say(s, String.duplicate("Writing docs. ", 130))
    assert {:ok, _} = Session.compact(s)
    id = Session.id(s)
    GenServer.stop(s)

    updated = "Run bin/stamp to sign delivery receipts."
    attrs = %{id: "sign", supersedes: [revision]}
    {:ok, current} = Episodes.put(c.grant, attrs, [Source.source(updated, 2)])
    assert {:ok, 1} = Index.reconcile(c.encoder)
    {resumed, provider} = start(c, answers(3), flags: ["--resume", id])
    assert {[block], _} = ask(resumed, provider, @prompt)
    [request] = Scripted.requests(provider)
    verified(resumed, request, current)
    assert block =~ updated
    refute block =~ @command
    assert :ok = Episodes.forget(c.grant, current)
    withheld(ask(resumed, provider, @prompt), resumed)
    assert {:ok, _} = ProjectMemory.configure(c.dir, false)
    withheld(ask(resumed, provider, @prompt), resumed)
  end

  defp why(s) do
    {:ok, json} = Command.manage({:session, s}, {:agent_memory_why, "session"}, :json)
    JSON.decode!(json)
  end

  defp verified(s, request, revision) do
    assert {[text], %{"delivered" => true, "sources" => [source]} = receipt} =
             evidence(s, request)

    [entry] = for row <- request.entries, row.payload["source"] == "source_memory", do: row
    assert receipt["request_id"] == request.context.request_id

    assert receipt["added_bytes"] ==
             byte_size(JSON.encode!(%{"type" => "user", "payload" => entry.payload})) + 1

    [_, data] = String.split(text, "\n", parts: 2)
    [original] = JSON.decode!(data)
    assert source["episode_revision"] == revision
    assert source == Map.take(original, Map.keys(source))
    receipt
  end

  defp withheld(result, s) do
    assert {[], %{"delivered" => false, "sources" => [], "added_bytes" => 0} = receipt} = result
    refute receipt["outcome"] == "timeout"
    refute receipt["semantic"] == "timeout"
    assert %{"sources" => [], "delivered" => false, "added_bytes" => 0} = why(s)
  end

  test "measurements, dates and callable names must refer to the requested detail" do
    for {question, yes, no} <- [
          {"How many crop marks per printed page?", "Add six crop marks per printed page.",
           "Add crop marks per printed page after 6 hours."},
          {"How long does the editor preview last?", "The editor preview lasts 12 minutes.",
           "The editor preview includes instructions on entering hours, version 12."},
          {"What is the parallel renderer limit?", "Limit the parallel renderer to three jobs.",
           "Set the parallel renderer limit on 2027-03-20."},
          {"On what date does the early preview begin?", "Start the early preview on 2026-10-01.",
           "Start the early preview at noon."},
          {"Which method generates export slugs?", "Call createSlug() to create export slugs.",
           "Generate export slugs using a slug library."},
          {"What command validates archived manifests?",
           "Run mix check to verify archived manifests.",
           "Run an audit to validate archived manifests."},
          {"Which command rebuilds only corrupted thumbnails?", nil,
           "Use npm run thumbs to rebuild thumbnails."}
        ] do
      q = %{text: question, words: Terms.query(question)}
      if yes, do: assert(Candidate.answers?(q, yes), question)
      refute Candidate.answers?(q, no), question
    end
  end

  test "independent floors for similarity and margin apply to the entire visible pool", ctx do
    c = local(ctx, "thresholds")
    refute Corroboration.enabled?(%{c.encoder | mode: "search"}, @digest)
    refute Corroboration.enabled?(put_in(c.encoder.embedder.id, "other"), @digest)
    refute Corroboration.enabled?(put_in(c.encoder.embedder.id, "local:11434:other"), @digest)
    query = %{text: @prompt, words: Terms.query(@prompt), limit: 1}
    pin = %{"entry_id" => "winner", "revision" => "origin"}

    best = %{
      source: :winner,
      pin: pin,
      semantic: 0.71,
      lexical: 0.75,
      compatible: true,
      exact_alias: false,
      tie: 0
    }

    next = %{best | source: :other, pin: %{"entry_id" => "other"}, semantic: 0.60, lexical: 0.1}
    sources = [%{pin: pin, text: @command, words: []}]
    request = %{encoder: c.encoder, visible: MapSet.new()}

    choose = fn r, rows -> Corroboration.decide(r, @digest, query, rows, sources) end
    assert {:select, ^pin} = choose.(request, [best, next])

    for rows <- [
          [%{best | semantic: 0.69}],
          [%{best | lexical: 0.49}],
          [best, %{next | semantic: 0.62}],
          [best, %{next | compatible: false, semantic: 0.62}]
        ] do
      assert {:proposed, _} = choose.(request, rows)
    end

    assert {:proposed, _} = choose.(%{request | visible: MapSet.new(["winner"])}, [best])
  end

  test "a named implementation, file type, or unit must actually be stated" do
    pairs = [
      {"Which library verifies payment signatures?", "Use LibProof to verify payment signatures.",
       "Use pro accounts to verify payment signatures."},
      {"What kind of archive should we export reports as?", "Export reports as TAR archives.",
       "Export reports as archives under tmp/reports/."},
      {"What units measure basket weight?", "Measure basket weight in kilograms.",
       "Measure basket weight in the packing room."},
      {"What number of client processes per tenant?", "Start four client processes per tenant.",
       "Start client processes per tenant at 10:00."},
      {"Which bitrate for client recordings?", "Client recordings use 64 kbps.",
       "Client recordings use 64 channels."},
      {"What is the thumbnail preview duration?", "Keep the thumbnail preview for 12 seconds.",
       "The thumbnail preview is 12 pixels wide."},
      {"Which key closes the editor pane?", "Escape closes the editor pane.",
       "The top menu closes the editor pane."},
      {"Which render_mode value enables detailed shadows?",
       "Set render_mode to high for detailed shadows.",
       "The render_mode toggle enables detailed shadows."}
    ]

    for {question, yes, no} <- pairs do
      q = %{text: question, words: Terms.query(question)}
      assert Candidate.answers?(q, yes), question
      refute Candidate.answers?(q, no), question
    end
  end

  test "lost permission on final expansion still vetoes a corroborated winner", ctx do
    {c, _} = seeded(ctx)
    phase = :atomics.new(1, [])
    owner = self()
    # Only this extra metadata read happens after the two-sided query
    # checks. Narrow the grant between expansion and final verification.
    original = c.host[:memory_encoder]

    factory = fn model ->
      {encoder, digest, verifier} = original.(model)

      {encoder,
       fn ->
         :atomics.add(phase, 1, 1)
         digest.()
       end, verifier}
    end

    hooks = [
      before_tool_call: fn
        %{name: "episode_fetch"}, _ ->
          if :atomics.get(phase, 1) == 3 do
            send(owner, :denied)
            {:deny, "no longer authorized"}
          else
            :allow
          end

        _, _ ->
          :allow
      end
    ]

    {s, p} = start(c, answers(1), memory_encoder: factory, extra_hooks: hooks)
    withheld(ask(s, p, @prompt), s)
    assert_received :denied
  end

  test "a cold publication in progress cannot stall or influence the same CLI session", ctx do
    c = local(ctx, "cold")
    {:ok, _} = Episodes.put(c.grant, %{id: "sign"}, [Source.source(@command)])
    owner = self()
    base = c.encoder.embedder

    stalled =
      Embeddings.new(base.id, fn :document, items ->
        send(owner, {:holding, self()})

        receive do
          :continue -> base.encode.(:document, items)
        after
          :timer.minutes(1) -> {:error, :expired}
        end
      end)

    task = Task.async(fn -> Index.reconcile(%{c.encoder | embedder: stalled}) end)
    assert_receive {:holding, worker}
    {s, p} = start(c, answers(3))
    assert {[], %{"semantic" => "indexing"}} = ask(s, p, @prompt)
    assert {[_], %{"support" => "words"}} = ask(s, p, "Sign delivery receipts")
    refute_received {:query, _}
    send(worker, :continue)
    assert {:ok, 1} = Task.await(task)
    assert {[_], %{"support" => "corroborated"}} = ask(s, p, @prompt)
    assert_received {:query, [@prompt]}
  end

  test "two equivalent commands conflict even with a decisive vector margin", ctx do
    c = local(ctx, "paired")
    question = "Which command validates signed receipts?"

    factory = fn model ->
      {base, digest, verifier} = c.host[:memory_encoder].(model)

      encoder =
        Embeddings.new(base.id, fn _, texts ->
          {:ok, Enum.map(texts, fn t -> if t =~ "bin/check", do: [0, 1], else: [1, 0] end)}
        end)

      {encoder, digest, verifier}
    end

    target = {:project, c.dir}
    {:ok, _} = Storage.set(target, "archives", "Run bin/audit to verify signed receipts.")

    {:ok, _} =
      Episodes.put(c.grant, %{id: "review"}, [
        Source.source("Run bin/check to check signed receipts.")
      ])

    {embedder, _, _} = factory.(@model)
    assert {:ok, 2} = Index.reconcile(%{c.encoder | embedder: embedder})
    {s, p} = start(c, answers(1), memory_encoder: factory)
    result = ask(s, p, question)
    withheld(result, s)
    assert {[], %{"semantic" => "conflict"}} = result
  end

  test "even matching local weights cannot activate either rejected policy", ctx do
    for {name, digest} <- [
          {@model, @digest},
          {"all-minilm:latest",
           "1b226e2802dbb772b5fc32a58f103ca1804ef7501331012de126ab22f67475ef"}
        ] do
      factory = fn model ->
        base =
          Embeddings.new("local:11434:" <> model, fn _, texts ->
            {:ok, List.duplicate([1, 0, 0], length(texts))}
          end)

        {base, fn -> {:ok, digest} end}
      end

      c = offline_workspace(Path.join(ctx.root, name), ctx.runtime, model: name, factory: factory)
      project = %{records: [["@sign", @command]]}
      truth = Corpus.seed(c, project, true)
      assert {:ok, 1} = Index.reconcile(c.encoder)
      assert %{"state" => "ready", "semantic" => "review_only"} = Status.report(c.encoder, true)
      trial = RecallEvaluation.trial(c, project, truth, ["command", @prompt, "@sign"])
      assert %{delivery: :miss, proposal: :correct, bytes: 0, receipt: nil} = trial

      refute Encoder.valid?(%{
               "model" => name,
               "provider" => "ollama",
               "verifier" => "enable"
             })
    end
  end

  test "replacing an authored question with a qualifying one cannot trigger disclosure", ctx do
    {c, _} = seeded(ctx)
    {session, provider} = start(c, answers(1))
    initial = Session.request_hooks(session)

    substitute = fn request, _ ->
      entries = List.update_at(request.entries, -1, &put_in(&1.payload["text"], @prompt))
      {:ok, %{request | entries: entries}}
    end

    :ok = Session.set_request_hooks(session, initial ++ [substitute])
    withheld(ask(session, provider, "Write the changelog."), session)
    [request] = Scripted.requests(provider)
    assert List.last(request.entries).payload["text"] == @prompt
    assert {[], %{"added_bytes" => 0, "sources" => []}} = evidence(session, request)
    refute_received {:query, _}
  end
end
