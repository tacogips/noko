"""Negative controls for the account replay evidence and observation boundary."""
import copy
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import replay


def fixture():
    return {
        "vars": list(replay.VARS),
        "states": [
            {
                "#meta": {"index": 0},
                "inp": {"op": "init", "arg": "none", "host": "none"},
                "s": {"phase": "cli", "origin": "none", "mixed": False, "listener": "none",
                      "control": False, "record": "absent", "pins": "match", "lost": False,
                      "failed": False, "slot": "empty"},
                "result": "initialized", "effect": "none", "wasLost": False, "priorRecord": "absent",
            },
            {
                "#meta": {"index": 1},
                "inp": {"op": "parse", "arg": "valid", "host": "none"},
                "s": {"phase": "mount", "origin": "valid", "mixed": False, "listener": "none",
                      "control": False, "record": "absent", "pins": "match", "lost": False,
                      "failed": False, "slot": "empty"},
                "result": "parsed", "effect": "none", "wasLost": False, "priorRecord": "absent",
            },
        ],
    }


def encoded(trace):
    return json.dumps(trace).encode()


def observed(index, row, **changes):
    got = {**row.expected, **changes}
    return "\t".join(["0", str(index), *(got[field] for field in replay.FIELDS)])


class AccountReplayControls(unittest.TestCase):
    def test_duplicate_json_key_and_bad_state_inventory_are_refused(self):
        with self.assertRaisesRegex(replay.ReplayError, "duplicate JSON key"):
            replay.decode_trace(b'{"vars":[],"states":[{"inp":{},"inp":{}}]}', "duplicate", "nominal")
        for damage, message in (("index", "row index"), ("missing", "incorrect fields"),
                                ("type", "must be a boolean"), ("init", "repeated init")):
            with self.subTest(damage=damage):
                trace = fixture()
                row = trace["states"][1]
                if damage == "index":
                    row["#meta"]["index"] = 0
                elif damage == "missing":
                    del row["priorRecord"]
                elif damage == "type":
                    row["s"]["lost"] = 0
                else:
                    row["inp"] = trace["states"][0]["inp"]
                with self.assertRaisesRegex(replay.ReplayError, message):
                    replay.decode_trace(encoded(trace), damage, "nominal")

    def test_missing_and_mutated_trace_are_refused_before_native_execution(self):
        with tempfile.TemporaryDirectory() as work:
            directory = Path(work)
            name = "trace.itf.json"
            data = encoded(fixture())
            hashes = {"nominal/" + name: replay.digest(data)}
            with self.assertRaisesRegex(replay.ReplayError, "missing"):
                replay.load_corpus(directory, "nominal", {name}, hashes)
            (directory / name).write_bytes(data)
            self.assertEqual(len(replay.load_corpus(directory, "nominal", {name}, hashes)), 1)
            (directory / "duplicate.itf.json").write_bytes(data)
            with self.assertRaisesRegex(replay.ReplayError, "unexpected"):
                replay.load_corpus(directory, "nominal", {name}, hashes)
            (directory / "duplicate.itf.json").unlink()
            (directory / name).write_bytes(data.replace(b'"mount"', b'"done"'))
            with self.assertRaisesRegex(replay.ReplayError, "trace digest mismatch"):
                replay.load_corpus(directory, "nominal", {name}, hashes)

    def test_stale_model_digest_is_refused(self):
        evidence = {"module": "account", "model": str(replay.MODEL),
                    "modelSha256": replay.digest(b"old model")}
        with self.assertRaisesRegex(replay.ReplayError, "stale ledger"):
            replay.ledger_inventory(evidence, b"new model")

    def test_omitted_duplicate_and_changed_native_rows_are_refused(self):
        rows = replay.decode_trace(encoded(fixture()), "trace", "nominal")
        traces = {"trace.itf.json": rows}
        first, second = [observed(index, row) for index, row in enumerate(rows)]
        self.assertEqual(replay.compare(traces, first + "\n" + second, "nominal"), 2)
        for output, message in ((first, "missing native observation"),
                                (first + "\n" + first, "duplicate"),
                                (first + "\n" + second + "\n" + second, "extra native observations")):
            with self.assertRaisesRegex(replay.ReplayError, message):
                replay.compare(traces, output, "nominal")
        for changed in ({"return": "disabled"}, {"phase": "done"}, {"effect": "health_bytes"},
                        {"wasLost": "true"}, {"priorRecord": "ours"}, {"port": "4101"}):
            with self.subTest(changed=changed), self.assertRaisesRegex(replay.ReplayError, "first divergence"):
                replay.compare(traces, first + "\n" + observed(1, rows[1], **changed), "nominal")

    def test_mutant_must_first_diverge_at_the_intended_cut(self):
        trace = fixture()
        cut = trace["states"][1]
        cut["inp"]["arg"] = "numeric_origin"
        cut["s"]["origin"] = "numeric_origin"
        rows = replay.decode_trace(encoded(trace), "numericOrigin", "mutant")
        traces = {"numericOrigin_counterexample_run.itf.json": rows}
        first, same = [observed(index, row) for index, row in enumerate(rows)]
        denied = observed(1, rows[1], result="exit_2", **{"return": "exit_2"},
                          phase="done", origin="none", port="0")
        self.assertEqual(replay.compare(traces, first + "\n" + denied, "mutant"), 2)
        altered_init = observed(0, rows[0], result="exit_2")
        wrong_result = observed(1, rows[1], result="disabled")
        for observed_rows in ((first, same), (altered_init, denied), (first, wrong_result)):
            with self.assertRaisesRegex(replay.ReplayError, "missing intended first divergence"):
                replay.compare(traces, "\n".join(observed_rows), "mutant")

    def test_itf_successor_must_keep_every_observation(self):
        source = fixture()
        for field in (*replay.VARS, *replay.STATE):
            with self.subTest(field=field):
                trace = copy.deepcopy(source)
                row = trace["states"][1]
                del (row if field in replay.VARS else row["s"])[field]
                with self.assertRaisesRegex(replay.ReplayError, "incorrect fields"):
                    replay.decode_trace(encoded(trace), "truncated", "nominal")
