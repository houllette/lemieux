Code.require_file("live_setup.exs", __DIR__)

defmodule ResearchBench.V5 do
  @moduledoc false

  alias Lemieux.Extensions.Web.Brave
  alias Lemieux.Tools.WebFetch
  alias ResearchBench.LiveSetup

  @spec setup(suite :: :all | :balanced) :: map()
  def setup(suite) when suite in [:all, :balanced] do
    System.put_env("RESEARCH_V5_CORPUS", Path.expand("bench/v5-corpus.json"))
    {:ok, _apps} = Application.ensure_all_started(:req_llm)

    config = LiveSetup.config()
    brave_key = LiveSetup.brave_key!(config, "v5 benchmark needs a Brave key")
    # Only the four-arm study requires a System One provider. Check it before model discovery.
    system_one = if suite == :all, do: LiveSetup.system_one(config)

    selection =
      LiveSetup.model(config, receive_timeout: :infinity, stream_idle_timeout: :timer.minutes(5))

    brave = Brave.new(api_key: brave_key)
    fetch = WebFetch.new(max_body_bytes: 524_288, max_text_chars: 30_000)
    base = fn -> LiveSetup.session(selection, "research-extension-v5-sessions") end

    pipeline = fn discovery ->
      base.() ++
        [
          search: {Brave, brave},
          fetch: fetch,
          top_k: 6,
          research_mode: :simple,
          max_total_bytes: 2_097_152,
          discovery: discovery
        ]
    end

    %{base: base, pipeline: pipeline, brave: brave, fetch: fetch, system_one: system_one}
  end
end
