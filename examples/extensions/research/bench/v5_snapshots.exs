defmodule ResearchBench.V5Snapshots do
  @moduledoc false

  alias Lemieux.Tools
  alias Lemieux.Tools.WebFetch

  @spec write(urls :: [String.t()], mode :: :audit | :source) :: [map()]
  def write(urls, mode) do
    {directory, report, session, cap} =
      case mode do
        :audit ->
          {"tmp/research-v5-audit-pages", "tmp/research-v5-audit-fetch.json", "v5-audit", 140_000}

        :source ->
          {"tmp/research-v5-pages", "tmp/research-v5-source-preflight.json", "v5-preflight",
           100_000}
      end

    fetch = WebFetch.new(max_body_bytes: 524_288, max_text_chars: 30_000)
    File.mkdir_p!(directory)

    rows =
      for {url, index} <- Enum.with_index(urls, 1) do
        id = "#{mode}-#{index}"

        receipt =
          Tools.run(
            [fetch],
            [],
            %{id: id, name: "web_fetch", arguments: %{"url" => url}},
            %{cwd: File.cwd!(), session_id: session, call_id: id, tool_output_bytes: cap}
          )

        path = Path.join(directory, "#{index}.txt")
        if not receipt.error?, do: File.write!(path, receipt.output)

        row = %{
          "url" => url,
          "path" => path,
          "error" => receipt.error?,
          "bytes" => get_in(receipt, [:structured_content, "bytes"]),
          "truncated" => get_in(receipt, [:structured_content, "truncated"]),
          "sha256" => Base.encode16(:crypto.hash(:sha256, receipt.output), case: :lower)
        }

        if mode == :source,
          do: Map.put(row, "text_chars", String.length(receipt.output)),
          else: row
      end

    File.write!(report, JSON.encode!(%{"rows" => rows, "fetch_calls" => length(rows)}))
    rows
  end
end
