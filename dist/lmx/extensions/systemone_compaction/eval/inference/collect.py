"""Export only measurement columns from private trial JSONL to reviewable CSV."""

import argparse
import csv
import json
import re
from pathlib import Path


def records(folder):
    for path in sorted(folder.glob("*.jsonl")):
        if not re.fullmatch("[a-z0-9-]+", path.stem):
            raise ValueError(f"Invalid run name {path.name}")
        with path.open(encoding="utf8") as source:
            for line in source:
                yield path.stem, json.loads(line)


def cols(row, keys, prefix=""):
    return {prefix + k: row.get(k) for k in keys.split()}


def usage(row, prefix):
    cost = row.get("cost_usd")
    return {
        prefix + "in": row.get("input_tokens"),
        prefix + "out": row.get("output_tokens"),
        prefix + "read": row.get("cache_read_tokens", 0),
        prefix + "write": row.get("cache_write_tokens", 0),
        prefix + "usd": None if cost is None else round(cost, 12),
    }


def joined(values):
    return "|".join(str(v) if v is not None else "_" for v in values)


def trial(run, r):
    # Some early development runs preceded the column rename.
    decisions = r.get("decision_usage", r.get("sdk"))
    row = dict(
        run=run,
        **cols(r, "tag case variant kind model scorer arm request_cap complete status pass"),
        **cols(r, "failure http_status"),
        **cols(r, "ms first_ms requests bytes tool_errors max_wave planned recovery_reads"),
        direct=r.get("direct", (r.get("typed") or {}).get("answered", 0)),
        tools=joined(r["tools"]),
        effort=joined(r["effort"]),
        **usage(r["main"], ""),
        **usage(decisions, "decision_"),
        decisions=joined(f"{stage}:{status}:{ms}" for stage, status, ms in r["decisions"]),
        **cols(r, "initial_hit required exposed unneeded compressed omitted critical_omission"),
        **cols(r, "shadow_views shadow_hit shadow_missing answer_sha256"),
    )
    # An interrupted request may have no usage record. Zero would imply
    # a known price even though the provider may have received the request.
    row["partial_usd"] = None
    if not r["complete"]:
        if row["usd"]:
            row["partial_usd"] = row["usd"]
        row["usd"] = None
    # All seven files were already read in the scripted history. Early
    # rows counted repeats within the final prompt only.
    if r["kind"] == "history":
        row["recovery_reads"] = r["tools"].count("read")
    return row


def details(run, r):
    key = {"run": run, "tag": r["tag"]}
    if review := r.get("review"):
        yield "review", dict(**key, **cols(review, "initial_pass reconsider entity values"))
    if catalog := r.get("catalog"):
        yield "catalog", dict(**key, **cols(catalog, "search empty enable ever"))
    if h := r.get("history"):
        yield "history", dict(
            **key, **cols(h, "outcome latency_ms saved_estimate potential warmup_requests"),
            keep=joined(h.get("keep", [])), **usage(h["warmup"], "warmup_")
        )
    if t := r.get("typed"):
        yield "typed", dict(
            **key, **cols(t, "method source_bytes candidate_bytes input_tokens output_tokens"),
            **cols(t, "latency_ms raw_correct qualified correct answered")
        )
    if c := r.get("corpus"):
        yield "corpus", dict(
            **key, exact=c.get("exact", c["facts"]),
            facts=c.get("facts") if "exact" in c else None,
            **cols(c, "sources required seen")
        )


def extraction(run, r):
    key = dict(run=run, **cols(r, "case model"))
    check = r.get("check") or {}
    fallback = r.get("fallback") or {}
    if fallback and fallback["case"] != r["case"]:
        raise ValueError(f"Mismatched fallback {key}")
    yield "records", dict(
        **key, **cols(r, "ms total_ms fallback_model"),
        **usage(r.get("usage", r), ""),
        check_ms=check.get("ms"), **usage(check, "check_"),
        fallback_ms=fallback.get("ms"), **usage(fallback.get("usage", {}), "fallback_")
    )
    final = {v["key"]: v for v in fallback.get("fields", [])}
    for field in r["fields"]:
        other = final[field["key"]] if fallback else {}
        yield "fields", dict(
            **key, **cols(field, "key type present exact outcome correct confidence p_null vote"),
            fallback_exact=other.get("exact")
        )


def export(source, target):
    target.mkdir(parents=True, exist_ok=True)
    tables = {}
    for run, r in records(source / "review"):
        tables.setdefault("trials", []).append(trial(run, r))
        for name, row in details(run, r):
            tables.setdefault(name, []).append(row)
    for run, r in records(source / "fields"):
        for name, row in extraction(run, r):
            tables.setdefault(name, []).append(row)

    if not tables:
        raise ValueError("No inputs found in review/ or fields/")
    for name, rows in tables.items():
        with (target / (name + ".csv")).open("x", encoding="utf8", newline="") as dest:
            out = csv.DictWriter(dest, fieldnames=rows[0], lineterminator="\n")
            out.writeheader()
            for row in rows:
                out.writerow({k: int(v) if isinstance(v, bool) else v for k, v in row.items()})
        print(f"{name} {len(rows)}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="Directory containing review/ and fields/")
    parser.add_argument("target", type=Path, help="Fresh CSV directory")
    args = parser.parse_args()
    export(args.source, args.target)
