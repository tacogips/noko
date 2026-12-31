"""Exercise the seeded diagnostic CLI with synthetic, authenticated ITFs."""
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import expiry_join as join
import expiry_seeded as seeded
import expiry_witnesses as loss
from test_expiry_join import directed_rows, encoded, envelope, named_rows


class ExpirySeededTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.recordings = {}
        for (short, long) in seeded.PAIRS:
            for index, sample in enumerate(("Held", "Free")):
                rows = directed_rows(long.start, sample, "late")
                for _ in range(8):
                    pre = rows[-1]["x"]
                    rows.append({"x": loss.successor(pre, {
                        "op": {"kind": "stutter", "row": 12, "site": ""},
                        "prior": loss.projection(pre),
                    }, "None")})
                for lane in (short, long):
                    document = envelope(loss.MODEL, rows[:lane.edges + 1])
                    # Distinct recordings can have identical words and rows.
                    document["#meta"]["timestamp"] += index
                    cls.recordings[lane.name, index] = encoded(document)

    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.trace_root = self.root / "traces"
        self.named_dir = self.root / "named"
        self.named_dir.mkdir()
        model_root = Path(__file__).resolve().parents[2]
        argv = ["--model-root", str(model_root), "--named-dir", str(self.named_dir),
                "--trace-root", str(self.trace_root)]
        self.paths = {}
        for key in seeded.RECEIPT_SHA:
            self.paths[key] = self.root / (key + ".json")
            argv.extend(["--" + key.replace("_", "-"), str(self.paths[key])])
        self.argv = argv

        shared = dict(commit=join.HANDOFF_REVISION, raven=loss.RAVEN, path=join.HANDOFF,
                      primary=list(join.LOGICAL_RUNS), extras=[], status="passed",
                      commands=[[], self.named_command(join.HANDOFF, self.named_dir), [], [], []])
        named = {}
        for run, start in join.LOGICAL_RUNS.items():
            data = encoded(envelope(join.HANDOFF, named_rows(start)))
            filename = run + ".itf.json"
            (self.named_dir / filename).write_bytes(data)
            named[filename] = [12, join.sha(data)]
        frozen = {"desk-handoff7": dict(shared, vars=list(join.LOGICAL), named=named)}
        inputs = {f"tests/deskproof/{name}.qnt":
                  join.sha((model_root / f"tests/deskproof/{name}.qnt").read_bytes())
                  for name in ("handoff", "custody", "approval", "owner", "overlap", "install")}
        logical = dict(shared, steps=[0] * 5, inputs=inputs, log=str(self.root / "old-named.log"),
                       logSha256="1" * 64, outputs={f"named/{name}": pair[1] for name, pair in named.items()})
        common = dict(commit=loss.REVISION, pin=loss.RAVEN, model=loss.MODEL,
                      modelSha256=loss.MODEL_SHA, imports=[], raven="2" * 64)
        directed = self.receipt("directed")
        physical = dict(common, module="handoff_loss", logdir=str(self.trace_root),
                        commands={"directed": self.named_command(
                            loss.MODEL, self.trace_root / "directed", "--main", "handoff_loss")},
                        steps={"directed": directed}, expected={"directed": list(join.PHYSICAL_RUNS)},
                        traces={f"directed/{run}.itf.json": f"{index + 5:064x}"
                                for index, run in enumerate(join.PHYSICAL_RUNS)},
                        failedPrior={"exit": 133}, isolatedRetry={"reason": "synthetic"})
        self.docs = dict(logical_summary=logical, frozen_manifest=frozen, lossh2=physical)
        for short, long in seeded.PAIRS:
            for lane in (short, long):
                folder = self.trace_root / lane.name
                folder.mkdir(parents=True)
                receipt = self.receipt(lane.name)
                argv = ["quint", "run", loss.MODEL, "--main", "handoff_loss", "--init", lane.start,
                        "--step", "step", "--invariant", "safe", "--max-samples=2",
                        f"--max-steps={lane.edges}", "--backend", "rust", "--seed=12345", "--verbosity=1",
                        "--n-traces=2", "--out-itf", str(folder / "{seq}.itf.json")]
                if lane.complete:
                    self.docs[lane.receipt] = dict(common, **receipt, commands={lane.name: argv},
                                                   adapted=True, receipt={"count": 2}, traces={})
                else:
                    physical["steps"][lane.name] = receipt
                    physical["commands"][lane.name] = argv
                for index in range(2):
                    self.write_recording(lane, index, self.recordings[lane.name, index])

    @staticmethod
    def named_command(model, folder, *main):
        return ["quint", "test", model, *main, "--match", "_run$", "--backend", "rust",
                "--seed=12345", "--out-itf", str(folder / "{test}.itf.json")]

    def receipt(self, lane):
        return dict(exit=0, status="passed", duration=1, log=str(self.root / (lane + ".log")),
                    sha256="3" * 64)

    def write_recording(self, lane, index, data):
        relative = f"{lane.name}/{index}.itf.json"
        (self.trace_root / relative).write_bytes(data)
        self.docs[lane.receipt]["traces"][relative] = join.sha(data)

    def edit(self, lane, index, change):
        document = json.loads(self.recordings[lane.name, index])
        change(document)
        self.write_recording(lane, index, encoded(document))

    def invoke(self, *, rebind=True):
        digests = {}
        for key, document in self.docs.items():
            data = encoded(document)
            self.paths[key].write_bytes(data)
            digests[key] = join.sha(data)
        stdout = StringIO()
        with patch.object(seeded, "SAMPLES", 2), patch.object(
                seeded, "RECEIPT_SHA", digests if rebind else seeded.RECEIPT_SHA), redirect_stdout(stdout):
            code = seeded.main(self.argv)
        records = [json.loads(line) for line in stdout.getvalue().splitlines()]
        self.assertEqual("summary", records[-1]["type"])
        self.assertFalse(records[-1]["currentAcceptance"])
        return code, records

    @staticmethod
    def selected(records, kind, **fields):
        return [record for record in records if record["type"] == kind
                and all(record[key] == value for key, value in fields.items())]

    def test_all_lanes_match_both_ways_with_indexed_repeated_stutter(self):
        code, records = self.invoke()
        self.assertEqual(0, code, self.selected(records, "error"))
        self.assertEqual("matched", records[-1]["status"])
        self.assertEqual({"sim", "serial60", "full140", "serial140"},
                         {row["lane"] for row in self.selected(records, "forward")})
        for summary in self.selected(records, "forward"):
            self.assertEqual(2, summary["multiplicity"])
            self.assertEqual([0, 1], summary["matches"])
            self.assertEqual([], summary["missing"])
        self.assertEqual(8, len(self.selected(records, "seeded")))
        for row in self.selected(records, "seeded"):
            self.assertEqual(1, row["reverse"]["multiplicity"])
            self.assertEqual([], row["comparison"]["missingCuts"])
            self.assertEqual([], row["comparison"]["differences"])
            self.assertEqual(row["cuts"], [pair[1] for pair in row["comparison"]["comparedCuts"]])
            self.assertEqual(list(range(row["states"])),
                             sorted(row["cuts"] + [edge[0] for edge in row["epsilon"]]))
            if row["extent"] == "prefix":
                self.assertEqual(61, row["states"])
                self.assertEqual(7, len(row["cuts"]))
                self.assertEqual("probeReturn", row["endpoint"]["kind"])
            else:
                self.assertEqual(141, row["states"])
                self.assertEqual(12, len(row["cuts"]))
                self.assertEqual(9, sum(edge[1] == "stutter" for edge in row["epsilon"]))
                hidden = [edge for edge in row["epsilon"] if edge[1] == "brokenInput"]
                self.assertEqual(1, len(hidden))
                self.assertLess(hidden[0][0], row["cuts"][-1])
        for pair in self.selected(records, "positionalOverlap"):
            self.assertEqual(61, pair["comparedRows"])
            self.assertEqual(60, pair["endpointIndex"])
            self.assertTrue(pair["endpointEqual"])
            self.assertIsNone(pair["firstDifferentRow"])
        self.assertEqual(4, len(self.selected(records, "positionalOverlap")))

    def test_terminal_stutter_retains_full_transition_check(self):
        long = seeded.PAIRS[0][1]

        def mutate(doc):
            last = doc["states"][-1]["x"]
            last.update(blocked=False, recovery="Idle")

        self.edit(long, 0, mutate)
        code, records = self.invoke()
        self.assertEqual(1, code)
        errors = self.selected(records, "error", detail="transition differs", index=140)
        self.assertEqual({"x.blocked", "x.recovery"}, {item["field"] for item in errors[0]["fields"]})
        self.assertEqual(139, errors[0]["preimageIndex"])

    def test_first_stutter_prior_is_recomputed_after_recovery(self):
        long = seeded.PAIRS[0][1]

        def mutate(doc):
            recovery = doc["states"][131]["x"]
            doc["states"][132]["x"]["prior"] = recovery["prior"]

        self.edit(long, 0, mutate)
        code, records = self.invoke()
        self.assertEqual(1, code)
        error, = [row for row in self.selected(records, "error")
                  if row.get("index") == 132 and "x.prior.spent" in row["detail"]]
        self.assertEqual(131, error["preimageIndex"])
        self.assertEqual(["x.prior.spent"], [item["field"] for item in error["fields"]])

    def test_cut_result_slot_and_history_diffs_after_word_match(self):
        long = seeded.PAIRS[0][1]

        def mutate(doc):
            post = next(row["x"] for row in doc["states"] if row["x"]["dispatched"]
                        and row["x"]["last"]["op"] == "childFailure")
            post["last"]["result"] = "Indeterminate"
            post["history"]["prevFailure"] = "None"
            post["observed"] = "Indeterminate"
            post["referenceHeld"] = False

        self.edit(long, 0, mutate)
        code, records = self.invoke()
        self.assertEqual(1, code)
        row, = self.selected(records, "seeded", lane=long.name, sample=0)
        self.assertTrue(row["comparison"]["matched"])
        difference, = row["comparison"]["differences"]
        self.assertEqual(10, difference["logical"]["index"])
        self.assertEqual(row["cuts"][10], difference["physical"]["index"])
        self.assertEqual({"projection.last.result", "projection.history.prevFailure",
                          "projection.s.childResult", "projection.s.keyHeld"},
                         {item["field"] for item in difference["fields"]})

    def test_exact_high_serial_operand_and_binding_control_both_match_directions(self):
        short = seeded.PAIRS[1][0]

        def mutate(doc):
            x = doc["states"][14]["x"]
            x["operand"]["key"]["#bigint"] = str(loss.SERIAL_MAX - 1)
            x["operand"]["input"]["consent"] = False

        self.edit(short, 0, mutate)
        code, records = self.invoke()
        self.assertEqual(1, code)
        row, = self.selected(records, "seeded", lane=short.name, sample=0)
        self.assertEqual(dict(matches=[], multiplicity=0, extra=True), row["reverse"])
        forward, = self.selected(records, "forward", lane=short.name)
        self.assertEqual([1], forward["matches"])
        self.assertEqual([0], forward["missing"])
        mismatch, = row["comparison"]["differences"]
        self.assertEqual({"operand.key", "operand.input.consent"}, {item["field"] for item in mismatch["fields"]})
        self.assertEqual([], row["comparison"]["missingCuts"])

    def test_swapped_start_label_does_not_supply_decoded_start(self):
        normal, serial = seeded.PAIRS[0][0], seeded.PAIRS[1][0]
        document = json.loads(self.recordings[serial.name, 0])
        document["#meta"]["timestamp"] += 100
        self.write_recording(normal, 0, encoded(document))
        code, records = self.invoke()
        self.assertEqual(1, code)
        row, = self.selected(records, "seeded", lane=normal.name, sample=0)
        self.assertEqual("init", row["expectedStart"])
        self.assertEqual("serialInit", row["start"])
        self.assertEqual(1, row["reverse"]["multiplicity"])
        self.assertTrue(row["reverse"]["extra"])
        serial_name = next(name for name, start in join.LOGICAL_RUNS.items() if start == "serialInit")
        self.assertEqual([serial_name], row["reverse"]["matches"])
        forward, = self.selected(records, "forward", lane=normal.name)
        self.assertEqual([0], forward["missing"])
        self.assertEqual([dict(sample=0, logical=serial_name)], forward["unexpectedMatches"])

    def test_positional_endpoint_reports_all_fields_and_original_indices(self):
        short, long = seeded.PAIRS[0]
        self.edit(short, 0, lambda doc: doc["states"][60]["x"].update(parent="Parked", busy=False))
        code, records = self.invoke()
        self.assertEqual(1, code)
        pair, = self.selected(records, "positionalOverlap", short="sim/0.itf.json", long="full140/0.itf.json")
        self.assertFalse(pair["endpointEqual"])
        self.assertEqual(60, pair["firstDifferentRow"])
        mismatch, = self.selected(records, "positionalDifference", short=pair["short"], long=pair["long"])
        self.assertEqual(60, mismatch["shortRow"]["index"])
        self.assertEqual(60, mismatch["longRow"]["index"])
        self.assertEqual({"x.parent", "x.busy"}, {field["field"] for field in mismatch["fields"]})
        row, = self.selected(records, "seeded", lane=short.name, sample=0)
        self.assertTrue(row["comparison"]["matched"])

    def test_bad_metadata_and_typed_values_with_authenticating_digest(self):
        short, long = seeded.PAIRS[0]
        serial, serial_long = seeded.PAIRS[1]
        self.edit(short, 0, lambda doc: doc["states"][2]["#meta"].update(index=True))
        self.edit(short, 1, lambda doc: doc["states"][0]["x"].update(dispatched=0))
        self.edit(long, 0, lambda doc: doc["#meta"].update(source=join.HANDOFF))
        self.edit(long, 1, lambda doc: doc["states"].pop())
        self.edit(serial, 0, lambda doc: doc["states"][0]["x"]["ticket"].update({"#bigint": "00"}))
        self.edit(serial_long, 0, lambda doc: doc["states"][2]["x"]["spent"]["#set"].append(
            doc["states"][2]["x"]["spent"]["#set"][0]))
        code, records = self.invoke()
        self.assertEqual(1, code)
        details = [entry["detail"] for entry in self.selected(records, "error")]
        for expected in ("index: expected 2", "expected bool", "model source", "exactly 141",
                         "canonical #bigint", "duplicate edge"):
            self.assertTrue(any(expected in detail for detail in details), expected)

    def test_missing_extra_and_trace_digest_mismatch_are_visible(self):
        short, long = seeded.PAIRS[0]
        (self.trace_root / short.name / "0.itf.json").unlink()
        (self.trace_root / long.name / "1000.itf.json").write_bytes(b"{}")
        (self.trace_root / long.name / "1.itf.json").write_bytes(b"{}")
        code, records = self.invoke()
        self.assertEqual(1, code)
        details = [entry["detail"] for entry in self.selected(records, "error")]
        self.assertIn("missing inventory entry", details)
        self.assertIn("extra inventory entry", details)
        self.assertIn("trace SHA-256 differs from manifest", details)
        row, = self.selected(records, "forward", lane=long.name)
        self.assertEqual([1], row["missing"])

    def test_duplicate_manifest_recording_even_with_all_inventory_paths(self):
        lane = seeded.PAIRS[0][0]
        self.write_recording(lane, 1, self.recordings[lane.name, 0])
        code, records = self.invoke()
        self.assertEqual(1, code)
        self.assertIn("duplicate original trace digest", self.selected(records, "error")[0]["detail"])

    def test_rejects_manifest_provenance_and_original_root_drift(self):
        code, records = self.invoke(rebind=False)
        self.assertEqual(1, code)
        self.assertIn("historical receipt SHA-256 differs", self.selected(records, "error")[0]["detail"])

        position = self.argv.index("--trace-root") + 1
        original = self.argv[position]
        self.argv[position] = str(self.root)
        code, records = self.invoke()
        self.assertEqual(1, code)
        self.assertIn("original manifest logdir", self.selected(records, "error")[0]["detail"])
        self.argv[position] = original

        self.docs["lossh2"]["steps"]["sim"]["exit"] = False
        code, records = self.invoke()
        self.assertEqual(1, code)
        self.assertIn("historical exit or status differs", self.selected(records, "error")[0]["detail"])

    def test_rejects_switched_recorded_init_command(self):
        self.docs["lossh6s"]["commands"]["serial140"][6] = "init"
        code, records = self.invoke()
        self.assertEqual(1, code)
        self.assertIn("historical command differs", self.selected(records, "error")[0]["detail"])

    def test_rejects_nonregular_and_oversized_originals(self):
        short, long = seeded.PAIRS[0]
        path = self.trace_root / short.name / "0.itf.json"
        path.unlink()
        os.mkfifo(path)
        path = self.trace_root / long.name / "0.itf.json"
        with path.open("wb") as stream:
            stream.truncate(seeded.ITF_LIMIT + 1)
        code, records = self.invoke()
        self.assertEqual(1, code)
        details = [entry["detail"] for entry in self.selected(records, "error")]
        self.assertTrue(any("regular original file" in detail for detail in details))
        self.assertTrue(any("exceeds" in detail for detail in details))

    def test_missing_and_unknown_arguments_fail_before_opening_evidence(self):
        for argv in ([], self.argv + ["--trace-roo", "other"]):
            with self.subTest(argv=argv), redirect_stderr(StringIO()), self.assertRaises(SystemExit) as failure:
                seeded.main(argv)
            self.assertEqual(2, failure.exception.code)


if __name__ == "__main__":
    unittest.main()
