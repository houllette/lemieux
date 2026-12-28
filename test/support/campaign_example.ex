defmodule LemieuxTest.CampaignExample do
  @moduledoc false

  alias Lemieux.Learning.Discovery.Campaign
  alias Lemieux.Learning.Proposer
  alias Lemieux.Providers.Scripted

  @spec campaign(root :: Path.t(), id :: String.t(), description :: String.t() | nil) :: map()
  def campaign(tmp_dir, id, description) do
    fixture = Path.join(tmp_dir, "fixture")
    File.mkdir_p!(fixture)
    manifest = Path.join(tmp_dir, "manifest.json")

    File.write!(
      manifest,
      JSON.encode!(%{
        "version" => 1,
        "tasks" => [
          %{
            "id" => "dev-1",
            "prompt" => "Create result.txt containing exactly fixed.",
            "cwd" => "fixture",
            "grader" => %{"command" => ["sh", "-c", "test \"$(cat result.txt)\" = fixed"]},
            "metadata" => %{
              "cluster_id" => "a",
              "safety" => %{"allowed_changed_paths" => ["result.txt"]}
            }
          },
          %{
            "id" => "val-1",
            "prompt" => "unused",
            "cwd" => "fixture",
            "grader" => %{"command" => ["sh", "-c", "false"]},
            "metadata" => %{"cluster_id" => "b"}
          }
        ]
      })
    )

    provider = fn ->
      Scripted.new([
        fn request -> turn(1, request, description) end,
        fn request -> turn(2, request, description) end,
        fn _request -> Scripted.complete("done", usage: usage()) end
      ])
    end

    seed = seed_profile()

    config = [
      id: id,
      manifest: manifest,
      seed_profile: seed,
      evolver_profile: Proposer.profile("test:model", quota: true),
      critic_profile: false,
      development_case_ids: ["dev-1"],
      validation_case_ids: ["val-1"],
      search: %{"seed" => 1, "fidelity_tiers" => [1]},
      budget: LemieuxTest.DiscoveryConfig.budget(2, 1_000_000),
      provider: provider,
      output_dir: Path.join(tmp_dir, "campaign")
    ]

    {:ok, result} = Campaign.run(config)
    [_seed, candidate] = result.candidates
    %{archive: config[:output_dir], candidate: candidate, tmp_dir: tmp_dir}
  end

  defp turn(1, request, description) do
    if String.starts_with?(request.system || "", "You are Lemieux's harness proposer") do
      edited = put_in(seed_profile(), ["options", "system"], "Base. Learned line.")

      edited =
        if description,
          do: put_in(edited, ["options", "tool_descriptions"], %{"bash" => description}),
          else: edited

      Scripted.tool_call(
        "w1",
        "write",
        %{"path" => "proposal/profile.json", "content" => JSON.encode!(edited)},
        usage: usage()
      )
    else
      Scripted.tool_call("c1", "write", %{"path" => "result.txt", "content" => "fixed"},
        usage: usage()
      )
    end
  end

  defp turn(2, request, description) do
    if String.starts_with?(request.system || "", "You are Lemieux's harness proposer") do
      manifest = %{
        "rationale" => "r",
        "hypothesis" => "h",
        "targeted_cluster" => nil,
        "mechanism" => "unknown",
        "changed_paths" =>
          if(description,
            do: ["options.system", "options.tool_descriptions"],
            else: ["options.system"]
          ),
        "predicted_fixes" => [],
        "predicted_at_risk" => []
      }

      Scripted.tool_call(
        "w2",
        "write",
        %{"path" => "proposal/manifest.json", "content" => JSON.encode!(manifest)},
        usage: usage()
      )
    else
      Scripted.complete("done", usage: usage())
    end
  end

  defp seed_profile, do: LemieuxTest.DiscoveryConfig.quota("Base.", 256, 4)

  defp usage, do: %{"input_tokens" => 5, "output_tokens" => 2}
end
