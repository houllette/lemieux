# Run from the repository root with MIX_ENV=test. See
# test/fixtures/memory_qualification/README.md for the locked protocol.
defmodule QualifyMemory do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory.Encoder
  alias Lemieux.{Contract, Embeddings, ID}
  alias Lemieux.Extensions.Workspace.Containment
  alias Lemieux.Providers.Scripted
  alias LemieuxTest.MemoryQualification, as: Qualification
  alias LemieuxTest.ProjectSearchFixtures
  alias LemieuxTest.RankingFixtures, as: Corpus
  alias LemieuxTest.RecallEvaluation
  alias LemieuxTest.RecallFixtures, as: Fixture

  @dir Path.expand("../test/fixtures/memory_qualification", __DIR__)
  @protocol File.read!(Path.join(@dir, "protocol.json"))
  @plan JSON.decode!(@protocol)
  @queries [
    {"proposal", "printing color", nil},
    {"exact", "rule.1", "Use letter paper."},
    {"supported", "press exports", "Use quartz for press exports."},
    {"ambiguous", "internal setting", nil}
  ]

  @spec run(args :: [String.t()]) :: :ok
  def run(args) do
    {:ok, sup} = Lemieux.Supervisor.start_link(name: QualificationRuntime)

    try do
      execute(args)
      :ok
    after
      Supervisor.stop(sup)
    end
  end

  defp execute(["development", "--scripted"]) do
    for arm <- ["words", "aliases", "hashed"] do
      accuracy("development", arm, &RecallEvaluation.hashed/1)
    end
  end

  defp execute([split, arm])
       when split in ["development", "final"] and arm in ["words", "aliases"],
       do: accuracy(split, arm, fn _ -> raise "the word controls must never encode" end)

  defp execute([stage, "--local", arm, port]) when stage in ["development", "final", "timing"] do
    true = arm in @plan["encoders"]
    factory = local(arm, String.to_integer(port))

    if stage == "timing",
      do: timing(arm, factory),
      else: accuracy(stage, arm, factory)
  end

  defp execute(["answers", "--local", model, port, file]) do
    check_lock!()
    ^model = @plan["answers"]["model"]
    port = String.to_integer(port)
    :ok = installed(model, port)
    results = file |> File.stream!() |> Enum.map(&JSON.decode!/1)
    for project <- Corpus.projects("final"), do: answers(project, results, model, port)
  end

  defp check_lock! do
    lock = Path.join(@dir, "SHA256SUMS")
    [digest, "protocol.json"] = lock |> File.stream!() |> Enum.at(0) |> String.split()
    ^digest = Contract.sha256(@protocol)
    :ok
  end

  defp local(arm, port) do
    :ok = installed(arm, port)

    fn ^arm ->
      {Embeddings.local(arm, port),
       fn ->
         :ok = installed(arm, port)
         {:ok, @plan["models"][arm]}
       end}
    end
  end

  defp installed(model, port) do
    expected = Map.fetch!(@plan["models"], model)
    {:ok, ^expected} = Encoder.local_digest(model, port)
    :ok
  end

  defp workspace(arm, factory, work) do
    tmp =
      Path.join(Containment.real_path(System.tmp_dir!()), "lmx-qualification-" <> ID.generate())

    File.mkdir!(tmp)

    try do
      File.chmod!(tmp, 0o700)
      {opts, calls} = Qualification.instrument(arm, factory)
      work.(Fixture.workspace(tmp, QualificationRuntime, opts), calls)
    after
      File.rm_rf!(tmp)
    end
  end

  defp accuracy(split, arm, factory) do
    if split == "final", do: check_lock!()

    for project <- Corpus.projects(split) do
      workspace(arm, factory, fn c, calls ->
        result = Qualification.run(c, project, arm, calls)
        print(split, arm, Qualification.pack(result))
      end)
    end
  end

  # Alternate which member of the pair goes first. Cold means there is
  # no published index. Sessions use the real CLI plan, with background
  # publication deliberately held until every cold observation is complete.
  defp timing(arm, factory) do
    for [history, keys] <- @plan["timing"]["journals"] do
      workspace("aliases", factory, fn words, _ ->
        workspace(arm, factory, &paired(words, &1, &2, history, keys))
      end)
    end
  end

  defp paired(words, configured, calls, history, keys) do
    for c <- [words, configured], do: :ok = ProjectSearchFixtures.seed(c, history, keys)
    cold = measure(words, configured, calls)
    build = Qualification.build(configured, calls)
    true = build.indexed == history + keys
    warm = measure(words, configured, calls)

    print("timing", configured.encoder.model, %{
      history: history,
      keys: keys,
      cold: cold,
      build: build,
      warm: warm
    })
  end

  defp measure(words, configured, calls) do
    Map.new(@queries, fn {path, query, expected} ->
      before = Qualification.counts(calls)
      {cpu, _} = :erlang.statistics(:runtime)

      pairs =
        for i <- 1..@plan["timing"]["samples_per_path"],
            do: comparison([words, configured], query, expected, i)

      {stop, _} = :erlang.statistics(:runtime)
      {path, %{cpu_ms: stop - cpu, calls: Qualification.delta(calls, before), pairs: pairs}}
    end)
  end

  defp comparison(contexts, query, expected, i) do
    contexts
    |> order(i)
    |> Enum.map(&turn(&1, query, expected))
    |> order(i)
  end

  defp order(pair, i) when rem(i, 2) == 0, do: Enum.reverse(pair)
  defp order(pair, _), do: pair

  defp turn(c, text, expected) do
    {session, {Scripted, agent} = p} = Fixture.start(c, [Scripted.complete("ok")])

    try do
      {wall, {blocks, receipt}} = :timer.tc(fn -> Fixture.ask(session, p, text) end)
      [request] = Scripted.requests(p)
      true = receipt["request_id"] == request.context.request_id
      :ok = verify_turn(request, blocks, receipt, expected)

      [
        receipt["latency_us"],
        wall,
        receipt["added_bytes"],
        receipt["outcome"],
        receipt["semantic"]
      ]
    after
      GenServer.stop(session)
      Agent.stop(agent)
    end
  end

  defp verify_turn(_, [], %{"delivered" => false, "sources" => [], "added_bytes" => 0}, _),
    do: :ok

  defp verify_turn(
         request,
         [text],
         %{"delivered" => true, "sources" => [source], "added_bytes" => bytes},
         expected
       )
       when is_binary(expected) do
    [payload] = for e <- request.entries, e.payload["source"] == "source_memory", do: e.payload
    ^bytes = byte_size(JSON.encode!(%{"type" => "user", "payload" => payload})) + 1
    [_, data] = String.split(text, "\n", parts: 2)
    [%{"excerpt" => ^expected} = row] = JSON.decode!(data)
    ^source = Map.take(row, Map.keys(source))
    :ok
  end

  # Replay the single source that actually reached the provider as a
  # separate, offline reading task. No tool, session, retrieved path or
  # private prompt is passed to the reader. Identical pairs share one call.
  defp answers(project, results, model, port) do
    arms =
      for result <- results, result["project"] == project.name do
        true = result["stage"] == "final" and result["protocol"] == Contract.sha256(@protocol)
        rows = Qualification.unpack(result, project)
        {result["arm"], Map.new(rows, &{&1.id, &1})}
      end

    true =
      Enum.sort(Enum.map(arms, &elem(&1, 0))) ==
        Enum.sort(["words", "aliases" | @plan["encoders"]])

    trials = Enum.map(project.questions, &answers_for(&1, project, arms, model, port))
    :ok = installed(model, port)
    print("answers", model, %{project: project.name, corpus: project.digest, cases: trials})
  end

  defp answers_for([id, question, target], project, arms, model, port) do
    oracle = if is_binary(target), do: target
    keys = Enum.flat_map(arms, fn {_, rows} -> [rows[id].delivered, rows[id].proposed] end)

    gold =
      if oracle, do: record(project, oracle) |> List.last() |> Map.fetch!("answer"), else: "NONE"

    marks =
      for key <- Enum.uniq([nil, oracle | keys]) do
        excerpt = if key, do: Enum.at(record(project, key), 1)
        {us, answer} = :timer.tc(fn -> answer(model, port, question, excerpt) end)
        [key, grade(normalize(answer), normalize(gold)), us]
      end

    [id, marks]
  end

  defp grade(value, value), do: "correct"
  defp grade("none", _), do: "abstained"
  defp grade(_, _), do: "wrong"

  defp record(project, key), do: Enum.find(project.records, &(hd(&1) == key))

  defp normalize(text),
    do: text |> String.trim() |> String.trim_trailing(".") |> String.downcase()

  defp answer(model, port, question, excerpt) do
    url = "http://127.0.0.1:#{port}/v1"
    spec = %LLMDB.Model{provider: :openai, id: model, base_url: url, capabilities: %{chat: true}}
    input = JSON.encode!(%{"question" => question, "decision" => excerpt})
    config = @plan["answers"]

    context =
      ReqLLM.Context.new([
        ReqLLM.Context.system(config["instruction"]),
        ReqLLM.Context.user(input)
      ])

    {:ok, result} =
      ReqLLM.generate_text(spec, context,
        base_url: url,
        api_key: "local",
        # The locked JSON uses 0. ReqLLM validates the same value as a float.
        temperature: config["temperature"] * 1.0,
        max_tokens: config["max_tokens"],
        req_http_options: [redirect: false, retry: false]
      )

    ReqLLM.Response.text(result)
  end

  defp print(stage, model, report) do
    info = %{
      stage: stage,
      arm: model,
      digest: @plan["models"][model],
      protocol: Contract.sha256(@protocol),
      platform: elem(:os.type(), 1),
      elixir: System.version(),
      otp: System.otp_release()
    }

    IO.puts(JSON.encode!(Map.merge(report, info)))
  end
end

QualifyMemory.run(System.argv())
