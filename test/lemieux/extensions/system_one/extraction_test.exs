defmodule Lemieux.Extensions.SystemOne.ExtractionTest do
  use ExUnit.Case, async: true

  alias Lemieux.Extensions.SystemOne.Extraction
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir
  @state "α service X-34 timed out after 162 ms"
  @fields %{
    "service" => %{"type" => "text", "instructions" => "Which service timed out?"},
    "ms" => %{"type" => "number", "instructions" => "Elapsed milliseconds."},
    "retry" => %{"type" => "number", "instructions" => "Explicit retry count, if stated."}
  }

  defp answer(value, type, span) do
    %{
      "valid" => true,
      "complete" => true,
      "type" => type,
      "value" => value,
      "confidence" => 0.98,
      "p_null" => if(value, do: 0.01, else: 0.99),
      "span" => span
    }
  end

  defp response do
    %{
      "model" => "local-extract",
      "truncated" => false,
      "usage" => %{"input_tokens" => 65, "output_tokens" => 3},
      "answers" => %{
        "service" => answer("X-34", "text", [10, 14]),
        "ms" => answer(162, "number", [31, 34]),
        "retry" => answer(nil, "number", nil)
      }
    }
  end

  setup %{tmp_dir: dir} do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: Scripted.new([]),
        model: "test:model",
        store: JSONL.new(dir)
      )

    owner = self()

    extract = fn state, fields ->
      send(owner, {:extract, state, fields})
      response()
    end

    opts = [
      model: "local-extract",
      extract: extract,
      input_per_million: 1.0,
      output_per_million: 0.0
    ]

    id = Session.id(session)
    ctx = %{session: session, supervisor: runtime, session_id: id, root_session_id: id}
    %{ctx: ctx, opts: opts}
  end

  test "supports exact Unicode offsets, keeps a null separate and records only provenance", %{
    ctx: ctx,
    opts: opts
  } do
    assert {:ok, fields} = Extraction.ask(ctx, @state, @fields, opts)
    assert_receive {:extract, @state, @fields}
    assert fields["service"] == {:span, "X-34", [10, 14]}
    assert fields["ms"] == {:span, 162, [31, 34]}
    assert fields["retry"] == :absent

    assert {:ok, %{value: value}} =
             Session.document(ctx.session, "systemone_inference.extraction")

    assert value["attempts"] == 1
    refute JSON.encode!(value) =~ "X-34"
    refute JSON.encode!(value) =~ "timed out"
    assert_in_delta Session.budget(ctx.session).spent_usd, 0.000065, 1.0e-9
    assert :skip = Extraction.ask(ctx, @state, @fields, opts)
    refute_received {:extract, _, _}
  end

  test "killing the extractor owner leaves an unresolved charge", %{ctx: ctx, opts: opts} do
    parent = self()

    extract = fn _, _ ->
      send(parent, {:extracting, self()})
      Process.sleep(:timer.minutes(1))
    end

    options = Keyword.merge(opts, extract: extract, timeout_ms: 60_000)
    {owner, ref} = spawn_monitor(fn -> Extraction.ask(ctx, @state, @fields, options) end)
    assert_receive {:extracting, worker}
    worker_ref = Process.monitor(worker)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^owner, _}
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}
    assert Session.budget(ctx.session).spent_usd == nil
    assert :skip = Extraction.ask(ctx, @state, @fields, opts)
    refute_received {:extract, _, _}
  end

  test "a grouped integer cannot be sliced into a different quantity" do
    fields = Map.take(@fields, ["ms"])

    for separator <- [" ", "'", "’", ",", "\u202f", "\u2009", "\u00a0", "٬"] do
      for {state, span} <- [{"1#{separator}162 ms", [2, 5]}, {"162#{separator}000 ms", [0, 3]}] do
        reply = %{response() | "answers" => %{"ms" => answer(162, "number", span)}}

        assert {:ok, %{"ms" => :uncertain}} =
                 Extraction.validate(state, fields, reply, "local-extract")
      end
    end

    reply = %{response() | "answers" => %{"ms" => answer(162, "number", [0, 3])}}

    assert {:ok, %{"ms" => {:span, 162, _}}} =
             Extraction.validate("162. Next", fields, reply, "local-extract")
  end

  test "a low-confidence or partial match is uncertain and never releases a proposed value" do
    for change <- [
          %{"value" => "fake"},
          %{"value" => "X", "span" => [10, 11]},
          %{"confidence" => 0.5},
          %{"p_null" => 0.7},
          %{"span" => nil},
          %{"span" => [10, 1000]},
          %{"type" => "number"},
          %{"valid" => false}
        ] do
      reply = update_in(response(), ["answers", "service"], &Map.merge(&1, change))

      assert {:ok, %{"service" => :uncertain, "ms" => {:span, 162, _}}} =
               Extraction.validate(@state, @fields, reply, "local-extract")
    end

    for reply <- [
          put_in(response()["model"], "other"),
          Map.put(response(), "truncated", true),
          update_in(response(), ["answers"], &Map.delete(&1, "ms")),
          put_in(response(), ["answers", "other"], answer("evil", "text", [1, 2]))
        ] do
      assert :skip = Extraction.validate(@state, @fields, reply, "local-extract")
    end
  end

  test "invalid input, asides, retries, delegates and budget denial cause no egress", %{
    ctx: ctx,
    opts: opts
  } do
    assert :skip = Extraction.ask(%{session: ctx.session}, @state, @fields, opts)

    for extra <- [
          %{aside: :summary},
          %{retry: :again},
          %{current_input: %{source: :extension_injected}},
          %{current_input: %{source: :resumed_history}},
          %{session_id: "child", root_session_id: "main"}
        ] do
      assert :skip = Extraction.ask(Map.merge(ctx, extra), @state, @fields, opts)
    end

    assert :skip = Extraction.ask(ctx, @state, %{"test" => %{"type" => "file"}}, opts)
    assert :skip = Extraction.ask(ctx, String.duplicate("s", 20_000), @fields, opts)
    budget = start_supervised!({Lemieux.JobBudget, max_requests: 1})
    assert :skip = Extraction.ask(Map.put(ctx, :job_budget, budget), @state, @fields, opts)
    assert :skip = Extraction.ask(ctx, @state, @fields, Keyword.put(opts, :max_cost_usd, 0.01))
    refute_received {:extract, _, _}
  end

  test "malformed, priced responses are charged, rejected and cannot cause retries", %{
    ctx: ctx,
    opts: opts
  } do
    invalid = fn _, _ -> Map.put(response(), "truncated", true) end
    assert :skip = Extraction.ask(ctx, @state, @fields, Keyword.put(opts, :extract, invalid))
    assert_in_delta Session.budget(ctx.session).spent_usd, 0.000065, 1.0e-9
    assert :skip = Extraction.ask(ctx, "another", @fields, opts)
    refute_received {:extract, _, _}
  end

  test "a broken host callback falls back and closes the budget", %{ctx: ctx, opts: opts} do
    failed = fn _, _ -> raise "private" end
    assert :skip = Extraction.ask(ctx, @state, @fields, Keyword.put(opts, :extract, failed))

    assert {:ok, %{value: %{"stopped" => true} = value}} =
             Session.document(ctx.session, "systemone_inference.extraction")

    refute JSON.encode!(value) =~ "private"
    assert Session.budget(ctx.session).spent_usd == nil
  end

  test "a host can opt into the ReqLLM Clairic API without exposing keys to session records", %{
    ctx: ctx,
    opts: opts
  } do
    parent = self()
    response = Map.put(response(), "model", "clairic-flash")

    adapter = fn req ->
      send(parent, {:wire, req})
      {req, Req.Response.new(status: 200, body: %{"success" => true, "result" => response})}
    end

    account = String.duplicate("a", 32)
    location = %{account_id: account, api_key: "private-credential", adapter: adapter}
    route = Keyword.merge(opts, model: "clairic-flash", cloudflare: location)
    assert :skip = Extraction.ask(ctx, @state, @fields, route)
    cfg = Keyword.delete(route, :extract)

    for invalid <- [
          %{location | api_key: ""},
          Map.delete(location, :account_id),
          Map.put(location, :base_url, "https://example.invalid")
        ] do
      assert :skip = Extraction.ask(ctx, @state, @fields, Keyword.put(cfg, :cloudflare, invalid))
    end

    refute_received {:wire, _}
    assert {:ok, %{"service" => {:span, "X-34", _}}} = Extraction.ask(ctx, @state, @fields, cfg)
    assert_receive {:wire, req}
    assert req.url.host == "api.cloudflare.com"
    assert req.url.path == "/client/v4/accounts/#{account}/ai/run/@cf/cloudflare/clairic-flash"
    assert Req.Request.get_header(req, "authorization") == ["Bearer private-credential"]
    assert req.options.max_retries == 0
    assert req.options.redirect == false
    assert %{"state" => @state, "fields" => @fields} = JSON.decode!(IO.iodata_to_binary(req.body))
    refute_received {:wire, _}
    refute inspect(Session.snapshot(ctx.session).entries) =~ "private-credential"
    assert_in_delta Session.budget(ctx.session).spent_usd, 0.000065, 1.0e-9
  end

  test "a rejected Workers AI response can still debit usage but cannot release a field", %{
    ctx: ctx,
    opts: opts
  } do
    rejected = %{"success" => false, "result" => Map.put(response(), "model", "clairic")}
    adapter = fn request -> {request, Req.Response.new(status: 200, body: rejected)} end
    cloud = %{account_id: String.duplicate("b", 32), api_key: "test", adapter: adapter}

    route =
      opts
      |> Keyword.delete(:extract)
      |> Keyword.merge(model: "clairic", cloudflare: cloud)

    assert :skip = Extraction.ask(ctx, @state, @fields, route)
    assert_in_delta Session.budget(ctx.session).spent_usd, 0.000065, 1.0e-9

    assert {:ok, %{value: %{"stopped" => true, "outcomes" => outcomes}}} =
             Session.document(ctx.session, "systemone_inference.extraction")

    assert outcomes == %{}
  end

  test "whole integers accept sentence punctuation and reject partial decimals or thousands" do
    fields = Map.take(@fields, ["ms"])

    for {state, span, expected} <- [
          {"162.", [0, 3], :span},
          {"162, then", [0, 3], :span},
          {"162.8", [0, 3], :uncertain},
          {"32.162", [3, 6], :uncertain},
          {"1,162", [2, 5], :uncertain},
          {"-162", [1, 4], :uncertain},
          {"−162", [1, 4], :uncertain},
          {".162", [1, 4], :uncertain},
          {"1\u202F162", [2, 5], :uncertain},
          {"162,000", [0, 3], :uncertain}
        ] do
      reply = Map.put(response(), "answers", %{"ms" => answer(162, "number", span)})
      assert {:ok, %{"ms" => result}} = Extraction.validate(state, fields, reply, "local-extract")

      if expected == :span,
        do: assert(result == {:span, 162, span}),
        else: assert(result == :uncertain)
    end
  end

  test "offsets count code points but a value cannot drop a combining accent" do
    fields = Map.take(@fields, ["service"])
    name = "cafe\u0301"
    state = "🚛 " <> name

    for {value, span, expected} <- [
          {"cafe", [2, 6], :uncertain},
          {name, [2, 7], {:span, name, [2, 7]}}
        ] do
      reply = Map.put(response(), "answers", %{"service" => answer(value, "text", span)})

      assert {:ok, %{"service" => ^expected}} =
               Extraction.validate(state, fields, reply, "local-extract")
    end
  end

  test "a host callback that times out cannot issue another attempt", %{ctx: ctx, opts: opts} do
    hold = fn _, _ -> Process.sleep(:timer.minutes(1)) end

    assert :skip =
             Extraction.ask(
               ctx,
               @state,
               @fields,
               Keyword.merge(opts, extract: hold, timeout_ms: 100)
             )

    assert {:ok, %{value: %{"attempts" => 1, "stopped" => true}}} =
             Session.document(ctx.session, "systemone_inference.extraction")

    assert :skip = Extraction.ask(ctx, "new state", @fields, opts)
    refute_received {:extract, _, _}
  end
end
