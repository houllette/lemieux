# Fetch citation pages absent from the frozen designated-source snapshots.
Code.require_file("v5_snapshots.exs", __DIR__)
ledger = "tmp/research-v5-ledger.json" |> File.read!() |> JSON.decode!()
source = "tmp/research-v5-source-preflight.json" |> File.read!() |> JSON.decode!()
have = MapSet.new(Enum.map(source["rows"], & &1["url"]))

urls =
  ledger
  |> Enum.flat_map(& &1["citations"])
  |> Enum.uniq()
  |> Enum.reject(&MapSet.member?(have, &1))

rows = ResearchBench.V5Snapshots.write(urls, :audit)

Enum.each(rows, fn row ->
  IO.puts("#{row["url"]}: error=#{row["error"]} truncated=#{row["truncated"]}")
end)
