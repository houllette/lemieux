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
