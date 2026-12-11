# Prepare inputs for a model comparison. This script never runs a model.
alias Lemieux.Agent.Definition
alias Lemieux.Extension.Profile

[output_dir, model] = System.argv()
File.mkdir!(output_dir)

for agent <- ["pr-review", "activity-digest"] do
  source = Path.join(__DIR__, agent)
  destination = Path.join(output_dir, agent)
  {:ok, definition} = Definition.load(source)
  {profile, _changes} = Profile.retarget(definition.profile, model)
  File.mkdir!(destination)
  File.write!(Path.join(destination, "profile.json"), JSON.encode!(profile))
  File.cp!(Path.join(source, "result.schema.json"), Path.join(destination, "result.schema.json"))
  {:ok, _definition} = Definition.load(destination)
end

digest = Path.join(__DIR__, "activity-digest")
Code.require_file(Path.join(digest, "host.exs"))
events = digest |> Path.join("events.json") |> File.read!() |> JSON.decode!()

for {name, start} <- [
      {"populated", ~U[2026-01-01 12:00:00Z]},
      {"empty", ~U[2026-01-01 12:10:00Z]}
    ] do
  {:ok, prompt} = ActivityDigest.prepare(start, events)
  File.write!(Path.join(output_dir, name <> ".json"), prompt)
end
