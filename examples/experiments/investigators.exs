# Live investigator comparison. Read the spending limits and the protocol
# in docs/subagents.md before running. Every arm shares the same whole-job
# allowance. The runner rotates their order for each successive case.
#
# LMX_INVESTIGATORS_MODEL selects the parent and default child provider:model.
# LMX_INVESTIGATORS_LIGHT_MODEL adds a fifth arm for single-file lookups.
# LMX_INVESTIGATORS_USAGE selects metered or quota. Metered runs reserve up
# to $0.30 per attempt against LMX_INVESTIGATORS_COST_CAP (default $1.40).
# LMX_INVESTIGATORS_CASES filters the large suite and simple controls by ID.
# LMX_INVESTIGATORS_CORPUS selects a custom source-facts-v1 suite.
# LMX_INVESTIGATORS_RUN names the output folder. Keep concurrency at one
# unless the provider supports several complete batches at once.

alias Lemieux.Benchmark.Investigators

model =
  System.get_env("LMX_INVESTIGATORS_MODEL") ||
    raise "set LMX_INVESTIGATORS_MODEL=provider:model to choose the model all arms run on"

usage_mode =
  System.get_env(
    "LMX_INVESTIGATORS_USAGE",
    if(String.starts_with?(model, "zai_coding_plan:"), do: "quota", else: "metered")
  )

unless usage_mode in ["metered", "quota"], do: raise(ArgumentError, "expected metered or quota")
metered? = usage_mode == "metered"

slug = String.replace(model, ~r/[^A-Za-z0-9.-]/, "_")

run =
  System.get_env(
    "LMX_INVESTIGATORS_RUN",
    "#{Date.to_iso8601(Date.utc_today())}-#{slug}"
  )

output_dir = Path.join("tmp/experiments/investigators", run)
File.mkdir_p!(output_dir)

corpora =
  case System.get_env("LMX_INVESTIGATORS_CORPUS") do
    nil -> Investigators.corpora(Path.expand("eval/corpus"))
    corpus -> [Path.expand(corpus)]
  end

manifest = Investigators.manifest!(corpora, System.get_env("LMX_INVESTIGATORS_CASES"))
suite = Path.join(output_dir, "manifest.json")
File.write!(suite, JSON.encode!(manifest))

# req_llm streams through eight HTTP/1 pools of one connection each and picks
# a pool per request, so three or four concurrent streams (a parent plus its
# children) collide often enough that one child per group queued behind a
# busy connection for the whole pool timeout and died at its deadline having
# read one file. The second attempt at this run lost four of nine Luna
# children that way. The pool is sized here, before any session starts, by
# restarting :req_llm with wider pools; nothing else in the VM holds a
# connection at this point.
Application.put_env(:req_llm, :stream_pool_size, 8)
Application.put_env(:req_llm, :stream_pool_count, 8)
:ok = Application.stop(:req_llm)
{:ok, _started} = Application.ensure_all_started(:req_llm)

# The transport inactivity timeout defaults to 30 s, which the first attempt
# at this run showed a queued provider can exceed before a child's first
# token; two minutes matches the child deadline. The pool timeout is kept
# short on purpose so a pool problem surfaces as an error, not a hang.
provider = Lemieux.Providers.ReqLLM.new(receive_timeout: 120_000, pool_timeout: 10_000)

agents =
  Investigators.agents(
    provider: provider,
    model: model,
    scout_light_model: System.get_env("LMX_INVESTIGATORS_LIGHT_MODEL"),
    metered?: metered?,
    sessions_dir: Path.join(output_dir, "sessions")
  )

cost_options =
  if metered?,
    do: [
      cost_cap_usd: String.to_float(System.get_env("LMX_INVESTIGATORS_COST_CAP", "1.40")),
      max_cost_per_attempt_usd: Investigators.max_cost()
    ],
    else: []

[
  suite: suite,
  agents: agents,
  benchmark_options:
    [
      max_concurrency: String.to_integer(System.get_env("LMX_INVESTIGATORS_CONCURRENCY", "1")),
      workspace_root: Path.join(output_dir, "workspaces"),
      output: Path.join(output_dir, "report.json")
    ] ++ cost_options
]
