defmodule Lemieux.Extensions.Browser.Fetch do
  @moduledoc false
  @behaviour Lemieux.Tool.Configured

  alias Lemieux.Extensions.Browser.Owner
  alias Lemieux.Extensions.Browser.Policy
  alias Lemieux.Tool
  alias Lemieux.Tool.Result
  alias Lemieux.Tools
  alias Lemieux.Tools.WebFetch
  alias Lemieux.WebFetch.HTML

  @type t :: %__MODULE__{http: WebFetch.t(), config: map(), url: String.t() | nil}
  defstruct [:http, :config, :url]

  @doc "Adds a separately approved rendering fallback to HTTP fetch when the host enables it."
  @spec wrap(tool :: Lemieux.Tool.t(), config :: map()) :: Lemieux.Tool.t()
  def wrap(%__MODULE__{http: http}, config), do: wrap(http, config)

  def wrap(%WebFetch{} = http, %{render: true} = config),
    do: %__MODULE__{http: http, config: config}

  def wrap(tool, _config), do: tool

  @impl true
  def name(%{url: nil}), do: "web_fetch"
  def name(_), do: "web_fetch_render"

  @impl true
  def description(%{url: nil, http: http}),
    do: WebFetch.description(http) <> " A JavaScript shell can request separate browser approval."

  def description(_),
    do: "Render this public URL in an isolated browser without clicks or typing."

  @impl true
  def schema(_), do: WebFetch.schema()

  @impl true
  def metadata(tool) do
    runtime = WebFetch.metadata(tool.http).runtime
    timeout = tool.config.startup_timeout_ms + if(tool.url, do: 0, else: runtime.timeout_ms)

    %{
      effects: %{
        class: "external",
        resource_types: ["public_web", "browser"],
        external_cost: if(tool.config.driver, do: "unknown", else: %{"maximum_usd" => 0}),
        idempotent: false,
        retryable: false
      },
      runtime: %{runtime | timeout_ms: timeout, concurrency: %{class: "exclusive"}}
    }
  end

  @impl true
  def run(%{url: nil} = tool, args, context) do
    with {:ok, result} <- WebFetch.run(tool.http, args, context) do
      maybe_render(tool, result, result.structured_content, context)
    end
  end

  def run(%{url: url} = tool, %{"url" => url} = args, context) when map_size(args) == 1 do
    # A render always gets a fresh profile. Reuse one public budget across
    # sites so cycling through hostnames cannot create unbounded owners.
    with :ok <- Policy.allow(tool.config.origins, url),
         scope = render_scope(tool.config.origins, url),
         config = %{
           tool.config
           | id: {:render, tool.config.id, scope},
             origins: scope,
             input: false
         },
         {:ok, doc} <- Owner.call(config, "web_fetch_render", args, context) do
      project(doc, tool.http.max_text_chars)
    else
      _ -> {:error, "browser rendering unavailable or failed"}
    end
  end

  def run(_, _, _), do: {:error, "refused a rewritten rendering request"}

  # A configured application never grants rendering its other origins.
  defp render_scope(:public, _url), do: :public
  defp render_scope(origins, url), do: Enum.filter(origins, &(Policy.allow([&1], url) == :ok))

  defp maybe_render(
         tool,
         original,
         %{"truncated" => false, "url" => url, "extraction" => %{"needs_render" => true}},
         context
       ) do
    if Policy.allow(tool.config.origins, url) == :ok do
      call = %{
        name: "web_fetch_render",
        arguments: %{"url" => url},
        id: "#{context[:call_id]}-render"
      }

      receipt =
        Tools.run(
          [%{tool | url: url}],
          context[:hooks] || [],
          call,
          Map.put(context, :call_id, call.id)
        )

      combine(original, receipt)
    else
      {:ok, original}
    end
  end

  defp maybe_render(_, result, _, _), do: {:ok, result}

  defp combine(
         original,
         %{error?: false, structured_content: %{"source" => "browser"} = content} = receipt
       ) do
    http = original.structured_content

    data =
      Map.merge(content, %{
        "http_fetch" => Map.delete(http, "text"),
        "bytes" => http["bytes"],
        "requested_url" => http["requested_url"],
        "browser_network_bytes" => nil
      })

    {:ok, Result.new(receipt.output, structured_content: data)}
  end

  defp combine(original, receipt) do
    outcome = if receipt.outcome == :denied, do: "denied", else: "error"
    data = Map.put(original.structured_content, "rendering", %{"outcome" => outcome})

    text =
      original.model_text <> "\n[Browser rendering #{outcome}. Returning the static extraction.]"

    {:ok, %{original | model_text: text, structured_content: data}}
  end

  @doc "Waits for two matching, ready document projections within the rendering budget."
  @spec document(state :: map(), timeout :: pos_integer()) :: {:ok, map()} | {:error, String.t()}
  def document(state, timeout) do
    deadline = System.monotonic_time(:millisecond) + min(3000, div(timeout * 3, 4))
    settle(state, nil, deadline)
  end

  defp settle(state, previous, deadline) do
    with {:ok, %{"html" => html, "url" => url, "ready" => ready, "truncated" => cut} = doc}
         when is_binary(html) and byte_size(html) <= 24_000 and is_boolean(ready) and
                is_boolean(cut) <-
           state.driver.document(state.handle),
         :ok <- Policy.allow(state.config.origins, url) do
      cond do
        ready and previous == doc ->
          {:ok, doc}

        System.monotonic_time(:millisecond) >= deadline ->
          {:error, "page did not settle"}

        true ->
          Process.sleep(100)
          settle(state, doc, deadline)
      end
    else
      _ -> {:error, "browser document unavailable"}
    end
  end

  defp project(doc, limit) do
    page = HTML.to_text(Tool.sanitize_web(doc["html"]), base: doc["url"])
    text = String.slice(page.text, 0, limit)
    truncated = doc["truncated"] or page.parser_truncated or String.length(page.text) > limit

    data = %{
      "source" => "browser",
      "url" => doc["url"],
      "text" => text,
      "title" => page.title,
      "status" => nil,
      "content_type" => "text/html",
      "links" => page.links,
      "truncated" => truncated,
      "rendered_bytes" => byte_size(doc["html"]),
      "extraction" => %{
        "method" => page.extraction,
        "needs_render" => false,
        "readable_chars" => String.length(text),
        "truncated" => page.parser_truncated
      }
    }

    output =
      [
        WebFetch.banner(doc["url"]),
        "Browser-rendered DOM. Network bytes unknown.",
        page.title,
        text,
        if(truncated, do: "[rendered content truncated]")
      ] ++ page.links

    {:ok, Result.new(Enum.join(Enum.reject(output, &is_nil/1), "\n\n"), structured_content: data)}
  end
end
