defmodule Lmx.SystemOneInferenceTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.{
    Config,
    ConfigReload,
    Diagnostics,
    Options,
    Runtime,
    SystemOneCompaction,
    SystemOneInference
  }

  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir
  @settings %{
    "version" => 1,
    "systemone_compaction" => %{"mode" => "off"},
    "systemone_inference" => %{
      "mode" => "always",
      "provider" => "local",
      "features" => ["discovery", "effort", "evidence"],
      "max_evaluations" => 5,
      "timeout_ms" => 1000
    },
    "systemone_providers" => %{
      "local" => %{
        "base_url" => "http://127.0.0.1:19099",
        "model" => "nimble",
        "input_per_million" => 0.0,
        "output_per_million" => 0.0
      }
    }
  }

  @shared %{
    "version" => 1,
    "systemone_provider" => "local",
    "systemone_providers" => @settings["systemone_providers"],
    "mcp_servers" => %{"sample" => %{"command" => "unstarted"}}
  }

  test "one setting supplies both scorers and each override only changes its own feature",
       %{tmp_dir: dir} do
    settings =
      @shared
      |> put_in(["systemone_providers", "other"], %{
        "base_url" => "http://localhost:3030",
        "model" => "other-model"
      })
      |> put_in(["systemone_providers", "incomplete"], %{"base_url" => "http://localhost:3031"})

    for {override, compact, infer} <- [
          {%{}, "local", "local"},
          {%{"systemone_compaction" => %{"provider" => "other"}}, "other", "local"},
          {%{"systemone_inference" => %{"provider" => "other"}}, "local", "other"},
          {%{"systemone_compaction" => %{"provider" => "incomplete"}}, nil, "local"},
          {%{"systemone_inference" => %{"provider" => "incomplete"}}, "local", nil},
          {%{"systemone_compaction" => %{"mode" => "off"}}, nil, "local"},
          {%{"systemone_inference" => %{"mode" => "off"}}, "local", nil}
        ] do
      {options, prepared} = prepare(dir, Map.merge(settings, override))
      report = Diagnostics.report(options, prepared)
      assert report["systemone_provider"] == "local"
      assert report["systemone_compaction"]["provider"] == compact
      assert report["systemone_inference"]["provider"] == infer
      assert report["systemone_inference"]["may_contact_provider"] == not is_nil(infer)
      refute JSON.encode!(report) =~ "127.0.0.1:19099"
    end
  end

  test "release host installs explicit features, reports no URL and leaves compaction off", %{
    tmp_dir: dir
  } do
    settings =
      @settings
      |> put_in(["systemone_inference", "max_cost_usd"], 0.02)
      |> put_in(["systemone_inference", "reservation_per_call_usd"], 0.003)

    {options, prepared} = prepare(dir, settings)

    assert {:ok, {Lemieux.Extensions.SystemOne.Inference, opts}} =
             SystemOneInference.spec(options.config, nil)

    assert opts[:provider].model == "nimble"
    assert opts[:input_per_million] == 0
    assert opts[:output_per_million] == 0
    assert opts[:features] == [:discovery, :effort, :evidence]
    report = Diagnostics.report(options, prepared)

    assert report["systemone_inference"] == %{
             "mode" => "always",
             "configured_mode" => "always",
             "active" => true,
             "reason" => "request_dependent",
             "discovery_owner" => nil,
             "effective_features" => ["effort", "evidence"],
             "may_contact_provider" => true,
             "provider" => "local",
             "discovery_selector" => "off",
             "features" => ["discovery", "effort", "evidence"],
             "max_evaluations" => 5,
             "max_cost_usd" => 0.02,
             "reservation_per_call_usd" => 0.003,
             "timeout_ms" => 1000
           }

    refute JSON.encode!(report) =~ "127.0.0.1:19099"
    assert report["systemone_compaction"]["mode"] == "off"
  end

  test "explain reports whether discovery actually took the selector", %{tmp_dir: dir} do
    for feature <- ["discovery", "wide_discovery"], mode <- ["auto", "on", "off"] do
      settings =
        @settings
        |> put_in(["systemone_inference", "features"], [feature])
        |> Map.put("mcp_servers", %{"sample" => %{"command" => "unstarted"}})

      {options, prepared} = prepare(dir, Map.put(settings, "mcp_discovery", mode))
      report = Diagnostics.report(options, prepared)
      assert report["systemone_inference"]["features"] == [feature]
      status = report["systemone_inference"]
      assert status["discovery_selector"] == mode
      assert status["active"] == (mode != "off")
      assert status["may_contact_provider"] == (mode != "off")
      assert status["discovery_owner"] == if(mode == "off", do: nil, else: "systemone_inference")

      assert status["reason"] ==
               if(mode == "off", do: "no_discovery", else: "when_schemas_hidden")

      refute JSON.encode!(prepared.harness.applied) =~ "127.0.0.1:19099"
    end
  end

  test "an ordinary configuration stays local and respects disabled extensions", %{tmp_dir: dir} do
    for settings <- [
          Map.put(@settings, "disabled_extensions", ["systemone_inference"]),
          Map.put(@settings, "systemone_inference", %{"mode" => "off"})
        ] do
      {options, prepared} = prepare(dir, settings)
      assert Diagnostics.report(options, prepared)["systemone_inference"]["mode"] == "off"

      refute Enum.any?(
               prepared.harness.applied,
               &(&1["module"] == "Lemieux.Extensions.SystemOne.Inference")
             )
    end

    {options, prepared} = prepare(dir, Map.delete(@settings, "systemone_inference"))
    report = Diagnostics.report(options, prepared)["systemone_inference"]
    assert report["mode"] == "auto"
    assert report["features"] == ["log_runs", "discovery"]
    assert report["provider"] == nil
    assert report["effective_features"] == ["log_runs"]
    assert report["active"]
    refute report["may_contact_provider"]
    assert report["discovery_selector"] == "off"
  end

  test "deterministic mode needs no provider and a missing endpoint key never reroutes", %{
    tmp_dir: dir
  } do
    {options, _} =
      prepare(dir, %{
        "version" => 1,
        "systemone_compaction" => %{"mode" => "off"},
        "systemone_inference" => %{"mode" => "deterministic", "features" => ["evidence"]}
      })

    assert {:ok, {Lemieux.Extensions.SystemOne.Inference, opts}} =
             SystemOneInference.spec(options.config, nil)

    refute opts[:provider]

    settings =
      put_in(
        @settings,
        ["systemone_providers", "local", "api_key_env"],
        "LMX_TEST_INFERENCE_KEY_MISSING"
      )

    assert {:error, reason} = SystemOneInference.spec(%Config{settings: settings}, nil)
    assert reason =~ "local"

    override = Map.put(settings, "systemone_inference", %{"provider" => "local"})
    shared = put_in(@shared["systemone_providers"], settings["systemone_providers"])

    for config <- [override, shared] do
      {options, prepared} = prepare(dir, config)
      assert {:ok, nil} = SystemOneCompaction.spec(options.config, nil)
      report = Diagnostics.report(options, prepared)["systemone_inference"]
      assert report["active"]
      assert report["mode"] == "auto"
      assert report["reason"] == "provider_unavailable"
      assert report["features"] == ["log_runs", "discovery"]
      refute report["may_contact_provider"]
      refute report["provider"]
    end
  end

  test "changing the shared route while inference is active requires a restart", %{tmp_dir: dir} do
    settings = Map.delete(@shared, "mcp_servers")
    {options, prepared} = prepare(dir, settings)
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: Scripted.new([]),
        model: "test:model",
        harness: prepared.harness,
        store: JSONL.new(dir)
      )

    {:ok, watcher} = ConfigReload.start(session, self(), options)
    before = Lemieux.Session.request_hooks(session)

    assert Enum.any?(
             before,
             &(:erlang.fun_info(&1, :module) == {:module, Lemieux.Extensions.SystemOne.Inference})
           )

    next = put_in(settings, ["systemone_providers", "local", "model"], "changed")

    File.write!(Config.path(options.config), JSON.encode!(next))
    assert :ok = ConfigReload.poll(watcher)
    assert Lemieux.Session.request_hooks(session) == before
    assert_receive {:config_reload_notice, ^session, :warning, [notice]}
    assert notice =~ "Restart lmx"
    assert notice =~ "systemone_providers"
  end

  test "disabled and local-only inference preserve live compaction without dropping hooks", %{
    tmp_dir: tmp
  } do
    local = %{"mode" => "deterministic", "features" => ["log_runs"]}
    disabled = Map.put(@settings, "disabled_extensions", ["systemone_inference"])
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})

    for {settings, n} <- [{disabled, 0}, {Map.put(@settings, "systemone_inference", local), 1}] do
      dir = Path.join(tmp, Integer.to_string(n))
      File.mkdir_p!(dir)
      {options, _} = prepare(dir, settings)
      {:ok, spec} = SystemOneInference.spec(options.config, nil)
      {:ok, harness} = Lemieux.Harness.assemble(%Lemieux.Harness{}, List.wrap(spec))

      {:ok, session} =
        Lemieux.start_session(
          supervisor: runtime,
          provider: Scripted.new([]),
          model: "test:model",
          harness: harness,
          store: JSONL.new(dir)
        )

      {:ok, watcher} = ConfigReload.start(session, self(), options)
      before = Lemieux.Session.request_hooks(session)
      assert length(before) == n

      next =
        Map.put(settings, "systemone_compaction", %{"provider" => "local", "mode" => "shadow"})

      File.write!(Config.path(options.config), JSON.encode!(next))
      assert :ok = ConfigReload.poll(watcher)
      hooks = Lemieux.Session.request_hooks(session)
      assert length(hooks) == n + 1
      assert Enum.take(hooks, n) == before
      assert_receive {:config_reload_notice, ^session, :info, [notice]}
      assert notice =~ "Config reloaded"
    end
  end

  test "a configured log view reaches the generator and the host retains the original file read",
       %{tmp_dir: dir} do
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})

    body =
      Enum.map_join(1..200, "\n", fn
        57 -> "failure: invalid release B247"
        i -> "heartbeat: processing another batch of archived artifacts #{i}"
      end)

    File.write!(Path.join(dir, "run.log"), body)
    store = JSONL.new(Path.join(dir, "sessions"))

    for mode <- ["off", "deterministic", "auto"] do
      settings = %{
        "version" => 1,
        "capture" => false,
        "watches" => false,
        "systemone_compaction" => %{"mode" => "off"},
        "systemone_inference" => %{"mode" => mode, "features" => ["log_runs"]}
      }

      settings =
        if mode == "auto", do: Map.delete(settings, "systemone_inference"), else: settings

      {options, _} = prepare(dir, settings)

      provider =
        Scripted.new([
          Scripted.tool_call("log", "read", %{"path" => "run.log"}),
          Scripted.complete("B247")
        ])

      assert {:ok, session} =
               Runtime.start_session(options,
                 supervisor: runtime,
                 provider: provider,
                 store: store,
                 cwd: dir,
                 tools: [Lemieux.Tools.Read]
               )

      assert {:ok, %{text: "B247"}} =
               Lemieux.Session.await(session, "Diagnose the failure in run.log.")

      assert [_, second] = Scripted.requests(provider)
      sent = Enum.find(second.entries, &(&1.type == :tool_result)).payload["output"]
      assert sent =~ "57\tfailure: invalid release B247"
      assert sent =~ "followed by its line number" == (mode != "off")
      assert {:ok, history} = Lemieux.Store.read(store, Lemieux.Session.id(session))
      stored = Enum.find(history, &(&1.type == :tool_result)).payload["output"]
      assert stored =~ "124\theartbeat: processing another batch of archived artifacts 124"
      refute stored =~ "followed by its line number"
      assert :ok = Lemieux.Transcript.validate(history)
    end
  end

  test "compaction forwards a complete forecast to the optional step" do
    policy = %{
      "model" => "test:model",
      "input_per_million" => 3,
      "cached_input_per_million" => 1,
      "prefill_ms_per_1k" => 100,
      "scorer_ms" => 40,
      "scorer_usd" => 0.0001
    }

    settings =
      Map.put(@settings, "systemone_compaction", %{
        "provider" => "local",
        "mode" => "apply",
        "economics" => policy
      })

    assert {:ok, {LemieuxSystemOneCompaction, opts}} =
             SystemOneCompaction.spec(%Config{settings: settings}, nil)

    assert opts[:economics] == policy
  end

  defp prepare(dir, settings) do
    path = Path.join(dir, "config.json")
    File.write!(path, JSON.encode!(settings))
    File.chmod!(path, 0o600)
    {:ok, options} = Options.parse(["--config", path, "--no-delegate"])

    {:ok, prepared} =
      Runtime.prepare(options,
        provider: Scripted.new([]),
        store: JSONL.new(dir),
        tools: [Lemieux.Tools.Read]
      )

    {options, prepared}
  end
end
