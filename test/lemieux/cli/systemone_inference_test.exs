defmodule Lemieux.CLI.SystemOneInferenceTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.{Config, SystemOneInference}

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
