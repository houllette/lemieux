# Project search evaluation

Start with the billing and release projects in `development`. Freeze the
policy (including weights, tie breaks and filtering) before running
`holdout`. Cartography and warehouse are independent ranking projects.
All four were written together, without reference to their model results.
No project here is eligible as fresh evidence for the final automatic
delivery gate. Reserve new projects and questions for that separate run.

Each `records` row contains an ID, approved text and optional setup. An
`@` ID names an episode. Other IDs name durable keys. `previous` installs
a superseded revision, `alias` attaches a reviewed search hint, `withdraw`
forgets the episode and `also` saves the same entry under a second route.
Each question has a local case ID, a prompt and the expected current
source, a pair of competing sources, or `null` for an unsupported prompt.
The runner checks every returned revision. The hit counts are first place,
top three and answerable questions, in that order. Search can show candidates
on unsupported prompts. A separate request-level evaluation judges delivery.

Run from the repository root. The default uses offline token hashes.
The local options need a separately installed, trusted loopback encoder.
All records and questions are synthetic. The runner creates disposable
enrolled workspaces and never opens a chat session.

```sh
MIX_ENV=test mix run scripts/measure_memory_ranking.exs
MIX_ENV=test mix run scripts/measure_memory_ranking.exs --competition
MIX_ENV=test mix run scripts/measure_memory_ranking.exs --local nomic-embed-text:v1.5
MIX_ENV=test mix run scripts/measure_memory_ranking.exs --local all-minilm:latest
```

## Baseline before ranking changes

On the code from #333, one run of each method gave the following results
on development. The timing workload in `scripts/measure_project_search.exs`
asks one question repeatedly and is counted separately.

| Search | Billing | Release |
| --- | --- | --- |
| Words | 9 / 13 / 16 | 7 / 14 / 17 |
| Words with aliases | 11 / 15 / 16 | 9 / 16 / 17 |
| Indexed token hashes | 7 / 14 / 16 | 7 / 16 / 17 |
| Indexed Nomic v1.5 | 7 / 16 / 16 | 7 / 17 / 17 |
| Indexed MiniLM | 10 / 16 / 16 | 8 / 17 / 17 |

In the separate 640-record controlled run, all five saved keys placed
first and all eleven history targets placed second. One key correction
and one history withdrawal produced the same index and six search results
as a full rebuild. This isolates the ordering problem under known scores.

## Policy fixed on development

Use a single ranking of current, readable sources across both stores.
The word and vector lists use competition ranks starting at one. Entries
with the same score receive the same rank. Incompatible identifiers and
numbers are excluded. Two routes to one source revision and quote contribute
only once. Prefer the route with a reviewed exact alias, then more matching
terms, then higher similarity. Break remaining ties by newest source time,
name and span offset. A literal saved key bypasses embedding.

- A word hit contributes the best eligible word coverage for this query
  divided by `4 + word rank`. Coverage is the fraction of distinct query
  terms matched. This discounts weak lists consisting of incidental words.
- A cosine of at least 0.30 contributes `1 / (4 + vector rank)`. An absent
  channel contributes zero. Order by exact reviewed alias, then total score,
  cosine, word coverage, newest time, name and offset.
- Report competing support before applying the result limit. Two distinct
  sources within 0.1 word coverage of each other at the top of a word list
  whose leader covers at least two thirds of the terms trigger a conflict.
  So do two leaders tied on both word coverage and cosine. Explicit search
  can still show both. A ranking alone never grants delivery.

On development, giving both lists equal weight lost a Nomic top-three
hit when three records matched only “before” or “after” in a retry question.
Scaling by coverage recovered it. We checked constants 1, 4, 10 and 60
against the development scores. The first two tied for the best first-place
results with coverage weighting. Four gives slightly more weight to lower
ranks relative to first place. The vector tie break resolved a location
question where the retention policy had greater word overlap.

The comparison includes the CLI word search without and with reviewed
aliases, a vector-only control, the previous separate-store interleaving
algorithm and the chosen fusion policy. All indexed variants use the same
snapshot, vector format, permissions, literal key shortcut, result limit and
final verification. The controls isolate the earlier ordering and similarity
signals, so they omit the new identity filter and cross-store deduplication.
All methods use the current tokenizer. The historical baseline above was
measured before binding job numbers to the word “job”.

For each held-out project compare first-place and top-three counts against
word search, preserve literal keys and require both sides of a conflict.
Run once per local model with `--split holdout` after fixing this policy.
Keep all holdout failures in the report. Future tuning needs fresh projects.

## Reading the recorded comparison

[results.jsonl](results.jsonl) contains the machine and revisions, then
one block per project and encoder. Each block starts with the corpus
and model digests, followed by the five method summaries. The last
line records the separate controlled experiment. To repeat the local
runs, use the commands above with `ERL_FLAGS='+S 4:4'` and the loopback
server's `--port`. The Nomic encoder uses `search_query:` and
`search_document:` prefixes. MiniLM receives the original strings.
Neither encoder receives alias text as part of a document.

- `hits` and `by_source` give first, top three and total. A duplicate
  route is attributed to the fixture's labeled source. `other_first`
  maps each missed first place to the returned ID or null. `misses`
  lists top-three misses.
- Each project includes one conflict and four unsupported questions.
  `competing_pairs` counts conflicts with both sides retrieved.
  `conflicts` also requires an explicit conflict outcome, which only
  the combined ranker produces. `positive_conflicts` lists answerable
  prompts where competing evidence was flagged. `unsupported_with_candidates`
  counts deliberate lookups that returned any result.
- `ms` gives nearest-rank p50 and p95 for all distinct prompts, including
  reads, encoding, ranking and verification. Words use the CLI JSON path.
  `bytes` is index size. `query_bytes` and `document_bytes` count text
  bytes before model prefixes and HTTP encoding. `batches` counts document
  calls during the build. The runner checks the query call count per prompt.
  Cold build timings include model loading only if the server needs it.

The combined policy met or beat both word controls at one and three
on each held-out project for both models. The offline token hash control
also met those floors on the holdout, but lost one top-three result to
words with aliases on billing development (`due`). The full-journal
diagnostic put all 16 targets first and matched the rebuilt index and
all six post-change lookups. The separate tests in
[RankingTest](../../lemieux/cli/project_memory/ranking_test.exs) cover
denied sources, changed permissions and filtered citations. No prompts
or results in this study were sent to a hosted model.
