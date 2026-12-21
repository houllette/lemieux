# Run from the repository root with MIX_ENV=test. See
# test/fixtures/memory_qualification/README.md for the original protocol
# and test/fixtures/memory_recheck/README.md for --recheck.
defmodule QualifyMemory do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory.Encoder
  alias Lemieux.{Contract, Embeddings, ID}
  alias Lemieux.Extensions.Workspace.Containment
  alias LemieuxTest.MemoryQualification, as: Qualification
  alias LemieuxTest.MemoryQualification.{Candidate, Timing}
  alias LemieuxTest.RankingFixtures, as: Corpus
  alias LemieuxTest.RecallEvaluation
  alias LemieuxTest.RecallFixtures, as: Fixture

  @shipped List.first(System.argv()) == "--shipped"
  @candidate List.first(System.argv()) == "--recheck"
  @revision @shipped or @candidate
  @suite if(@revision, do: "memory_recheck", else: "memory_qualification")
  @dir Path.expand("../test/fixtures/" <> @suite, __DIR__)
  @protocol File.read!(Path.join(@dir, "protocol.json"))
  @plan JSON.decode!(@protocol)
  @final if(@revision, do: "fresh", else: "final")

  @spec run(args :: [String.t()]) :: :ok
  def run(args) do
    {:ok, sup} = Lemieux.Supervisor.start_link(name: QualificationRuntime)

    try do
      args = if @revision, do: tl(args), else: args
      if @shipped, do: true = hd(args) in ["development", "regression", "final"]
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
       when split in ["development", "regression", "final"] and arm in ["words", "aliases"],
       do: accuracy(split, arm, fn _ -> raise "the word controls must never encode" end)

  defp execute(["timing", "--local", arm, port]) do
    if @revision, do: raise("select a host listed in the protocol")
    true = arm in @plan["encoders"]
    timing(arm, local(arm, String.to_integer(port)), nil)
  end

  defp execute(["timing", "--local", arm, port, runner]) do
    true = arm in @plan["encoders"]
    true = @plan["timing"]["hosts"][runner] == Atom.to_string(elem(:os.type(), 1))
    timing(arm, local(arm, String.to_integer(port)), runner)
  end

  defp execute([stage, "--local", arm, port])
       when stage in ["development", "regression", "final"] do
    true = arm in @plan["encoders"]
    accuracy(stage, arm, local(arm, String.to_integer(port)))
  end

  defp execute(["answers", "--local", model, port, file]) do
    check_lock!()
    ^model = @plan["answers"]["model"]
    port = String.to_integer(port)
    :ok = installed(model, port)
    results = file |> File.stream!() |> Enum.map(&JSON.decode!/1)
    for project <- Corpus.projects(@final), do: answers(project, results, model, port)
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

      opts =
        if @candidate,
          do: Keyword.update!(opts, :factory, &Candidate.factory/1),
          else: opts

      work.(Fixture.workspace(tmp, QualificationRuntime, opts), calls)
    after
      File.rm_rf!(tmp)
    end
  end

  defp accuracy(split, arm, factory) do
    if split in ["regression", "final"], do: check_lock!()

    cohort =
      case split do
        "regression" -> "final"
        "final" -> @final
        _ -> split
      end

    for project <- Corpus.projects(cohort) do
      workspace(arm, factory, fn c, calls ->
        record(Qualification.run(c, project, arm, calls), split, arm)
      end)
    end
  end

  defp record(result, split, arm) do
    if @shipped,
      do: print("shipped-" <> split, arm, deliveries(result)),
      else: print(split, arm, Qualification.pack(result))
  end

  # These are post-decision regressions on already published questions.
  # Keep one compact record per project, separate from the locked votes.
  defp deliveries(result) do
    rows = result.cases

    %{
      project: result.project,
      corpus: result.corpus,
      count: length(rows),
      top3: Enum.count(rows, &(&1.rank in 1..3)),
      timeouts: Enum.count(rows, &(&1.semantic == "timeout" or &1.outcome == "timeout")),
      bytes: Enum.sum(Enum.map(rows, & &1.bytes)),
      delivered: for(r <- rows, r.delivered, into: %{}, do: {r.id, r.delivered}),
      proposed: for(r <- rows, r.proposed, into: %{}, do: {r.id, r.proposed}),
      outcomes: Enum.frequencies_by(rows, &(&1.support || &1.semantic || &1.outcome))
    }
  end

  # The replay keeps the original four paths. The revised run also
  # records a separately timed supported paraphrase and a stage profile.
  defp timing(arm, factory, runner) do
    check_lock!()
    timing = @plan["timing"]

    for journal <- timing["journals"] do
      options = %{
        journal: journal,
        detail: @revision,
        samples: timing["samples_per_path"],
        traces: timing["profile_turns"] || 0
      }

      result = pair(arm, factory, options)
      print("timing", arm, Map.put(result, :runner, runner))
    end
  end

  defp pair(arm, factory, options) do
    workspace("aliases", factory, fn words, _ ->
      workspace(arm, factory, &Timing.paired(words, &1, &2, options))
    end)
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
