# When to ask Clairic

[Summary](FINDINGS.md) · [Protocol and rates](README.md) · [Record measurements](results/records.csv) · [Field measurements](results/fields.csv)

**Extraction is a different decision from generating a response.**
A host might know that it needs the latest value of a particular CI
assertion or the worker responsible at the time of failure. The answer
could be any substring in a log. Clairic can propose an integer, a text
span or a missing value. The host can check the type and exact bytes
before deciding whether the generator needs the original source.

Use [the extraction API](../../README.md#typed-extraction) when the host
knows the fields and can authorize the source. Preserve the original text
and treat every result as a suggestion. Neither confidence nor agreement
with a decision model gives a result the authority to choose a tool
argument or establish a fact on its own.

## A literal can belong to the wrong event

One [test case](challenge.exs) contains two jobs and a retry.

> ci A: actual 189, expected 180. ci B: expected 892, actual 892. ci A retry: actual 178. Only ci B published on build 7190.

The last observation for A is 178. Both models selected an incorrect
literal with a valid source range. Flash reported 95.4% confidence, full
Clairic 99.97%. Jev gave the proposed value 0.96 both times. A low vote on
a different field forced the entire record to the generator. Accepting
fields one at a time would have preserved the error.

## Isolated records

Each set contains twenty records with three fields each. The grades check
exact values and types, including explicit nulls. Models received only the
source and field specifications. Flash and full Clairic used local 4-bit
weights. Their speed on this computer is secondary here. The main questions
are which errors get through and how much generation we can avoid.

| Set | Model | Exact fields | Entire record exact | Fields passing validation | Wrong among those | Wrong with Jev vote ≥0.85 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Basic | Flash | 59/60 | 19/20 | 55 | 0 | 0 |
| Basic | Full | 58/60 | 18/20 | 54 | 0 | 0 |
| Basic | Luna | 60/60 | 20/20 | — | — | — |
| Basic | Terra | 60/60 | 20/20 | — | — | — |
| Stress | Flash | 49/60 | 11/20 | 51 | 7 | 3 |
| Stress | Full | 55/60 | 15/20 | 56 | 1 | 1 |
| Stress | Luna | 56/60 | 17/20 | — | — | — |
| Stress | Terra | 60/60 | 20/20 | — | — | — |

The basic rows use `check-flash` and `check-full`. The earlier unchecked
runs have the same raw and validation totals. On the stress set, one of
Flash's errors was a false null. Restricting decisions to records with three
non-null spans would have accepted only 3/20 and 4/20 respectively.

### Development replay

The table below charges one extraction per record, one Jev call only on
eligible records when using the vote, and an independent Terra response
for each escalation. This is a **replay** of measured component results.
The stress answers influenced the choice of gate. A record qualifies when
all three proposed values are literal spans or supported nulls. Voting
then requires all three Jev scores to reach 0.85.

| Set | Extractor and policy | Direct | Direct errors | Escalated | Final exact | Modeled USD/pass |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Basic | Terra only | — | — | 20 | 20/20 | 0.000848 |
| Basic | Flash, validate | 15 | 0 | 5 | 20/20 | 0.000269 |
| Basic | Full, validate | 15 | 0 | 5 | 20/20 | 0.000348 |
| Basic | Flash, validate and vote | 12 | 0 | 8 | 20/20 | 0.000407 |
| Basic | Full, validate and vote | 13 | 0 | 7 | 20/20 | 0.000446 |
| Stress | Terra only | — | — | 20 | 20/20 | 0.000874 |
| Stress | Flash, validate | 14 | 5 | 6 | 15/20 | 0.000440 |
| Stress | Full, validate | 16 | 1 | 4 | 19/20 | 0.000347 |
| Stress | Flash, validate and vote | 7 | 0 | 13 | 20/20 | 0.000647 |
| Stress | Full, validate and vote | 9 | 0 | 11 | 20/20 | 0.000650 |

With the vote and Terra, modeled cost fell about 26% on stress. Even
instantaneous extraction would miss the 15% median improvement target
because the majority still needed generation. With Luna as the fallback,
the same vote policy got 17/20 with either extractor. Cost per success
**rose** from $0.000109 for Luna alone to $0.000160 with Flash and
$0.000259 with full Clairic. Which generator a decision replaces matters
as much as how cheap the decision is.

```sh
python3 -B report.py --fields
python3 -B report.py --cascade check-flash --replay terra --policy qualified
python3 -B report.py --cascade stress-full --replay stress-terra --compare stress-terra
python3 -B report.py --cascade stress-flash --replay stress-luna --compare stress-luna
```

## Live handoff on new records

We froze the whole-record rule at 0.85 before running the [reserve cases](reserve.exs).
Both extractors ran locally. Jev verified each qualifying record in a
single request. Terra actually answered the escalated cases from the original
source. Its prompt omitted the extraction and vote to avoid anchoring.
The standalone Terra and Luna controls made one fresh request per record.

| Route | Raw fields | Raw records | Jev calls | Direct errors / accepted | Generations | Final exact | Modeled USD/pass |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Luna | 57/60 | 17/20 | 0 | — | 20 | 17/20 | 0.000105 |
| Terra | 60/60 | 20/20 | 0 | — | 20 | **20/20** | 0.000859 |
| Flash → Jev → Terra | 54/60 | 14/20 | 16 | 1/10 | 10 | 18/20 | 0.000564 |
| Full → Jev → Terra | 58/60 | 18/20 | 12 | 0/10 | 10 | 19/20 | 0.000614 |

Both routes halved the number of generations. The modeled cost per success
fell 34% and 28% respectively against Terra. Neither matched its observed
quality. Luna alone was much cheaper if 17/20 were acceptable.

* **A wrong answer got through.** In `shards`, the source says “Suite
  storage timed out on shard 17”. Flash nominated a wrong literal for the
  suite at 0.948 confidence. Jev scored it 0.94. The host accepted it.
* **Escalation can also fail.** In `multisite`, the two regions have different
  upstream hosts and only one incident cleared. Both policies correctly
  deferred. On both fallback calls Terra missed the cleared incident's
  upstream. Its standalone call passed. Replaying that standalone result
  would overstate live accuracy by one record for each route.
* **A missing value is still a prediction.** Flash returned two false
  nulls that qualified locally. The vote rejected both. Full Clairic had
  one false null on a record already ineligible for voting.

### Would a second extractor help?

We replayed the recorded decisions with the same standalone Terra answer
on any escalation. This **post hoc simulation** holds the fallback fixed.
The live fallback on `multisite` failed where the standalone answer passed.
That explains why this table can reach 20/20 even though the live handoff
did not.

* **First confirmed** asks Flash first, then full Clairic only if Flash
  declines or fails verification. The first verified record wins.
* **Both confirmed** asks full Clairic only after a verified Flash result.
  A rejection at either step sends the whole original record to Terra.
  Return full Clairic's result when both pass. The gates are independent
  checks of each proposal. They do not compare the values to each other.

| Reserve replay | Flash | Full | Jev | Terra | Wrong direct | Final | Modeled USD/pass |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Flash only | 20 | 0 | 16 | 10 | 1 | 19/20 | 0.000529 |
| Full only | 0 | 20 | 12 | 10 | 0 | 20/20 | 0.000573 |
| First confirmed | 20 | 10 | 20 | 8 | 1 | 19/20 | 0.000525 |
| Both confirmed | 20 | 10 | 24 | 12 | 0 | 20/20 | 0.000648 |

The first strategy saved two more generations but let the same incorrect
suite name through. Requiring both gates matched full alone and cost
13% more per verified record. On the separate stress set all four
replays reached 20/20 with Terra. Their costs per success were $0.000647,
$0.000650, $0.000669 and $0.000703 in table order. Against the smaller
Luna fallback the same four reserve policies reached 18, 17, 18 and
17 of 20. With Terra as the fallback, full Clairic alone was the cheaper
of the two error-free reserve replays. More votes did not establish
greater reliability.

```sh
python3 -B report.py --chain reserve-flash reserve-full reserve-terra
python3 -B report.py --chain reserve-flash reserve-full reserve-luna
python3 -B report.py --chain stress-flash stress-full stress-terra
```

### How fast would another extractor need to be?

Measure the local end-to-end path, then replace only extraction latency
with a constant per-record delay. Leave the votes, escalations, session
overhead and prices of the other requests unchanged. This gives a latency
budget for a replacement service with identical answers.

| Route | Local path median | Local path p95 | Extractor ms for 15% faster median | Extractor ms for ≤10% tail regression | Max USD/M input for 20% cheaper |
| --- | ---: | ---: | ---: | ---: | ---: |
| Terra control | 1.42 s | 1.96 s | — | — | — |
| Flash route | 2.26 s | 3.58 s | 515 | 312 | 0.309 |
| Full route | 6.53 s | 10.44 s | 505 | 6 | 0.371 |

Timing includes a warm MLX worker. It excludes loading the weights. The
full route's remaining tail budget was only 5.6 ms on this sample because
of time already spent on other requests. With 20 records one slow fallback
can change that figure substantially. The cost estimates apply published
input rates to the local token counts. No hosted Clairic calls were made.

**Use extraction to propose fields that can be checked independently.**
Returning an exact span is valuable for provenance and still leaves the
question of which event the span describes. The live misses rule out
automatic acceptance for general tasks. Observe direct errors and fallback
errors separately when trying a new service or field schema.

```sh
python3 -B report.py --fields --runs 'reserve-*'
python3 -B report.py --cascade reserve-flash --compare reserve-terra
python3 -B report.py --cascade reserve-full --compare reserve-terra
```

## What happens in the loop with a known CI contract?

The host knows which one or two logs to read and which fields the task
requires. A proposed read still runs through the tool scheduler and
normal authorization. A direct response requires atomic values grounded
in numbered log bodies. The host does arithmetic and formatting. The
otherwise identical path with Terra answers whenever local checks decline.
This is a [fixture-specific control](extract.exs). It is useful to hosts
with explicit contracts. It does not interpret arbitrary chat.

All these policies passed the same eight tasks, four development and four
holdout. The second extraction block reused the controls from the first
block. Times include the complete session and warm local extraction.

| Path | Generations | Extractions | Jev | Direct | USD/pass | Median | p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Ordinary | 16 | 0 | 0 | 0 | 0.003727 | 2.69 s | 3.19 s |
| Plan reads | 8 | 0 | 0 | 0 | 0.003318 | 1.34 s | 2.90 s |
| Plan and encode repeats | 8 | 0 | 0 | 0 | 0.001450 | 1.04 s | 1.30 s |
| Add rules | 4 | 0 | 0 | 4 | 0.000641 | 0.47 s | 1.32 s |
| Flash on numbered text | 5 | 8 | 0 | 3 | 0.001010 | 6.07 s | 15.83 s |
| Flash on narrower text | 5 | 8 | 0 | 3 | 0.000778 | 2.60 s | 3.82 s |
| Rules then narrow Flash | 3 | 4 | 0 | 5 | 0.000435 | 0.81 s | 3.52 s |
| Same with Jev check | 7 | 4 | 5 | 1 | 0.001292 | 2.16 s | 3.52 s |
| Full on numbered text | 2 | 8 | 0 | 6 | 0.001127 | 20.05 s | 62.58 s |
| Full on narrower text | 1 | 8 | 0 | 7 | 0.000375 | 5.10 s | 9.59 s |
| Rules then narrow full | 1 | 4 | 0 | 7 | **0.000316** | 2.45 s | 9.68 s |
| Same with Jev check | 7 | 4 | 7 | 1 | 0.001337 | 3.84 s | 9.47 s |

Three effects are worth separating.

1. Knowing the reads halved generation calls. Encoding repeated lines cut
   their cost further. Rules alone already solved four tasks. This order of
   controls keeps the model from getting credit for work the host could do.
2. Removing inventory samples known to be irrelevant cut full Clairic input
   from 21,500 to 4,459 tokens. Adding full Clairic after rules avoided
   **three of the four remaining generations**, at 51% lower modeled cost
   per success than rules alone. It handled `handoff`, `join` and `override`
   while deferring `missing`. Flash added only `handoff`. With Gemma as
   fallback, rules then Flash also solved 8/8 with three generations.
3. Asking Jev to validate the entire formatted answer accepted only one
   candidate per block. No wrong answers were prevented in this sample.
   This differs from checking individual field values on shorter sources.
   A classifier can be cheaper than a generator and still be an expensive
   choice if it repeatedly rejects correct work.

These eight cases describe a promising use of extraction. They cannot
justify defaulting to a direct answer. Check the observed misses in the
independent record experiments before deciding what a host may accept.

```sh
python3 -B report.py --runs typed-terra typed-hold-terra
python3 -B report.py --runs full-terra full-hold-terra
python3 -B report.py --runs full-terra full-hold-terra --detail typed
python3 -B report.py --runs typed-gemma typed-hold-gemma --detail typed
```
