# Single-arm follow-up using the balanced query strategy without discovery.
Code.require_file("v5_setup.exs", __DIR__)
%{pipeline: pipeline} = ResearchBench.V5.setup(:balanced)

[
  suite: "bench/v5-balanced-manifest.json",
  execution: :live,
  agents: [
    {"one-search-balanced", ResearchExtension,
     fn -> Keyword.put(pipeline.(false), :query_strategy, :balanced) end}
  ],
  benchmark_options: [
    repetitions: 1,
    max_concurrency: 1,
    output: "tmp/research-v5-balanced-report.json"
  ]
]
