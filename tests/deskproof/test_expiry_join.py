"""Synthetic positive and negative controls for the historical ITF reader."""
from copy import deepcopy
from contextlib import redirect_stdout
from dataclasses import replace
from io import StringIO
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import expiry_join as join
import expiry_witnesses as loss


def wire(value):
    if type(value) is int:
        return {"#bigint": str(value)}
    if isinstance(value, loss.EdgeSet):
        return {"#set": [wire(member) for member in value]}
    if type(value) is dict:
        return {key: wire(item) for key, item in value.items()}
    return value


def envelope(model, states):
    return {
        "#meta": {"format": "ITF", "format-description": join.ITF_URL, "source": model, "status": "ok",
                  "description": "Created by Quint on Fri Jan 01 2027 00:39:17 GMT+0900",
                  "timestamp": 1798731557000},
        "vars": list(states[0]),
        "states": [dict(wire(state), **{"#meta": {"index": index}}) for index, state in enumerate(states)],
    }


def named_rows(start):
    """Construct the synthetic named word directly from schema 3 milestones."""
    serial = loss.seed(start)
    slot = dict(
        phase="Idle", child="None", disk="Idle", durable="Idle", pending="None", ack="None",
        visible=False, premature=False, committed=False, offer=0, serial=serial,
        ticket=0, lastTicket=0, generation=0, nextSession=1, mode="Instance",
        frozen=dict(loss.A), actual=dict(loss.A), reviewed=False, owner=True, live=True, stop=False,
        exited=False, locked=False, uncertain=False, blocked=False, retryable=False, reaped=False,
        orphan=False, peer="None", reserved=False, abandoned=False, mkdir=False, started=False,
        issued=0, winner="None", loss="None", status="Idle", physical=True, takenSerial=0,
        takenKey=0, offerKey=0, hubCounter=0, keyHeld=False, sendCut="None", fileSynced=False,
        childFailure="None", childResult="None", pid=0, birth=0, waited="None", elapsed=0,
        termSent=False, killSent=False,
    )
    history = dict(prevFailure="None", prevResult="None", exchange="None", expected="None")
    changes = (
        (("init", "physical", serial, loss.A, "Idle"), {}),
        (("offerSuccessor", "", 1, loss.A, "Published"), dict(offer=serial + 1, serial=serial + 1, offerKey=1)),
        (("offerTakeExact", "", serial + 1, loss.A, "Taken"),
         dict(offer=0, offerKey=0, takenSerial=serial + 1, takenKey=1)),
        (("allocateTicket", "", 1, loss.A, "Allocated"), dict(ticket=1, hubCounter=1)),
        (("review", "Concurrent", 1, loss.B, "Affirmative"),
         dict(frozen=loss.B, actual=loss.B, mode="Concurrent", reviewed=True)),
        (("launch", "Concurrent", 1, loss.B, "Pending"), dict(lastTicket=1, phase="Enqueued", status="Pending")),
        (("spawn", "Concurrent", 1, loss.B, "Pending"),
         dict(phase="Active", child="Intent", disk="Intent", durable="Intent", generation=1, pid=1, birth=1)),
        (("enterKey", "", 1, loss.B, "Locked"), dict(keyHeld=True)),
        (("frame", "Prepare", 1, loss.B, "Prepared"), dict(pending="Prepared")),
        (("loss", "expiry", 1, loss.B, "Interrupted"),
         dict(live=False, stop=True, loss="expiry", status="Requested", childFailure=loss.FAILURE)),
        (("childFailure", "", 1, loss.B, loss.FAILURE), dict(childResult=loss.FAILURE)),
        (("persist", "broken", 1, loss.B, "Requested"), dict(pending="None")),
    )
    rows = []
    for event, update in changes:
        history = dict(history, prevFailure=slot["childFailure"], prevResult=slot["childResult"])
        if event[0] == "frame":
            history["exchange"] = "Prepare"
        if event[0] == "loss":
            history["expected"] = loss.FAILURE
        slot = dict(slot, **update)
        rows.append(dict(dispatched=True, history=history, last=loss.event(*event), s=slot))
    return rows


def directed_rows(start, sample, completion):
    """Drive explicit synthetic edge orders through the existing loss interpreter."""
    states = [loss.initial(start)]

    def move(*edges):
        for kind in edges:
            pre = states[-1]
            post = dict(op=edge(kind), prior=loss.projection(pre))
            states.append(loss.successor(pre, post, "None"))

    def edge(kind):
        pre = states[-1]
        return dict(kind=kind, row=loss.EDGE_ROWS.get(kind, pre["probeRow"]),
                    site=loss.probe_site(pre) if kind in loss.PROBE_EDGES
                    else "broken" if kind == "brokenInput" else "")

    def probe():
        move("probeRequest", "probeSample", "probeReturn")

    def observe():
        probe()
        probe()
        move("reply")
        probe()

    def broken():
        probe()
        move("brokenInput", "installFault", "afterFileSync", "restoreFault")
        probe()
        move("writeFailure", "stop")
        probe()
        probe()
        move("reply")
        probe()

    probe()
    for _ in range(5):
        probe()
        move("reply")
        probe()
    for _ in range(5):
        probe()
    move("reply")
    probe()
    probe()
    move("acquire")
    probe()
    move("reply")
    probe()
    probe()
    move("beginPrepare")
    probe()
    move("reply")
    probe()

    if (sample, completion) == ("Free", "early"):
        move("probeRequest", "probeSample", "deadline", "callbackFalse", "refuse", "probeReturn",
             "release", "writeResult", "writeCompletion", "childExit")
        probe()
    else:
        probe()
        move("deadline")
        if sample == "Free":
            move("callbackFalse", "refuse", "probeRequest", "release", "probeSample", "probeReturn")
        elif completion == "early":
            move("probeRequest", "probeSample", "callbackFalse", "refuse", "release",
                 "writeResult", "writeCompletion", "probeReturn")
        else:
            probe()
    move("reply")
    probe()
    if (sample, completion) == ("Held", "late"):
        move("callbackFalse", "refuse", "release")
    if completion == "late":
        move("writeResult", "writeCompletion")
    observe()
    if (sample, completion) in (("Held", "early"), ("Free", "late")):
        move("childExit")
    broken()
    if (sample, completion) == ("Held", "late"):
        move("childExit")
    move("exactWait", "publishBlocked", "recover", "stutter")
    return [dict(x=state) for state in states]


def encoded(document):
    return json.dumps(document, separators=(",", ":")).encode()


def synthetic(name, start, model, document):
    data = encoded(document)
    original = f"/synthetic/{name}.itf.json"
    count = join.CUT_COUNT if model == join.HANDOFF else join.DIRECTED_COUNT
    return join.Member(name, start, model, join.sha(data), count, original), data


class ExpiryJoinTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.named = [
            synthetic(name, start, join.HANDOFF, envelope(join.HANDOFF, named_rows(start)))
            for name, start in join.LOGICAL_RUNS.items()
        ]
        cls.directed = [
            synthetic(name, start, loss.MODEL, envelope(loss.MODEL, directed_rows(start, sample, timing)))
            for name, (start, sample, timing) in join.PHYSICAL_RUNS.items()
        ]

    def index(self, entries):
        errors = []
        witnesses = []
        for member, data in entries:
            witness = join.decode(member, Path(member.name + ".itf.json"), data)
            witnesses.append(witness)
            errors.extend(join.index_witness(witness))
        return witnesses, errors

    def mutate(self, entry, edit):
        member, data = entry
        document = json.loads(data)
        edit(document)
        data = encoded(document)
        return replace(member, sha256=join.sha(data)), data

    def test_two_starts_all_cuts_and_hidden_occurrences(self):
        logical, errors = self.index(self.named)
        physical, physical_errors = self.index(self.directed)
        errors.extend(physical_errors)
        result = join.join(logical, physical, errors)
        self.assertEqual([], errors)
        self.assertEqual([4, 4], [entry["multiplicity"] for entry in result["forward"]])
        self.assertEqual([1] * 8, [entry["multiplicity"] for entry in result["reverse"]])
        self.assertEqual(8, len(result["comparisons"]))
        self.assertEqual([], result["missing"])
        self.assertEqual([], result["extra"])
        exit_indices = set()
        for word in result["physical"]:
            self.assertEqual(12, len(word["cuts"]))
            self.assertEqual(54, len(word["cuts"][11]["projection"]["s"]))
            self.assertEqual(121, len(word["epsilon"]))
            positions = sorted(entry["index"] for entry in word["cuts"] + word["epsilon"])
            self.assertEqual(list(range(133)), positions)
            broken = [entry for entry in word["epsilon"] if entry["edge"]["kind"] == "brokenInput"]
            self.assertEqual(1, len(broken))
            self.assertEqual("persist", broken[0]["operand"]["op"])
            self.assertEqual(10, broken[0]["row"])
            self.assertLess(broken[0]["index"], word["cuts"][11]["index"])
            self.assertEqual("persist", word["cuts"][11]["projection"]["last"]["op"])
            exit_indices.add(next(edge["index"] for edge in word["epsilon"] if edge["edge"]["kind"] == "childExit"))
            self.assertEqual(["exactWait", "publishBlocked", "recover", "stutter"],
                             [edge["edge"]["kind"] for edge in word["epsilon"][-4:]])
        self.assertEqual(3, len(exit_indices))

    def test_result_slot_and_history_differences_after_match(self):
        def edit(document):
            row = document["states"][10]
            row["last"]["result"] = "Indeterminate"
            row["s"]["childResult"] = "Indeterminate"
            row["s"]["locked"] = True
            row["s"]["keyHeld"] = False
            row["history"]["prevFailure"] = "None"

        logical, errors = self.index([self.mutate(self.named[0], edit), self.named[1]])
        physical, physical_errors = self.index(self.directed)
        errors.extend(physical_errors)
        result = join.join(logical, physical, errors)
        self.assertEqual(4, result["forward"][0]["multiplicity"])
        self.assertEqual(4, len(errors))
        for comparison in result["comparisons"][:4]:
            self.assertTrue(comparison["matched"])
            failure = comparison["firstDifference"]
            self.assertEqual(10, failure["logical"]["index"])
            self.assertEqual(10, failure["physical"]["row"])
            self.assertEqual("Interrupted", failure["logicalPreimage"]["last"]["result"])
            self.assertEqual(
                {"projection.history.prevFailure", "projection.last.result", "projection.s.childResult",
                 "projection.s.locked", "projection.s.keyHeld"},
                {entry["field"] for entry in failure["fields"]},
            )

    def test_binding_change_yields_empty_matches_in_both_directions(self):
        def edit(document):
            document["states"][4]["last"]["input"]["consent"] = False

        logical, errors = self.index([self.mutate(self.named[0], edit), self.named[1]])
        physical, physical_errors = self.index(self.directed)
        errors.extend(physical_errors)
        result = join.join(logical, physical, errors)
        self.assertEqual([0, 4], [entry["multiplicity"] for entry in result["forward"]])
        self.assertEqual([0] * 4 + [1] * 4, [entry["multiplicity"] for entry in result["reverse"]])
        self.assertEqual(1, len(result["missing"]))
        self.assertEqual(4, len(result["extra"]))
        self.assertEqual("operand.input.consent", result["comparisons"][0]["firstDifference"]["fields"][0]["field"])

    def test_off_by_one_high_serial_changes_exact_word_key(self):
        def edit(document):
            document["states"][2]["last"]["key"]["#bigint"] = "72057594037927934"

        logical, errors = self.index([self.named[0], self.mutate(self.named[1], edit)])
        physical, physical_errors = self.index(self.directed)
        errors.extend(physical_errors)
        result = join.join(logical, physical, errors)
        self.assertEqual([4, 0], [entry["multiplicity"] for entry in result["forward"]])
        failure = result["comparisons"][4]["firstDifference"]["fields"][0]
        self.assertEqual(("operand.key", 72057594037927934, 72057594037927935),
                         (failure["field"], failure["expected"], failure["actual"]))

    def test_missing_and_duplicate_occurrences_are_counted(self):
        logical, errors = self.index(self.named)
        physical, physical_errors = self.index(self.directed)
        errors.extend(physical_errors)
        duplicate = join.join(logical, [*physical, physical[0]], errors)
        self.assertEqual(5, duplicate["forward"][0]["multiplicity"])
        self.assertEqual("word multiplicity differs", errors[0]["detail"])
        errors = []
        missing = join.join(logical, physical[1:], errors)
        self.assertEqual(3, missing["forward"][0]["multiplicity"])
        self.assertEqual("word multiplicity differs", errors[0]["detail"])

    def test_schedule_labels_do_not_supply_observations(self):
        # Keep the held/late identity while giving it otherwise valid free/late bytes.
        wanted, _ = self.directed[0]
        _, data = self.directed[2]
        _, errors = self.index([(replace(wanted, sha256=join.sha(data)), data)])
        self.assertTrue(any(change["field"] == "schedule.loss.sample"
                            for error in errors for change in error.get("differences", [])))

    def test_switched_originals_use_decoded_starts(self):
        ordinary, _ = self.directed[0]
        _, ceiling_data = self.directed[4]
        switched = replace(ordinary, sha256=join.sha(ceiling_data)), ceiling_data
        logical, errors = self.index(self.named)
        physical, physical_errors = self.index([switched, *self.directed[1:]])
        errors.extend(physical_errors)
        result = join.join(logical, physical, errors)
        self.assertEqual([3, 5], [entry["multiplicity"] for entry in result["forward"]])
        self.assertEqual("serialInit", result["physical"][0]["start"])
        self.assertEqual("init", result["physical"][0]["expectedStart"])
        self.assertTrue(any(change["field"] == "x.start"
                            for error in errors for change in error.get("differences", [])))

    def test_dispatched_operand_and_hidden_edge_tampering(self):
        def edit(document):
            rows = document["states"]
            for row in rows:
                x = row["x"]
                if x["op"]["kind"] == "brokenInput":
                    x["dispatched"] = True
                if x["op"] == {"kind": "reply", "row": {"#bigint": "11"}, "site": ""}:
                    x["operand"]["input"]["grant"] = {"#bigint": "21"}

        witnesses, errors = self.index([self.mutate(self.directed[0], edit)])
        self.assertEqual(13, len(witnesses[0].cuts))
        self.assertTrue(any(change["field"] == "x.operand.input.grant"
                            for error in errors for change in error.get("differences", [])))
        self.assertTrue(any(error["edge"]["kind"] == "brokenInput" for error in errors))

    def test_strict_itf_shape_even_with_rebound_digest(self):
        def duplicate_set(document):
            entries = document["states"][-1]["x"]["spent"]["#set"]
            entries.append(deepcopy(entries[0]))

        edits = (
            (self.named[0], lambda doc: doc["states"].pop(), "exactly 12"),
            (self.named[0], lambda doc: doc["states"][2]["#meta"].update(index=1), "index: expected 2"),
            (self.named[0], lambda doc: doc["states"][1]["#meta"].update(index=True), "index: expected 1"),
            (self.named[0], lambda doc: doc["#meta"].update(source=loss.MODEL), "model source"),
            (self.named[0], lambda doc: doc["#meta"].update(extra=True), "extra"),
            (self.named[0], lambda doc: doc["vars"].reverse(), "ITF.vars"),
            (self.named[0], lambda doc: doc["states"][1]["s"].update(issued=0), "issued: expected object"),
            (self.named[0], lambda doc: doc["states"][0]["s"].update(serial={"#bigint": "00"}), "canonical"),
            (self.named[0], lambda doc: doc["states"][0]["s"]["actual"].update(extra=False), "actual: missing"),
            (self.directed[0], duplicate_set, "duplicate edge"),
        )
        for entry, edit, detail in edits:
            with self.subTest(detail=detail):
                member, data = self.mutate(entry, edit)
                with self.assertRaisesRegex(loss.AuditError, detail):
                    join.decode(member, Path(member.name), data)

    def test_duplicate_json_member_and_trace_digest(self):
        member, data = self.named[0]
        tampered = data.replace(b'"status":"ok"', b'"status":"ok","status":"ok"', 1)
        with self.assertRaisesRegex(loss.AuditError, "SHA-256"):
            join.decode(member, Path(member.name), tampered)
        with self.assertRaisesRegex(loss.AuditError, "duplicate .*key"):
            join.decode(replace(member, sha256=join.sha(tampered)), Path(member.name), tampered)

    def test_directory_inventory_reports_missing_and_extra_files(self):
        with TemporaryDirectory() as directory:
            path = Path(directory)
            member, data = self.named[0]
            (path / (member.name + ".itf.json")).write_bytes(data)
            (path / "unselected.itf.json").write_bytes(data)
            errors = []
            witnesses = join.read_inventory(path, [entry[0] for entry in self.named], errors)
            self.assertEqual(1, len(witnesses))
            self.assertEqual([self.named[1][0].name + ".itf.json"], errors[0]["missing"])
            self.assertEqual(["unselected.itf.json"], errors[0]["extra"])

    def test_cli_joins_manifest_bound_originals_and_rejects_receipt_drift(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            named_dir, directed_dir = root / "named", root / "directed"
            named_dir.mkdir()
            directed_dir.mkdir()
            for path, entries in ((named_dir, self.named), (directed_dir, self.directed)):
                for member, data in entries:
                    (path / (member.name + ".itf.json")).write_bytes(data)

            def command(model, group, *module):
                output = f"/synthetic/{group}/{{test}}.itf.json"
                return ["quint", "test", model, *module, "--match", "_run$", "--backend", "rust",
                        "--seed=12345", "--out-itf", output]

            shared = dict(commit=join.HANDOFF_REVISION, raven=loss.RAVEN, path=join.HANDOFF,
                          primary=list(join.LOGICAL_RUNS), extras=[], status="passed",
                          commands=[[], command(join.HANDOFF, "named"), [], [], []])
            named = {entry.name + ".itf.json": [entry.count, entry.sha256] for entry, _ in self.named}
            frozen = {"desk-handoff7": dict(shared, vars=list(join.LOGICAL), named=named)}
            local_root = Path(__file__).resolve().parents[2]
            inputs = {f"tests/deskproof/{name}.qnt": join.sha((local_root / f"tests/deskproof/{name}.qnt").read_bytes())
                      for name in ("handoff", "custody", "approval", "owner", "overlap", "install")}
            logical = dict(shared, steps=[0] * 5, inputs=inputs, log="/synthetic/old-named.log",
                           logSha256="1" * 64, outputs={f"named/{name}": pair[1] for name, pair in named.items()})
            physical = dict(commit=loss.REVISION, pin=loss.RAVEN, raven="2" * 64, module="handoff_loss",
                            model=loss.MODEL, modelSha256=loss.MODEL_SHA, imports=[], logdir="/synthetic",
                            commands=dict(directed=command(loss.MODEL, "directed", "--main", "handoff_loss")),
                            steps=dict(directed=dict(exit=0, status="passed", duration=1,
                                                     log="/synthetic/old-directed.log", sha256="3" * 64)),
                            expected=dict(directed=list(join.PHYSICAL_RUNS)),
                            traces={f"directed/{entry.name}.itf.json": entry.sha256 for entry, _ in self.directed})
            logical_path, frozen_path, physical_path = (root / f"{name}.json" for name in ("logical", "frozen", "physical"))
            for path, value in ((logical_path, logical), (frozen_path, frozen), (physical_path, physical)):
                path.write_bytes(encoded(value))
            argv = ["--logical-summary", str(logical_path), "--frozen-manifest", str(frozen_path),
                    "--physical-summary", str(physical_path), "--model-root", str(local_root),
                    "--named-dir", str(named_dir), "--directed-dir", str(directed_dir)]
            stream = StringIO()
            with redirect_stdout(stream):
                self.assertEqual(0, join.main(argv))
            result = json.loads(stream.getvalue())
            self.assertEqual("matched", result["status"])
            self.assertFalse(result["currentAcceptance"])
            self.assertEqual("/synthetic/old-directed.log", result["provenance"]["physical"]["originalReceipt"]["log"])
            self.assertEqual(str(directed_dir / (self.directed[0][0].name + ".itf.json")), result["physical"][0]["source"])

            physical["steps"]["directed"]["exit"] = False
            physical_path.write_bytes(encoded(physical))
            stream = StringIO()
            with redirect_stdout(stream):
                self.assertEqual(1, join.main(argv))
            self.assertIn("directed exit or status differs", json.loads(stream.getvalue())["errors"][0]["detail"])


if __name__ == "__main__":
    unittest.main()
