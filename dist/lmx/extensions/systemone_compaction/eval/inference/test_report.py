"""Offline checks for the arithmetic used in the evaluation."""

from contextlib import redirect_stdout
import io
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import collect
import audit
import report


class MetricsTest(unittest.TestCase):
    def trial(self, arm, case, success, variant="0"):
        return {
            "arm": arm, "case": case, "kind": "logs", "variant": variant,
            "model": "openai_codex:fixture", "scorer": "jev",
            "complete": "1", "pass": str(int(success)),
            "usd": "0.01", "decision_usd": "0.002", "warmup_usd": "0.001",
            "requests": "2", "warmup_requests": "1", "stages": ["one:ok:20"],
            "ms": "150", "first_ms": "50",
            **dict.fromkeys("in out read write decision_in recovery_reads critical_omission".split(), "0")
        }

    def test_usage_separates_routes_and_counts_warmups_exclusions_checks_and_fallbacks(self):
        terra, luna = "openai_codex:gpt-6.1-terra", "openai_codex:gpt-6-luna"
        session = dict(self.trial("a", "x", True), model=terra, decision_in=10,
                       warmup_read=15, method="clairic", input_tokens=20, output_tokens=1)
        interrupted = dict(session, excluded="missing usage", complete="0", requests="1",
                           usd=None, warmup_requests=0, stages=[], method=None)
        field = dict(model="clairic", out=3, check_ms=5, check_in=25, check_usd=0.001,
                     fallback_ms=20, fallback_model=luna, fallback_out=9, fallback_usd=0.01)
        field["in"] = 30
        accepted = dict(field, fallback_ms=None, fallback_out=None, fallback_usd=None)
        usage = audit.usage([session, interrupted], [field, accepted])
        self.assertEqual(usage[terra]["calls"], 4)
        self.assertEqual(usage[terra]["read"], 15)
        self.assertEqual(usage[terra]["unpriced"], 1)
        self.assertAlmostEqual(usage[terra]["known_USD"], 0.011)
        self.assertEqual(usage[luna]["calls"], 1)
        self.assertEqual(usage[luna]["out"], 9)
        self.assertEqual(usage["jev"]["calls"], 3)
        self.assertEqual(usage["jev"]["in"], 60)
        self.assertAlmostEqual(usage["jev"]["known_USD"], 0.004)
        self.assertEqual(usage["clairic"]["calls"], 3)
        self.assertEqual(usage["clairic"]["in"], 80)
        self.assertIsNone(usage["clairic"]["known_USD"])

    def test_partial_attempt_preserves_known_usage_without_pricing_the_whole_session(self):
        raw = dict(model="openai_codex:gpt-6.2-sol", kind="workflow", requests=3,
                   main=dict(input_tokens=2801, output_tokens=76, cost_usd=0.006362),
                   decision_usage={}, complete=False, decisions=[], tools=[], effort=[])
        row = collect.trial("interrupted", raw)
        self.assertIsNone(row["usd"])
        self.assertEqual(row["partial_usd"], 0.006362)
        complete = collect.trial("done", dict(raw, complete=True))
        self.assertIsNone(complete["partial_usd"])
        result = audit.usage([dict(row, scorer="jev", stages=[])], [])[raw["model"]]
        self.assertEqual(result["known_USD"], 0.006362)
        self.assertEqual(result["unpriced"], 3)

    def test_missing_tariffs_fail_closed_and_every_attempt_costs(self):
        rows = [self.trial("test", name, ok) for name, ok in [("a", True), ("b", False)]]
        for r in rows:
            r["charge"] = report.charge(r)
        result = report.metrics(rows)
        self.assertAlmostEqual(result["USD/pass"], 0.026)
        self.assertEqual(result["generations"], 6)
        self.assertEqual(result["decisions"], 2)
        self.assertEqual(result["decision_ms"], 40)
        self.assertEqual(result["decision_share"], 40/300)
        self.assertIsNone(report.charge(dict(rows[0], complete="0")))
        self.assertIsNone(report.charge(dict(rows[0], model="ollama:test")))
        self.assertAlmostEqual(report.charge(dict(rows[0], method="clairic", input_tokens=1000)), 0.01324)
        rows[-1]["charge"] = report.charge(dict(rows[-1], decision_usd=None))
        self.assertIsNone(report.metrics(rows)["USD/pass"])
        self.assertEqual(report.p95(range(1, 21)), 19)

    def test_local_decision_cost_is_unpriced_only_if_the_model_ran(self):
        row = dict(self.trial("wide", "a", True), kind="selection", model="test:selection",
                   scorer="nimble", decisions="wide:ok:100", decision_usd="0", warmup_usd=0)
        self.assertIsNone(report.charge(row))
        self.assertEqual(report.charge(dict(row, arm="deterministic", decisions="")), 0)

    def test_workload_mix_reweights_attempts_including_failures_before_taking_quantiles(self):
        rows = [dict(self.trial("A", "a", True), charge=1.0, ms="100"),
                dict(self.trial("A", "b", True), charge=3.0, ms="500"),
                dict(self.trial("A", "c", False), kind="mcp", charge=2.0, ms="1100")]
        result = report.traffic(rows, [1, 1, 0])
        self.assertEqual(result["verified"], 0.5)
        self.assertEqual(result["USD/pass"], 4.0)
        self.assertEqual((result["p50"], result["p95"]), (800, 1100))
        rows[2]["charge"] = None
        self.assertIsNone(report.traffic(rows, [1, 1, 0])["USD/pass"])
        self.assertEqual(report.traffic(rows, [19, 0, 0])["USD/pass"], 2)
        self.assertEqual(report.traffic(rows, [19, 1, 0])["p95"], 500)
        for mix in [[1, 1, 1], [0, 0, 0], [-1, 1, 1]]:
            with self.assertRaises(ValueError):
                report.traffic(rows, mix)

    def test_repeated_arms_are_not_independent_and_ties_still_have_uncertainty(self):
        pair = [
            self.trial(arm, name, True, variant)
            for arm in ["A", "B"] for name in ["one", "two"] for variant in ["1", "2"]
        ]
        result = report.paired(pair, "A", "B")
        self.assertEqual((result["families"], result["pairs"]), (2, 4))
        self.assertEqual(result["delta"], 0)
        self.assertGreater(result["loss_bound_if_zero"], 0.8)
        for invalid in [pair[:-1], pair + pair[:1]]:
            with self.assertRaises(ValueError):
                report.paired(invalid, "A", "B")

    def test_only_model_routing_pairs_can_choose_a_different_generator(self):
        a = dict(self.trial("tier_mid", "a", True), model="mid", charge=1)
        b = dict(self.trial("tier_batch", "a", True), model="low", charge=0.25)
        result = report.paired([a, b], "tier_mid", "tier_batch")
        self.assertEqual(result["cost_ratio"], 0.25)
        with self.assertRaises(ValueError):
            report.paired([dict(a, arm="baseline"), b], "baseline", "tier_batch")
        with self.assertRaises(ValueError):
            report.paired([a, dict(b, scorer="other")], "tier_mid", "tier_batch")

    def test_paired_cost_charges_failed_trials_and_exposes_undefined_intervals(self):
        rows = [
            dict(self.trial(arm, name, arm == "A" or name == "one"),
                 charge=2 if arm == "A" else 1, ms=4 if arm == "A" else 3)
            for arm in ["A", "B"] for name in ["one", "two"]
        ]
        result = report.paired(rows, "A", "B")
        self.assertEqual(result["cost_ratio"], 1)
        # Resampling the same lost task twice gives zero successes.
        self.assertIsNone(result["cost_hi"])
        self.assertEqual(result["p50_ratio"], 0.75)
        self.assertEqual(result["p95_lo"], 0.75)
        rows[-1]["charge"] = None
        self.assertIsNone(report.paired(rows, "A", "B")["cost_ratio"])

    def test_decision_limits_charge_failures_and_recompute_order_with_each_call(self):
        control = [dict(self.trial("A", k, True), charge=1, stages=[], decision_usd=0, ms=100)
                   for k in ("one", "two")]
        first = dict(self.trial("B", "one", True), charge=0.25, decision_usd=0.05, ms=60,
                     decision_in=400000, stages=["screen:ok:10", "discovery:ok:10"])
        other = dict(self.trial("B", "two", False), charge=0.40, decision_usd=0.10, ms=90,
                     decision_in=600000)
        rows = control + [other, first]
        r, = report.decision_limits(rows, "A", "B")
        self.assertAlmostEqual(r["rate_to_match"], 0.50)
        self.assertAlmostEqual(r["rate_to_gate"], 0.30)
        self.assertAlmostEqual(r["fee_share"], 0.15 / 0.65)
        self.assertEqual(r["ms_to_match"], 30)
        self.assertEqual(r["ms_to_gate"], 20)
        # At 35 ms per call the first task sets p95, exactly 110% of control.
        self.assertEqual(r["ms_to_tail"], 34)
        self.assertEqual((r["pairs"], r["calls"]), (2, 3))
        first["charge"] = None
        self.assertIsNone(report.decision_limits(rows, "A", "B")[0]["rate_to_match"])
        with self.assertRaisesRegex(ValueError, "match"):
            report.decision_limits(rows[:-1], "A", "B")
        with self.assertRaisesRegex(ValueError, "control"):
            report.decision_limits(rows, "B", "A")

    def test_decision_limits_distinguish_infeasible_from_unbounded_and_split_models(self):
        rows = []
        for model in ["fast", "slow"]:
            for i in range(20):
                x = dict(self.trial("A", str(i), True), model=model, ms=100, stages=[],
                         charge=1, decision_in=0, decision_usd=0)
                y = dict(x, arm="B", ms=60 if model == "fast" else 120)
                if i == 0:
                    y.update(stages=["discovery:ok:5"], decision_in=10)
                rows.extend([x, y])
        pooled, fast, slow = report.decision_limits(rows, "A", "B")
        self.assertEqual(pooled["pairs"], 40)
        self.assertEqual(fast["ms_to_gate"], "unbounded")
        self.assertEqual(fast["ms_to_tail"], "unbounded")
        self.assertEqual(slow["ms_to_gate"], "infeasible")
        self.assertEqual(slow["ms_to_tail"], "infeasible")
        self.assertLess(slow["rate_to_gate"], 0)

    def test_replay_cannot_assume_an_unmeasured_vote_or_use_another_extractor(self):
        record = dict(run="fast", case="one", model="clairic", ms=42, qualified=True,
                      confirmed=False, check_ms=None, fallback_model=None, **{"in": "100"})
        control = dict(run="control", case="one", model="openai_codex:test", ms=10, usd=0.01)
        with self.assertRaisesRegex(ValueError, "verification"):
            report.cascade([record, control], "fast", "control")
        with self.assertRaisesRegex(ValueError, "generator"):
            report.cascade([record, dict(control, model="clairic")], "fast", "control", "qualified")

    def test_direct_wrong_answers_are_visible_alongside_later_recoveries(self):
        rows = [
            dict(method="rules", qualified="1", answered="1", correct="0", requests="0"),
            dict(method="clairic", qualified="1", answered="0", correct="1", requests="1"),
            dict(method="clairic", qualified="0", answered="0", correct="0", requests="2"),
        ]
        result = report.typed_metrics(rows)
        self.assertEqual((result["direct"], result["wrong"], result["fallback"]), (1, 1, 2))
        self.assertEqual(result["extracts"], 2)

    def test_directory_misses_include_wrong_order_and_failed_escalation(self):
        base = dict(self.trial("checked_join", "rollbacks", False), planned="1",
                    tools="read|ops__a|ops__b", direct="1", requests="0", initial_hit="1",
                    unneeded="0", max_wave="3", stages=["coverage:ok:12"])
        failed = dict(base, direct="0", requests="1", initial_hit="0", unneeded="1")
        result = report.directory_metrics([base, failed, dict(base, **{"pass": "1"})])
        self.assertEqual((result["direct"], result["wrong"], result["escalated"]), (2, 1, 1))
        self.assertEqual((result["verified"], result["checks"], result["lookups"]), (1, 3, 6))
        scored = dict(base, arm="scored_join", stages=["assignment:ok:5"])
        ordered = dict(failed, arm="wide_ordered", stages=["wide:ok:3"])
        gates = report.directory_metrics([scored, ordered])
        self.assertEqual((gates["checks"], gates["assignments"], gates["escalated"]), (0, 1, 1))
        parts = dict(base, arm="wide_parts", stages=["wide:ok:50", "service:ok:20", "role:ok:11"])
        partial = dict(failed, arm="wide_fill", stages=["wide:ok:87", "role:ok:49"])
        terms = dict(base, arm="wide_terms", stages=["wide:ok:77"])
        fields = report.directory_metrics([parts, partial, terms])
        self.assertEqual((fields["service"], fields["role"], fields["escalated"]), (1, 2, 1))
        with self.assertRaises(ValueError):
            report.directory_metrics([dict(base, requests="1")])

    def test_json_fences_explain_some_misses_but_do_not_change_the_grade(self):
        row = dict(self.trial("parallel_plan", "enrollment", False, "3"),
                   tools="read|ops__door_failure", direct="0", initial_hit="1",
                   seen="2", sources_required="2", status="stop",
                   answer_sha256="1a55039cd797a8880264264d654611567862c52395ba837af2d185d85274efe8")
        for invalid in [dict(row, status="length"), dict(row, seen="1"),
                        dict(row, tools="read|ops__other"), dict(row, answer_sha256="0"*64)]:
            self.assertEqual(report.directory_metrics([invalid])["fence_only"], 0)
        result = report.directory_metrics([row])
        self.assertEqual((result["fence_only"], result["verified"]), (1, 0))

    def test_rechecks_distinguish_misses_fixes_and_regressions(self):
        rows = [
            {"initial_pass": initial, "reconsider": action, "pass": final}
            for initial, action, final in [("0", "0", "0"), ("1", "1", "0"), ("0", "1", "1")]
        ]
        metrics = report.review_metrics(rows)
        self.assertEqual((metrics["missed"], metrics["fixed"], metrics["lost"]), (1, 1, 1))
        self.assertEqual((metrics["reconsidered"], metrics["initial"], metrics["final"]), (2, 1, 1))
        with self.assertRaises(ValueError):
            report.review_metrics([{"initial_pass": "1", "reconsider": "0", "pass": "0"}])

    def test_preserved_spellings_have_the_recorded_digests(self):
        self.assertTrue(audit.checked_answers())
        with self.assertRaises(ValueError):
            audit.checked_answers({"0" * 64: "a different candidate"})

    def test_replacement_must_match_every_excluded_task_and_control(self):
        excluded = dict(self.trial("wide", "policy", False), run="catalog-probe",
                        excluded="inactive control", tag="1")
        good = dict(self.trial("wide", "policy", True), run="catalog-wide", tag="2")
        audit.check_replacements([excluded, good], expected=1)
        for bad in [[], [dict(good, arm="tree")], [dict(good, model="different")],
                    [dict(good, variant="1")], [good, dict(good, tag="3")]]:
            with self.assertRaises(ValueError):
                audit.check_replacements([excluded] + bad, expected=1)
        with self.assertRaises(ValueError):
            audit.check_replacements([dict(excluded, run="unexpected"), good], expected=1)

    def test_tier_counts_separate_routing_from_later_catalog_work(self):
        rows = [dict(self.trial("tier_gate", "a", True), model="openai_codex:gpt-6-luna",
                     stages=["hard:ok:60", "simple:ok:71", "screen:ok:700", "discovery:ok:50"]),
                dict(self.trial("tier_gate", "b", False), model="openai_codex:gpt-6.1-terra",
                     stages=["hard:failed:300"])]
        result = report.tier_metrics(rows)
        self.assertEqual([result[k] for k in ("luna", "terra", "sol")], [1, 1, 0])
        self.assertEqual(result["preflight"], 3)
        self.assertEqual(result["failed"], 1)
        self.assertEqual(result["preflight_p50"], 215.5)
        self.assertEqual(result["subsequent"], 2)
        with self.assertRaises(ValueError):
            report.tier_metrics([dict(rows[0], model="other")])

    def test_restart_manifest_allows_repeated_tags_but_rejects_forks_merges_and_cycles(self):
        row = dict(run="a", tag="42", resume="b")
        next_row = dict(run="b", tag="42", resume="c")
        self.assertEqual(report.restarts([row, next_row]), {("a", "42"): "b", ("b", "42"): "c"})
        for bad in [dict(run="a", tag="43", resume="d"), dict(run="d", tag="42", resume="b"),
                    dict(run="c", tag="43", resume="a"), dict(run="d", tag=None, resume="e")]:
            with self.assertRaises(ValueError):
                report.restarts([row, next_row, bad])

    def test_restart_replaces_the_same_tag_once_and_preserves_the_rest_of_the_block(self):
        start = dict(self.trial("tree_low", "rollback_pair", True), tag="132926",
                     run="cadence-luna-7", model="low", scorer="jev", kind="workflow")
        stopped = dict(start, tag="132927", excluded="missing usage", complete="0", charge=None,
                       **{"pass": "0"})
        replacement = dict(start, tag="132927", run="cadence-luna-7-b", charge=0.3)
        end = dict(replacement, tag="132930", case="review_pair")
        rows = [start, stopped, replacement, end]
        plan = [dict(run=start["run"], rows="3", sha256=audit.signature([start, replacement, end]),
                     arguments="--model low --scorer jev --dry-run")]
        audit.check_plan(rows, plan)
        audit.check_replacements(rows, expected=1)
        self.assertEqual(list(report.first_attempts(rows)), [start, dict(stopped, excluded=None), end])
        for bad in [rows[:-1], [start, stopped, end, replacement], [start, replacement, end],
                    [start, stopped, dict(replacement, tag="132928"), end]]:
            with self.assertRaises(ValueError):
                audit.check_plan(bad, plan)
        with self.assertRaises(ValueError):
            audit.check_replacements([start, stopped, dict(replacement, model="high"), end],
                                     expected=1)

        # A later request can fail independently in the same scheduled block.
        interrupted_again = dict(end, excluded="missing usage", complete="0", charge=None,
                                 **{"pass": "0"})
        retry = dict(end, run="cadence-luna-7-c")
        chain = [start, stopped, replacement, interrupted_again, retry]
        with patch.dict(report.RESTARTS, {(end["run"], end["tag"]): retry["run"]}):
            audit.check_plan(chain, plan)
            audit.check_replacements(chain, expected=2)
            first = list(report.first_attempts(chain))
            self.assertEqual([r["pass"] for r in first], ["1", "0", "0"])
            with self.assertRaises(ValueError):
                audit.check_plan(chain[:-1], plan)

    def test_elapsed_recovery_includes_every_attempt_in_one_denominator(self):
        base = dict(self.trial("tree", "x", False), charge=None, excluded="missing usage",
                    tag="133836", run="cadence-sol-2-b", ms="200")
        retry = dict(base, run="cadence-sol-2-c", ms="300")
        last = dict(base, run="cadence-sol-2-d", excluded=None, ms="100", charge=0.01,
                    **{"pass": "1"})
        other = dict(last, tag="133837", ms="500")
        result = report.attempt_metrics([last, base, other, retry])
        self.assertEqual(result["first"], "1/2")
        self.assertEqual(result["final"], "2/2")
        self.assertEqual(result["interruptions"], 2)
        self.assertEqual(result["generations"], 12)
        self.assertEqual(result["decisions"], 4)
        self.assertEqual(result["extra_ms"], 500)
        self.assertEqual(result["p50"], 550)
        self.assertEqual(result["p95"], 600)
        self.assertIsNone(result["USD/pass"])
        for partial in [[base, retry], [last, base], [retry, last]]:
            with self.assertRaises(ValueError):
                report.attempt_metrics(partial)

    def test_free_instant_decisions_remove_only_recorded_serial_time_and_cost(self):
        rows = [
            dict(self.trial("test", name, ok), effort="high|_", charge=0.013)
            for name, ok in [("a", True), ("b", False)]
        ]
        result = report.decision_metrics(rows)
        self.assertAlmostEqual(result["free_USD/pass"], 0.022)
        self.assertEqual((result["instant_p50"], result["instant_p95"]), (130, 130))
        self.assertEqual(result["high"], 2)
        rows[-1]["charge"] = None
        self.assertIsNone(report.decision_metrics(rows)["free_USD/pass"])

    def test_counts_each_effort_stage_and_a_saturated_session_once(self):
        row = dict(self.trial("test", "sample", True), charge=0.013,
                   stages=["screen:ok:4", "discovery:ok:5"] +
                          ["intent:ok:3", "review:ok:4"] * 5 +
                          ["intent:ok:3", "review:failed:4"])
        result = report.decision_metrics([row, dict(row, stages=["route:ok:2"])])
        self.assertEqual([result[k] for k in ("screen", "discovery", "route", "intent",
                                             "review", "evidence", "at_limit", "failed")],
                         [1, 1, 1, 6, 6, 0, 1, 1])

    def test_routing_counts_only_reached_branches(self):
        def case(name, eligible, accepted, correct):
            return {"run": "fast", "case": name, "model": "clairic-flash",
                    "qualified": eligible, "confirmed": accepted, "pass": correct,
                    "ms": 5, "total_ms": 15, "fallback_model": "better",
                    "check_usd": 0.00002, "check_ms": 2, "in": 1000,
                    "fallback_usd": 0.001, "fields": [{"fallback_exact": "1"}] * 3}

        records = [
            case("direct", True, True, 0), case("low_vote", True, False, 1),
            case("uncertain", False, False, 0)
        ]
        metrics = report.cascade(records, "fast")
        self.assertEqual(metrics["pass"], "2/3")
        self.assertEqual((metrics["checks"], metrics["direct"], metrics["wrong"]), (2, 1, 1))
        self.assertAlmostEqual(metrics["USD"], 0.00234)
        with self.assertRaises(ValueError):
            report.cascade(records, "fast", "other")

    def test_two_extractors_pay_only_for_reached_stages_and_never_route_on_grades(self):
        def sample(name, model, confirmed, passed):
            return dict(case=name, run=model, model=model, qualified=confirmed,
                        confirmed=confirmed, check_ms=5 if confirmed else None,
                        check_usd=0.00001 if confirmed else None, ms=10, **{"in": 1000, "pass": passed})

        rows = [
            sample("wrong", "clairic-flash", True, 0),
            sample("declined", "clairic-flash", False, 0),
            sample("wrong", "clairic", False, 1),
            sample("declined", "clairic", True, 1),
            *[{"case": key, "model": "s2", "run": "s2", "ms": 20, "usd": 0.001, "pass": 1}
              for key in ("wrong", "declined")]
        ]
        args = ["clairic-flash", "clairic", "s2"]
        outcomes = {r["policy"]: r for r in report.chain(rows, *args)}
        first = outcomes["first confirmed"]
        self.assertEqual((first["second"], first["checks"], first["generations"]), (1, 2, 0))
        self.assertEqual((first["wrong"], first["pass"]), (1, "1/2"))
        self.assertAlmostEqual(first["USD"], 0.00046)
        self.assertEqual(first["p50"], 20)
        both = outcomes["both confirmed"]
        self.assertEqual((both["second"], both["checks"], both["generations"]), (1, 1, 2))
        self.assertEqual(both["pass"], "2/2")
        self.assertAlmostEqual(both["USD"], 0.00245)
        self.assertEqual(both["p95"], 45)
        bad = [rows[:-1], rows + rows[:1], [dict(rows[0], check_ms=None), *rows[1:]]]
        for invalid in bad:
            with self.assertRaises(ValueError):
                report.chain(invalid, *args)
        with self.assertRaises(ValueError):
            report.chain(rows, args[0], args[0], "s2")

    def test_extraction_headroom_charges_escalation_and_preserves_the_missing_answer(self):
        records = [
            {"run": "route", "case": "a", "model": "clairic", "in": 1000,
             "qualified": False, "confirmed": False, "pass": 0,
             "ms": 8000, "total_ms": 8750, "fallback_model": "s2",
             "fallback_usd": 0.001, "fields": [{"fallback_exact": "1"}] * 3},
            {"run": "route", "case": "b", "model": "clairic", "in": 1000,
             "qualified": True, "confirmed": True, "pass": 0,
             "ms": 7000, "total_ms": 7120, "fallback_model": "s2",
             "check_ms": 120, "check_usd": 0.0001}
        ]
        controls = [
            {"run": "alone", "case": case, "model": "s2", "ms": 1000, "usd": 0.001, "pass": 1}
            for case in ["a", "b"]
        ]
        result = report.cascade(records + controls, "route", compare="alone")
        self.assertEqual(result["pass"], "1/2")
        self.assertEqual(result["ms_to_match"], 565)
        self.assertEqual(result["ms_to_gate"], 415)
        self.assertEqual(result["ms_to_tail"], 350)
        self.assertAlmostEqual(result["rate_to_match"], -0.05)
        self.assertAlmostEqual(result["rate_to_gate"], -0.15)
        with self.assertRaises(ValueError):
            report.cascade(records + controls[:-1], "route", compare="alone")

    def test_one_vote_per_investigation_cluster_and_one_for_the_ci_template(self):
        rows = [
            dict(self.trial(arm, case, arm == "test" and case.startswith("logjoin")),
                 kind="corpus", run="investigate-1")
            for arm in ["base", "test"] for case in ["logjoin-a", "logjoin-b", "datajoin-c"]
        ]
        result = report.paired(rows, "base", "test")
        self.assertEqual((result["families"], result["pairs"], result["delta"]), (2, 3, 0.5))
        for r in rows:
            r.update(kind="logs", run="ci-trial")
        self.assertEqual(report.paired(rows, "base", "test")["families"], 1)

    def test_paired_cues_share_one_workflow_family_for_each_service(self):
        groups = [report.family(dict(kind="workflow", case="cue_" + suffix))
                  for suffix in ("a_1", "a_2", "b_1")]
        self.assertEqual(groups[0], groups[1])
        self.assertNotEqual(groups[1], groups[2])

    def test_patch_families_follow_discovery_clusters_across_file_formats(self):
        cases = ["json-settings-repair", "ini-pool-sizes", "makefile-tab-separator",
                 "makefile-phony-test", "rename-config-key", "elixir-discount-rounding"]
        groups = [report.family(dict(kind="patch", case=case)) for case in cases]
        self.assertEqual(groups[0], groups[1])
        self.assertEqual(groups[2], groups[3])
        self.assertEqual(len(set(groups)), 4)

    def test_plan_requires_complete_order_and_only_authorized_models(self):
        rows = [dict(run="clean", tag="1", case="a", variant="0", arm="tier_low",
                     scorer="jev", model="low"),
                dict(run="clean", tag="2", case="a", variant="0", arm="tier_tree",
                     scorer="jev", model="high")]
        block = dict(run="clean", rows="2", sha256=audit.signature(rows),
                     arguments="--model mid --tier-models low,high --scorer jev --dry-run")
        audit.check_plan(rows, [block])
        for bad in [rows[:1], rows + rows, rows[::-1], [dict(rows[0], model="mid"), rows[1]],
                    [rows[0], dict(rows[1], model="other")], [rows[0], dict(rows[1], scorer="other")],
                    [rows[0], dict(rows[1], variant="3")]]:
            with self.assertRaises(ValueError):
                audit.check_plan(bad, [block])
        with self.assertRaises(ValueError):
            audit.check_plan(rows, [block, block])

    def test_a_failed_screen_is_distinct_from_a_valid_negative(self):
        def row(required, exposed, hit, errors):
            return dict(kind="selection", required=str(required), exposed=str(exposed),
                        initial_hit=str(hit), unneeded="0", stages=errors, **{"pass": str(hit)})
        result = report.catalog_metrics([
            row(1, 1, 1, []), row(2, 1, 0, []), row(0, 0, 1, ["screen:failed:4"]),
            row(0, 0, 1, [])
        ])
        self.assertEqual(result["initial_positive"], "1/2")
        self.assertEqual(result["initial_negative"], "2/2")
        self.assertEqual(result["failed"], 1)
        self.assertEqual(result["valid_hits"], 2)

    def test_unobserved_extraction_transport_is_not_free(self):
        failure = dict(self.trial("extract", "one", True), method="failed", input_tokens=0)
        self.assertIsNone(report.charge(failure))
        self.assertEqual(report.metrics([dict(failure, charge=None)])["extracts"], 1)

    def test_inconsistent_corpus_scoring_is_rejected(self):
        row = dict(kind="corpus", exact="1", sources="1", seen="2", sources_required="3",
                   facts="1", **{"pass": "1"})
        with self.assertRaises(ValueError):
            report.corpus_metrics([row])
        row["pass"] = "0"
        summary = report.corpus_metrics([row])
        self.assertEqual((summary["facts"], summary["sources"], summary["retrieved"]), (1, 1, 0))

    def test_export_whitelists_fields_and_rejects_overwrite(self):
        with tempfile.TemporaryDirectory() as root:
            base = Path(root)
            (base / "fields").mkdir()
            (base / "fields" / "run.jsonl").write_text(
                '{"case":"one","model":"model","secret":"excluded","fields":'
                '[{"key":"name","exact":true,"raw":"excluded"}]}\n', encoding="utf8")
            target = base / "out"
            with redirect_stdout(io.StringIO()):
                collect.export(base, target)
            for path in target.glob("*.csv"):
                self.assertNotIn("excluded", path.read_text(encoding="utf8"))
            self.assertEqual(list(report.read(target, "fields"))[0]["exact"], "1")
            with self.assertRaises(FileExistsError):
                collect.export(base, target)

    def test_default_table_keeps_partial_arms_and_unrelated_runs_out_of_the_denominator(self):
        rows = [dict(self.trial(arm, "slow", passed), run=run, charge=0.01)
                for arm, run, passed in [("baseline", "fresh-abc", True),
                                        ("baseline", "debug", False),
                                        ("tree", "fresh-abc", False)]]
        output = io.StringIO()
        with patch.object(report, "trials", return_value=rows), redirect_stdout(output):
            report.main([])
        self.assertIn("| baseline | 1/1 |", output.getvalue())
        self.assertNotIn("| tree |", output.getvalue())
        output = io.StringIO()
        with patch.object(report, "trials", return_value=rows), redirect_stdout(output):
            report.main(["--runs", "fresh-*"])
        self.assertIn("| tree | 0/1 |", output.getvalue())

    def test_recovery_counts_previously_seeded_reads(self):
        row = dict(kind="history", tools=["read", "read"], recovery_reads=1,
                   main={}, sdk={}, complete=True, decisions=[], effort=[])
        self.assertEqual(collect.trial("demo", row)["recovery_reads"], 2)
        self.assertEqual(collect.trial("demo", dict(row, kind="logs"))["recovery_reads"], 1)


if __name__ == "__main__":
    unittest.main()
