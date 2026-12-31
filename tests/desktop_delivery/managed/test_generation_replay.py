import copy
import json
from pathlib import Path
import unittest
from unittest.mock import patch

import generation_replay as replay


def state():
    return {**dict.fromkeys(replay.INT_FIELDS, 0), **dict.fromkeys(replay.BOOL_FIELDS, False)}


def itf_integer(n):
    return {"#bigint": str(n)}


def trace_fixture():
    def row(index, op, decision, values, arg=0, input_value=0, observed=0):
        return {
            "#meta": {"index": index},
            "last": {"op": op, "arg": itf_integer(arg), "input": itf_integer(input_value),
                     "observed": itf_integer(observed), "decision": decision, "contract": True},
            "s": {key: itf_integer(value) if type(value) is int else value for key, value in values.items()},
        }

    return {
        "#meta": {"format": "ITF", "format-description": "https://apalache-mc.org/docs/adr/015adr-trace.html",
                  "source": replay.MODEL, "status": "ok", "description": "Created by Quint on fixture",
                  "timestamp": 1},
        "vars": ["last", "s"],
        "states": [row(0, "init", "None", state()),
                   row(1, "install", "Accepted", state() | {"installed": 1})],
    }


def parse(trace):
    return replay.parse_trace(json.dumps(trace).encode())


def transcript(index, op, decision, values, *, fault="None", observed=0, effects=0, frozen=True, unsupported=False):
    boolean = lambda value: "true" if value else "false"
    cells = [index, replay.OPS.index(op), decision, fault, observed, *(values[k] for k in replay.INT_FIELDS),
             *(boolean(values[k]) for k in replay.BOOL_FIELDS), effects, boolean(frozen), boolean(unsupported)]
    return ",".join(map(str, cells)) + "\n"


class DecodeTests(unittest.TestCase):
    def test_expectations_do_not_enter_packet(self):
        source = trace_fixture()
        healthy = parse(source)
        mutated = copy.deepcopy(source)
        mutated["states"][1]["last"].update(decision="Refused", observed=itf_integer(23))
        mutated["states"][1]["s"].update(installed=itf_integer(0), drift=itf_integer(23), fenced=True)
        damaged = parse(mutated)
        self.assertNotEqual(healthy, damaged)
        self.assertEqual(replay.packet([row.action for row in healthy]), "000000010000")
        self.assertEqual([row.action for row in healthy], [row.action for row in damaged])

    def test_itf_rejects_unknown_fields_types_indices_and_faults(self):
        for mutation in (
            lambda t: t["#meta"].update(source="other.qnt"),
            lambda t: t["states"][1]["#meta"].update(index=True),
            lambda t: t["states"][1]["last"].update(arg=0),
            lambda t: t["states"][1]["last"].update(arg={"#bigint": "00"}),
            lambda t: t["states"][1]["last"].update(input=itf_integer(2)),
            lambda t: t["states"][1]["last"].update(contract=False),
            lambda t: t["states"][1]["s"].update(fenced=0),
            lambda t: t["states"][1]["s"].update(next=itf_integer(0)),
            lambda t: t["states"][1]["s"].update(drift=itf_integer(35)),
            lambda t: t["states"][1]["last"].update(op="exec"),
        ):
            with self.subTest(mutation=mutation):
                trace = trace_fixture()
                mutation(trace)
                with self.assertRaises(replay.Invalid):
                    parse(trace)
        for raw in (b'{"last":{},"last":{}}', b'{"value":NaN}'):
            with self.assertRaises(replay.Invalid):
                replay.decode(raw)

    def test_ledger_requires_reviewed_bytes_and_exact_inventory(self):
        ledger = Path(__file__).resolve().parents[3] / ".riela/incoming/generation3a.summary.json"
        self.assertEqual(len(replay.INVENTORY), 1019)
        self.assertEqual(len(set(replay.INVENTORY)), 1019)
        for data in (b"{}", b'{"commit":"a","commit":"b"}'):
            with self.assertRaisesRegex(replay.Invalid, "SHA-256"):
                replay.ledger_outputs(data)
        if ledger.is_file():
            data = ledger.read_bytes()
            self.assertEqual(set(replay.ledger_outputs(data)), set(replay.INVENTORY))
            with self.assertRaises(replay.Invalid):
                replay.ledger_outputs(data + b"\n")

    def test_inventory_cannot_hide_missing_or_extra_entries(self):
        indexed = {name: "0" * 64 for name in replay.INVENTORY}
        replay.fields(indexed, replay.INVENTORY)
        for name in ("named/no_handoff_run.itf.json", "sim/999.itf.json"):
            damaged = indexed.copy()
            damaged[f"{name}.duplicate"] = damaged.pop(name)
            with self.assertRaises(replay.Invalid):
                replay.fields(damaged, replay.INVENTORY)


class CompareTests(unittest.TestCase):
    def test_detects_native_cursor_effect_and_frozen_observation_changes(self):
        init, install = parse(trace_fixture())
        first = transcript(0, "init", "None", init.state)
        exact = transcript(1, "install", "Accepted", install.state)
        initial, installed = replay.decode_native(first + exact)
        self.assertEqual(replay.compare(init, initial, None), {})
        self.assertEqual(replay.compare(install, installed, initial), {})
        for option, field in (
            ({"observed": 23}, "observed"), ({"effects": 1}, "effects"), ({"frozen": False}, "frozen"),
        ):
            altered = replay.decode_native(transcript(1, "install", "Accepted", install.state, **option))[0]
            self.assertIn(field, replay.compare(install, altered, initial))
        altered = replay.decode_native(transcript(1, "install", "Accepted", state()))[0]
        self.assertIn("installed", replay.compare(install, altered, initial))

    def test_native_transcript_truncation_and_out_of_sequence_are_errors(self):
        first = transcript(0, "init", "None", state())
        with self.assertRaises(replay.Invalid):
            replay.decode_native(first.rstrip("\n"))
        with patch.object(replay.subprocess, "run") as run:
            run.return_value = replay.subprocess.CompletedProcess([], 0, first.encode(), b"")
            with self.assertRaisesRegex(replay.Invalid, "incomplete"):
                replay.run_native(Path("/native-consumer"), [replay.Action("init"), replay.Action("install")])
            run.return_value = replay.subprocess.CompletedProcess([], 0, first.replace("0,0,", "1,0,", 1).encode(), b"")
            with self.assertRaisesRegex(replay.Invalid, "out of sequence"):
                replay.run_native(Path("/native-consumer"), [replay.Action("init")])

    def test_unsupported_row_leaves_obligation_open_and_compares_tail(self):
        expected = parse(trace_fixture())
        first = transcript(0, "init", "None", state())
        second = transcript(1, "install", "Refused", state(), observed=23, unsupported=True)
        third = transcript(2, "install", "Accepted", expected[1].state)
        with patch.object(replay, "run_native", return_value=replay.decode_native(first + second + third)):
            report = replay.replay_report(Path("/native-consumer"), {"sim/0.itf.json": [*expected, expected[1]]})
        self.assertFalse(report["ok"])
        self.assertEqual(report["matchedRows"], 2)
        self.assertEqual(report["unsupported"][0]["index"], 1)
        self.assertEqual(report["unsupported"][0]["laterMismatches"], 0)

    def test_omission_inventory_matches_model_and_pending_cuts_keep_prior_progress(self):
        import re

        model = Path(__file__).resolve().parents[3] / replay.MODEL
        names = set(re.findall(r"^  action (omit_[a-z_]+) =", model.read_text(), re.MULTILINE))
        controls = {control.name: control for control in replay.control_inventory()}
        self.assertEqual(set(controls), names)
        self.assertEqual(len(controls), 61)
        self.assertEqual(controls["omit_pending_cli_inode"].actions[-3:], (
            replay.Action("flushStartAck", 0), replay.Action("disturb", 26), replay.Action("flushStartAck", 1),
        ))
        self.assertEqual(controls["omit_pending_cli_inode"].decision, "Indeterminate")


if __name__ == "__main__":
    unittest.main()
