# Trusted host configuration. Snapshots inputs before either arm runs.
Code.require_file("refinement_cases.exs", __DIR__)

alias LemieuxBuilderBench.Campaign
alias LemieuxBuilderBench.RefinementCases

model = System.fetch_env!("LMX_MODEL")
repository = System.fetch_env!("LEMIEUX_EXTENSION_BASE")
root = Path.expand(System.get_env("BUILDER_REFINEMENT_DIR", "tmp/refinement"))
:ok = File.mkdir_p(root)
inputs = Path.join(root, "inputs")
ids = RefinementCases.prepare(inputs, repository)
grader = Path.join(__DIR__, "refinement_grade.exs")

cluster = fn id ->
  if String.starts_with?(id, "audit_"), do: "source_audit", else: "project_maintenance"
end

suite = Campaign.write_suite(root, ids, cluster, grader, [])
provider = Keyword.get_lazy(binding(), :host_provider, &Lemieux.CLI.Runtime.provider/0)

{:ok, _} =
  Lemieux.Learning.Extension.ModelSearch.select(provider, [
    %{"model" => model, "efforts" => ["default", "low"]}
  ])

profile =
  Lemieux.Learning.Builder.profile(model, reasoning_effort: "default")
  |> Lemieux.Extension.Profile.quota(12)

profiles = [
  {"default", profile},
  {"low", put_in(profile, ["options", "reasoning_effort"], "low")}
]

Campaign.config(root, suite, provider, profiles, 16)
