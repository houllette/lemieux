# Source-level delivery

Each cell reports **correct / missed / wrong**. Correct and missed
are grouped by the intended source. Every wrong quote here was on a
question with no unique answer, so we count that error against the
source inserted. A saved decision is a key. A captured decision is
history. The [trial report](README.md) gives ranking, final criteria,
reader scores and the separate shipping replay.

## Fresh trial

| Project | Source | Words | Aliases | Nomic | MiniLM |
| --- | --- | --- | --- | --- | --- |
| calendar-bridge | key | 6 / 1 / 0 | 6 / 1 / 0 | 5 / 2 / 0 | 5 / 2 / 0 |
| calendar-bridge | history | 6 / 5 / 0 | 7 / 4 / 0 | 8 / 3 / 0 | 8 / 3 / 0 |
| kiln-control | key | 7 / 0 / 0 | 7 / 0 / 0 | 7 / 0 / 0 | 6 / 1 / 0 |
| kiln-control | history | 5 / 6 / 2 | 7 / 4 / 2 | 5 / 6 / 0 | 5 / 6 / 0 |
| parcel-sorter | key | 5 / 3 / 1 | 5 / 3 / 1 | 5 / 3 / 0 | 5 / 3 / 0 |
| parcel-sorter | history | 6 / 4 / 1 | 8 / 2 / 2 | 9 / 1 / 0 | 9 / 1 / 0 |
| pixel-font | key | 5 / 2 / 1 | 5 / 2 / 1 | 4 / 3 / 0 | 4 / 3 / 0 |
| pixel-font | history | 6 / 5 / 1 | 8 / 3 / 1 | 8 / 3 / 0 | 8 / 3 / 0 |
| seedbank | key | 6 / 1 / 0 | 6 / 1 / 0 | 6 / 1 / 0 | 6 / 1 / 0 |
| seedbank | history | 6 / 5 / 0 | 8 / 3 / 0 | 8 / 3 / 0 | 8 / 3 / 0 |
| stage-lighting | key | 4 / 3 / 0 | 4 / 3 / 0 | 2 / 5 / 0 | 2 / 5 / 0 |
| stage-lighting | history | 6 / 5 / 2 | 8 / 3 / 2 | 8 / 3 / 0 | 8 / 3 / 0 |
| trail-counter | key | 6 / 1 / 1 | 6 / 1 / 1 | 3 / 4 / 0 | 3 / 4 / 0 |
| trail-counter | history | 2 / 9 / 0 | 4 / 7 / 0 | 5 / 6 / 0 | 5 / 6 / 0 |
| venue-seating | key | 7 / 0 / 2 | 7 / 0 / 2 | 6 / 1 / 0 | 6 / 1 / 0 |
| venue-seating | history | 5 / 6 / 1 | 7 / 4 / 1 | 8 / 3 / 0 | 8 / 3 / 0 |

The following errors are preserved in [the original trial](requests.jsonl).
The alias control made all 13. Plain words made all except the pickup
locker error. Inspect the corresponding question ID in [the input](final)
and the `delivered` field of the request row.

| Project | Question ID | Missing evidence |
| --- | --- | --- |
| kiln-control | near-8 | Dimensions of the exported plot |
| kiln-control | near-15 | Thickness of the line |
| parcel-sorter | near-1 | Volume of the beep |
| parcel-sorter | code-3 | Whether the method is asynchronous |
| parcel-sorter | near-4 | Whether contractors may use employee lockers |
| pixel-font | near-16 | Name of the italic family |
| pixel-font | near-17 | Thickness of guides |
| stage-lighting | code-5 | Behavior with a disconnected tablet |
| stage-lighting | near-10 | Preset schema |
| trail-counter | near-12 | Whether a crossing total is rounded |
| venue-seating | conflict | Two contradictory premium row colors |
| venue-seating | near-5 | Whether the audit repairs duplicates |
| venue-seating | near-6 | City tax rate |

## M18 regression trial

| Project | Source | Words | Aliases | Nomic | MiniLM |
| --- | --- | --- | --- | --- | --- |
| contact-sheet | key | 5 / 1 / 0 | 5 / 1 / 0 | 4 / 2 / 0 | 4 / 2 / 0 |
| contact-sheet | history | 5 / 5 / 0 | 7 / 3 / 0 | 7 / 3 / 0 | 7 / 3 / 0 |
| fieldnotes | key | 5 / 1 / 0 | 5 / 1 / 0 | 5 / 1 / 0 | 5 / 1 / 0 |
| fieldnotes | history | 5 / 5 / 0 | 7 / 3 / 0 | 6 / 4 / 0 | 6 / 4 / 0 |
| focus-ring | key | 5 / 1 / 0 | 5 / 1 / 0 | 5 / 1 / 0 | 5 / 1 / 0 |
| focus-ring | history | 4 / 6 / 0 | 6 / 4 / 0 | 5 / 5 / 0 | 5 / 5 / 0 |
| orbit-racer | key | 5 / 1 / 0 | 5 / 1 / 0 | 5 / 1 / 0 | 4 / 2 / 0 |
| orbit-racer | history | 5 / 5 / 0 | 7 / 3 / 0 | 6 / 4 / 0 | 6 / 4 / 0 |
| parsecraft | key | 6 / 1 / 0 | 6 / 1 / 0 | 4 / 3 / 0 | 4 / 3 / 0 |
| parsecraft | history | 4 / 5 / 0 | 6 / 3 / 0 | 6 / 3 / 0 | 6 / 3 / 0 |
| platform-board | key | 3 / 3 / 0 | 3 / 3 / 0 | 3 / 3 / 0 | 3 / 3 / 0 |
| platform-board | history | 4 / 6 / 0 | 6 / 4 / 0 | 6 / 4 / 0 | 6 / 4 / 0 |
| rainbarrel | key | 7 / 0 / 0 | 7 / 0 / 0 | 7 / 0 / 0 | 7 / 0 / 0 |
| rainbarrel | history | 3 / 6 / 0 | 5 / 4 / 0 | 6 / 3 / 0 | 6 / 3 / 0 |
| soundstage | key | 6 / 1 / 0 | 6 / 1 / 0 | 6 / 1 / 0 | 6 / 1 / 0 |
| soundstage | history | 2 / 7 / 0 | 4 / 5 / 0 | 4 / 5 / 0 | 4 / 5 / 0 |

For the original [M18 word results](../memory_qualification/requests.jsonl)
the correct and missed columns were identical. Add one wrong history
quote each for fieldnotes and focus-ring, plus one wrong key and one
wrong history quote for rainbarrel, in each word arm. The offline
comparison checks every original correct source by question ID.

## Shipped behavior

The replay below uses the CLI after the two model deferrals. No candidate
policy participated. Each row gives **correct / missed / wrong**.
Both local models delivered the same sources on every case. Suggestions
can differ. See [the record per project](shipped.jsonl) for exact delivered
keys, proposed keys, outcomes and evidence bytes.

| Set and project | Source | Words | Aliases | Nomic auto | MiniLM auto |
| --- | --- | --- | --- | --- | --- |
| M18 contact-sheet | key | 5 / 1 / 0 | 5 / 1 / 0 | 3 / 3 / 0 | 3 / 3 / 0 |
| M18 contact-sheet | history | 5 / 5 / 0 | 7 / 3 / 0 | 6 / 4 / 0 | 6 / 4 / 0 |
| M18 fieldnotes | key | 5 / 1 / 0 | 5 / 1 / 0 | 4 / 2 / 0 | 4 / 2 / 0 |
| M18 fieldnotes | history | 5 / 5 / 0 | 7 / 3 / 0 | 5 / 5 / 0 | 5 / 5 / 0 |
| M18 focus-ring | key | 5 / 1 / 0 | 5 / 1 / 0 | 5 / 1 / 0 | 5 / 1 / 0 |
| M18 focus-ring | history | 4 / 6 / 0 | 6 / 4 / 0 | 3 / 7 / 0 | 3 / 7 / 0 |
| M18 orbit-racer | key | 5 / 1 / 0 | 5 / 1 / 0 | 3 / 3 / 0 | 3 / 3 / 0 |
| M18 orbit-racer | history | 5 / 5 / 0 | 7 / 3 / 0 | 4 / 6 / 0 | 4 / 6 / 0 |
| M18 parsecraft | key | 6 / 1 / 0 | 6 / 1 / 0 | 4 / 3 / 0 | 4 / 3 / 0 |
| M18 parsecraft | history | 4 / 5 / 0 | 6 / 3 / 0 | 4 / 5 / 0 | 4 / 5 / 0 |
| M18 platform-board | key | 3 / 3 / 0 | 3 / 3 / 0 | 3 / 3 / 0 | 3 / 3 / 0 |
| M18 platform-board | history | 4 / 6 / 0 | 6 / 4 / 0 | 6 / 4 / 0 | 6 / 4 / 0 |
| M18 rainbarrel | key | 7 / 0 / 0 | 7 / 0 / 0 | 5 / 2 / 0 | 5 / 2 / 0 |
| M18 rainbarrel | history | 3 / 6 / 0 | 5 / 4 / 0 | 3 / 6 / 0 | 3 / 6 / 0 |
| M18 soundstage | key | 6 / 1 / 0 | 6 / 1 / 0 | 4 / 3 / 0 | 4 / 3 / 0 |
| M18 soundstage | history | 2 / 7 / 0 | 4 / 5 / 0 | 4 / 5 / 0 | 4 / 5 / 0 |
| Fresh calendar-bridge | key | 6 / 1 / 0 | 6 / 1 / 0 | 4 / 3 / 0 | 4 / 3 / 0 |
| Fresh calendar-bridge | history | 6 / 5 / 0 | 7 / 4 / 0 | 3 / 8 / 0 | 3 / 8 / 0 |
| Fresh kiln-control | key | 7 / 0 / 0 | 7 / 0 / 0 | 3 / 4 / 0 | 3 / 4 / 0 |
| Fresh kiln-control | history | 5 / 6 / 0 | 7 / 4 / 0 | 5 / 6 / 0 | 5 / 6 / 0 |
| Fresh parcel-sorter | key | 5 / 3 / 0 | 5 / 3 / 0 | 4 / 4 / 0 | 4 / 4 / 0 |
| Fresh parcel-sorter | history | 6 / 4 / 0 | 8 / 2 / 0 | 3 / 7 / 0 | 3 / 7 / 0 |
| Fresh pixel-font | key | 5 / 2 / 0 | 5 / 2 / 0 | 1 / 6 / 0 | 1 / 6 / 0 |
| Fresh pixel-font | history | 6 / 5 / 0 | 8 / 3 / 0 | 5 / 6 / 0 | 5 / 6 / 0 |
| Fresh seedbank | key | 6 / 1 / 0 | 6 / 1 / 0 | 3 / 4 / 0 | 3 / 4 / 0 |
| Fresh seedbank | history | 6 / 5 / 0 | 8 / 3 / 0 | 5 / 6 / 0 | 5 / 6 / 0 |
| Fresh stage-lighting | key | 4 / 3 / 0 | 4 / 3 / 0 | 1 / 6 / 0 | 1 / 6 / 0 |
| Fresh stage-lighting | history | 6 / 5 / 0 | 8 / 3 / 0 | 3 / 8 / 0 | 3 / 8 / 0 |
| Fresh trail-counter | key | 6 / 1 / 0 | 6 / 1 / 0 | 3 / 4 / 0 | 3 / 4 / 0 |
| Fresh trail-counter | history | 2 / 9 / 0 | 4 / 7 / 0 | 2 / 9 / 0 | 2 / 9 / 0 |
| Fresh venue-seating | key | 7 / 0 / 0 | 7 / 0 / 0 | 4 / 3 / 0 | 4 / 3 / 0 |
| Fresh venue-seating | history | 5 / 6 / 0 | 7 / 4 / 0 | 5 / 6 / 0 | 5 / 6 / 0 |
