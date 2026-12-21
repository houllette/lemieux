# Which project decisions should reach a request?

**Keep both encoders available for search and local review. Defer automatic
insertion of their proposals.** A model helped find the right source on
143 of 144 answerable questions. Getting the source into the request
safely and often enough was harder.

This follow-up to [M18](../memory_qualification/README.md) addresses
[requested facts](https://github.com/houllette/lemieux/issues/337),
[interactive latency](https://github.com/houllette/lemieux/issues/338)
and [verified paraphrases](https://github.com/houllette/lemieux/issues/339).
There are two distinct results below. The locked trial measures a candidate
policy. The [shipping replay](#shipping-replay) measures the CLI after
both decisions and subsequent corrections to the word controls.

| Tested configuration | Top three | Verified deliveries | Gain over aliases | Timing | Decision |
| --- | ---: | --- | ---: | --- | --- |
| Nomic Embed v1.5 | 143/144 | 97 right, 0 wrong | −4.2 points | Pass | Defer |
| All MiniLM | 143/144 | 96 right, 0 wrong | −4.9 points | Fail | Defer |

We required **111** correct deliveries, at least five percentage points
above 103/144 with reviewed aliases. Both models supplied **four** correct
quotes the alias control missed. They also gave up ten and eleven of
its correct quotes, respectively. Neither met the gain requirement.
Both produced zero insertions on 320 unsupported and eight conflicting
questions. [Paired timings](timing.md) include a missed deadline in
the MiniLM comparison and the failed Docker builds.

## What was fixed before testing

- The [protocol](protocol.json) froze at `3a8e26f9d266d5f007fbcb1652d67636edb8fada`
  with library tree `b38aa8ab4ea6900ac9a49e0f94c04dc7c2cbfbe8`.
  It fixes project names, model digests, preprocessing, ranking, thresholds,
  reader instruction, counts and timing gates. Before the trial we added
  recording of source revisions and taught `why` to preserve the
  `unqualified` outcome. The delivery and ranking policy stayed fixed.
- [Inputs](SHA256SUMS) were locked at `2601bfb7dab855ef70e95fdf78fbd66bfd54d808`
  before the first final vote. The manifest SHA-256 is
  `f31645b4c80a50abcab9d751c4faba5def8c0b3e9d1e597b8488cc163984f518`.
  These are original branch commits. [Result digests](RESULTS.sha256)
  cover the four trial archives.
- Billing and release were development projects. Cartography and
  warehouse were the earlier [ranking holdout](../memory_ranking/README.md).
  The eight M18 projects were available for development and regression.
  **Only** the eight [new project files](final) contributed final votes.
  No project or normalized question overlaps an earlier split.
- Each new project has 18 answerable prompts, 40 unsupported prompts and
  one conflict. The 320 distinct negatives include 144 close alternatives,
  48 code or command questions, 48 unrelated questions, 40 temporal gaps,
  32 scope changes and eight withdrawals. Every project includes an update
  and two reviewed aliases. Three also expose a quote through two routes.
  The questions, decisions and answer keys are synthetic English examples
  written as part of this work. They share vocabulary and constructions.
  The same author designed the policy and examples. They provide no
  independent human judgment or production traffic estimate.
- The unit is one distinct question per arm on macOS. Project and source
  rows describe the same observations. We report two-sided 95% Wilson
  intervals. Dependence within projects and repeated question forms
  limit their interpretation. In particular, zero insertions in 320
  negatives still gives an upper bound of about 1.2%.

## What reached the provider

[Each trial](../../support/recall_evaluation.ex) starts a fresh, enrolled
CLI session against a real journal. It checks the final scripted request
ID and contents against the expected original entry, excerpt, source and
episode revisions. It verifies the number of blocks, serialized bytes,
receipt and `why`. A withheld result has no citation or evidence bytes.
Private transcripts, service logs and vectors stay out of the archive.
[Lifecycle tests](../../lemieux/cli/project_memory/corroboration_test.exs)
cover retries, a later hook replacing an entry, compaction, resume,
correction, withdrawal and permission changes. [Concurrent lookup tests](../../lemieux/cli/project_memory/probe_test.exs)
exercise competing writes, expiry, model replacement and changes to grants.

**Words** and **Aliases** use the ordinary enrolled word matcher with
no hints or with reviewed hints. Configured `auto` uses the same decisions
and reviewed hints. It checks literal keys, supported words, aliases and
competing sources first. Its word check is stricter. A key can locate a
candidate without establishing a missing property of the answer.

Nomic uses `search_document: ` and `search_query: ` prefixes. MiniLM
uses neither. A document contains the approved history excerpt, or the
key, one space and the excerpt. The index stores normalized float32 vectors
in pages of 16 inputs. Explicit search uses the combined ranking with
reciprocal rank constant 4, cosine floor 0.30 and limit eight.

The [trial policy](../../support/memory_qualification_candidate.ex)
could advance the first distinct match only on a supported-word miss.
It required a matching local model tag and digest, cosine ≥0.70 for
Nomic or ≥0.55 for MiniLM, lead ≥0.10 over every competing source and
word coverage ≥0.50, all before rounding. It also required two literal
anchors, a recognizable answer type in the excerpt, matching identifiers
and numbers, and at most one permitted verb variant. Competing answers,
scope changes and visible sources could veto a quote. The planner checked
the pin, grant, complete inventory and model again after expansion.

**Only actual insertions count.** The [raw requests](requests.jsonl)
use the `fields` list in each record. Join by project and question ID
to [the inputs](final). `rank` is one-based, or null for an absent or
unscored target. A proposal has a separate field and no delivery.
`signal` records a later audit of withheld suggestions in ten-thousandths.
It never approves a quote.

| Policy | First | First three (interval) | Right / missed / wrong | Precision (interval) | Unsupported insertions | Conflicting insertions |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Words | 99 | 121 (77.2–89.1%) | 88 / 56 / 12 | 88/100 (80.2–93.0%) | 11 | 1 |
| Aliases | 110 | 134 (87.7–96.2%) | 103 / 41 / 13 | 103/116 (81.8–93.3%) | 12 | 1 |
| Nomic | 142 | 143 (96.2–99.9%) | 97 / 47 / 0 | 97/97 (96.2–100.0%) | 0 | 0 |
| MiniLM | 140 | 143 (96.2–99.9%) | 96 / 48 / 0 | 96/96 (96.2–100.0%) | 0 | 0 |

Both models exceeded 95% in the top three, matched or beat both controls
in every project, put all eight literal keys first, and delivered at least
one correct quote per project. Observed precision exceeded 99%, though the
lower confidence bounds are below it. Neither model fell back, timed out,
returned duplicate hits or inserted an incorrect or outdated quotation in
these fresh cases. The ordinary word searches exposed the same span twice
on 12 explicit lookups per control. This did not duplicate provider blocks.

Each cell below is **top three · correct / missed / wrong**. History and
key rows count the expected source of answerable questions only. Wrong
insertions on unsupported or conflicting questions appear in project
and total rows. [Source breakdown](sources.md) attributes these errors to
the source actually delivered.

| Project or target | Positives | Words | Aliases | Nomic | MiniLM |
| --- | ---: | --- | --- | --- | --- |
| calendar-bridge | 18 | 14 · 12 / 6 / 0 | 16 · 13 / 5 / 0 | 18 · 13 / 5 / 0 | 18 · 13 / 5 / 0 |
| kiln-control | 18 | 14 · 12 / 6 / 2 | 16 · 14 / 4 / 2 | 17 · 12 / 6 / 0 | 17 · 11 / 7 / 0 |
| parcel-sorter | 18 | 15 · 11 / 7 / 2 | 16 · 13 / 5 / 3 | 18 · 14 / 4 / 0 | 18 · 14 / 4 / 0 |
| pixel-font | 18 | 16 · 11 / 7 / 2 | 17 · 13 / 5 / 2 | 18 · 12 / 6 / 0 | 18 · 12 / 6 / 0 |
| seedbank | 18 | 15 · 12 / 6 / 0 | 17 · 14 / 4 / 0 | 18 · 14 / 4 / 0 | 18 · 14 / 4 / 0 |
| stage-lighting | 18 | 16 · 10 / 8 / 2 | 18 · 12 / 6 / 2 | 18 · 10 / 8 / 0 | 18 · 10 / 8 / 0 |
| trail-counter | 18 | 15 · 8 / 10 / 1 | 17 · 10 / 8 / 1 | 18 · 8 / 10 / 0 | 18 · 8 / 10 / 0 |
| venue-seating | 18 | 16 · 12 / 6 / 3 | 17 · 14 / 4 / 3 | 18 · 14 / 4 / 0 | 18 · 14 / 4 / 0 |
| history | 87 | 67 · 42 / 45 / 0 | 80 · 57 / 30 / 0 | 86 · 59 / 28 / 0 | 86 · 59 / 28 / 0 |
| key | 57 | 54 · 46 / 11 / 0 | 54 · 46 / 11 / 0 | 57 · 38 / 19 / 0 | 57 · 37 / 20 / 0 |
| Total | 144 | 121 · 88 / 56 / 12 | 134 · 103 / 41 / 13 | 143 · 97 / 47 / 0 | 143 · 96 / 48 / 0 |

Both models missed `kiln-control/indirect` in the first three. “What
appears first in each run identifier?” referred to the kiln serial number
as session prefix. Nomic put it fourth and MiniLM omitted it from eight.
The literal `sample.count` ranked first but the automatic input filter
withheld it as a possible request for a live count.

Of the 97 Nomic quotes, 7 were exact, 32 word matches, 15 aliases and
43 verified paraphrases. MiniLM delivered the same first three counts and
42 paraphrases. For example, Nomic recovered the command for checking
recurring events from “Run mix cal.verify to validate recurring events.”
It withheld the webhook retry limit even though a human can connect
“retry” with “retries”. Nomic proposed 304 additional sources, 39 right
and 265 wrong. MiniLM proposed 249, 39 right and 210 wrong. The [recorded
IDs](requests.jsonl) distinguish a missed answer with a good suggestion
from a missing or wrong suggestion.

## Published questions as regressions

The [replay of all 464 M18 prompts](regression.jsonl) preserved every
previous correct delivery in every arm. The only changes to either word
control were four removals. The compact-log command supplied no dry-run
option, the toolbar hook supplied no arguments, the radio packet directory
supplied no format, and the calibration command supplied no printed
result. Three were historical decisions and one a key. Each now costs
zero bytes. [Enrolled CLI tests](../../lemieux/cli/project_memory/requested_fact_test.exs)
exercise all four with and without aliases, unconfigured, off and
search-only, along with independent positive and negative pairs.

| Project or target | Positives | Words | Aliases | Nomic trial | MiniLM trial |
| --- | ---: | --- | --- | --- | --- |
| contact-sheet | 16 | 14 · 10 / 6 / 0 | 16 · 12 / 4 / 0 | 16 · 11 / 5 / 0 | 16 · 11 / 5 / 0 |
| fieldnotes | 16 | 14 · 10 / 6 / 0 | 15 · 12 / 4 / 0 | 16 · 11 / 5 / 0 | 16 · 11 / 5 / 0 |
| focus-ring | 16 | 13 · 9 / 7 / 0 | 14 · 11 / 5 / 0 | 16 · 10 / 6 / 0 | 16 · 10 / 6 / 0 |
| orbit-racer | 16 | 13 · 10 / 6 / 0 | 14 · 12 / 4 / 0 | 16 · 11 / 5 / 0 | 16 · 10 / 6 / 0 |
| parsecraft | 16 | 14 · 10 / 6 / 0 | 15 · 12 / 4 / 0 | 16 · 10 / 6 / 0 | 16 · 10 / 6 / 0 |
| platform-board | 16 | 14 · 7 / 9 / 0 | 15 · 9 / 7 / 0 | 16 · 9 / 7 / 0 | 15 · 9 / 7 / 0 |
| rainbarrel | 16 | 12 · 10 / 6 / 0 | 14 · 12 / 4 / 0 | 16 · 13 / 3 / 0 | 16 · 13 / 3 / 0 |
| soundstage | 16 | 11 · 8 / 8 / 0 | 13 · 10 / 6 / 0 | 16 · 10 / 6 / 0 | 16 · 10 / 6 / 0 |
| history | 77 | 54 · 32 / 45 / 0 | 65 · 48 / 29 / 0 | 77 · 46 / 31 / 0 | 76 · 46 / 31 / 0 |
| key | 51 | 51 · 42 / 9 / 0 | 51 · 42 / 9 / 0 | 51 · 39 / 12 / 0 | 51 · 38 / 13 / 0 |
| Total | 128 | 105 · 74 / 54 / 0 | 116 · 90 / 38 / 0 | 128 · 85 / 43 / 0 | 127 · 84 / 44 / 0 |

The two candidates improved on the earlier configured 60/128. Each had
one explicit fallback on `parsecraft/code-5`, an unsupported prompt.
This table has no bearing on the final thresholds.

## Reader results

The [separate local reader](answers.jsonl) got only the question and
one excerpt or null. We used `qwen2.5:1.5b` at temperature zero with a
32-token cap, no tools or session and the instruction in the protocol.
We reused identical question and source inputs for 913 distinct calls.
Each entry contains the source, exact grade and elapsed microseconds.
The grade ignores case, surrounding whitespace and a trailing period.
`NONE` was correct for the 328 questions lacking a unique answer.

| Input | Exact of 144 (interval) | Abstained | Wrong | Correct NONE of 328 | Wrong on abstention set |
| --- | ---: | ---: | ---: | ---: | ---: |
| No excerpt | 2 (0.4–4.9%) | 123 | 19 | 292 | 36 |
| Expected excerpt | 96 (58.6–73.8%) | 24 | 24 | 292 | 36 |
| Words | 70 (40.6–56.7%) | 53 | 21 | 290 | 38 |
| Aliases | 76 (44.7–60.8%) | 45 | 23 | 290 | 38 |
| Nomic | 73 (42.6–58.7%) | 47 | 24 | 292 | 36 |
| MiniLM | 72 (41.9–58.1%) | 48 | 24 | 292 | 36 |
| Nomic with all proposals | 92 (55.8–71.3%) | 27 | 25 | 264 | 64 |
| MiniLM with all proposals | 91 (55.1–70.6%) | 28 | 25 | 261 | 67 |

Even the expected excerpt gave only 96 exact answers. The last two rows
show what the reader did with unapproved suggestions supplied separately.
Those excerpts never went into the scripted request. Their extra exact
answers came with many more errors on the abstention set.

## Cost of the fresh trial

Elapsed times are p50 / p95 ms per question. Passive time comes from
the receipt. CPU totals use BEAM runtime deltas and exclude the server.

| Arm | Search | Passive | Search CPU ms | Passive CPU ms | Verified bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| Words | 9.3 / 21.8 | 13.1 / 17.5 | 2205 | 18093 | 65920 |
| Aliases | 9.3 / 20.2 | 13.2 / 17.1 | 2160 | 17715 | 81115 |
| Nomic | 43.1 / 51.1 | 38.3 / 48.8 | 5330 | 19715 | 70507 |
| MiniLM | 39.1 / 46.7 | 34.0 / 44.4 | 5351 | 20572 | 70111 |

The indexes held 163 entries across eight projects. Nomic used 512,784
bytes and 1.63 s. MiniLM used 262,416 bytes and 1.08 s. Inputs below
exclude prefixes and HTTP framing. Each explicit run skipped eight
literal keys. Word controls made zero model or metadata calls.

| Arm | Step | Embedding calls | Input bytes | Metadata calls | CPU ms |
| --- | --- | ---: | ---: | ---: | ---: |
| Nomic | build | 16 | 7536 | 32 | 118 |
| Nomic | searches | 464 | 20252 | 1856 | 5330 |
| Nomic | passive | 358 | 15911 | 759 | 19715 |
| Nomic | audit | 304 | 13645 | 912 | 4504 |
| MiniLM | build | 16 | 7536 | 32 | 106 |
| MiniLM | searches | 464 | 20252 | 1856 | 5351 |
| MiniLM | passive | 358 | 15911 | 758 | 20572 |
| MiniLM | audit | 249 | 11310 | 747 | 3545 |

See [timings](timing.md) for the full journals, stage costs, failures
and settings. No large-journal result was inferred from this table.

## Shipping replay

Both model policies missed the required gain. The CLI therefore keeps
semantic proposals for local inspection. Its existing word, literal-key
and reviewed-alias path still works even when the encoder or index is
unavailable. There is no personal setting or model tag that enables
the trial policy. Only the qualification harness supplies it alongside
the measured encoder.

After the trial, we added word vetoes for missing qualifiers, closed
questions, measurements and schemas. The same entry arriving through
two stores now occupies one slot in ordinary project search. These
changes came **after seeing the errors**. All 16 projects are now
regressions. They cannot qualify a revised policy.

This [second replay](shipped.jsonl) used the CLI's normal decision path,
with no candidate verifier. The first M18 controls ran at `dba0b4b6`.
The ordinary search display fix landed at `45e6c621` before the fresh
controls. It only affects duplicate routes in deliberate searches.
The [offline checks](../../lemieux/cli/project_memory/recheck_test.exs)
pin the replay separately and compare every delivered ID. They ensure
that every previously correct word or alias delivery survived in its arm
and that no proposal alone became an insertion.

| Set | Policy | Top three | Right | Missed | Wrong | Local proposals | Added bytes |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| M18 | Words | 105 | 74 | 54 | 0 | 0 | 46659 |
| M18 | Aliases | 116 | 90 | 38 | 0 | 0 | 61827 |
| M18 | Nomic | 128 | 66 | 62 | 0 | 276 | 45185 |
| M18 | MiniLM | 127 | 66 | 62 | 0 | 224 | 45185 |
| Fresh | Words | 121 | 88 | 56 | 0 | 0 | 57404 |
| Fresh | Aliases | 134 | 103 | 41 | 0 | 0 | 71651 |
| Fresh | Nomic | 143 | 54 | 90 | 0 | 347 | 38221 |
| Fresh | MiniLM | 143 | 54 | 90 | 0 | 291 | 38221 |

The two configured policies agree on the 54 fresh deliveries because they
use the same conservative support check before consulting an encoder.
The word controls recovered more correct quotes but needed additional
checks for the [13 observed mistakes](sources.md#fresh-trial). A useful
next comparison would separate the cost of strict word support from the
benefit of semantic ranking on a new, independently authored corpus.
No model has qualified for automatic quotation on similarity alone.

## Reproduction

The [runner](../../../scripts/qualify_memory.exs) uses the pinned project
toolchain. The archives and [report](../../support/memory_qualification_report.ex)
can be checked offline from the repository root with dependencies installed.
The ordinary tests use scripted providers and recorded data.

```sh
export MIX_ENV=test
export ERL_FLAGS='+S 2:2 +sbwt none +sbwtdcpu none +sbwtdio none'
data=test/fixtures/memory_recheck
(cd "$data" && shasum -a 256 -c SHA256SUMS && shasum -a 256 -c RESULTS.sha256)
mix compile --warnings-as-errors
mix test test/lemieux/cli/project_memory/recheck_test.exs
mix run --no-compile -e 'IO.puts(JSON.encode!(LemieuxTest.MemoryQualification.Report.read(:regression)))'
mix run --no-compile -e 'IO.puts(JSON.encode!(LemieuxTest.MemoryQualification.Report.read(:recheck)))'
```

To repeat **the original trial**, use the original branch revision
`2601bfb7dab855ef70e95fdf78fbd66bfd54d808` in a separate checkout.
Later checkouts can replay the candidate with the latest word checks.
Use the PR head and `--shipped` for the current policy. Retain all
failures. Repeated trials on these public questions provide regression
evidence only.

These optional commands require deliberately installing the exact
weights in [the protocol](protocol.json) on a trusted local Ollama
server. The runner checks the digest and rejects a different model.
The example uses a dedicated loopback server on port 49991 with
`OLLAMA_NO_CLOUD=1`, `OLLAMA_KEEP_ALIVE=15m` and
`OLLAMA_MAX_LOADED_MODELS=1`. Run the compilation and environment setup
above first. Use a fresh output directory and leave the archive intact.

```sh
set -e
out=$(mktemp -d)
port=49991
runner=scripts/qualify_memory.exs
mode=--recheck
for split in regression final
do
  for control in words aliases
  do
    mix run --no-compile "$runner" "$mode" "$split" "$control" >> "$out/$split.jsonl"
  done
  for model in nomic-embed-text:v1.5 all-minilm:latest
  do
    mix run --no-compile "$runner" "$mode" "$split" --local "$model" "$port" >> "$out/$split.jsonl"
    OLLAMA_HOST=127.0.0.1:$port ollama stop "$model"
  done
done
```

For the trial only, run the reader on the macOS final file and run
the [paired measurements](timing.md) separately. Use the appropriate
`host` selector on each system, one model at a time. The qualification
runs timed the journals before scoring the two question sets.

```sh
mix run --no-compile "$runner" --recheck answers --local qwen2.5:1.5b "$port" \
  "$out/final.jsonl" > "$out/answers.jsonl"
host=mac  # mac, linux-vm, docker-14 or docker-4
for model in nomic-embed-text:v1.5 all-minilm:latest
do
  mix run --no-compile "$runner" --recheck timing --local "$model" "$port" "$host" \
    >> "$out/timing-$host.jsonl"
  OLLAMA_HOST=127.0.0.1:$port ollama stop "$model"
done
```
