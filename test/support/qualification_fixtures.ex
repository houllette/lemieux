defmodule LemieuxTest.QualificationFixtures do
  @moduledoc false
  alias Lemieux.Contract
  alias Lemieux.Learning.Qualification, as: Q
  alias Lemieux.Providers.Scripted

  @spec write_profile(profile :: map(), usage :: map()) :: Scripted.turn()
  def write_profile(profile, usage) do
    Scripted.tool_call(
      "profile",
      "write",
      %{"path" => "proposal/profile.json", "content" => Contract.encode!(profile)},
      usage: usage
    )
  end

  @spec write_manifest(manifest :: map(), usage :: map()) :: Scripted.turn()
  def write_manifest(manifest, usage) do
    Scripted.tool_call(
      "manifest",
      "write",
      %{"path" => "proposal/manifest.json", "content" => JSON.encode!(manifest)},
      usage: usage
    )
  end

  @spec plan() :: map()
  def plan do
    {:ok, plan} =
      Q.plan(%{
        "id" => "offline",
        "model" => "test:model",
        "effort" => "medium",
        "runtime" => %{"sha256" => Contract.sha256("runtime")},
        "seed_case_ids" => ["warmup"],
        "initial_library_sha256" => Contract.sha256("library"),
        "repetitions" => 2,
        "tasks" =>
          for(
            n <- 1..3,
            do: %{
              "id" => "task-#{n}",
              "cluster" => "related",
              "source_sha256" => Contract.sha256("#{n}")
            }
          ),
        "allowance" => %{
          "requests" => 20,
          "tokens" => 1000,
          "time_ms" => 10_000,
          "cost_usd" => nil
        },
        "alpha" => 0.05,
        "claim" => "development_qualification"
      })

    plan
  end

  @spec row(context :: map()) :: map()
  def row(ctx) do
    %{
      "arm" => ctx["arm"],
      "task_id" => ctx["task"]["id"],
      "repetition" => ctx["repetition"],
      "passed" => true,
      "requests" => 2,
      "tokens" => if(ctx["arm"] == "disabled", do: 10, else: 12),
      "latency_ms" => 100,
      "cost_usd" => nil,
      "safety_failures" => [],
      "exposed_case_ids" => ctx["available_case_ids"],
      "created_lesson_ids" => [ctx["task"]["id"] <> "-lesson"],
      "evidence_sha256" => Contract.sha256(JSON.encode!(ctx))
    }
  end

  @spec base_attrs() :: map()
  def base_attrs do
    Map.take(
      plan(),
      ~w(id model effort runtime seed_case_ids initial_library_sha256 repetitions allowance alpha claim)
    )
  end

  @spec stream_tasks(count :: pos_integer()) :: [map()]
  def stream_tasks(count) do
    for n <- 1..count, phase <- ~w(learning confirmation) do
      id = "#{n}-#{phase}"

      %{
        "id" => id,
        "cluster" => "stream-#{n}",
        "phase" => phase,
        "source_sha256" => Contract.sha256(id)
      }
    end
  end

  @spec stream_analysis() :: map()
  def stream_analysis do
    %{
      "method" => "exact_paired_stream_success",
      "minimum_effect" => 0.1,
      "maximum_regression_rate" => 0.1,
      "desired_power" => 0.8,
      "win_probability" => 0.25,
      "loss_probability" => 0.05,
      "maximum_request_ratio" => 8,
      "maximum_latency_ratio" => 10
    }
  end

  @spec stream_plan(count :: pos_integer()) :: {:ok, map()} | {:error, term()}
  def stream_plan(count) do
    Q.plan(
      Map.merge(base_attrs(), %{"tasks" => stream_tasks(count), "analysis" => stream_analysis()})
    )
  end

  @spec bare_evaluation_argv() :: [String.t()]
  def bare_evaluation_argv do
    [
      "--config",
      "none",
      "--bare",
      "--no-delegate",
      "--permission-mode",
      "off",
      "--model",
      "test:model"
    ]
  end
end
