"""Positive/negative pairs for the offline alias diagnostic."""

from copy import deepcopy
import json
import unittest

import alias_evidence as diagnostic


def wire(value):
    if type(value) is int:
        return {"#bigint": str(value)}
    if isinstance(value, dict):
        return {key: wire(child) for key, child in value.items()}
    return value


def document(rows):
    return {
        "#meta": {"format": "ITF", "status": "ok"},
        "vars": diagnostic.VARS.copy(),
        "states": [dict(wire(record), **{"#meta": {"index": index}})
                   for index, record in enumerate(rows)],
    }


def begin(attempt=1):
    state = deepcopy(diagnostic.INITIAL)
    state.update(phase="active", attempt=attempt)
    state["progress"]["custody"] = True
    return dict(op="begin", input=dict(diagnostic.EMPTY, attempt=attempt),
                s=state, reply="started", requested=1)


def first_grant(outcome):
    state = begin()["s"]
    if outcome == "clean":
        state["progress"].update(count=1, last=1, consumed=1)
        reply, requested = "accepted", 2
    else:
        state.update(phase="failed")
        state["progress"]["stoppedAt"] = 1
        reply, requested = "failed", 0
    return dict(op="complete", input=diagnostic.completion(1, 1, 1, 12, outcome=outcome),
                s=state, reply=reply, requested=requested)


class AliasEvidenceTest(unittest.TestCase):
    def assert_edge(self, before, after, op=None):
        expected, predicates = diagnostic.successor(before, op or after["op"], after["input"])
        diagnostic.require_equal(expected, after, "after")
        return predicates

    def test_first_grant_rejects_double_application_and_post_write_input(self):
        clean = first_grant("clean")
        rows = [diagnostic.INIT, begin(), clean]
        self.assertEqual(["first_grant_clean"], [label for label, *_ in diagnostic.inspect_trace(rows)])
        for path, value, error in (
            (("requested",), 3, r"\.requested"),
            (("s", "progress", "last"), 2, r"\.s\.progress\.last"),
            (("input", "effect"), 2, r"\.input\.effect"),
        ):
            with self.subTest(path=path):
                bad = deepcopy(clean)
                parent = bad
                for key in path[:-1]:
                    parent = parent[key]
                parent[path[-1]] = value
                anchors = {2: ("complete", clean["input"])}
                with self.assertRaisesRegex(diagnostic.EvidenceError, error):
                    diagnostic.inspect_trace([*rows[:-1], bad], anchors)

    def test_failed_grant_rejects_erased_stop(self):
        failed = first_grant("failed")
        rows = [diagnostic.INIT, begin(), failed]
        self.assertEqual(["first_grant_failed"], [label for label, *_ in diagnostic.inspect_trace(rows)])
        bad = deepcopy(failed)
        bad["s"]["progress"]["stoppedAt"] = 0
        with self.assertRaisesRegex(diagnostic.EvidenceError, r"\.stoppedAt"):
            diagnostic.inspect_trace([*rows[:-1], bad])

    def test_crash_records_empty_input_and_old_request(self):
        state = begin()["s"]
        state.update(phase="recovery", cleanup="pending")
        state["progress"].update(custody=False, stoppedAt=1, cut=0)
        crashed = dict(op="crash", input=diagnostic.EMPTY.copy(), s=state, reply="recovery", requested=0)
        rows = [diagnostic.INIT, begin(), crashed]
        self.assertEqual(["crash_at_first_grant"], [label for label, *_ in diagnostic.inspect_trace(rows)])
        self.assert_edge(rows[1], crashed, "restart")
        bad = deepcopy(crashed)
        bad["input"]["effect"] = 1
        with self.assertRaisesRegex(diagnostic.EvidenceError, r"\.input\.effect"):
            diagnostic.inspect_trace([*rows[:-1], bad])

    def test_opposite_ticket_selection_in_both_attempts(self):
        for attempt in (1, 2):
            with self.subTest(attempt=attempt):
                app_id = 3 - attempt
                old = begin(attempt)
                old["requested"] = 27
                old["s"]["progress"].update(count=26, last=26, consumed=1)
                old["s"]["content"].update(zip=14, image=8)
                old["s"]["appResult"] = dict(id=app_id, submitted=14, validated=True)
                state = deepcopy(old["s"])
                state["progress"].update(count=27, last=27)
                state["dmgResult"] = dict(id=attempt, submitted=8, validated=False)
                accepted = dict(op="complete", input=diagnostic.completion(attempt, 27, attempt, 8),
                                s=state, requested=28, reply="accepted")
                self.assertTrue(self.assert_edge(old, accepted)["validObservation"])
                self.assertEqual(
                    [f"tickets_{'AB'[attempt - 1]}_app_{'AB'[app_id - 1]}_dmg_{'AB'[attempt - 1]}"],
                    list(diagnostic.discriminate(old, accepted)),
                )
                for field, replacement in (("observed", app_id), ("binding", 14)):
                    bad = deepcopy(accepted)
                    bad["input"][field] = replacement
                    with self.assertRaises(diagnostic.EvidenceError):
                        self.assert_edge(old, bad)

    def test_observe_distinguishes_image_and_mounted_app(self):
        old = begin()
        old["requested"] = 34
        old["s"]["progress"].update(count=33, last=33, consumed=1)
        old["s"]["content"].update(image=9, frozen=19)
        old["s"]["mounted"]["status"] = "open"
        state = deepcopy(old["s"])
        state["progress"].update(count=34, last=34)
        state["mounted"].update(status="checked", observed=19)
        actual = dict(op="complete", input=diagnostic.completion(1, 34, 19, 9),
                      s=state, requested=35, reply="accepted")
        self.assertTrue(self.assert_edge(old, actual)["validObservation"])
        bad = deepcopy(actual)
        bad["input"].update(observed=9, binding=19)
        with self.assertRaises(diagnostic.EvidenceError):
            self.assert_edge(old, bad)

    def test_containment_preserves_failed_detach_and_cut(self):
        old = begin()
        old["requested"] = 0
        old["s"].update(phase="recovery", cleanup="pending")
        old["s"]["progress"].update(count=34, last=34, stoppedAt=35, cut=34, consumed=1)
        old["s"]["mounted"].update(status="checked", observed=19)
        state = deepcopy(old["s"])
        state["cleanup"] = "contained"
        state["mounted"]["status"] = "detached"
        actual = dict(op="contain", input=dict(diagnostic.EMPTY, outcome="clean"),
                      s=state, requested=0, reply="contained")
        self.assertTrue(self.assert_edge(old, actual)["pendingRecovery"])
        self.assertEqual(["contain_failed_detach"], list(diagnostic.discriminate(old, actual)))
        bad = deepcopy(actual)
        bad["s"]["mounted"]["detaches"] = 1
        with self.assertRaisesRegex(diagnostic.EvidenceError, r"\.detaches"):
            self.assert_edge(old, bad)

    def test_receipt_rejects_second_move_and_nonzero_request(self):
        old = begin()
        old["requested"] = 62
        old["s"]["progress"].update(count=61, last=61, consumed=3)
        old["s"]["publication"].update(destination="moved", moves=1, approvedAttempt=1)
        old["s"]["content"]["manifestRevision"] = 9
        state = deepcopy(old["s"])
        state["progress"].update(count=62, last=62)
        state["publication"]["receiptAttempt"] = 1
        state["phase"] = "received"
        actual = dict(op="complete", input=diagnostic.completion(1, 62, 1, 9),
                      s=state, requested=0, reply="accepted")
        self.assertTrue(self.assert_edge(old, actual)["eligible"])
        self.assertEqual(["receipt_A"], list(diagnostic.discriminate(old, actual)))
        bad = deepcopy(actual)
        bad["s"]["publication"]["moves"] = 2
        with self.assertRaisesRegex(diagnostic.EvidenceError, r"\.moves"):
            self.assert_edge(old, bad)
        with self.assertRaisesRegex(diagnostic.EvidenceError, r"\.requested"):
            self.assert_edge(old, dict(actual, requested=63))

    def test_refused_foreign_begin_preserves_attempt_and_publication(self):
        old = begin()
        old["requested"] = 0
        old["s"].update(phase="recovery", cleanup="pending")
        old["s"]["progress"].update(count=57, last=57, stoppedAt=58, cut=57, consumed=3)
        old["s"]["publication"].update(destination="moved", moves=1, approvedAttempt=1)
        refused = dict(op="begin", input=dict(diagnostic.EMPTY, attempt=2),
                       s=deepcopy(old["s"]), requested=0, reply="refused")
        self.assert_edge(old, refused)
        self.assertEqual(["foreign_begin_after_move"], list(diagnostic.discriminate(old, refused)))
        bad = deepcopy(refused)
        bad["s"].update(attempt=2)
        bad["s"]["publication"].update(approvedAttempt=2)
        with self.assertRaisesRegex(diagnostic.EvidenceError, r"\.attempt"):
            self.assert_edge(old, bad)

    def test_strict_itf_schema(self):
        rows = [diagnostic.INIT, begin(), first_grant("clean")]
        good = document(rows)
        self.assertEqual(rows, diagnostic.read_trace(json.dumps(good).encode()))
        for name, mutate, message in (
            ("vars", lambda d: d["vars"].reverse(), "trace.vars"),
            ("index", lambda d: d["states"][0]["#meta"].update(index=False), "#meta.index"),
            ("bigint", lambda d: d["states"][2]["requested"].update({"#bigint": "02"}), "canonical"),
            ("range", lambda d: d["states"][2]["requested"].update({"#bigint": "63"}), "outside"),
            ("missing", lambda d: d["states"][2]["s"].pop("publication"), "exactly"),
            ("type", lambda d: d["states"][2]["input"].update(explicitKeychain=0), "invalid explicitKeychain"),
        ):
            with self.subTest(name=name):
                bad = deepcopy(good)
                mutate(bad)
                with self.assertRaisesRegex(diagnostic.EvidenceError, message):
                    diagnostic.read_trace(json.dumps(bad).encode())
        duplicate = json.dumps(good).replace('"index": 0', '"index": 0, "index": 0')
        with self.assertRaisesRegex(diagnostic.EvidenceError, "duplicate JSON key"):
            diagnostic.read_trace(duplicate.encode())


if __name__ == "__main__":
    unittest.main()
