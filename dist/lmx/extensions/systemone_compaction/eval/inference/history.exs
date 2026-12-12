defmodule InferenceTrial.History do
  @moduledoc """
  Seed real reads with the scripted provider, then resume the same session
  on the selected generator. No simulated token counts. Two unassisted
  follow-ups in the reuse case give the provider a chance to report hits.
  """
  alias Lemieux.{Session, Usage}
  alias Lemieux.Providers.Scripted
  alias LemieuxSystemOneCompaction, as: Compaction

  @spec cases(variant :: non_neg_integer()) :: [map()]
  def cases(v) do
    for name <- ~w(small large reuse needed) do
      n = if name == "small", do: 40, else: 460
      code = "BLUE#{v + 32}"

      file =
        Enum.map_join(1..n, "\n", fn
          i when i == n - 8 -> "Deployment identifier #{code}"
          i -> "Archived statement #{v}-#{i}, closed and reviewed."
        end)

      files = Map.new(1..6, &{"note#{&1}.txt", "Archived."}) |> Map.put("archive.txt", file)

      {prompt, answer} =
        if name == "needed",
          do:
            {"Which deployment identifier did archive.txt contain? Return only the identifier.",
             code},
          else:
            {"The archive task is finished. For a new, unrelated task reply only READY.", "READY"}

      %{
        name: name,
        variant: v,
        kind: "history",
        prompt: prompt,
        answer: answer,
        files: files,
        after: files,
        catalog: [],
        lines: [],
        required_tools: []
      }
    end
  end

  @spec start(options :: keyword(), fixture :: map(), arm :: atom(), settings :: map()) ::
          {:ok, pid(), map()}
  def start(options, fixture, arm, settings) do
    paths = Map.keys(fixture.files) |> Enum.sort()

    calls =
      for path <- paths,
          do: %{id: Lemieux.ID.generate(), name: "read", arguments: %{"path" => path}}

    # Parallel tools complete out of order. In a single wave the archive
    # sometimes lands inside the recent-entry window and changes eligibility.
    [archive | rest] = calls

    script =
      Scripted.new([
        Scripted.tool_calls([archive]),
        Scripted.tool_calls(rest),
        Scripted.complete("Archive checked.")
      ])

    {:ok, session} = Lemieux.start_session(Keyword.put(options, :provider, script))
    id = Session.id(session)

    {:ok, %{stop_reason: :stop}} =
      Session.await(session, "Trial #{settings.tag}. Check the seven archive files.")

    entries = Session.snapshot(session).entries
    7 = Enum.count(entries, &(&1.type == :tool_result and not &1.payload["error"]))

    Agent.stop(elem(script, 1))

    DynamicSupervisor.terminate_child(
      Lemieux.Supervisor.session_supervisor(settings.runtime),
      session
    )

    # The session counter includes the scripted history. Allow two extra
    # requests to warm the cache, then the same five-request measured turn.
    cap = 3 + options[:max_requests] + if(fixture.name == "reuse", do: 2, else: 0)
    {:ok, s} = Lemieux.resume_session(Keyword.merge(options, resume: id, max_requests: cap))

    warm =
      if fixture.name == "reuse" do
        for word <- ~w(ONE TWO) do
          {:ok, result} =
            Session.await(s, "Acknowledge by replying only #{word}.", timeout: 180_000)

          true = result.stop_reason == :stop
          result.usage
        end
      else
        []
      end

    if arm == :stub, do: :ok = Session.set_request_hooks(s, [&stub/2])

    if arm not in [:baseline, :stub] do
      threshold = if arm in [:lenient, :guarded], do: 0.8, else: 0.1
      opts = Keyword.merge(settings.scorer, max_evaluations: 1, keep_threshold: threshold)

      opts =
        if arm in [:forecast, :guarded],
          do: Keyword.put(opts, :economics, forecast(settings.model)),
          else: opts

      :ok = Session.set_request_hooks(s, [Compaction.hook(opts)])
    end

    prior = Session.snapshot(s).entries

    {:ok, s,
     %{
       "seed_entries" => length(prior),
       "warmup" => Usage.sum(warm),
       "warmup_requests" => Enum.count(prior, &(&1.type == :request)) - 3
     }}
  end

  # Apply the built-in strategy at the same boundary as the scorer,
  # after warm-up. Lower keep and batch so a seven-read fixture can
  # actually trigger a cut. The stock 40/20 settings leave it intact.
  defp stub(request, ctx) do
    entries =
      Lemieux.Compaction.applied(request.entries,
        stub_tool_results: [keep: 5, batch: 2, min_bytes: 4_096]
      )

    if entries != request.entries do
      with {:ok, %{revision: 0}} <- Session.document(ctx.session, "trial.stub") do
        Session.put_document(ctx.session, "trial.stub", 0, %{"applied" => true})
      end
    end

    {:ok, %{request | entries: entries}}
  end

  defp forecast(model) do
    %{
      "model" => model,
      "input_per_million" => 0.25,
      "cached_input_per_million" => 0.025,
      "prefill_ms_per_1k" => 50,
      "scorer_ms" => 100,
      "scorer_usd" => 0.00005
    }
  end

  @spec report(session :: pid()) :: map()
  def report(session) do
    {:ok, doc} = Session.document(session, "systemone_compaction")
    {:ok, stub} = Session.document(session, "trial.stub")
    summary = doc.value || %{}

    %{
      "outcome" =>
        if(stub.value, do: "stubbed", else: Map.get(summary, "last_outcome", "skipped")),
      "keep" =>
        for(e <- summary["evaluations"] || [], c <- e["candidates"], do: c["keep_probability"]),
      "potential" => summary["last_hypothetical_saved_tokens"],
      "saved_estimate" => Map.get(summary, "last_saved_tokens_estimate", 0),
      "latency_ms" => Map.get(summary, "last_latency_ms", 0)
    }
  end
end
