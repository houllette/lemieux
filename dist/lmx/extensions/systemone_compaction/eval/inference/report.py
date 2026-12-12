"""Recompute costs, verified outcomes and paired uncertainty from the checked-in CSVs."""

import argparse
import csv
import hashlib
import itertools
import json
import math
import random
import statistics as stats
from collections import Counter, defaultdict
from fnmatch import fnmatchcase
from functools import lru_cache
from pathlib import Path

# These are *what-if* prices, in USD per million local input tokens.
# No conversion of local runtime to a cloud latency is justified.
RATES = {"clairic-flash": 0.10, "clairic": 0.24}
RESTARTS = {
    ("cadence-luna-7", "132927"): "cadence-luna-7-b",
    ("cadence-sol-2", "133831"): "cadence-sol-2-b",
    ("cadence-sol-2-b", "133836"): "cadence-sol-2-c",
    ("cadence-sol-2-c", "133836"): "cadence-sol-2-d",
    ("cadence-sol-4", "133867"): "cadence-sol-4-b",
    ("cadence-sol-6", "133913"): "cadence-sol-6-b",
    ("cadence-sol-7", "133921"): "cadence-sol-7-b",
    ("cadence-sol-8", "133945"): "cadence-sol-8-b",
    ("dense-sol-1", "139016"): "dense-sol-1-b",
    ("dense-sol-10", "139185"): "dense-sol-10-b",
    ("dense-sol-10-b", "139193"): "dense-sol-10-c",
    ("dense-sol-10-c", "139198"): "dense-sol-10-d",
    ("dense-sol-12", "139223"): "dense-sol-12-b",
    ("dense-sol-12-b", "139225"): "dense-sol-12-c",
    ("dense-sol-3", "139054"): "dense-sol-3-b",
    ("dense-sol-4", "139062"): "dense-sol-4-b",
    ("dense-sol-9", "139179"): "dense-sol-9-b",
    ("history-terra", "15213"): "history-terra-b",
}


def first_attempts(rows):
    # Keep the interruption, including its elapsed time and unknown cost.
    # Drop only its replacement. The rest of the resumed block ran once.
    resumed = {(tail, tag) for (_, tag), tail in RESTARTS.items()}
    for row in rows:
        key = (row["run"], row["tag"])
        if key in resumed:
            continue
        if key in RESTARTS and row.get("excluded") == "missing usage":
            yield dict(row, excluded=None)
        else:
            yield row


def read(root, name):
    with (root / (name + ".csv")).open(encoding="utf8", newline="") as f:
        for row in csv.DictReader(f):
            yield {k: (None if v == "" else v) for k, v in row.items()}


def unique(rows, keys):
    result = {}
    for r in rows:
        key = tuple(r[k] for k in keys)
        if key in result:
            raise ValueError(f"Duplicate {keys}: {key}")
        result[key] = r
    return result


def plus(*amounts):
    if None not in amounts:
        return math.fsum(float(x) for x in amounts)


def charge(row):
    # Include costs even on failed answers, denied tools and recoveries.
    # History bills prior warmup calls. Local generation and scoring have
    # no authoritative price, even when the transport charged nothing.
    if row["model"].startswith("ollama:") or row["complete"] != "1":
        return None
    if row.get("decisions") and row["scorer"] != "jev":
        return None
    main = 0 if row["kind"] == "selection" else row["usd"]
    method = row.get("method")
    extraction = 0
    if method and method != "rules":
        if method not in RATES or not int(row["input_tokens"]):
            return None
        extraction = int(row["input_tokens"]) * RATES[method] / 1e6
    return plus(main, row["decision_usd"], row.get("warmup_usd", 0), extraction)


def trials(root):
    keys = ["run", "tag"]
    rows = unique(read(root, "trials"), keys)
    for name in ["history", "corpus", "typed", "catalog", "review"]:
        if not (root / (name + ".csv")).exists():
            continue
        for key, detail in unique(read(root, name), keys).items():
            # History and typed fields do not overwrite the main usage.
            row = rows[key]
            if name == "corpus":
                detail["sources_required"] = detail.pop("required")
            row.update(detail)

    for r in rows.values():
        if r["complete"] != "1":
            r["excluded"] = "missing usage"
        elif r["run"] == "catalog-probe" and r["arm"] == "wide" and not r["decisions"]:
            r["excluded"] = "inactive control"
        if r["pass"] == "1" and r["status"] != "stop":
            raise ValueError(f"Invalid success at {r['tag']}")
        r["charge"] = charge(r)
        r["stages"] = (r["decisions"] or "").split("|") if r["decisions"] else []
        if r["kind"] == "selection" and (int(r["requests"]) or r["pass"] != r["initial_hit"]):
            raise ValueError("A selection probe must be scored on initial exposure alone")
        if r["arm"] == "shadow" and int(r["omitted"]) + int(r["compressed"]):
            raise ValueError("Shadow applied a view")
        if r["arm"] in ("baseline", "fixed", "deterministic", "stub", "index", "lexical") and r["stages"]:
            raise ValueError("Unexpected extra model in control")
        yield r


def p95(values):
    return sorted(values)[math.ceil(len(values) * 0.95) - 1]


def total(rows, key):
    return sum(int(r[key]) for r in rows)


def stage_ms(row):
    return sum(int(d.rsplit(":", 1)[1]) for d in row["stages"])


def metrics(rows):
    success = total(rows, "pass")
    amount = plus(*(r["charge"] for r in rows))
    elapsed = [int(r["ms"]) for r in rows]
    decision_ms = sum(map(stage_ms, rows))
    return {
        "pass": f"{success}/{len(rows)}",
        "generations": total(rows, "requests") + sum(int(r.get("warmup_requests", 0)) for r in rows),
        "decisions": sum(len(r["stages"]) for r in rows),
        "decision_ms": decision_ms,
        "decision_share": decision_ms / sum(elapsed) if sum(elapsed) else None,
        "extracts": sum(r.get("method") not in (None, "rules") for r in rows),
        "uncached": total(rows, "in") + sum(int(r.get("warmup_in", 0)) for r in rows),
        "cached": total(rows, "read") + sum(int(r.get("warmup_read", 0)) for r in rows),
        "written": total(rows, "write") + sum(int(r.get("warmup_write", 0)) for r in rows),
        "output": total(rows, "out") + sum(int(r.get("warmup_out", 0)) for r in rows),
        "decision_in": total(rows, "decision_in"),
        "extract_in": sum(int(r.get("input_tokens", 0)) for r in rows),
        "USD": amount,
        "USD/pass": amount / success if success and amount is not None else None,
        "p50": stats.median(elapsed),
        "p95": p95(elapsed),
        "first": stats.median(int(r["first_ms"]) for r in rows),
        "critical": total(rows, "critical_omission"),
        "recoveries": total(rows, "recovery_reads"),
    }


def attempt_metrics(rows):
    """Charge all attempts. Each original task contributes one elapsed time."""
    previous = {(tail, key[1]): key for key, tail in RESTARTS.items()}
    pending = unique((r for r in rows if r.get("excluded")), ["run", "tag"])
    finished = [r for r in rows if not r.get("excluded")]
    durations = []
    first = extra = 0
    for row in finished:
        key = row["run"], row["tag"]
        elapsed = int(row["ms"])
        while key in previous:
            key = previous[key]
            row = pending.pop(key, None)
            if row is None:
                raise ValueError("Include all attempts from the same block")
            extra += int(row["ms"])
            elapsed += int(row["ms"])
        durations.append(elapsed)
        first += int(row["pass"])
    if pending:
        raise ValueError("Include the completed restart for every interruption")
    counts = metrics(rows)
    return {
        "first": f"{first}/{len(finished)}", "final": f"{total(finished, 'pass')}/{len(finished)}",
        "interruptions": len(rows) - len(finished), "extra_ms": extra,
        "generations": counts["generations"], "decisions": counts["decisions"],
        "USD/pass": counts["USD/pass"] if len(rows) == len(finished) else None,
        "p50": stats.median(durations), "p95": p95(durations),
    }


def traffic(rows, mix):
    """Expected outcome at a different mix of log, catalog and short tasks."""
    groups = defaultdict(list)
    for row in rows:
        groups[row["kind"]].append(row)
    kinds = ("logs", "mcp", "short")
    if min(mix) < 0 or not sum(mix) or groups.keys() - set(kinds):
        raise ValueError("Use nonnegative weights and only logs, mcp and short sessions")
    selected = [(groups[k], w) for k, w in zip(kinds, mix) if w]
    if any(not g for g, _ in selected):
        raise ValueError("Every arm needs observations for each positively weighted class")
    # Use integer ranks. Replicating each row weight times could allocate
    # arbitrarily large lists. Percentiles of the pooled distribution also
    # differ from averaging each class's percentile.
    scale = math.lcm(*(len(g) for g, _ in selected))
    sample = [(r, w * scale // len(g)) for g, w in selected for r in g]
    times = sorted((int(r["ms"]), w) for r, w in sample)
    n = scale * sum(mix)

    def ordered(rank):
        for ms, w in times:
            rank -= w
            if rank <= 0:
                return ms

    passed = sum(w * int(r["pass"]) for r, w in sample)
    cost = plus(*(None if r["charge"] is None else w * r["charge"] for r, w in sample))
    return {
        "verified": passed / n,
        "USD/pass": cost / passed if passed and cost is not None else None,
        "p50": (ordered((n + 1) // 2) + ordered(n // 2 + 1)) / 2,
        "p95": ordered((95 * n + 99) // 100),
    }


def decision_metrics(rows):
    # Hold provider replies, model choices, tools, retries and local
    # bookkeeping fixed. This removes only measured serial decision calls.
    direct = [max(0, int(r["ms"]) - stage_ms(r)) for r in rows]
    effort = [(r.get("effort") or "").split("|") for r in rows]
    costs = plus(*(r["charge"] for r in rows))
    extra = plus(*(r["decision_usd"] for r in rows))
    passes = total(rows, "pass")
    calls = [s.split(":", 2) for r in rows for s in r["stages"]]
    stages = Counter(name for name, _, _ in calls)
    return {
        "high": sum(e.count("high") for e in effort),
        "low": sum(e.count("low") for e in effort),
        **{key: stages[key] for key in ("screen", "discovery", "route", "intent", "review", "evidence")},
        "at_limit": sum(len(r["stages"]) == 14 for r in rows),
        "failed": sum(status == "failed" for _, status, _ in calls),
        "decision_USD": extra,
        "decision_ms": sum(map(stage_ms, rows)),
        "free_USD/pass": (costs - extra) / passes if passes and None not in (costs, extra) else None,
        "instant_p50": stats.median(direct), "instant_p95": p95(direct),
    }


def tier_metrics(rows):
    models = {"openai_codex:gpt-6-luna": "luna", "openai_codex:gpt-6.1-terra": "terra",
              "openai_codex:gpt-6.2-sol": "sol"}
    if any(r["model"] not in models or not r["arm"].startswith("tier_") for r in rows):
        raise ValueError("Expected the three-model routing study")
    selected = Counter(models[r["model"]] for r in rows)
    stages = {"simple", "exception", "hard", "tier", "profile"}
    elapsed, preflight, failed = [], 0, 0
    for r in rows:
        calls = [s.split(":") for s in r["stages"] if s.split(":")[0] in stages]
        preflight += len(calls)
        failed += sum(result == "failed" for _, result, _ in calls)
        elapsed.append(sum(int(ms) for _, _, ms in calls))
    return {
        "verified": total(rows, "pass"), "tasks": len(rows),
        **{k: selected[k] for k in models.values()},
        "preflight": preflight, "failed": failed, "preflight_p50": stats.median(elapsed),
        "subsequent": sum(len(r["stages"]) for r in rows) - preflight,
    }


def catalog_metrics(rows):
    positive = [r for r in rows if int(r["required"])]
    negative = [r for r in rows if not int(r["required"])]
    failed = [r for r in rows if any(":failed:" in d for d in r["stages"])]

    def fraction(group, key):
        if group and all(r.get(key) is not None for r in group):
            return f"{total(group, key)}/{len(group)}"

    return {
        "initial_positive": fraction(positive, "initial_hit"),
        "initial_negative": fraction(negative, "initial_hit"),
        "failed": len(failed),
        "valid_hits": total(rows, "initial_hit") - total(failed, "initial_hit"),
        "exposed": total(rows, "exposed"),
        "unneeded": total(rows, "unneeded"),
        "search": total(rows, "search") if all("search" in r for r in rows) else None,
        "empty": total(rows, "empty") if all("empty" in r for r in rows) else None,
        "enable": total(rows, "enable") if all("enable" in r for r in rows) else None,
        "ever_positive": fraction(positive, "ever"),
        "positive": fraction(positive, "pass"),
        "negative": fraction(negative, "pass"),
    }


def corpus_metrics(rows):
    def retrieved(r):
        return int(r["seen"]) == int(r["sources_required"])

    if any(r["pass"] == "1" and not (r["exact"] == r["sources"] == "1" and retrieved(r))
           for r in rows):
        raise ValueError("Passed investigation is missing evidence")
    return {
        "tasks": len(rows), "exact": total(rows, "exact"), "sources": total(rows, "sources"),
        "facts": total(rows, "facts") if all(r["facts"] is not None for r in rows) else None,
        "retrieved": sum(map(retrieved, rows)), "verified": total(rows, "pass")
    }


def typed_metrics(rows):
    direct = [r for r in rows if r["answered"] == "1"]
    return {
        "tasks": len(rows),
        "rules": sum(r["method"] == "rules" for r in rows),
        "extracts": sum(r["method"] != "rules" for r in rows),
        "qualified": total(rows, "qualified"),
        "direct": len(direct),
        "wrong": len(direct) - total(direct, "correct"),
        "fallback": sum(int(r["requests"]) > 0 for r in rows),
    }


@lru_cache(maxsize=1)
def fenced_answers():
    # Only reference data, independently checked against workflow.exs.
    # Reconstruct a single common presentation. Permit citation order
    # to vary exactly as in the original grade. Do not parse model text.
    path = Path(__file__).with_name("directory_keys.json")
    keys = json.loads(path.read_text(encoding="utf8"))
    table = {}
    for name, ref in keys.items():
        digests = set()
        for citations in itertools.permutations(ref["sources"]):
            value = json.dumps({"answer": ref["answer"], "sources": citations}, indent=2)
            body = "```json\n" + value + "\n```"
            digests.add(hashlib.sha256(body.encode("utf8")).hexdigest())
        table[name] = (digests, {"read", *ref["tools"]}, len(ref["sources"]))
    return table


def fence_only(r):
    if r["status"] != "stop" or r["pass"] == "1" or r["case"] not in fenced_answers():
        return False
    digests, required, count = fenced_answers()[r["case"]]
    return (r["answer_sha256"] in digests and required.issubset((r["tools"] or "").split("|"))
            and int(r["seen"]) == int(r["sources_required"]) == count)


def directory_metrics(rows):
    conditional = {"lexical_join", "lexical_check", "tree_join", "checked_join", "lexical_ordered",
                   "ordered_join", "scored_join", "hybrid_join", "wide_ordered", "wide_terms",
                   "wide_parts", "wide_fill"}
    direct = [r for r in rows if r["direct"] == "1"]
    if any(r["planned"] != "1" or r["requests"] != "0" or r["arm"] not in conditional
           for r in direct):
        raise ValueError("Invalid direct directory answer")
    return {
        "tasks": len(rows), "initial": total(rows, "initial_hit"),
        "lookups": sum(name.startswith("ops__") for r in rows
                       for name in (r["tools"] or "").split("|")),
        "checks": sum(d.startswith("coverage:") for r in rows for d in r["stages"]),
        "assignments": sum(d.startswith("assignment:") for r in rows for d in r["stages"]),
        "service": sum(d.startswith("service:") for r in rows for d in r["stages"]),
        "role": sum(d.startswith("role:") for r in rows for d in r["stages"]),
        "direct": len(direct), "wrong": len(direct) - total(direct, "pass"),
        "escalated": sum(r["arm"] in conditional and int(r["requests"]) > 0 for r in rows),
        "fence_only": sum(map(fence_only, rows)) if all(r["variant"] == "3" for r in rows) else None,
        "verified": total(rows, "pass"),
    }


def review_metrics(rows):
    flagged = [r for r in rows if r["reconsider"] == "1"]
    unflagged = [r for r in rows if r["reconsider"] == "0"]
    if any(r["initial_pass"] != r["pass"] for r in unflagged):
        raise ValueError("An unchanged draft has different grades")
    return {
        "tasks": len(rows), "initial": total(rows, "initial_pass"),
        "reconsidered": len(flagged), "unnecessary": total(flagged, "initial_pass"),
        "missed": len(unflagged) - total(unflagged, "initial_pass"),
        "fixed": sum(r["initial_pass"] == "0" and r["pass"] == "1" for r in flagged),
        "lost": sum(r["initial_pass"] == "1" and r["pass"] == "0" for r in flagged),
        "final": total(rows, "pass"),
    }


def family(r):
    if r["kind"] == "workflow" and r["case"].startswith("cue_"):
        return "workflow", r["case"].rsplit("_", 1)[0]
    if r["kind"] == "corpus":
        return "corpus", r["case"].split("-", 1)[0]
    if r["kind"] == "patch":
        # metadata.cluster_id for the selected discovery-v1 tasks.
        groups = {"ini": "config-repair", "json": "config-repair", "makefile": "make-build",
                  "elixir": "elixir-project", "rename": "rename-consistency"}
        return "patch", groups[r["case"].split("-", 1)[0]]
    if r.get("run", "").startswith("ci-"):
        return "ci", "job-pair"
    return r["kind"], r["case"]


def ratios(pairs):
    # The denominator is successes over the entire resample, including
    # attempts where only one policy solved the task. Conditioning on
    # mutual success would make futile searches look cheap.
    def values(rows):
        times = [int(r["ms"]) for r in rows]
        success = total(rows, "pass")
        amount = plus(*(r.get("charge") for r in rows))
        cost = amount / success if amount is not None and success else None
        return cost, stats.median(times), p95(times)

    a, b = (values(side) for side in zip(*pairs))
    return [y / x if x and y is not None else None for x, y in zip(a, b)]


def matches(rows, control, candidate):
    keys = ["kind", "case", "variant", "model", "scorer"]
    if control.startswith("tier_") and candidate.startswith("tier_"):
        # In this experiment selection of the generator is the intervention.
        keys.remove("model")
    a, b = (unique((r for r in rows if r["arm"] == arm), keys) for arm in [control, candidate])
    if not a or a.keys() != b.keys():
        raise ValueError(f"Both arms must match exactly on {', '.join(keys)}")
    return [(ref, b[key]) for key, ref in a.items()]


def decision_limits(rows, control, candidate):
    pairs = matches(rows, control, candidate)
    groups = defaultdict(list)
    for a, b in pairs:
        if a["stages"] or a["model"] != b["model"]:
            raise ValueError("Use a control without decisions and the same generator on each task")
        groups[a["model"]].append((a, b))
    if not any(b["stages"] for _, b in pairs):
        raise ValueError("No decisions in the candidate arm")
    if len(groups) == 1:
        return [limits(next(iter(groups)), pairs)]
    return [limits("pooled", pairs)] + [limits(name, groups[name]) for name in sorted(groups)]


def limits(name, pairs):
    controls, candidates = zip(*pairs)
    times = [int(r["ms"]) for r in controls]
    work = [(int(r["ms"]) - stage_ms(r), len(r["stages"])) for r in candidates]
    if any(ms < 0 for ms, _ in work):
        raise ValueError("Decision time exceeds elapsed time")

    def allowance(statistic, num, den, strict=False):
        target = statistic(times) * num

        def meets(delay):
            # The task setting the percentile can change with the delay.
            t = statistic([ms + n * delay for ms, n in work]) * den
            return t < target if strict else t <= target

        # Beyond twice the largest control time, even one delayed call
        # contributing half of an even median would exceed its target.
        low, high = 0, 2 * max(times) + 1
        if not meets(low):
            return "infeasible"
        if meets(high):
            return "unbounded"
        while high - low > 1:
            middle = (low + high) // 2
            if meets(middle):
                low = middle
            else:
                high = middle
        return low

    base = plus(*(r["charge"] for r in controls))
    cost = plus(*(r["charge"] for r in candidates))
    fees = plus(*(r["decision_usd"] for r in candidates))
    tokens = total(candidates, "decision_in")
    ref, passed = total(controls, "pass"), total(candidates, "pass")

    def rate(fraction):
        if ref and passed and tokens and None not in (base, cost, fees):
            return (fraction * base * passed / ref - (cost - fees)) * 1e6 / tokens

    return {"model": name, "pairs": len(pairs), "calls": sum(n for _, n in work),
            "fee_share": fees / cost if cost and fees is not None else None,
            "rate_to_match": rate(1), "rate_to_gate": rate(0.8),
            "ms_to_match": allowance(stats.median, 1, 1),
            "ms_to_gate": allowance(stats.median, 17, 20),
            "ms_to_tail": allowance(p95, 11, 10, strict=True)}


def paired(rows, control, candidate):
    # A family contributes its mean difference, even across model swaps
    # or numeric variants. Independent resampling of individual sessions
    # would overstate precision. Missing matches are an error.
    classified = defaultdict(list)
    pairs = matches(rows, control, candidate)
    for ref, comparison in pairs:
        classified[family(ref)].append((ref, comparison))
    groups = list(classified.values())
    diffs = [[int(y["pass"]) - int(x["pass"]) for x, y in group] for group in groups]
    effects = [stats.mean(v) for v in diffs]
    rng = random.Random(367)
    n = len(effects)
    sample = []
    draws = [[], [], []]
    for _ in range(10000):
        indices = rng.choices(range(n), k=n)
        sample.append(stats.mean(effects[i] for i in indices))
        observed = ratios(pair for i in indices for pair in groups[i])
        for bucket, value in zip(draws, observed):
            if value is not None:
                bucket.append(value)
    sample.sort()
    # A point mass at zero from resampling ties is not evidence of
    # equivalence. Give a separate exact upper limit on losing a family
    # when none lost. Assumes independent representative families.
    wins = sum(v.count(1) for v in diffs)
    losses = sum(v.count(-1) for v in diffs)
    result = {
        "pairs": len(pairs), "families": n, "wins": wins, "losses": losses,
        "delta": stats.mean(effects), "lo": sample[249], "hi": sample[9749],
        "loss_bound_if_zero": 1 - 0.025 ** (1 / n) if losses == 0 else None,
    }
    point = ratios(pair for group in groups for pair in group)
    for name, value, bucket in zip(("cost", "p50", "p95"), point, draws):
        # Never silently condition a confidence interval on the draws
        # with a nonzero denominator or known price.
        bucket.sort()
        result[name + "_ratio"] = value
        result[name + "_lo"] = bucket[249] if len(bucket) == len(sample) else None
        result[name + "_hi"] = bucket[9749] if len(bucket) == len(sample) else None
    return result


def field_records(root):
    keys = ["run", "case", "model"]
    rows = unique(read(root, "records"), keys)
    for key, f in unique(read(root, "fields"), keys + ["key"]).items():
        rows[key[:-1]].setdefault("fields", []).append(f)
    for r in rows.values():
        fs = r["fields"]
        if len(fs) != 3:
            raise ValueError("Expected a three-field contract")
        r["pass"] = int(all(f["exact"] == "1" for f in fs))
        r["qualified"] = all(f["outcome"] in ("span", "absent") for f in fs)
        r["confirmed"] = r["qualified"] and all(
            f["vote"] is not None and float(f["vote"]) >= 0.85 for f in fs
        )
        if r["fallback_model"]:
            if (r["fallback_ms"] is None) != r["confirmed"]:
                raise ValueError("Fallback disagrees with the preregistered gate")
            if r["qualified"] != (r["check_ms"] is not None):
                raise ValueError("Expected exactly one check on a qualifying record")
            if any((f["fallback_exact"] is None) != r["confirmed"] for f in fs):
                raise ValueError("Missing or unexpected escalation result")
        yield r


def field_metrics(rows):
    fs = [f for r in rows for f in r["fields"]]
    accepted = [f for f in fs if f["outcome"] in ("span", "absent")]
    return {
        "exact": f"{total(fs, 'exact')}/{len(fs)}",
        "records": f"{total(rows, 'pass')}/{len(rows)}",
        "valid": len(accepted), "wrong": len(accepted) - total(accepted, "correct"),
        "spans": sum(f["outcome"] == "span" for f in fs),
        "false_null": sum(f["outcome"] == "absent" and f["present"] == "1" for f in fs),
        "endorsed_errors": sum(
            f["correct"] == "0" and float(f["vote"] or 0) >= 0.85 for f in accepted
        ),
        "p50": stats.median(int(r["ms"]) for r in rows),
        "USD": plus(*(r["usd"] for r in rows)),
    }


def cascade(records, primary, fallback=None, policy="confirmed", compare=None):
    rows = unique((r for r in records if r["run"] == primary), ["case"])
    replay = unique((r for r in records if r["run"] == fallback), ["case"])
    if not rows or (fallback and rows.keys() != replay.keys()):
        raise ValueError("Missing paired controls")
    if fallback and (len({r["model"] for r in replay.values()}) != 1 or
                     any(r["model"] in RATES or r.get("fallback_model") for r in replay.values())):
        raise ValueError("Replay requires one standalone generator")
    cost, elapsed, rest = [], [], []
    success, direct, wrong, checks, tokens = 0, 0, 0, 0, 0
    models = {r["model"] for r in rows.values()}
    if len(models) != 1 or not models <= RATES.keys():
        raise ValueError("Expected a single extraction model")
    for key, r in rows.items():
        if bool(fallback) == bool(r["fallback_model"]) or (not fallback and policy != "confirmed"):
            raise ValueError("Do not mix replay and observed routing")
        tokens += int(r["in"])
        ms = int(r["ms"])
        if policy == "confirmed" and r["qualified"]:
            if r["check_ms"] is None:
                raise ValueError("Cannot replay confirmation without a measured verification")
            checks += 1
            cost.append(r["check_usd"])
            ms += int(r["check_ms"])
        accept = r[policy] if policy != "spans" else all(f["outcome"] == "span" for f in r["fields"])
        if accept:
            direct += 1
            wrong += 1 - r["pass"]
            success += r["pass"]
        elif fallback:
            control = replay[key]
            success += control["pass"]
            cost.append(control["usd"])
            ms += int(control["ms"])
        else:
            success += all(f["fallback_exact"] == "1" for f in r["fields"])
            cost.append(r["fallback_usd"])
        elapsed.append(ms if fallback else int(r["total_ms"]))
        rest.append(elapsed[-1] - int(r["ms"]))
    amount = plus(*cost, tokens * RATES[next(iter(models))] / 1e6)
    result = {
        "checks": checks, "direct": direct, "wrong": wrong, "escalations": len(rows) - direct,
        "pass": f"{success}/{len(rows)}", "USD": amount,
        "USD/pass": amount / success if success and amount is not None else None,
        "p50": stats.median(elapsed), "p95": p95(elapsed),
    }
    if compare:
        control = unique((r for r in records if r["run"] == compare), ["case"])
        expected = {r["fallback_model"] for r in rows.values()} if not fallback else {r["model"] for r in replay.values()}
        if rows.keys() != control.keys() or {r["model"] for r in control.values()} != expected:
            raise ValueError("Different cases or generator in direct control")
        result.update(headroom(control.values(), rest, tokens, plus(*cost), success))
    return result


def chain(records, first, second, generator):
    # Reuse independently measured responses. Deciding whether to call
    # another model must be possible before seeing any reference grade.
    a, b, g = [unique((r for r in records if r["run"] == name), ["case"])
               for name in (first, second, generator)]
    if not a or not a.keys() == b.keys() == g.keys():
        raise ValueError("Missing paired records")
    models = [{r["model"] for r in block.values()} for block in (a, b, g)]
    if (any(len(group) != 1 for group in models) or models[0] == models[1]
            or not (models[0] | models[1]) <= RATES.keys() or models[2] & RATES.keys()
            or any(r.get("fallback_model") for r in g.values())):
        raise ValueError("Expected two different extractors and one standalone generator")
    for key in a:
        schemas = {frozenset((f["key"], f["type"]) for f in block[key].get("fields", ()))
                   for block in (a, b, g)}
        if len(schemas) != 1:
            raise ValueError("Mismatched field contracts")

    def route(policy, x, y):
        if policy == "first only":
            return [x]
        if policy == "second only":
            return [y]
        if policy == "first confirmed":
            return [x] if x["confirmed"] else [x, y]
        # A veto by the first model escalates immediately. The second
        # supplies the record only if both independently clear the gate.
        return [x, y] if x["confirmed"] else [x]

    def measure(policy):
        elapsed, costs = [], []
        success = checks = wrong = generations = calls = 0
        for key, x in a.items():
            reached = route(policy, x, b[key])
            calls += int(b[key] in reached)
            ms = 0
            for r in reached:
                ms += int(r["ms"])
                costs.append(int(r["in"]) * RATES[r["model"]] / 1e6)
                if r["qualified"]:
                    if r["check_ms"] is None:
                        raise ValueError("Missing verifier call")
                    checks += 1
                    ms += int(r["check_ms"])
                    costs.append(r["check_usd"])
            choice = reached[-1]
            if choice["confirmed"]:
                wrong += 1 - choice["pass"]
            else:
                choice = g[key]
                generations += 1
                ms += int(choice["ms"])
                costs.append(choice["usd"])
            success += choice["pass"]
            elapsed.append(ms)
        usd = plus(*costs)
        return {"policy": policy, "second": calls, "checks": checks, "generations": generations,
                "direct": len(a) - generations, "wrong": wrong, "pass": f"{success}/{len(a)}",
                "USD": usd, "USD/pass": usd / success if success and usd is not None else None,
                "p50": stats.median(elapsed), "p95": p95(elapsed)}

    return [measure(p) for p in ("first only", "second only", "first confirmed", "both confirmed")]


def headroom(controls, remaining_ms, tokens, overhead, success):
    # Hold the routing outcomes and measured downstream latency fixed.
    # A negative budget means even a free, instantaneous extractor
    # cannot meet that dimension at the observed quality.
    times = [int(r["ms"]) for r in controls]
    total_cost = plus(*(r["usd"] for r in controls))
    passed = total(controls, "pass")

    def rate(fraction):
        if passed and success and tokens and overhead is not None and total_cost is not None:
            target = fraction * total_cost * success / passed
            return (target - overhead) * 1e6 / tokens

    return {
        "ms_to_match": stats.median(times) - stats.median(remaining_ms),
        "ms_to_gate": 0.85 * stats.median(times) - stats.median(remaining_ms),
        "ms_to_tail": p95(times) * 11 / 10 - p95(remaining_ms),
        "rate_to_match": rate(1), "rate_to_gate": rate(0.8),
    }


def print_table(rows):
    for i, row in enumerate(rows):
        if i == 0:
            print("|", " | ".join(row), "|")
            print("|", " | ".join("---" for _ in row), "|")
        values = ["—" if v is None else f"{v:.8g}" if isinstance(v, float) else str(v)
                  for v in row.values()]
        print("|", " | ".join(values), "|")


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--data", type=Path, default=Path(__file__).with_name("results"))
    p.add_argument("--runs", nargs="+", help="Run names or quoted globs. Defaults to the main "
                                            "comparison for sessions and all sets for --fields")
    p.add_argument("--kind", help="Filter sessions by task kind")
    p.add_argument("--first-attempt", action="store_true",
                   help="Count interrupted attempts instead of replacements. Their costs stay unknown.")
    p.add_argument("--arms", nargs="+")
    p.add_argument("--group", default="arm", help="Comma-separated group columns")
    details = {"catalog": catalog_metrics, "corpus": corpus_metrics, "decisions": decision_metrics,
               "tiers": tier_metrics, "attempts": attempt_metrics,
               "typed": typed_metrics, "review": review_metrics, "directory": directory_metrics}
    p.add_argument("--detail", choices=details,
                   help="Break down attempts, catalogs, decisions, routing, evidence, extraction or drafts")
    p.add_argument("--pair", nargs=2, metavar=("CONTROL", "CANDIDATE"))
    p.add_argument("--limits", action="store_true",
                   help="With --pair, solve for decision price and delay by generator")
    p.add_argument("--mix", type=int, nargs=3, metavar=("LOGS", "MCP", "SHORT"),
                   help="Reweight matched session arms by the expected number of tasks of each kind")
    field_mode = p.add_mutually_exclusive_group()
    field_mode.add_argument("--fields", action="store_true")
    field_mode.add_argument("--cascade", help="Extractor run name, uses live fallback by default")
    field_mode.add_argument("--chain", nargs=3, metavar=("FIRST", "SECOND", "GENERATOR"),
                            help="Replay two extractors against one standalone fallback")
    p.add_argument("--replay", help="Use this standalone generation run as the fallback")
    p.add_argument("--compare", help="Use matched standalone control for break-even estimates")
    p.add_argument("--policy", choices=["qualified", "spans", "confirmed"], default="confirmed")
    args = p.parse_args(argv)
    if args.limits and (not args.pair or args.detail):
        p.error("Use --limits with --pair and without --detail")
    if args.detail == "attempts" and (args.first_attempt or args.pair):
        p.error("Use --detail attempts on all attempts and without --pair")
    if args.mix and (args.fields or args.cascade or args.chain or args.pair or args.detail or args.kind):
        p.error("Use --mix with session runs and arms only")
    if not args.cascade and (args.compare or args.replay or args.policy != "confirmed"):
        p.error("Use --cascade with --compare, --replay or --policy")
    if (args.fields or args.cascade or args.chain) and (
            args.kind or args.arms or args.detail or args.pair or args.first_attempt):
        p.error("Session filters do not apply to field experiments")
    if args.chain:
        return print_table(chain(list(field_records(args.data)), *args.chain))
    if args.cascade:
        records = list(field_records(args.data))
        return print_table([cascade(records, args.cascade, args.replay, args.policy, args.compare)])
    # Different case mixes cannot share a denominator. Without an explicit
    # selection, display the seven arms that ran on all primary tasks.
    if args.runs is None:
        args.runs = ["*"] if args.fields else ["fresh-*"]
        if not (args.fields or args.arms or args.kind or args.pair or args.detail):
            args.arms = "baseline deterministic adaptive batched always shadow effort".split()
    source = field_records(args.data) if args.fields else trials(args.data)
    if args.first_attempt:
        source = first_attempts(source)
    filtered = [r for r in source if any(fnmatchcase(r["run"], g) for g in args.runs)
                and (not r.get("excluded") or
                     (args.detail == "attempts" and r["excluded"] == "missing usage"))
                and (not args.kind or r["kind"] == args.kind)
                and (args.detail != "catalog" or r["kind"] in ("mcp", "selection", "workflow"))
                and (args.detail != "corpus" or "exact" in r)
                and (args.detail != "directory" or r["kind"] == "workflow")
                and (args.detail != "tiers" or r["arm"].startswith("tier_"))
                and (args.detail != "typed" or "method" in r)
                and (args.detail != "review" or "initial_pass" in r)
                and (not args.arms or r["arm"] in args.arms)]
    if not filtered:
        p.error("Empty selection")
    if args.limits:
        return print_table(decision_limits(filtered, *args.pair))
    if args.pair:
        return print_table([paired(filtered, *args.pair)])
    groups = defaultdict(list)
    keys = ["run"] if args.fields else args.group.split(",")
    for r in filtered:
        groups[tuple(r[k] for k in keys)].append(r)
    summarize = field_metrics if args.fields else metrics
    if args.detail:
        summarize = details[args.detail]
    if args.mix:
        summarize = lambda rows: traffic(rows, args.mix)
    print_table(dict(**dict(zip(keys, k)), **summarize(groups[k])) for k in sorted(groups))


if __name__ == "__main__":
    main()
