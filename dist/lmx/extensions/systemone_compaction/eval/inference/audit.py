"""Independent checks on the posted measurements. Never runs a model."""

import argparse
import hashlib
import json
import math
from collections import Counter, defaultdict
from pathlib import Path

import report

# Per million tokens from Lemieux's matching OpenAI comparison catalog
# at collection. The tuple order is uncached, cache read, cache write, output.
PRICES = {
    "openai_codex:gpt-6-luna": (0.10, 0.01, 0.125, 0.50),
    "openai_codex:gpt-6.1-terra": (1.0, 0.05, 1.25, 5.0),
    "openai_codex:gpt-6.2-sol": (2.0, 0.10, 2.50, 10.0),
    "jev": (0.042, 0, 0, 0),
}


def signature(rows):
    data = "".join(f"{r['tag']}\t{r['case']}\t{r['variant']}\t{r['arm']}\n" for r in rows)
    return hashlib.sha256(data.encode("utf8")).hexdigest()


def check_plan(rows, plan):
    # Compare with the runner's dry-run schedules, independent of outcome.
    # Treat the arguments as data. Never execute anything from the manifest.
    by_run = defaultdict(list)
    restarts = {name: (tag, tail) for (name, tag), tail in report.RESTARTS.items()}
    for row in rows:
        by_run[row["run"]].append(row)
    for block in report.unique(plan, ["run"]).values():
        run = block["run"]
        observed = by_run[run]
        name = run
        visited = set()
        while name in restarts:
            tag, tail = restarts[name]
            resumed = by_run[tail]
            if (name in visited or not observed or observed[-1].get("excluded") != "missing usage"
                    or not resumed or observed[-1]["tag"] != tag or resumed[0]["tag"] != tag):
                raise ValueError(f"Invalid restart boundary in {name}")
            observed = observed[:-1] + resumed
            visited.add(name)
            name = tail
        args = block["arguments"].split()
        if len(observed) != int(block["rows"]) or signature(observed) != block["sha256"]:
            raise ValueError(f"Missing or unexpected trials in {run}")
        mid = args[args.index("--model") + 1]
        scorer = args[args.index("--scorer") + 1]
        allowed = {mid}
        fixed = {}
        if "--tier-models" in args:
            low, high = args[args.index("--tier-models") + 1].split(",")
            fixed = dict(tier_low=low, tier_mid=mid, tier_high=high)
            allowed = set(fixed.values())
        for r in observed:
            models = {fixed[r["arm"]]} if r["arm"] in fixed else allowed
            if r["scorer"] != scorer or r["model"] not in models:
                raise ValueError(f"Unexpected model in {run}/{r['tag']}")


def check_price(row, model, prefix, calls):
    rates = PRICES[model]
    amounts = [int(row[prefix + col]) for col in ("in", "read", "write", "out")]
    micros = math.fsum(value * rate for value, rate in zip(amounts, rates))
    observed = float(row[prefix + "usd"]) * 1e6
    # Codex rounds each completion to a microdollar before aggregation.
    tolerance = 1e-6 + (0 if model == "jev" else 0.5 * calls)
    if min(amounts) < 0 or not math.isclose(micros, observed, abs_tol=tolerance, rel_tol=0):
        raise ValueError(f"Check {model} {prefix} usage for {row['run']}/{row['case']}")


def checked_answers(answers=None):
    if answers is None:
        answers = json.loads(Path(__file__).with_name("spellings.json").read_text(encoding="utf8"))
    for digest, text in answers.items():
        if hashlib.sha256(text.encode("utf8")).hexdigest() != digest:
            raise ValueError("Unexpected text for a known answer digest")
    return answers


def check_replacements(rows, expected=27 + len(report.RESTARTS)):
    # Interrupted requests restarted at the same tag. The inactive
    # control was rerun alone, so its tags changed with the order.
    keys = ["run", "case", "variant", "kind", "model", "scorer", "arm"]
    replacements = []
    originals = []
    resumed = {(tail, tag) for (_, tag), tail in report.RESTARTS.items()}
    for r in rows:
        key = r["run"], r["tag"]
        if r.get("excluded"):
            if key in report.RESTARTS and r["excluded"] == "missing usage":
                run = report.RESTARTS[key]
            elif r["run"] == "catalog-probe" and r["excluded"] == "inactive control":
                run = "catalog-wide"
            else:
                raise ValueError(f"Unaccounted exclusion {r['run']}/{r['tag']}")
            originals.append(dict(r, run=run))
        if r["run"] == "catalog-wide" or key in resumed:
            replacements.append(r)
    old = report.unique(originals, keys)
    new = report.unique(replacements, keys)
    if len(old) != expected or old.keys() != new.keys():
        raise ValueError("Excluded trials and replacements must match exactly")


def check_trials(rows):
    spellings = checked_answers()
    matched = set()
    for r in rows:
        where = f"{r['run']}/{r['tag']}"
        if r["scorer"] == "jev":
            check_price(r, "jev", "decision_", len(r["stages"]))
        if r["model"].startswith("openai_codex:") and r["complete"] == "1":
            check_price(r, r["model"], "", int(r["requests"]))
            if r.get("warmup_usd") is not None:
                check_price(r, r["model"], "warmup_", int(r["warmup_requests"]))
        if r.get("partial_usd") is not None:
            if r["complete"] == "1" or r["usd"] is not None:
                raise ValueError(f"Partial charge on a priced session {where}")
            check_price(dict(r, usd=r["partial_usd"]), r["model"], "", int(r["requests"]))
        if r["kind"] == "history" and "warmup_requests" not in r:
            raise ValueError(f"Missing history detail {where}")
        if r["kind"] in ("corpus", "workflow") or r["run"].startswith("ci-"):
            report.corpus_metrics([r])
        if r["kind"] == "workflow":
            report.directory_metrics([r])
        elif r.get("direct", "0") != r.get("answered", "0"):
            raise ValueError(f"Unexplained direct answer {where}")
        if r["arm"] in ("rules", "cascade", "extract", "narrow", "verify") and "method" not in r:
            raise ValueError(f"Missing typed detail {where}")
        if r.get("answered") == "1" and (r["qualified"] != "1" or r["requests"] != "0"):
            raise ValueError(f"Invalid direct answer {where}")
        if r["arm"] in ("recheck", "review_gate") and r.get("reconsider") is not None:
            report.review_metrics([r])
            if r["arm"] == "review_gate":
                votes = [float(r[k]) for k in ("entity", "values")]
                if len(r["stages"]) != 1 or (min(votes) < 0.8) != (r["reconsider"] == "1"):
                    raise ValueError(f"Inconsistent review outcome {where}")
            elif r["stages"] or r["reconsider"] != "1":
                raise ValueError(f"Missing forced recheck {where}")
        if r["kind"] == "corpus" and r["facts"] is None and r["exact"] == "0":
            if r["answer_sha256"] not in spellings or r["sources"] != "1":
                raise ValueError(f"Unexplained old spelling {where}")
            matched.add(r["answer_sha256"])
        if len(r["stages"]) > 14 or int(r["requests"]) > int(r["request_cap"] or 5):
            raise ValueError(f"Cap exceeded {where}")
    if matched != set(spellings):
        raise ValueError("Missing development trials for spelling audit")


def check_fields(records):
    for r in records:
        if r["model"].startswith("openai_codex:"):
            check_price(r, r["model"], "", 1)
        if r["check_ms"] is not None:
            check_price(r, "jev", "check_", 1)
        if r["fallback_ms"] is not None:
            check_price(r, r["fallback_model"], "fallback_", 1)
        if r["confirmed"] and not r["qualified"]:
            raise ValueError("Unchecked field accepted")
        for f in r["fields"]:
            if f["outcome"] in ("span", "absent") and f["correct"] != f["exact"]:
                raise ValueError(f"Incorrect accepted field count {r['run']}/{r['case']}")


def usage(sessions, records):
    """Inventory actual attempts, including exclusions, without charging hypothetical replays."""
    tokens = ("in", "read", "write", "out")
    totals = defaultdict(lambda: dict.fromkeys(("calls", *tokens, "unpriced"), 0))
    costs = defaultdict(list)

    def add(model, row, calls=1, prefix=""):
        if not calls:
            return
        counts = totals[model]
        counts["calls"] += calls
        for key in tokens:
            counts[key] += int(row.get(prefix + key) or 0)
        # Local endpoints may report zero cost. We have no tariff for them.
        price = row.get(prefix + "usd") if model in PRICES else None
        if price is None:
            counts["unpriced"] += calls
            if not prefix and model in PRICES and row.get("partial_usd") is not None:
                costs[model].append(float(row["partial_usd"]))
        else:
            costs[model].append(float(price))

    for row in sessions:
        add(row["model"], row, int(row["requests"]))
        add(row["model"], row, int(row.get("warmup_requests", 0)), "warmup_")
        add(row["scorer"], row, len(row["stages"]), "decision_")
        if row.get("method") in report.RATES:
            add(row["method"], {"in": row["input_tokens"], "out": row["output_tokens"]})
    for row in records:
        add(row["model"], row)
        if row["check_ms"] is not None:
            add("jev", row, prefix="check_")
        if row["fallback_ms"] is not None:
            add(row["fallback_model"], row, prefix="fallback_")
    return {k: dict(v, known_USD=math.fsum(costs[k]) if costs[k] else None)
            for k, v in sorted(totals.items())}


def audit(root):
    sessions = list(report.trials(root))
    records = list(report.field_records(root))
    if not sessions or not records:
        raise ValueError("No measurements")
    plan = list(report.read(Path(__file__).parent, "plan"))
    if not plan:
        raise ValueError("Empty schedule")
    check_plan(sessions, plan)
    check_replacements(sessions)
    check_trials(sessions)
    check_fields(records)
    exclusions = Counter(r["excluded"] for r in sessions if r.get("excluded"))
    print(f"Checked {len(sessions)} session rows, {len(records)} field records "
          f"and {len(plan)} scheduled blocks")
    for cause, count in sorted(exclusions.items()):
        print(f"Retained {count} rows with {cause}, excluded from completed pairs")
    report.print_table(dict(route=k, **v) for k, v in usage(sessions, records).items())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=Path(__file__).with_name("results"))
    audit(parser.parse_args().data)
