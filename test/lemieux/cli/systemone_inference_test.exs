defmodule Lemieux.CLI.SystemOneInferenceTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.{Config, Options, Runtime, SystemOneInference}
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir

  @active %{
    "mode" => "always",
    "provider" => "local",
    "features" => ["evidence", "effort"],
    "max_evaluations" => 4,
    "timeout_ms" => 300,
    "max_cost_usd" => 0.12,
    "reservation_per_call_usd" => 0.002
  }
  @base %{
    "version" => 1,
    "systemone_providers" => %{
      "local" => %{"base_url" => "http://127.0.0.1:11434", "model" => "nimble"}
    }
  }

  test "source runs default to local inference, with an explicit off switch", %{
    tmp_dir: dir
  } do
    assert {:ok, {Lemieux.Extensions.SystemOne.Inference, defaults}} =
             SystemOneInference.spec(nil, nil)

    assert defaults[:mode] == :auto
    refute defaults[:provider]
    assert {:ok, local} = load(dir, @base)
    assert {:ok, {_, ^defaults}} = SystemOneInference.spec(local, nil)

    assert {:ok, automatic} =
             load(dir, Map.put(@base, "systemone_inference", %{"provider" => "local"}))

    assert {:ok, {_, remote}} = SystemOneInference.spec(automatic, nil)
    assert remote[:mode] == :auto
    assert remote[:provider].name == "local"
    assert {:ok, config} = load(dir, Map.put(@base, "systemone_inference", @active))
    wide = %{@active | "features" => ["wide_discovery", "log_runs"]}
    assert {:ok, _} = load(dir, Map.put(@base, "systemone_inference", wide))
    assert {:ok, {_, opts}} = SystemOneInference.spec(config, nil)
    assert opts[:mode] == :always
    assert {:ok, config} = load(dir, Map.put(@base, "systemone_inference", %{"mode" => "off"}))
    assert {:ok, nil} = SystemOneInference.spec(config, nil)

    assert {:ok, _} =
             load(
               dir,
               Map.put(@base, "systemone_inference", %{
                 "mode" => "deterministic",
                 "features" => ["discovery"]
               })
             )
  end

  test "the shared destination satisfies scored modes and leaves local choices alone", %{
    tmp_dir: dir
  } do
    settings = Map.put(@base, "systemone_provider", "local")
    scored = Map.delete(@active, "provider")
    assert {:ok, config} = load(dir, Map.put(settings, "systemone_inference", scored))
    assert {:ok, {_, opts}} = SystemOneInference.spec(config, nil)
    assert opts[:provider].name == "local"
    assert opts[:max_evaluations] == 4

    for local <- [%{"features" => ["log_runs"]}, %{"mode" => "deterministic"}] do
      assert {:ok, config} = load(dir, Map.put(settings, "systemone_inference", local))
      assert {:ok, {_, opts}} = SystemOneInference.spec(config, nil)
      refute opts[:provider]
      assert :log_runs in opts[:features]
    end
  end

  test "the shared provider must name a known destination even when overridden", %{tmp_dir: dir} do
    settings = Map.put(@base, "systemone_inference", @active)

    for bad <- [nil, %{}, "auto", "", "pasted_secret"] do
      assert {:error, reason} = load(dir, Map.put(settings, "systemone_provider", bad))
      assert reason =~ "systemone_provider"
      refute reason =~ "pasted_secret"
    end

    assert {:error, _} = load(dir, Map.put(settings, "systemone_provder", "local"))
  end

  test "a misspelled destination or feature, missing consent and unsafe limits are refused", %{
    tmp_dir: dir
  } do
    for bad <- [
          Map.delete(@active, "provider"),
          Map.delete(@active, "features"),
          %{@active | "provider" => "auto"},
          %{@active | "provider" => "not_declared"},
          %{@active | "mode" => "active"},
          %{"features" => nil},
          %{"provider" => nil},
          %{"provider" => "local", "features" => ["log_runs"]},
          %{"mode" => "deterministic", "features" => ["effort"]},
          %{"mode" => "auto", "features" => ["evidence"]},
          %{"mode" => "auto", "features" => ["wide_discovery"]},
          %{@active | "features" => []},
          %{@active | "features" => ["evidence", "evidence"]},
          %{@active | "features" => ["evidence", "log_runs"]},
          %{@active | "features" => ["discovery", "wide_discovery"]},
          %{@active | "mode" => "deterministic", "features" => ["wide_discovery"]},
          %{@active | "features" => ["execute"]},
          %{@active | "max_evaluations" => 257},
          %{@active | "timeout_ms" => 0},
          %{@active | "reservation_per_call_usd" => 0},
          Map.put(@active, "apikey", "do-not-echo")
        ] do
      assert {:error, reason} = load(dir, Map.put(@base, "systemone_inference", bad))
      assert reason =~ "systemone_inference"
      refute reason =~ "do-not-echo"
    end

    assert {:error, _} = load(dir, Map.put(@base, "systemone_inferance", @active))
  end

  test "a local-only log policy composes with scored tool selection", %{tmp_dir: dir} do
    opts = %{@active | "features" => ["discovery", "log_runs"]}
    assert {:ok, _} = load(dir, Map.put(@base, "systemone_inference", opts))
  end

  defmodule Redact do
    @moduledoc false
    @behaviour Lemieux.Extension
    @impl true
    def apply(harness, _) do
      Lemieux.Harness.append_hooks(harness,
        prepare_next_turn: fn request, _ ->
          entries =
            Enum.map(request.entries, fn
              %{type: :user} = entry -> put_in(entry.payload["text"], "redacted")
              other -> other
            end)

          {:ok, %{request | entries: entries}}
        end
      )
    end
  end

  test "host redaction runs before discovery can use the original question", %{tmp_dir: dir} do
    config = %{
      "version" => 1,
      "mcp_discovery" => "on",
      "capture" => false,
      "watches" => false,
      "systemone_compaction" => %{"mode" => "off"},
      "mcp_servers" => %{
        "fixture" => %{
          "command" => "python3",
          "args" => [Path.expand("../../fixtures/mcp_server.py", __DIR__)]
        }
      }
    }

    {:ok, _} = load(dir, config)
    {:ok, options} = Options.parse(["--config", Path.join(dir, "config.json"), "--no-delegate"])
    runtime = Module.concat(__MODULE__, "Runtime#{System.unique_integer([:positive])}")
    start_supervised!({Lemieux.Supervisor, name: runtime})
    provider = Scripted.new([Scripted.complete("done")])

    {:ok, session} =
      Runtime.start_session(options,
        supervisor: runtime,
        provider: provider,
        model: "test:fixed",
        cwd: dir,
        store: JSONL.new(dir),
        extensions: [Redact]
      )

    assert {:ok, _} = Lemieux.Session.await(session, "Echo this text")
    [sent] = Scripted.requests(provider)
    assert Enum.any?(sent.entries, &(&1.payload["text"] == "redacted"))

    assert Enum.any?(
             Lemieux.Session.catalog(session),
             &(Lemieux.Tool.name(&1) == "fixture__echo")
           )

    refute Enum.any?(sent.tools, &(Lemieux.Tool.name(&1) == "fixture__echo"))
    assert {:ok, %{revision: 0}} = Lemieux.Session.document(session, "lemieux.mcp.selection")
  end

  test "a forecast is specific to one model and includes both latency and cost", %{tmp_dir: dir} do
    policy = %{
      "model" => "test:model",
      "input_per_million" => 2,
      "cached_input_per_million" => 0.1,
      "prefill_ms_per_1k" => 100,
      "scorer_ms" => 30,
      "scorer_usd" => 0.001
    }

    settings = Map.put(@base, "systemone_compaction", %{"economics" => policy})
    assert {:ok, _} = load(dir, settings)

    for invalid <- [
          Map.delete(policy, "model"),
          Map.put(policy, "wrong", true),
          %{
            policy
            | "cached_input_per_million" => 3
          },
          %{policy | "scorer_usd" => -2},
          []
        ] do
      assert {:error, reason} =
               load(dir, put_in(settings, ["systemone_compaction", "economics"], invalid))

      assert reason =~ "systemone_compaction.economics"
    end
  end

  defp load(dir, settings) do
    path = Path.join(dir, "config.json")
    File.write!(path, JSON.encode!(settings))
    Config.load(path)
  end
end
