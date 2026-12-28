Code.require_file("v5_snapshots.exs", __DIR__)

corpus = "bench/v5-corpus.json" |> File.read!() |> JSON.decode!()
urls = corpus["tasks"] |> Enum.flat_map(& &1["claims"]) |> Enum.map(& &1["source"]) |> Enum.uniq()

rows = ResearchBench.V5Snapshots.write(urls, :source)

Enum.each(rows, fn row ->
  IO.puts(
    "#{row["url"]}: error=#{row["error"]} chars=#{row["text_chars"]} truncated=#{row["truncated"]}"
  )
end)
