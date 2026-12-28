# Paired real-web research comparison. The offline bench in compare.exs uses a
# scripted responder. This run spends Brave quota and model tokens: four
# tasks, two arms, one model request per attempt, serial execution. The model
# comes from live_setup.exs (RESEARCH_MODEL; by default an Ixway route). An
# Ixway route cannot price a request before routing it, so dollar
# caps would reject the run instead of limiting it; the bound is the request
# count, and the provider's or gateway's own budget remains authoritative.

{:ok, _apps} = Application.ensure_all_started(:req_llm)

Code.require_file("live_setup.exs", __DIR__)

alias Lemieux.Extensions.Web.Brave
alias Lemieux.Tools.WebFetch
alias ResearchBench.LiveSetup

config = LiveSetup.config()
brave_key = LiveSetup.brave_key!(config, "bench/live.exs needs a Brave key")

selection =
  LiveSetup.model(config, receive_timeout: :infinity, stream_idle_timeout: :timer.minutes(5))

brave = Brave.new(api_key: brave_key)
base = fn -> LiveSetup.session(selection, "research-extension-live-sessions") end

[
  suite: "bench/live-manifest.json",
  execution: :live,
  agents: [
    {"model-alone", ResearchExtension.Baseline, base},
    {"grounded-fetch", ResearchExtension,
     fn ->
       base.() ++
         [
           search: {Brave, brave},
           fetch: WebFetch.new(),
           top_k: 4,
           research_mode: :simple,
           discovery: false
         ]
     end}
  ],
  benchmark_options: [
    repetitions: 1,
    max_concurrency: 1,
    output: "tmp/research-live-report.json"
  ]
]
