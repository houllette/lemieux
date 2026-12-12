Code.require_file("../../eval/inference/trial.exs", __DIR__)

defmodule InferenceTrialTest do
  use ExUnit.Case, async: true
  @moduletag capture_log: true
  alias InferenceTrial.{Fixtures, History, Holdout, ReadPlan}
  alias Lemieux.{Entry, Provider, Request}
  alias Lemieux.Providers.Scripted
  alias Lemieux.Tools.Read
  alias LemieuxSystemOne.Test

  setup do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})
    client = Test.client()
    on_exit(fn -> Test.close(client) end)
    %{runtime: runtime, client: client}
  end

  defp settings(ctx, words) do
    script =
      for word <- words,
          do: Scripted.complete(word, usage: %{"input_tokens" => 30, "output_tokens" => 2})

    scripted_settings(ctx, script)
  end

  defp scripted_settings(ctx, script) do
    %{
      runtime: ctx.runtime,
      model: "test:model",
      provider: Scripted.new(script),
      params: [],
      tag: 10351,
      label: "scripted",
      scorer: [client: ctx.client, input_per_million: 0.0, output_per_million: 0.0]
    }
  end

  defp tier_settings(ctx),
    do: Map.put(settings(ctx, ["done"]), :tier_models, ["test:low", "test:high"])

  test "an interrupted trial gives a category and HTTP status without a provider body", ctx do
    task = Map.put(Fixtures.task("sample", "short", "Check status", "done"), :variant, 0)

    failure =
      Scripted.http_error(503, reason: "private response", headers: [{"x-id", "private header"}])

    cfg = scripted_settings(ctx, [failure])
    row = InferenceTrial.run(task, :baseline, cfg)
    assert row["status"] == "error"
    refute row["complete"]
    refute row["pass"]
    assert row["failure"] == "server"
    assert row["http_status"] == 503
    refute JSON.encode!(row) =~ "private"
  end

  test "the distractor log includes every operation and two unique records per identifier" do
    tasks = InferenceTrial.Workflow.cases(5)
    assert length(tasks) == 24

    for f <- tasks do
      events =
        f.files["incidents.log"]
        |> String.split("\n")
        |> Enum.filter(&String.starts_with?(&1, "V"))

      ids = Enum.map(f.catalog, & &1["value"])
      assert length(Enum.uniq(ids)) == 64
      assert length(events) == 128
      assert Enum.frequencies_by(events, &String.slice(&1, 0, 5)) == Map.new(ids, &{&1, 2})
      assert length(f.refs) == 2 * length(f.required_tools)
    end
  end

  test "match explicit clauses to operations, keeping values and sources together", ctx do
    f = Enum.find(InferenceTrial.Workflow.cases(5), &(&1.name == "review_pair"))

    for arm <- [:ordered_join, :hybrid_join] do
      select_ops(ctx.client, f.required_tools)
      r = InferenceTrial.run(f, arm, settings(ctx, ["unused"]))
      assert r["pass"] and r["direct"] == 1
      assert r["requests"] == 0 and length(r["decisions"]) == 2
    end

    select_ops(ctx.client, f.required_tools)

    Test.stub_callback(ctx.client, fn req ->
      payload = JSON.decode!(IO.iodata_to_binary(req.body))
      assert payload["state"]["part_1"] == "the invoice job awaiting approval"
      refute JSON.encode!(payload["state"]) =~ "incidents.log"

      {:answers,
       %{
         "p1_t1" => {:noul, 0.1},
         "p1_t2" => {:noul, 0.9},
         "p2_t1" => {:noul, 0.9},
         "p2_t2" => {:noul, 0.1}
       }}
    end)

    scored = InferenceTrial.run(f, :scored_join, settings(ctx, ["unused"]))
    assert scored["pass"] and scored["direct"] == 1
    assert ["assignment", "ok", _] = List.last(scored["decisions"])
    Test.verify!(ctx.client)
  end

  test "abstain on implicit pairs, ties, weak support or additional runs", ctx do
    tasks = InferenceTrial.Workflow.cases(5)

    for {name, arm} <- [
          {"failure_pair", :hybrid_join},
          {"except", :scored_join},
          {"precedence", :ordered_join},
          {"images", :scored_join}
        ] do
      f = Enum.find(tasks, &(&1.name == name))

      targets =
        if name == "images", do: ["ops__lens_active" | f.required_tools], else: f.required_tools

      select_ops(ctx.client, targets)
      text = JSON.encode!(%{"answer" => f.answer, "sources" => f.refs})
      r = InferenceTrial.run(f, arm, settings(ctx, [text]))
      assert r["pass"] and r["direct"] == 0 and r["requests"] == 1
      assert length(r["decisions"]) == 2
    end

    f = Enum.find(tasks, &(&1.name == "review_pair"))

    for scores <- [[0.88, 0.89, 0.91, 0.05], [0.91, 0.01, 0.91, 0.01], [0.01, 0.84, 0.95, 0.05]] do
      select_ops(ctx.client, f.required_tools)

      Test.stub(
        ctx.client,
        Enum.zip(~w(p1_t1 p1_t2 p2_t1 p2_t2), scores) |> Map.new(fn {k, p} -> {k, {:noul, p}} end)
      )

      r = InferenceTrial.run(f, :scored_join, settings(ctx, ["declined"]))
      assert r["requests"] == 1 and r["direct"] == 0
      refute r["pass"]
    end

    Test.verify!(ctx.client)
  end

  test "single batch can hand off, order locally, or reject a grounded distractor", ctx do
    f = Enum.find(InferenceTrial.Workflow.cases(5), &(&1.name == "images"))
    [target] = f.required_tools
    answer = JSON.encode!(%{"answer" => f.answer, "sources" => f.refs})

    for {arm, op, count} <- [
          {:wide_plan, target, 1},
          {:wide_ordered, target, 0},
          {:wide_ordered, "ops__door_failure", 1}
        ] do
      Test.stub_callback(ctx.client, fn req ->
        tools = JSON.decode!(IO.iodata_to_binary(req.body))["state"]["tools"]
        assert map_size(tools) == 64

        {:answers,
         Map.new(tools, fn {key, t} ->
           {key, {:noul, if(t["name"] == op, do: 0.99, else: 0.01)}}
         end)}
      end)

      r = InferenceTrial.run(f, arm, settings(ctx, [answer]))
      assert r["pass"] == (op == target)
      assert r["requests"] == count
      assert r["direct"] == 1 - count
      assert [["wide", "ok", _]] = r["decisions"]
    end

    Test.verify!(ctx.client)
  end

  test "a fresh pair for each service changes the requested run while keeping all decoys" do
    tasks = InferenceTrial.Workflow.cases(6)
    assert length(tasks) == 40
    new = Enum.filter(tasks, &String.starts_with?(&1.name, "cue_"))
    assert length(new) == 16
    assert Enum.all?(new, &(length(&1.required_tools) == 1 and length(&1.catalog) == 64))

    groups = Enum.group_by(new, &String.slice(&1.name, 0, 5))
    assert map_size(groups) == 8
    service = fn f -> f.required_tools |> hd() |> String.split("_") |> Enum.at(2) end

    for {_, pair} <- groups do
      assert [a, b] = pair
      assert a.required_tools != b.required_tools
      assert service.(a) == service.(b)
      assert a.catalog == b.catalog
    end
  end

  test "separate service and run choices can veto a fully grounded answer", ctx do
    f = Enum.find(InferenceTrial.Workflow.cases(6), &(&1.name == "invoices"))
    [right] = f.required_tools

    for operation <- [right, "ops__slip_failure"] do
      wide(ctx.client, [operation])
      choose(ctx.client, "slip")
      choose(ctx.client, "preview")
      row = InferenceTrial.run(f, :wide_parts, settings(ctx, ["escalate"]))
      assert row["pass"] == (operation == right)
      assert row["direct"] == if(operation == right, do: 1, else: 0)
      assert Enum.map(row["decisions"], &hd/1) == ~w(wide service role)
    end

    for req <- Test.requests(ctx.client) do
      body = JSON.decode!(IO.iodata_to_binary(req.body))

      if body["questions"]["pick"] do
        assert body["state"] == %{"clause" => "the most recent invoice rendering simulation"}
        assert map_size(body["questions"]["pick"]["criteria"]) == 9
      end
    end

    Test.verify!(ctx.client)
  end

  test "the host can check exact terms, fill just the ambiguous dimension, or decline", ctx do
    tasks = InferenceTrial.Workflow.cases(6)
    f = Enum.find(tasks, &(&1.name == "review_pair"))
    wide(ctx.client, f.required_tools)
    direct = InferenceTrial.run(f, :wide_terms, settings(ctx, ["unused"]))
    assert direct["pass"] and direct["direct"] == 1
    assert [["wide", "ok", _]] = direct["decisions"]

    invoice = Enum.find(tasks, &(&1.name == "invoices"))
    wide(ctx.client, invoice.required_tools)
    decline = InferenceTrial.run(invoice, :wide_terms, settings(ctx, ["escalate"]))
    assert decline["direct"] == 0 and decline["requests"] == 1

    wide(ctx.client, invoice.required_tools)
    choose(ctx.client, "preview")
    fill = InferenceTrial.run(invoice, :wide_fill, settings(ctx, ["unused"]))
    assert fill["pass"] and fill["direct"] == 1
    assert Enum.map(fill["decisions"], &hd/1) == ~w(wide role)

    wide(ctx.client, invoice.required_tools)
    choose(ctx.client, "unknown")
    skip = InferenceTrial.run(invoice, :wide_parts, settings(ctx, ["escalate"]))
    assert skip["direct"] == 0 and skip["requests"] == 1
    assert Enum.map(skip["decisions"], &hd/1) == ~w(wide service)
    Test.verify!(ctx.client)
  end

  defp wide(client, names) do
    Test.stub_callback(client, fn req ->
      tools = JSON.decode!(IO.iodata_to_binary(req.body))["state"]["tools"]

      {:answers,
       Map.new(tools, fn {key, t} ->
         {key, {:noul, if(t["name"] in names, do: 0.99, else: 0.01)}}
       end)}
    end)
  end

  defp choose(client, label) do
    Test.stub_response(client, %{
      "model" => "jev-latest",
      "usage" => %{"input_tokens" => 100, "output_tokens" => 3},
      "answers" => %{"pick" => %{"type" => "choice", "choice" => label}}
    })
  end

  test "the format audit uses the same references as the read-only directory task" do
    expected =
      Map.new(InferenceTrial.Workflow.cases(3), fn f ->
        {f.name, %{"answer" => f.answer, "sources" => f.refs, "tools" => f.required_tools}}
      end)

    path = Path.expand("../../eval/inference/directory_keys.json", __DIR__)
    assert JSON.decode!(File.read!(path)) == expected
  end

  test "tier branches settle before generation, using only the original prompt", ctx do
    task = Map.put(Fixtures.task("sample", "short", "Reply as requested.", "done"), :variant, 2)

    Test.stub_sequence(ctx.client, [
      {:answers, %{"simple" => {:noul, 0.92}}},
      {:answers, %{"exception" => {:noul, 0.05}}}
    ])

    cfg = tier_settings(ctx)
    row = InferenceTrial.run(task, :tier_tree, cfg)
    assert row["pass"]
    assert row["model"] == "test:low"
    assert [["simple", "ok", _], ["exception", "ok", _]] = row["decisions"]
    assert [%{model: "test:low"}] = Scripted.requests(cfg.provider)

    for request <- Test.requests(ctx.client) do
      body = JSON.decode!(IO.iodata_to_binary(request.body))
      assert body["state"] == %{"goal" => task.prompt}
      refute JSON.encode!(body["state"]) =~ task.answer
    end
  end

  test "the other branch can request the high tier and a failed vote uses the original tier",
       ctx do
    task =
      Map.put(
        Fixtures.task("sample", "short", "Why did the migration fail?", "done"),
        :variant,
        2
      )

    Test.stub_sequence(ctx.client, [
      {:answers, %{"simple" => {:noul, 0.01}}},
      {:answers, %{"hard" => {:noul, 0.88}}},
      {:http, 502, %{}}
    ])

    first = InferenceTrial.run(task, :tier_tree, tier_settings(ctx))
    assert first["model"] == "test:high"
    assert [["simple", "ok", _], ["hard", "ok", _]] = first["decisions"]
    second = InferenceTrial.run(task, :tier_batch, tier_settings(ctx))
    assert second["model"] == "test:model"
    assert [["tier", "failed", _]] = second["decisions"]
    assert second["requests"] == 1
  end

  test "one closed choice between work profiles can change tiers and is metered", ctx do
    task = Map.put(Fixtures.task("profile", "short", "Update one literal.", "done"), :variant, 2)

    Test.stub_response(ctx.client, %{
      "model" => "jev-latest",
      "usage" => %{"input_tokens" => 360, "output_tokens" => 6},
      "answers" => %{"pick" => %{"type" => "choice", "choice" => "mechanical"}}
    })

    row = InferenceTrial.run(task, :tier_choice, tier_settings(ctx))
    assert row["pass"]
    assert row["model"] == "test:low"
    assert [["profile", "ok", _]] = row["decisions"]
    assert row["decision_usage"]["input_tokens"] == 360
    assert [req] = Test.requests(ctx.client)
    body = JSON.decode!(IO.iodata_to_binary(req.body))
    assert body["state"] == %{"goal" => task.prompt}
    assert %{"type" => "choice", "criteria" => criteria} = body["questions"]["pick"]
    assert Enum.sort(Map.keys(criteria)) == ~w(investigation localized mechanical)
  end

  test "the complexity gate buys a second decision only on the cheap branch", ctx do
    task = Map.put(Fixtures.task("sample", "short", "Reply as requested.", "done"), :variant, 2)

    Test.stub_sequence(ctx.client, [
      {:answers, %{"hard" => {:noul, 0.91}}},
      {:answers, %{"hard" => {:noul, 0.17}}},
      {:answers, %{"simple" => {:noul, 0.77}}},
      {:answers, %{"hard" => {:noul, 0.17}}},
      {:answers, %{"hard" => {:noul, 0.91}}}
    ])

    high = InferenceTrial.run(task, :tier_gate, tier_settings(ctx))
    assert high["model"] == "test:high"
    assert [["hard", "ok", _]] = high["decisions"]
    low = InferenceTrial.run(task, :tier_gate, tier_settings(ctx))
    assert low["model"] == "test:low"
    assert [["hard", "ok", _], ["simple", "ok", _]] = low["decisions"]
    assert InferenceTrial.run(task, :tier_save, tier_settings(ctx))["model"] == "test:low"
    assert InferenceTrial.run(task, :tier_save, tier_settings(ctx))["model"] == "test:model"
  end

  test "model routing requires a distinct, explicitly supplied pair on the same route" do
    opts = [model: "openai_codex:mid", tier_models: "openai_codex:low,openai_codex:high"]

    assert InferenceTrial.Tier.models!([:tier_batch], opts) ==
             ~w(openai_codex:low openai_codex:high)

    for cfg <- [
          Keyword.delete(opts, :tier_models),
          Keyword.put(opts, :tier_models, "openai_codex:mid,openai_codex:high"),
          Keyword.put(opts, :model, "ollama:test")
        ] do
      assert_raise ArgumentError, fn -> InferenceTrial.Tier.models!([:tier_batch], cfg) end
    end

    assert_raise ArgumentError, fn -> InferenceTrial.Tier.models!([:baseline], opts) end

    assert_raise ArgumentError, fn ->
      InferenceTrial.Tier.models!([:tier_mid, :baseline], opts)
    end
  end

  test "a host read wave goes through both real tools before a single generation", ctx do
    pair = Enum.find(Holdout.cases(2), &(&1.name == "pair"))
    cfg = settings(ctx, [pair.answer])
    result = InferenceTrial.run(pair, :plan, cfg)
    assert result["pass"]
    assert result["tools"] == ~w(read read)
    assert result["max_wave"] == 2
    assert result["requests"] == 1
    assert result["planned"] == 1
    assert result["complete"]
    assert result["compressed"] > 100
    refute result["critical_omission"]
    assert [%{entries: entries}] = Scripted.requests(cfg.provider)
    assert Enum.count(entries, &(&1.type == :tool_result)) == 2
  end

  test "a critical vote can ask once for a fresh answer without seeing the grade", ctx do
    fixture = List.last(InferenceTrial.Variable.cases(2))
    Test.stub(ctx.client, %{"entity" => {:noul, 0.03}, "values" => {:noul, 0.99}})
    cfg = settings(ctx, ["draft", fixture.answer])
    row = InferenceTrial.run(fixture, :review_gate, cfg)
    assert row["pass"]
    assert row["requests"] == 2
    assert row["planned"] == 1
    assert row["review"]["reconsider"]
    refute row["review"]["initial_pass"]
    assert [["check_answer", "ok", _]] = row["decisions"]
    assert [request] = Test.requests(ctx.client)
    state = IO.iodata_to_binary(request.body) |> JSON.decode!() |> Map.fetch!("state")
    assert state["draft"] == "draft"
    assert state["evidence"] =~ "pool birch uses rack violet"
    refute state["evidence"] =~ "heartbeat:"
    refute JSON.encode!(state) =~ fixture.answer
    refute JSON.encode!(row) =~ "draft"
    assert [_, next] = Scripted.requests(cfg.provider)
    last_user = Enum.find(Enum.reverse(next.entries), &(&1.type == :user))
    assert Lemieux.Transcript.stop_hook?(last_user)
    refute last_user.payload["text"] =~ fixture.answer
  end

  test "a confident wrong decision is a failure and unconditional checking can regress", ctx do
    fixture = hd(InferenceTrial.Variable.cases(2))
    Test.stub(ctx.client, %{"entity" => {:noul, 0.95}, "values" => {:noul, 0.97}})
    row = InferenceTrial.run(fixture, :review_gate, settings(ctx, ["wrong"]))
    refute row["pass"]
    refute row["review"]["initial_pass"]
    refute row["review"]["reconsider"]
    assert row["requests"] == 1

    checked = InferenceTrial.run(fixture, :recheck, settings(ctx, [fixture.answer, "wrong"]))
    refute checked["pass"]
    assert checked["review"]["initial_pass"]
    assert checked["review"]["reconsider"]
    assert checked["decisions"] == []
    assert checked["requests"] == 2
    advised = InferenceTrial.run(fixture, :guided, settings(ctx, [fixture.answer]))
    assert advised["pass"]
    assert advised["requests"] == 1
    assert length(Test.requests(ctx.client)) == 1
  end

  test "a flat rejection can only compress repeated text even with uniformly high confidence",
       ctx do
    for f <- InferenceTrial.Variable.cases(2) do
      Test.stub(ctx.client, Map.new(1..8, &{"block_#{&1}", {:noul, 0.01}}))
      row = InferenceTrial.run(f, :plan_adaptive, settings(ctx, [f.answer]))
      assert row["compressed"] > 0
      assert row["omitted"] == 0
      refute row["critical_omission"]
      assert [["evidence", "ok", _]] = row["decisions"]
    end

    Test.verify!(ctx.client)
  end

  test "a confident vote for unrelated samples fails the omission gate even on a right guess",
       ctx do
    for f <- InferenceTrial.Variable.cases(2) do
      Test.stub(
        ctx.client,
        Map.new(1..8, &{"block_#{&1}", {:noul, if(&1 == 1, do: 0.9, else: 0.01)}})
      )

      base = InferenceTrial.run(f, :plan, settings(ctx, [f.answer]))
      assert base["pass"] and base["compressed"] > 0
      refute base["critical_omission"]
      row = InferenceTrial.run(f, :plan_adaptive, settings(ctx, [f.answer]))
      assert row["pass"]
      assert row["omitted"] > 20, inspect(f.name)
      assert row["critical_omission"] == f.name not in ~w(plain anchored join3), inspect(f.name)
      assert [["evidence", "ok", _]] = row["decisions"]
    end

    Test.verify!(ctx.client)
  end

  test "a withheld read, a different prompt or a continuation cannot get planned calls", ctx do
    cfg = settings(ctx, ["1", "2", "3"])
    prompt = "Read a.log"
    plan = ReadPlan.wrap(cfg.provider, prompt, ["a.log"])
    user = Entry.new(:user, %{"text" => prompt})

    for {tools, entries} <- [
          {[], [user]},
          {[Read], [user, user]},
          {[Read], [Entry.new(:user, %{"text" => "skip"})]}
        ] do
      request = Request.new("test:model", tools: tools, entries: entries)
      assert :ok = Provider.run(plan, request, fn e -> send(self(), e) end)
      assert_receive {:done, :stop}
    end

    assert length(Scripted.requests(cfg.provider)) == 3
    assert_raise ArgumentError, fn -> ReadPlan.wrap(cfg.provider, prompt, ["../z.log"]) end
  end

  test "replayed histories count warmup, preserve recency boundaries and grade loss", ctx do
    for f <- History.cases(0) do
      warm = if f.name == "reuse", do: ["ONE", "TWO"], else: []
      cfg = settings(ctx, warm ++ [f.answer])
      if f.name != "small", do: Test.stub(ctx.client, %{"keep_1" => {:noul, 0.01}})
      result = InferenceTrial.run(f, :forecast, cfg)
      assert result["pass"]
      assert result["history"]["warmup_requests"] == length(warm)
      assert result["history"]["outcome"] == if(f.name == "small", do: "skipped", else: "applied")
      assert result["critical_omission"] == (f.name == "needed")
    end

    Test.verify!(ctx.client)
  end

  test "the batched stub control can recover an old result, at the price of another read", ctx do
    needed = List.last(History.cases(3))
    cfg = settings(ctx, [])
    call = %{id: "recover", name: "read", arguments: %{"path" => "archive.txt"}}
    usage = %{"input_tokens" => 100, "output_tokens" => 8}

    provider =
      Scripted.new([
        Scripted.tool_calls([call], usage: usage),
        Scripted.complete(needed.answer, usage: usage)
      ])

    row = InferenceTrial.run(needed, :stub, %{cfg | provider: provider})
    assert row["history"]["outcome"] == "stubbed"
    assert row["pass"] and row["critical_omission"]
    assert row["recovery_reads"] == 1
    assert row["requests"] == 2 and row["decisions"] == []
    [first, second] = Scripted.requests(provider)

    assert Enum.any?(
             first.entries,
             &String.contains?(&1.payload["output"] || "", "no longer included")
           )

    refute Enum.any?(first.entries, &String.contains?(&1.payload["output"] || "", needed.answer))
    assert Enum.any?(second.entries, &String.contains?(&1.payload["output"] || "", needed.answer))
  end

  test "correct words alone cannot pass the tool or edit grader", ctx do
    for f <- Fixtures.cases(2) ++ Holdout.cases(3), f.name in ~w(change patch read mapping) do
      row = InferenceTrial.run(f, :baseline, settings(ctx, [f.answer]))
      refute row["pass"]
      assert row["requests"] == 1
    end
  end

  test "patches require exact changes and refuse edits outside the named files", ctx do
    all = InferenceTrial.Patches.cases(0)
    assert length(all) == 8

    for f <- all do
      assert Enum.all?(f.files, fn {file, before} -> before != f.after[file] end)
      refute Map.has_key?(f.files, "check.sh")
    end

    task = Enum.find(all, &(&1.name == "ini-duplicate-section"))
    args = %{"path" => "app.ini", "old" => "\n[database]\nport = 543\n", "new" => ""}
    read = Scripted.tool_call("one", "read", %{"path" => "app.ini"})
    done = Scripted.complete("DONE")

    for {edit, expected} <- [
          {args, true},
          {%{args | "new" => "\n"}, false},
          {%{args | "path" => "other.ini"}, false}
        ] do
      provider = Scripted.new([read, Scripted.tool_call("two", "edit", edit), done])
      cfg = %{settings(ctx, []) | provider: provider}
      row = InferenceTrial.run(task, :baseline, cfg)
      assert row["pass"] == expected
      if edit["path"] == "other.ini", do: assert(row["tool_errors"] == 1)
    end
  end

  test "format losses stay distinct from incorrect facts, including contradictions" do
    [log, cfg | _] = InferenceTrial.Corpus.cases(1)
    assert log.prompt =~ "literal slash"
    assert cfg.prompt =~ "literal slash"
    assert Enum.at(InferenceTrial.Corpus.cases(0), 1).prompt != cfg.prompt

    grade = fn f, answer ->
      text = JSON.encode!(%{"answer" => answer, "sources" => f.refs})
      InferenceTrial.Corpus.grade(f, text, [])
    end

    assert %{"facts" => true, "exact" => false} =
             grade.(log, String.replace(log.answer, "/", " / "))

    assert %{"facts" => true, "exact" => false} =
             grade.(cfg, "4500 ms, config/includes/eu-tuning.conf")

    for extra <- [cfg.answer <> " or 1500", "14500/config/includes/eu-tuning.conf", 4500] do
      assert %{"facts" => false, "exact" => false} = grade.(cfg, extra)
    end
  end

  test "the alternative readings reproduce the exact hashes and source sets of the first block" do
    cases = InferenceTrial.Corpus.cases(0)
    path = Path.expand("../../eval/inference/spellings.json", __DIR__)
    examples = path |> File.read!() |> JSON.decode!()
    assert map_size(examples) == 5

    for {digest, text} <- examples do
      assert Base.encode16(:crypto.hash(:sha256, text), case: :lower) == digest

      assert [%{"facts" => true, "exact" => false}] =
               for(
                 fixture <- cases,
                 grade = InferenceTrial.Corpus.grade(fixture, text, []),
                 grade["sources"],
                 do: grade
               )
    end
  end

  test "the repository grader separates facts, conflicting citations and unseen evidence", ctx do
    fixtures = InferenceTrial.Corpus.cases(0) ++ InferenceTrial.Corpus.cases(2)
    assert length(Enum.uniq_by(fixtures, & &1.name)) == 30

    for f <- fixtures do
      refute Map.has_key?(f.files, "check.sh")
      text = JSON.encode!(%{"answer" => f.answer, "sources" => f.refs})

      assert %{"facts" => true, "sources" => true, "seen" => 0} =
               InferenceTrial.Corpus.grade(f, text, [])

      wrong = JSON.encode!(%{"answer" => f.answer, "sources" => ["other:1"]})
      assert %{"facts" => true, "sources" => false} = InferenceTrial.Corpus.grade(f, wrong, [])

      calls =
        Enum.map(f.refs, fn ref ->
          [path, number] = String.split(ref, ":")

          %{
            id: Lemieux.ID.generate(),
            name: "read",
            arguments: %{"path" => path, "offset" => String.to_integer(number), "limit" => 1}
          }
        end)

      provider = Scripted.new([Scripted.tool_calls(calls), Scripted.complete(text)])
      cfg = %{settings(ctx, []) | provider: provider}
      result = InferenceTrial.run(f, :baseline, cfg)
      assert result["pass"], inspect({f.name, result["corpus"]})
      assert result["corpus"]["seen"] == length(f.refs)
      assert result["requests"] == 2
    end
  end

  test "one wide pass ranks the full authorized catalog without invoking a generator", ctx do
    [fixture | _] = InferenceTrial.Catalogs.cases(0)
    target = hd(fixture.required_tools)

    ids =
      fixture.catalog |> Enum.map(&("ops__" <> &1["name"])) |> Enum.sort() |> Enum.with_index(1)

    answers =
      Map.new(ids, fn {name, i} ->
        {"tool_#{i}", {:noul, if(name == target, do: 0.95, else: 0.02)}}
      end)

    Test.stub(ctx.client, answers)

    cfg = %{settings(ctx, []) | model: "probe"}
    result = InferenceTrial.run(fixture, :wide, cfg)
    assert result["kind"] == "selection"
    assert result["pass"]
    assert result["initial_hit"]
    assert result["exposed"] == 1
    assert result["unneeded"] == 0
    assert result["requests"] == 0
    assert [["wide", "ok", _]] = result["decisions"]
    assert [req] = Test.requests(ctx.client)
    assert map_size(JSON.decode!(IO.iodata_to_binary(req.body))["questions"]) == 64
    assert [] = Scripted.requests(cfg.provider)
    Agent.stop(elem(cfg.provider, 1))
  end

  test "a mixed investigation must call the right operations and cite the corresponding log",
       ctx do
    fixtures = InferenceTrial.Workflow.cases(1)
    assert length(fixtures) == 8

    for f <- fixtures do
      assert length(f.catalog) == 64
      assert length(f.refs) == 2 * length(f.required_tools)

      assert Enum.all?(f.required_tools, fn tool ->
               name = String.replace_prefix(tool, "ops__", "")
               op = Enum.find(f.catalog, &(&1["name"] == name))

               String.contains?(f.answer, op["value"]) and
                 not String.contains?(f.prompt, op["value"])
             end)

      text = JSON.encode!(%{"answer" => f.answer, "sources" => f.refs})
      read = Scripted.tool_call("entry", "read", %{"path" => "incidents.log"})
      incomplete = Scripted.new([read, Scripted.complete(text)])
      cfg = %{settings(ctx, []) | provider: incomplete}
      refute InferenceTrial.run(f, :fixed, cfg)["pass"]

      remote =
        for name <- f.required_tools,
            do: %{id: Lemieux.ID.generate(), name: name, arguments: %{}}

      steps = [read, Scripted.tool_calls(remote), Scripted.complete(text)]
      result = InferenceTrial.run(f, :fixed, %{cfg | provider: Scripted.new(steps)})
      assert result["pass"]
      assert result["corpus"]["seen"] == length(f.refs)
      assert result["exposed"] == 64
    end
  end

  test "the new catalogs test abstention and require the right remote calls" do
    fixtures = InferenceTrial.Catalogs.cases(0)
    assert length(fixtures) == 27
    assert Enum.count(fixtures, &(&1.required_tools == [])) == 6

    for f <- fixtures do
      assert length(f.catalog) == 64
      assert length(Enum.uniq_by(f.catalog, & &1["value"])) == 64
      assert Fixtures.grade(f, f.answer, f.required_tools, ".")

      if f.required_tools == [] do
        assert f.answer == "NONE"
        refute Fixtures.grade(f, f.answer, ["ops__anything"], ".")
      else
        refute Fixtures.grade(f, f.answer, [], ".")
      end
    end
  end

  test "effort controls hold the same discovery tree and full log constant", ctx do
    [f | _] = InferenceTrial.Workflow.cases(4)
    [target] = f.required_tools
    text = JSON.encode!(%{"answer" => f.answer, "sources" => f.refs})
    intent = %{"complex" => {:noul, 0.95}, "verbatim" => {:noul, 0.01}}
    review = %{"risk" => {:noul, 0.99}}
    route = Map.merge(intent, review)

    for {arm, expected, stages, votes} <- [
          {:tree_low, "low", [], []},
          {:tree_high, "high", [], []},
          {:tree_once, "high", ~w(route), [route]},
          {:tree_batch, "high", ~w(route route), [route, route]},
          {:tree_each, "high", ~w(intent review intent review), [intent, review, intent, review]}
        ] do
      select_ops(ctx.client, [target])
      Enum.each(votes, &Test.stub(ctx.client, &1))

      calls = [
        %{id: "read", name: "read", arguments: %{"path" => "incidents.log"}},
        %{id: "query", name: target, arguments: %{}}
      ]

      script = Scripted.new([Scripted.tool_calls(calls), Scripted.complete(text)])
      row = InferenceTrial.run(f, arm, %{settings(ctx, []) | provider: {Test.Efforts, script}})
      assert row["pass"] and row["initial_hit"]
      assert row["effort"] == [expected, expected]
      assert Enum.map(row["decisions"], &hd/1) == ~w(screen discovery) ++ stages
      assert row["compressed"] == 0 and row["omitted"] == 0
      Test.verify!(ctx.client)
    end
  end

  test "a planned workflow can fall back to manual discovery without sending the log to Jev",
       ctx do
    [f | _] = InferenceTrial.Workflow.cases(1)
    Test.stub(ctx.client, Map.new(1..8, &{"group_#{&1}", {:noul, 0.01}}))
    [target] = f.required_tools
    args = %{"action" => "enable", "names" => [target]}
    text = JSON.encode!(%{"answer" => f.answer, "sources" => f.refs})

    provider =
      Scripted.new([
        Scripted.tool_call("enable", "mcp_discover", args),
        Scripted.tool_call("query", target, %{}),
        Scripted.complete(text)
      ])

    result = InferenceTrial.run(f, :focused_plan, %{settings(ctx, []) | provider: provider})
    assert result["pass"]
    assert result["requests"] == 3 and result["planned"] == 1
    assert result["tools"] == ["read", "mcp_discover", target]
    assert result["compressed"] > 100 and result["omitted"] == 0
    assert [["screen", "ok", _]] = result["decisions"]
    assert [wire] = Test.requests(ctx.client)
    body = IO.iodata_to_binary(wire.body)
    refute body =~ "heartbeat:"
    refute body =~ "first FAIL"
    Test.verify!(ctx.client)
  end

  test "a closed read-only workflow can check the ordering, compute and cite without generation",
       ctx do
    tasks = InferenceTrial.Workflow.cases(3)
    assert length(tasks) == 16
    f = Enum.find(tasks, &(&1.name == "rollback_pair"))
    assert f.required_tools == ~w(ops__week_undo ops__door_undo)
    select_ops(ctx.client, f.required_tools)

    Test.stub(ctx.client, %{
      "covers" => {:noul, 0.94},
      "forward" => {:noul, 0.02},
      "reverse" => {:noul, 0.98}
    })

    cfg = settings(ctx, ["unexpected generation"])
    row = InferenceTrial.run(f, :checked_join, cfg)
    assert row["pass"]
    assert row["requests"] == 0 and row["planned"] == 1
    assert Enum.sort(row["tools"]) == Enum.sort(["read" | f.required_tools])
    assert row["max_wave"] == 3
    assert [["screen", "ok", _], ["discovery", "ok", _], ["coverage", "ok", _]] = row["decisions"]
    assert Scripted.requests(cfg.provider) == []

    for r <- Test.requests(ctx.client) do
      body = IO.iodata_to_binary(r.body)
      refute body =~ "first FAIL"
      refute body =~ ~r/V\d{4}/
    end

    Test.verify!(ctx.client)
  end

  test "a weak coverage score, an incomplete lookup or missing evidence requires the generator",
       ctx do
    [f | _] = InferenceTrial.Workflow.cases(3)
    [op] = f.required_tools
    text = JSON.encode!(%{"answer" => f.answer, "sources" => f.refs})
    select_ops(ctx.client, [op])
    Test.stub(ctx.client, %{"covers" => {:noul, 0.84}})
    row = InferenceTrial.run(f, :checked_join, settings(ctx, [text]))
    assert row["pass"] and row["requests"] == 1 and row["max_wave"] == 2

    select_ops(ctx.client, [op])

    incomplete =
      update_in(f.files["incidents.log"], &String.replace(&1, ~r/^V\d+ retry .*$/m, "missing"))

    row = InferenceTrial.run(incomplete, :tree_join, settings(ctx, [text]))
    assert row["requests"] == 1
    refute row["pass"]

    Test.stub(ctx.client, Map.new(1..8, &{"group_#{&1}", {:noul, 0.01}}))
    row = InferenceTrial.run(f, :tree_join, settings(ctx, [text]))
    assert row["requests"] == 1 and row["tools"] == ["read"]
    refute row["pass"]
    Test.verify!(ctx.client)
  end

  test "an unchecked tree can confidently answer in the wrong order and the grader rejects it",
       ctx do
    f = Enum.find(InferenceTrial.Workflow.cases(3), &(&1.name == "rollback_pair"))
    select_ops(ctx.client, f.required_tools)
    row = InferenceTrial.run(f, :tree_join, settings(ctx, ["unused"]))
    assert row["requests"] == 0 and row["direct"] == 1
    refute row["pass"]
    assert row["corpus"]["sources"]
    refute row["corpus"]["exact"]
    Test.verify!(ctx.client)
  end

  test "only directory workflows can issue a lookup wave and an ordinary plan needs generation",
       ctx do
    f = hd(InferenceTrial.Workflow.cases(3))
    select_ops(ctx.client, f.required_tools)
    text = JSON.encode!(%{"answer" => f.answer, "sources" => f.refs})
    row = InferenceTrial.run(f, :parallel_plan, settings(ctx, [text]))
    assert row["pass"] and row["max_wave"] == 2
    assert row["requests"] == 1 and row["direct"] == 0

    assert_raise ArgumentError, fn ->
      InferenceTrial.run(hd(Holdout.cases(3)), :tree_join, settings(ctx, []))
    end

    Test.verify!(ctx.client)
  end

  defp select_ops(client, names) do
    for stage <- ["groups", "tools"] do
      Test.stub_callback(client, fn req ->
        data = JSON.decode!(IO.iodata_to_binary(req.body))

        scores =
          Map.new(data["state"][stage], fn {key, group} ->
            hit = Enum.any?(List.wrap(group), &(&1["name"] in names))
            {key, {:noul, if(hit, do: 0.99, else: 0.02)}}
          end)

        {:answers, scores}
      end)
    end
  end

  test "the short catalog control includes names and descriptions only and measures search misses",
       ctx do
    [fixture | _] = InferenceTrial.Catalogs.cases(2)
    target = hd(fixture.required_tools)

    calls =
      for args <- [
            %{"action" => "search", "query" => "inexistentword"},
            %{"action" => "search", "query" => "fraud"},
            %{"action" => "enable", "names" => [target]}
          ] do
        call = %{id: Lemieux.ID.generate(), name: "mcp_discover", arguments: args}
        Scripted.tool_calls([call])
      end

    read = %{id: Lemieux.ID.generate(), name: target, arguments: %{}}

    provider =
      Scripted.new(calls ++ [Scripted.tool_calls([read]), Scripted.complete(fixture.answer)])

    cfg = %{settings(ctx, []) | provider: provider}
    result = InferenceTrial.run(fixture, :index, cfg)
    assert result["pass"] and result["decisions"] == []
    assert result["exposed"] == 0
    assert result["catalog"] == %{"search" => 2, "empty" => 1, "enable" => 1, "ever" => true}
    first = hd(Scripted.requests(provider))
    prompt = Enum.find(first.entries, &(&1.type == :user)).payload["text"]

    for candidate <- fixture.catalog do
      assert prompt =~ "ops__" <> candidate["name"]
      assert prompt =~ candidate["description"]
      refute prompt =~ candidate["value"]
    end
  end

  test "the sensitivity block only changes instructions and budget" do
    [base, directed, extended, long] =
      for v <- 0..3, do: hd(InferenceTrial.Catalogs.cases(v))

    assert directed.prompt =~ "search"
    refute base.prompt =~ "search"
    assert base.prompt == long.prompt
    assert extended.prompt == directed.prompt
    assert extended.cap == 9
    assert long.cap == 9
    assert directed.cap == 5

    assert Enum.all?(
             [directed, extended, long],
             &(&1.catalog == base.catalog and &1.answer == base.answer)
           )
  end

  test "a narrow vote can avoid a broad pass and fallback stays inside the catalog", ctx do
    [f | _] = InferenceTrial.Catalogs.cases(1)
    cfg = %{settings(ctx, []) | model: "probe"}
    lexical = InferenceTrial.run(f, :lexical, cfg)
    assert lexical["exposed"] == 8
    assert lexical["decisions"] == []
    assert lexical["pass"]
    no = Map.new(1..8, &{"tool_#{&1}", {:noul, 0.01}})
    Test.stub(ctx.client, Map.put(no, "tool_1", {:noul, 0.93}))
    direct = InferenceTrial.run(f, :staged, cfg)
    assert [["discovery", "ok", _]] = direct["decisions"]
    assert direct["exposed"] == 1

    Test.stub(ctx.client, no)
    Test.stub(ctx.client, Map.new(1..64, &{"tool_#{&1}", {:noul, 0.01}}))
    abstain = InferenceTrial.run(f, :staged, cfg)
    assert [["discovery", "ok", _], ["wide", "ok", _]] = abstain["decisions"]
    assert abstain["exposed"] == 0
    Test.verify!(ctx.client)
    Agent.stop(elem(cfg.provider, 1))
  end

  test "two-job diagnosis requires both outcomes and citations to the right revision", ctx do
    fixtures = InferenceTrial.CI.cases(2)
    assert length(fixtures) == 6
    assert length(Enum.uniq_by(fixtures, & &1.answer)) == 6

    for f <- fixtures do
      answer = JSON.encode!(%{"answer" => f.answer, "sources" => f.refs})
      cfg = settings(ctx, [answer])
      row = InferenceTrial.run(f, :plan, cfg)
      assert row["pass"], f.name
      assert row["corpus"]["seen"] == length(f.refs)
      assert row["max_wave"] == 2
      assert row["requests"] == 1
      assert row["compressed"] > 200
      refute row["critical_omission"]
      first = hd(String.split(f.answer, "/"))
      bad = JSON.encode!(%{"answer" => first, "sources" => f.refs})
      refute InferenceTrial.Corpus.grade(f, bad, [])["facts"]
      wrong = JSON.encode!(%{"answer" => f.answer, "sources" => ["retry.log:1" | tl(f.refs)]})
      refute InferenceTrial.Corpus.grade(f, wrong, [])["sources"]
    end
  end
end
