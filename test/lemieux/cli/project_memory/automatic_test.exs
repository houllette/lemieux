defmodule Lemieux.CLI.ProjectMemory.AutomaticTest do
  # The deadline test uses a real 100 ms probe. Give it the file server
  # to itself so it can reach the blocked encoder before the deadline.
  use ExUnit.Case, async: false

  import LemieuxTest.RecallFixtures
  import LemieuxTest.ContinuityFixtures, only: [answers: 1]

  alias Lemieux.CLI.ProjectMemory
  alias Lemieux.CLI.ProjectMemory.{Automatic, Index}
  alias Lemieux.Conversation.Command.AgentMemory, as: Command
  alias Lemieux.Embeddings
  alias Lemieux.Extensions.AgentMemory.Storage
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Memory.Episodes
  alias Lemieux.Providers.Scripted
  alias Lemieux.{Session, Tool, Transcript}
  alias LemieuxTest.ProjectSearchFixtures, as: Fixture

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} = context do
    runtime = :"lmx_recall_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: runtime})
    offline_workspace(tmp, runtime, default_timeouts: context[:default_timeouts])
  end

  defp explanation(session) do
    {:ok, text} = Command.manage({:session, session}, {:agent_memory_why, "session"}, :json)
    JSON.decode!(text)
  end

  defp episode(c, id, text, name \\ nil) do
    {:ok, rev} = Episodes.put(c.grant, %{id: id}, [Fixture.source(text)])

    if name do
      {:ok, _} = Episodes.summarize(c.grant, rev, %{text: name, generator: "operator-alias-v1"})
    end

    rev
  end

  defp silent({blocks, receipt}) do
    assert blocks == []
    assert %{"delivered" => false, "added_bytes" => 0, "sources" => []} = receipt
    refute receipt["outcome"] == "timeout"
    refute receipt["semantic"] == "timeout"
    receipt
  end

  test "a perfect vector and a shared topic cannot supply a missing fact", c do
    {:ok, _} = Storage.set({:project, c.dir}, "codec", "Compress release archives with zstd.")
    episode(c, "currency", "Set the wire transfer currency to CAD.")
    episode(c, "retention", "Keep signed reports for seven years.")
    assert {:ok, 3} = Index.reconcile(c.encoder)

    queries = [
      "How are release archives encrypted?",
      "Which bank for a wire transfer?",
      "Who signs the signed reports?"
    ]

    {s, p} = start(c, answers(length(queries)))

    for query <- queries do
      receipt = silent(ask(s, p, query))
      assert receipt["outcome"] == "unsupported"
      assert_received {:query, [^query]}
      refute inspect(receipt) =~ query
    end
  end

  test "a reviewed paraphrase delivers exactly its current quotation and revision", c do
    text = "Use quartz for press exports."
    revision = episode(c, "ink", text, "printing color")
    assert {:ok, 1} = Index.reconcile(c.encoder)
    {s, p} = start(c, answers(2))
    assert {[block], receipt} = ask(s, p, "Which printing color?")
    assert block =~ text
    refute block =~ "printing color"

    assert %{
             "delivered" => true,
             "sources" => [%{"episode_revision" => ^revision}],
             "support" => "alias",
             "added_bytes" => bytes
           } = receipt

    assert bytes > 0
    assert :ok = Episodes.forget(c.grant, revision)
    silent(ask(s, p, "Which printing color?"))
  end

  test "semantic proposals stay local and distinct from a miss or a delivered reference", c do
    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)
    {s, p} = start(c, answers(2))

    assert %{"outcome" => "review", "semantic" => "proposed"} =
             silent(ask(s, p, "Which printing color?"))

    assert_received {:query, ["Which printing color?"]}
    assert %{"semantic" => "proposed", "delivered" => false, "added_bytes" => 0} = explanation(s)
    action = {:agent_memory_suggestion, "project", %{c.encoder | session: s}}
    assert {:ok, source} = Command.manage({:project, c.dir}, action, :json)
    assert %{"key" => "@ink", "excerpt" => "Use quartz for press exports."} = JSON.decode!(source)
    assert [_] = Scripted.requests(p)
    refute_received {:query, _}
    assert %{"outcome" => "miss"} = silent(ask(s, p, "Office opening hours?"))
    assert {:error, "No current suggestion." <> _} = Command.manage({:project, c.dir}, action)
  end

  test "a cold index preserves supported words and conflicts across both stores", c do
    {:ok, _} = Storage.set({:project, c.dir}, "press", "Use quartz for press exports.")
    {s, p} = start(c, answers(3))
    assert {[block], %{"delivered" => true, "support" => "words"}} = ask(s, p, "Press exports?")
    assert block =~ "quartz"
    episode(c, "ink", "Use indigo for press exports.")
    assert %{"outcome" => "conflict"} = silent(ask(s, p, "Press exports?"))
    assert %{"outcome" => "conflict", "delivered" => false, "sources" => []} = explanation(s)
    assert {[exact], %{"support" => "exact"}} = ask(s, p, "press")
    assert exact =~ "quartz"
    refute_received {:query, _}
    refute_received {:document, _}
  end

  test "sensitive text, project changes, scope switches and unrelated follow-ups stay out", c do
    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)

    queries = [
      "Press exports password",
      "Change press exports",
      "Press exports now?",
      "For another workspace, press exports?",
      "Go on",
      "Switch to another task, press exports?",
      "For project Coast, press exports?",
      "Project decision: press exports"
    ]

    {s, p} = start(c, answers(length(queries)))
    for query <- queries, do: silent(ask(s, p, query))
    refute_received {:query, _}
  end

  test "a later tool restriction or prompt edit suppresses proposals and direct matches", c do
    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)
    {s, p} = start(c, answers(4))
    initial = Session.request_hooks(s)

    no_fetch = fn r, _ ->
      {:ok, %{r | tools: Enum.reject(r.tools, &(Tool.name(&1) == "episode_fetch"))}}
    end

    replace = fn r, _ ->
      {:ok,
       %{r | entries: List.update_at(r.entries, -1, &put_in(&1.payload["text"], "press exports"))}}
    end

    for hook <- [no_fetch, replace] do
      :ok = Session.set_request_hooks(s, initial ++ [hook])
      silent(ask(s, p, "printing color"))
      silent(ask(s, p, "Press exports?"))
    end

    refute_received {:query, _}
  end

  test "a correction or revocation after assembly cannot dispatch the old citation", c do
    {:ok, row} = Storage.set({:project, c.dir}, "press", "Use quartz for press exports.")
    {s, p} = start(c, answers(2))
    initial = Session.request_hooks(s)

    update = fn r, _ ->
      {:ok, _} =
        Storage.set({:project, c.dir}, "press", "Use indigo for press exports.", row["entry_id"])

      {:ok, r}
    end

    :ok = Session.set_request_hooks(s, initial ++ [update])
    assert {[evidence], %{"delivered" => true}} = ask(s, p, "Press exports?")
    assert evidence =~ "indigo"
    refute evidence =~ "quartz"

    revoke = fn r, _ ->
      {:ok, _} = ProjectMemory.configure(c.dir, false)
      {:ok, r}
    end

    :ok = Session.set_request_hooks(s, initial ++ [revoke])
    silent(ask(s, p, "Press exports?"))
  end

  test "a reviewed alternative cannot supply an unrelated missing word", c do
    episode(c, "ink", "Use quartz for press exports.", "printing color")
    {s, p} = start(c, answers(1))
    silent(ask(s, p, "Press exports printing?"))
  end

  test "a retry cannot substitute a different winner from the other store", c do
    revision = episode(c, "ink", "Use quartz for press exports.", "printing color")

    timeout = fn _ ->
      :ok = Episodes.forget(c.grant, revision)
      {:ok, _} = Storage.set({:project, c.dir}, "color", "Use indigo for printing color.")
      Scripted.stream_timeout()
    end

    retry = [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
    {s, p} = start(c, [timeout | answers(1)], provider_retry: retry)
    silent(ask(s, p, "Which printing color?"))
    [first, second] = Scripted.requests(p)
    assert {[quote], %{"delivered" => true}} = evidence(s, first)
    assert quote =~ "quartz"
    assert silent(evidence(s, second))["outcome"] == "stale"

    assert %{"outcome" => "stale", "sources" => [], "added_bytes" => 0, "delivered" => false} =
             explanation(s)
  end

  test "a tool result cannot trigger another passive search", c do
    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)

    call =
      Scripted.tool_call("search", "agent_memory", %{"action" => "list", "lifetime" => "project"})

    {s, p} = start(c, [call | answers(1)])
    silent(ask(s, p, "Which printing color?"))
    assert [_, _] = Scripted.requests(p)
    assert_received {:query, ["Which printing color?"]}
    refute_received {:query, _}
  end

  test "retries reuse one verified source and cannot turn a local proposal into a quote", c do
    revision = episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)

    add_alias = fn _ ->
      {:ok, _} =
        Episodes.summarize(c.grant, revision, %{
          text: "printing color",
          generator: "operator-alias-v1"
        })

      Scripted.stream_timeout()
    end

    retry = [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]

    script = [
      add_alias,
      Scripted.complete("ok"),
      Scripted.stream_timeout(),
      Scripted.complete("ok")
    ]

    {s, p} = start(c, script, provider_retry: retry)
    assert %{"outcome" => "stale"} = silent(ask(s, p, "Which printing color?"))

    assert {[block], %{"outcome" => "reused", "delivered" => true, "sources" => [pin]}} =
             ask(s, p, "Which printing color?")

    assert pin["episode_revision"] == revision
    assert %{"outcome" => "reused", "sources" => [ref], "delivered" => true} = explanation(s)
    assert ref["entry_id"] == pin["entry_id"]
    [proposed, refused, confirmed, _retry] = Scripted.requests(p)
    assert %{"semantic" => "proposed"} = silent(evidence(s, proposed))
    silent(evidence(s, refused))
    assert {[^block], %{"outcome" => "selected", "sources" => [^pin]}} = evidence(s, confirmed)
    assert_received {:query, ["Which printing color?"]}
    refute_received {:query, _}
  end

  test "a visible decision vetoes another source until clear and a fork cannot restore a copied original",
       c do
    {s, p} = start(c, answers(4))
    text = "Use quartz for press exports."
    ask(s, p, "Project decision: " <> text)
    {:ok, _} = Storage.set({:project, c.dir}, "other", "Use linen for press exports.")
    assert %{"outcome" => "visible"} = silent(ask(s, p, "Press exports?"))
    {:ok, child} = Transcript.fork(c.host[:store], Session.id(s))
    {:ok, _} = Session.clear(s)
    assert {[key], _} = ask(s, p, "Press exports?")
    assert key =~ "linen"
    GenServer.stop(s)
    {:ok, other} = Storage.recall({:project, c.dir}, "other")
    :ok = Storage.forget({:project, c.dir}, "other", other["entry_id"])
    {fork, provider} = start(c, answers(1), flags: ["--resume", child])
    assert silent(ask(fork, provider, "Press exports?"))["outcome"] == "miss"
  end

  test "an actual cut and resume recover a missing session checkpoint before project evidence",
       c do
    {s, _} = start(c, answers(5) ++ [Scripted.complete("Materials discussed")])
    original = "Use quartz for press exports."
    entry = LemieuxTest.ContinuityFixtures.say(s, original)
    id = Session.id(s)
    {:ok, _} = Storage.put({:session, s}, id, entry, "color", original)
    {:ok, _} = Storage.set({:project, c.dir}, "other", "Use linen for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)

    for _ <- 1..4,
        do: LemieuxTest.ContinuityFixtures.say(s, String.duplicate("Writing docs. ", 130))

    assert {:ok, _} = Session.compact(s)
    assert Session.summarized_entry_ids(s, [entry.id]) == [entry.id]
    GenServer.stop(s)
    {resumed, provider} = start(c, answers(2), flags: ["--resume", id])
    silent(ask(resumed, provider, "How are press exports encrypted?"))

    assert {[block], %{"delivered" => true, "sources" => [%{"key" => "color"}]}} =
             ask(resumed, provider, "Press exports?")

    assert block =~ original

    assert %{"delivered" => true, "sources" => [%{"entry_id" => original_id, "key" => "color"}]} =
             explanation(resumed)

    assert original_id == entry.id
    refute block =~ "linen"
    refute_received {:query, _}
  end

  test "a changed arity, a different task and an unreviewed hint add no evidence", c do
    version = episode(c, "parse", "For parse/2 keep unknown columns.")

    {:ok, _} =
      Episodes.summarize(c.grant, version, %{text: "fallback parsing", generator: "generated-v1"})

    {s, p} = start(c, answers(4))
    assert {[block], _} = ask(s, p, "How does parse/2 handle unknown columns?")
    assert block =~ "parse/2"

    for text <- [
          "What happens to unknown columns in parse/3?",
          "What about the release plan?",
          "fallback parsing"
        ] do
      silent(ask(s, p, text))
    end
  end

  test "a requested property needs its own support even with the right identifier", c do
    episode(c, "smoke", "Job 25 runs the installer smoke suite.")
    episode(c, "other", "Job 26 runs the release process.")
    episode(c, "ledger", "Export ledger entries in JSON.")
    episode(c, "uploads", "Keep signed upload archives for five years.")
    {s, p} = start(c, answers(7))

    for {query, content} <- [
          {"What does job 25 test?", "installer"},
          {"What format do we export ledger entries in?", "JSON"}
        ] do
      assert {[block], _} = ask(s, p, query)
      assert block =~ content
    end

    for text <- [
          "What does job 26 test?",
          "Where do we keep signed upload archives?",
          "Who signs upload archives?",
          "What format do we keep upload archives in?",
          "Which job 25 signing key?"
        ] do
      silent(ask(s, p, text))
    end
  end

  test "two plausible answers in one store, and a competing store, survive offline lookup", c do
    episode(c, "ink", "Use quartz for press exports.")
    episode(c, "paint", "Use indigo for press exports.")
    {s, p} = start(c, answers(2))
    assert %{"outcome" => "ambiguous"} = silent(ask(s, p, "Press exports?"))
    {:ok, _} = Storage.set({:project, c.dir}, "press", "Use linen for press exports.")
    assert %{"outcome" => "conflict"} = silent(ask(s, p, "Press exports?"))
    refute_received {:query, _}
  end

  defp blocked(c) do
    owner = self()

    factory = fn model ->
      {base, digest} = Fixture.factory(owner).(model)

      embedder =
        Embeddings.new(base.id, fn :query, _ ->
          send(owner, {:waiting, self()})

          receive do
            :finish -> {:ok, [[1, 0, 0]]}
          after
            :timer.minutes(1) -> {:error, :expired}
          end
        end)

      {embedder, digest}
    end

    %{c | host: Keyword.put(c.host, :memory_encoder, factory)}
  end

  test "a completed proposal must arrive within the probe cap and half the remaining turn", c do
    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)

    # Every worker finishes normally. Only the handoff to the planner crosses
    # the deadline, by one microsecond on the second call of each pair.
    select = fn remaining, elapsed ->
      time = :atomics.new(1, [])
      base = c.encoder.embedder

      query =
        Embeddings.new(base.id, fn :query, texts ->
          :atomics.put(time, 1, elapsed)
          base.encode.(:query, texts)
        end)

      access = %{
        session: nil,
        history: c.grant,
        authorize: fn -> :ok end,
        list_keys: fn -> {:ok, [], fn -> :ok end} end,
        visible: MapSet.new(),
        probe?: true,
        deadline: remaining,
        monotonic_us: fn -> :atomics.get(time, 1) end
      }

      result = Automatic.select(%{c.encoder | embedder: query}, "printing color", access)
      assert_received {:query, ["printing color"]}
      result
    end

    for {remaining, limit} <- [{8_000_000, 4_000_000}, {12_000_000, 5_000_000}] do
      assert {:abstain, :review, :proposed, ref} = select.(remaining, limit)
      assert is_binary(ref)
      assert {:abstain, :miss, :timeout, nil} = select.(remaining, limit + 1)
    end
  end

  @tag :default_timeouts
  test "a slow measurement ends locally and cannot complete into the next request", c do
    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)
    {s, p} = start(blocked(c), answers(2))

    assert {[],
            %{"semantic" => "timeout", "delivered" => false, "added_bytes" => 0, "sources" => []}} =
             ask(s, p, "Which printing color?")

    assert_received {:waiting, worker}
    refute Process.alive?(worker)
    send(worker, :finish)
    assert {[quote], %{"support" => "words"}} = ask(s, p, "press exports")
    assert quote =~ "quartz"
    refute_received {:waiting, _}
  end

  test "cancelling an in-flight measurement leaves no receipt, dispatch or orphan", c do
    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)
    {s, p} = start(blocked(c), answers(1))
    id = Session.id(s)
    :ok = Session.prompt(s, "Which printing color?")
    assert_receive {:waiting, worker}
    ref = Process.monitor(worker)
    :ok = Session.cancel(s)
    assert_receive {:lemieux, ^id, {:finished, :cancelled}}
    assert_receive {:DOWN, ^ref, :process, ^worker, _}
    assert [] == Scripted.requests(p)
    assert {:ok, nil} = SourceMemory.receipt(s, "continuity.recall")
  end

  test "a reviewed attribute needs the named subject and a direct request for that attribute",
       c do
    episode(c, "size", "For printed catalogs use A4.", "paper size")
    {s, p} = start(c, answers(4))

    assert {[block], %{"support" => "alias"}} =
             ask(s, p, "Which size should printed catalogs use?")

    assert block =~ "use A4"
    refute block =~ "paper size"
    silent(ask(s, p, "Which size should printed banners use?"))
    silent(ask(s, p, "Which vendor for printed catalogs?"))
    silent(ask(s, p, "Which paper for printed catalogs?"))
  end

  test "a grant denied on this turn cannot trigger a query, read or retry", c do
    episode(c, "demo", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)

    {s, p} =
      start(c, [Scripted.stream_timeout() | answers(1)],
        provider_retry: [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
      )

    {:ok, ["episode_search"]} = Session.disable_tools(s, ["episode_search"])
    silent(ask(s, p, "Which printing color?"))
    assert [_, _] = attempts = Scripted.requests(p)
    for req <- attempts, do: assert(silent(evidence(s, req))["outcome"] == "unauthorized")

    assert %{"outcome" => "unauthorized", "delivered" => false, "added_bytes" => 0} =
             explanation(s)

    refute_received {:query, _}
  end

  test "permission is checked again before use and completion after revocation is discarded", c do
    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)
    {s, p} = start(blocked(c), answers(1))
    id = Session.id(s)
    :ok = Session.prompt(s, "Which printing color?")
    assert_receive {:waiting, worker}
    assert {:ok, _} = ProjectMemory.configure(c.dir, false)
    send(worker, :finish)
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    [request] = Scripted.requests(p)
    receipt = silent(evidence(s, request))
    assert %{"delivered" => false, "sources" => [], "added_bytes" => 0} = explanation(s)
    refute receipt["proposal_sha256"]
    refute receipt["semantic"] == "proposed"
  end

  test "withdrawing or replacing the configured encoder leaves fresh trusted decisions usable",
       c do
    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)
    {s, p} = start(c, answers(3))
    File.write!(c.encoder.path, JSON.encode!(%{"memory_search" => %{"mode" => "off"}}))
    assert %{"semantic" => "disabled"} = silent(ask(s, p, "Which printing color?"))
    assert {[block], _} = ask(s, p, "press exports")
    assert block =~ "quartz"

    File.write!(
      c.encoder.path,
      JSON.encode!(put_in(Fixture.settings(), ["memory_search", "model"], "other"))
    )

    silent(ask(s, p, "Which printing color?"))
    assert %{"semantic" => "disabled", "delivered" => false} = explanation(s)
    refute_received {:query, _}
  end

  test "only a single bounded authored range can reach the local encoder", c do
    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)
    {s, p} = start(c, answers(4))
    text = "printing color press exports"

    for {prompt, opts} <- [
          {text, [authored_ranges: []]},
          {text, [authored_ranges: [[0, 8], [9, 5]]]},
          {"printing color " <> String.duplicate("x", 1_010), []},
          {text, [authored_ranges: [[0, 14]]]}
        ] do
      assert {:ok, %{stop_reason: :stop}} = Session.await(s, prompt, opts)
      silent(evidence(s, List.last(Scripted.requests(p))))
    end

    assert_received {:query, ["printing color"]}
    refute_received {:query, _}
  end

  test "an incomplete generation never triggers a rebuild or overrides fresh records", c do
    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)
    assert_received {:document, _}
    {:ok, _} = Storage.set({:project, c.dir}, "size", "Use letter paper.")
    {s, p} = start(c, answers(3))
    assert %{"semantic" => "indexing"} = silent(ask(s, p, "Which printing color?"))
    assert {[block], _} = ask(s, p, "Press exports?")
    assert block =~ "quartz"
    {:ok, _} = Storage.set({:project, c.dir}, "color", "Use indigo for press exports.")
    assert %{"outcome" => "conflict"} = silent(ask(s, p, "Press exports?"))
    refute_received {:query, _}
    refute_received {:document, _}
  end

  test "an offline encoder records a safe reason without losing supported words", c do
    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)

    factory = fn _ ->
      offline = Embeddings.new(c.encoder.embedder.id, fn :query, _ -> {:error, :unavailable} end)
      {offline, c.encoder.digest}
    end

    {s, p} = start(c, answers(2), memory_encoder: factory)
    assert %{"semantic" => "unavailable"} = silent(ask(s, p, "Which printing color?"))
    assert {[block], _} = ask(s, p, "Press exports?")
    assert block =~ "quartz"
  end

  test "a correction during a local lookup invalidates its proposal", c do
    old = episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)
    {s, p} = start(blocked(c), answers(2))
    id = Session.id(s)
    :ok = Session.prompt(s, "Which printing color?")
    assert_receive {:waiting, worker}

    assert {:ok, _} =
             Episodes.put(c.grant, %{id: "ink", supersedes: [old]}, [
               Fixture.source("Use indigo for press exports.")
             ])

    send(worker, :finish)
    assert_receive {:lemieux, ^id, {:finished, :stop}}
    [request] = Scripted.requests(p)
    receipt = silent(evidence(s, request))
    assert %{"delivered" => false, "sources" => [], "added_bytes" => 0} = explanation(s)
    refute receipt["proposal_sha256"]
    assert {[block], _} = ask(s, p, "Press exports?")
    assert block =~ "indigo"
    refute block =~ "quartz"
  end

  test "a request-specific tool scope restricts passive lookup as well as tool calls", c do
    restrict = fn request, _ ->
      {:ok, put_in(request.context[:tool_scopes], %{deny_history: true})}
    end

    permit = fn
      %{name: "episode_search"}, %{tool_scopes: %{deny_history: true}} -> {:deny, "restricted"}
      _, _ -> :allow
    end

    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)

    {s, p} =
      start(c, answers(2), extra_hooks: [prepare_next_turn: restrict, before_tool_call: permit])

    assert %{"outcome" => "unauthorized"} = silent(ask(s, p, "Press exports?"))
    silent(ask(s, p, "Which printing color?"))
    refute_received {:query, _}
  end

  test "a preposition alone cannot turn a format or deadline into a location", c do
    episode(c, "format", "Keep daily reports in the CSV format.")
    episode(c, "time", "Publish score cards at midnight.")
    episode(c, "place", "Keep printed proofs in the London office.")
    {s, p} = start(c, answers(3))
    silent(ask(s, p, "Where should we keep daily reports?"))
    silent(ask(s, p, "Where do we publish score cards?"))
    assert {[quote], _} = ask(s, p, "Where should we keep printed proofs?")
    assert quote =~ "London"
  end

  test "per-key refusals and workspace revocation during enumeration prevent disclosure", c do
    {:ok, _} = Storage.set({:project, c.dir}, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)
    owner = self()
    dir = c.dir

    for action <- [:deny, :revoke] do
      hook = fn
        %{name: "agent_memory", arguments: %{"action" => "recall", "key" => "ink"}}, _ ->
          send(owner, {:checked, action})

          if action == :revoke do
            {:ok, _} = ProjectMemory.configure(dir, false)
            :allow
          else
            {:deny, "not readable"}
          end

        _, _ ->
          :allow
      end

      {s, p} = start(c, answers(1), extra_hooks: [before_tool_call: hook])
      receipt = silent(ask(s, p, "Press exports?"))
      assert_received {:checked, ^action}
      if action == :revoke, do: assert(receipt["outcome"] == "unauthorized")
      refute_received {:query, _}
      GenServer.stop(s)
    end
  end

  test "a visible or ambiguous session decision explains why project lookup was skipped", c do
    episode(c, "ink", "Use quartz for press exports.")
    assert {:ok, 1} = Index.reconcile(c.encoder)
    {s, p} = start(c, answers(4))

    for {key, text, expected} <- [
          {"first", "Use indigo for press exports.", "visible"},
          {"second", "Use ivory for press exports.", "ambiguous"}
        ] do
      entry = LemieuxTest.ContinuityFixtures.say(s, "Project decision: " <> text)
      {:ok, _} = Storage.put({:session, s}, Session.id(s), entry, key, text)
      assert silent(ask(s, p, "Press exports?"))["outcome"] == expected
    end

    refute_received {:query, _}
  end

  test "a saved key can locate a decision but cannot supply a missing fact or identifier", c do
    project = {:project, c.dir}
    {:ok, _} = Storage.set(project, "bank.currency", "Set the wire transfer currency to CAD.")
    {:ok, _} = Storage.set(project, "encrypt", "Compress release archives with zstd.")
    {:ok, _} = Storage.set(project, "job-17", "Job 18 runs the installer smoke suite.")
    {s, p} = start(c, answers(5))

    for text <- [
          "Which bank for a wire transfer?",
          "How do we encrypt release archives?",
          "What does job 17 test?"
        ] do
      assert %{"outcome" => "unsupported"} = silent(ask(s, p, text))
    end

    assert {[key], %{"support" => "exact"}} = ask(s, p, "bank.currency")
    assert key =~ "CAD"
    assert {[word], %{"support" => "words"}} = ask(s, p, "Which currency for a wire transfer?")
    assert word =~ "CAD"
  end
end
