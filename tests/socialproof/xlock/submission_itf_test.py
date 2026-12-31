"""Synthetic controls for the public retained-run, trace and schedule APIs."""

from copy import deepcopy
from dataclasses import asdict, replace
import json
from pathlib import Path
import tempfile
import unittest

from submission_itf import (
    DIRECTED, DIRECTED_NAMES, EXPECTED_NAMES, MODEL, MODEL_SHA256, SIMULATION_NAMES,
    TraceError, corpus, decode_trace, load_run, load_trace, sha256,
)
from submission_itf_schedule import Boundary, Clock, Cut, Invocation, Peer, map_schedule, plan_trace
from submission_itf_types import INITIAL_INPUT, INITIAL_STATE, Input


DENIED = "named/denied_run.itf.json"
SIM = "sim/0.itf.json"
MODEL_FILE = Path(__file__).with_name(Path(MODEL).name)


def itf_value(value):
    if type(value) is int:
        return {"#bigint": str(value)}
    if type(value) is dict:
        return {key: itf_value(v) for key, v in value.items()}
    if type(value) is tuple:
        return [itf_value(v) for v in value]
    return value


def wire(event, state, index):
    return {"#meta": {"index": index}, "input": itf_value(asdict(event)),
            "state": itf_value(asdict(state))}


def encode(value):
    return json.dumps(value, separators=(",", ":")).encode()


def sample():
    fixture = replace(INITIAL_STATE, leaf="absent")
    idle = fixture.callers[1]
    entered = replace(idle, stage="applyPreview")
    denied = replace(idle, stage="done", cause="wrongConfirmation",
                     result=replace(idle.result, category="Denied"))
    entered_state = replace(fixture, callers=(idle, entered, idle))
    denied_state = replace(fixture, callers=(idle, denied, idle))
    return {
        "#meta": {
            "format": "ITF",
            "format-description": "https://apalache-mc.org/docs/adr/015adr-trace.html",
            "source": MODEL,
            "status": "ok",
            "description": "Created by Quint on Fri Jan 01 2027 00:39:17 GMT+0900",
            "timestamp": 1798731557267,
        },
        "vars": ["input", "state"],
        "states": [
            wire(INITIAL_INPUT, INITIAL_STATE, 0),
            wire(Input("fixture", 0, "absent", -1, 0, 0, False), fixture, 1),
            wire(Input("enter", 2, "apply", -1, 299, 299, False), entered_state, 2),
            wire(Input("preview", 2, "wrongConfirmation", -1, 0, 0, False), denied_state, 3),
        ],
    }


def summary(digest, member):
    main = Path(MODEL).stem
    outputs = {name: sha256(name.encode()) for name in EXPECTED_NAMES}
    outputs[member] = digest
    return {
        "commit": "1" * 40,
        "raven": "2" * 40,
        "path": MODEL,
        "inputs": {MODEL: MODEL_SHA256},
        "commands": [
            ["raven", "quint", "check", MODEL],
            ["quint", "test", MODEL, "--main", main, "--match", "_run$", "--backend", "rust",
             "--seed=12345", "--out-itf", "/retained/named/{test}.itf.json"],
            ["quint", "run", MODEL, "--main", main, "--init", "init", "--step", "step",
             "--invariant", "safe", "--max-samples=1000", "--max-steps=60", "--backend",
             "rust", "--seed=12345", "--verbosity=1", "--n-traces=1000", "--out-itf",
             "/retained/sim/{seq}.itf.json"],
        ],
        "steps": [{"index": i, "exit": 0, "duration": 1.5, "log": f"/retained/{i}.log",
                   "logSha256": "3" * 64} for i in range(3)],
        "primary": list(DIRECTED),
        "outputs": outputs,
    }


class SubmissionITFTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.summary_file = self.root / "summary.json"

    def load_summary(self, value, *, pin=None, model=MODEL_FILE):
        data = encode(value)
        self.summary_file.write_bytes(data)
        return load_run(self.summary_file, pin or sha256(data), model)

    def bind(self, raw, member=DENIED):
        return self.load_summary(summary(sha256(raw), member))

    def decode(self, value, member=DENIED):
        raw = encode(value)
        return decode_trace(self.bind(raw, member), member, raw)

    def test_ingest_and_plan_from_retained_files(self):
        raw = encode(sample())
        run = self.bind(raw)
        path = self.root / "transport.itf.json"
        path.write_bytes(raw)
        trace = load_trace(run, DENIED, path)
        plan = plan_trace(trace)
        self.assertEqual(trace.commitment.sha256, sha256(raw))
        self.assertEqual(trace.commitment.summary_sha256, run.summary_sha256)
        self.assertEqual(trace.commitment.input_key, run.input_key)
        self.assertEqual((trace.commitment.seed, trace.commitment.max_post_states), (12345, 3))
        self.assertEqual(plan.schedule.fixture, "absent")
        self.assertEqual([(l.invocation, l.confirmation) for l in plan.schedule.launches],
                         [(Invocation(2, 1), "mismatch")])
        self.assertEqual([t.checkpoint for t in plan.schedule.targets], [0, 1, 2, 3])
        self.assertEqual(plan.expectations[-1].state.callers[1].result.category, "Denied")

    def test_trace_hash_binds_even_schema_valid_state_and_run_name(self):
        value = sample()
        raw = encode(value)
        run = self.bind(raw)
        value["states"][-1]["state"]["callers"][1]["result"]["category"] = "Unknown"
        for member, received in ((DENIED, encode(value)), (SIM, raw), (DENIED, raw + b"\n")):
            with self.subTest(member=member), self.assertRaisesRegex(TraceError, "digest mismatch"):
                decode_trace(run, member, received)
        with self.assertRaisesRegex(TraceError, "unknown committed trace name"):
            decode_trace(run, "sim/000.itf.json", raw)

    def test_duplicate_json_members_at_all_depths(self):
        original = encode(sample())
        needles = (b'"vars":["input","state"]', b'"index":0', b'"#bigint":"0"',
                   b'"durable":false')
        for needle in needles:
            raw = original.replace(needle, needle + b"," + needle, 1)
            with self.subTest(needle=needle), self.assertRaisesRegex(TraceError, "duplicate"):
                decode_trace(self.bind(raw), DENIED, raw)
        data = encode(summary(sha256(original), DENIED))
        altered = data.replace(b'"primary":', b'"primary":[],"primary":', 1)
        self.summary_file.write_bytes(altered)
        with self.assertRaisesRegex(TraceError, "duplicate"):
            load_run(self.summary_file, sha256(altered), MODEL_FILE)

    def test_manifest_requires_trusted_hash_model_bounds_options_and_names(self):
        base = summary(sha256(encode(sample())), DENIED)
        with self.assertRaisesRegex(TraceError, "summary digest mismatch"):
            self.load_summary(base, pin="0" * 64)

        controls = (
            ("seed", lambda s: s["commands"][2].__setitem__(-5, "--seed=42")),
            ("bound", lambda s: s["commands"][2].__setitem__(12, "--max-steps=61")),
            ("command order", lambda s: s["commands"].reverse()),
            ("output root", lambda s: s["commands"][1].__setitem__(-1, "/other/named/{test}.itf.json")),
            ("ordered names", lambda s: s["primary"].reverse()),
            ("missing trace", lambda s: s["outputs"].pop(SIM)),
            ("extra trace", lambda s: s["outputs"].__setitem__("sim/1000.itf.json", "f" * 64)),
            ("copied trace digest", lambda s: s["outputs"].__setitem__(SIM, s["outputs"][DENIED])),
            ("digest variant", lambda s: s["outputs"].__setitem__(SIM, "A" * 64)),
            ("step index", lambda s: s["steps"][0].__setitem__("index", False)),
            ("step exit", lambda s: s["steps"][2].__setitem__("exit", 1)),
            ("model commitment", lambda s: s["inputs"].__setitem__(MODEL, "0" * 64)),
        )
        for label, mutation in controls:
            modified = deepcopy(base)
            mutation(modified)
            with self.subTest(label=label), self.assertRaises(TraceError):
                self.load_summary(modified)
        changed_model = self.root / "changed.qnt"
        changed_model.write_bytes(MODEL_FILE.read_bytes() + b"\n")
        with self.assertRaisesRegex(TraceError, "model digest mismatch"):
            self.load_summary(base, model=changed_model)

    def test_closed_shape_types_and_variants(self):
        controls = (
            ("vars order", ("vars",), ["state", "input"]),
            ("metadata", ("#meta", "status"), "violation"),
            ("source", ("#meta", "source"), "foreign.qnt"),
            ("timestamp bool", ("#meta", "timestamp"), True),
            ("row bool", ("states", 0, "#meta", "index"), False),
            ("bigint number", ("states", 2, "input", "actor"), 2),
            ("bigint syntax", ("states", 2, "input", "actor", "#bigint"), "02"),
            ("operation", ("states", 2, "input", "op"), "newLock"),
            ("variant", ("states", 3, "input", "value"), "EIO"),
            ("slot", ("states", 3, "input", "slot", "#bigint"), "0"),
            ("actor", ("states", 2, "input", "actor", "#bigint"), "3"),
            ("clock pair", ("states", 2, "input", "tick", "#bigint"), "301"),
            ("ok bool", ("states", 3, "input", "ok"), 0),
            ("unused ok", ("states", 3, "input", "ok"), True),
            ("state cardinality", ("states", 1, "state", "callers"), []),
            ("fd mutant", ("states", 3, "state", "callers", 1, "fd", "#bigint"), "2"),
            ("initial state", ("states", 0, "state", "leaf"), "absent"),
            ("unrelated state", ("states", 3, "state", "host"), True),
            ("stage drift", ("states", 2, "state", "callers", 1, "stage"), "readApply"),
            ("record state", ("states", 1, "state", "records", 2), "corrupt"),
            ("result category", ("states", 3, "state", "callers", 1, "result", "category"), "Busy"),
        )
        for label, path, replacement in controls:
            value = sample()
            parent = value
            for key in path[:-1]:
                parent = parent[key]
            parent[path[-1]] = replacement
            with self.subTest(label=label), self.assertRaises(TraceError):
                self.decode(value)
        for add in (True, False):
            value = sample()
            state = value["states"][0]["state"]
            if add:
                state["extra"] = None
            else:
                del state["peer"]
            with self.assertRaisesRegex(TraceError, "State members"):
                self.decode(value)

    def test_row_order_and_counts_even_when_bytes_have_commitment(self):
        original = sample()
        self.assertIsNone(self.decode(original, SIM).commitment.named_state_count)
        for label, rows, member in (
            ("missing", original["states"][:-1], DENIED),
            ("extra", original["states"] + original["states"][-1:], DENIED),
            ("reordered", original["states"][:2] + original["states"][:1:-1], DENIED),
            ("bound", original["states"] * 16, SIM),
            ("empty", [], SIM),
        ):
            with self.subTest(label=label), self.assertRaises(TraceError):
                self.decode(dict(original, states=rows), member)

    def test_corpus_requires_complete_inventory(self):
        for name in EXPECTED_NAMES:
            path = self.root / name
            path.parent.mkdir(exist_ok=True)
            path.touch()
        self.assertEqual(corpus(self.root), EXPECTED_NAMES)
        self.assertEqual(corpus(self.root, named_only=True), DIRECTED_NAMES)
        (self.root / SIMULATION_NAMES[-1]).unlink()
        with self.assertRaisesRegex(TraceError, "sim trace inventory differs"):
            corpus(self.root)
        (self.root / "named/extra.itf.json").touch()
        with self.assertRaisesRegex(TraceError, "named trace inventory differs"):
            corpus(self.root, named_only=True)

    def test_schedule_keeps_read_and_syscall_results_out_of_controls(self):
        trace = self.decode(sample())
        event = trace.rows[-1].input
        denied = replace(event, value="apply")
        allowed = replace(denied, ok=True)
        start = tuple(r.input for r in trace.rows[:-1])
        for first, second in (
            (denied, allowed),
            (Input("readApply", 2, "missing", 0, 0, 0, False),
             Input("readApply", 2, "verified", 0, 0, 0, False)),
            (Input("exclusive", 2, "EEXIST", -1, 0, 0, False),
             Input("exclusive", 2, "EIO", -1, 0, 0, False)),
            (Input("closeRejected", 2, "EWOULDBLOCK", -1, 0, 0, True),
             Input("closeRejected", 2, "EWOULDBLOCK", -1, 0, 0, False)),
            (Input("send", 2, "allowed", -1, 299, 299, False),
             Input("send", 2, "denied", -1, 299, 299, False)),
        ):
            with self.subTest(op=first.op):
                self.assertEqual(map_schedule(start + (first,)), map_schedule(start + (second,)))

    def test_schedule_retains_distinct_lifetimes_and_control_boundaries(self):
        def event(op, actor, value, slot=-1, wall=0, tick=0):
            return Input(op, actor, value, slot, wall, tick, False)

        inputs = (
            INITIAL_INPUT, event("fixture", 0, "absent"), event("enter", 2, "apply", -1, 299, 299),
            event("readApply", 2, "verified", 0), event("readStatus", 2, "verified", 0),
            event("nest", 2, "apply", -1, 299, 299), event("lookup", 3, "opened"),
            event("send", 2, "allowed", -1, 299, 299), event("observe", 2, "lost"),
            event("beforeReceipt", 2, "stop"), event("crash", 2, "release"),
            event("enter", 2, "status", -1, 301, 301), event("readStatus", 2, "verified", 0),
        )
        schedule = map_schedule(inputs)
        first, nested, standalone = schedule.launches
        self.assertEqual(first.invocation, Invocation(2, 1))
        self.assertEqual(nested.parent, first.invocation)
        self.assertEqual(schedule.targets[6].invocation, Invocation(3, 1))
        self.assertEqual(standalone.invocation, Invocation(2, 2))
        self.assertEqual(standalone.standalone_reader_role, 1)
        apply_read, delegated_read = schedule.targets[3:5]
        self.assertEqual(apply_read.site.record_kind, delegated_read.site.record_kind)
        self.assertNotEqual(apply_read.site.scope, delegated_read.site.scope)
        self.assertEqual(schedule.targets[-1].occurrence, 1)
        self.assertEqual(schedule.controls, (Clock(7, Invocation(2, 1), "send", 299, 299),
                                            Peer(8, Invocation(2, 1), "accept_and_drop_reply"),
                                            Cut(9, Invocation(2, 1), 6, 1, False),
                                            Boundary(10, 9, Invocation(2, 1), "crash")))


if __name__ == "__main__":
    unittest.main()
