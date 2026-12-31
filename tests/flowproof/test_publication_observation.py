"""Offline regressions for publication launch and durable observation."""
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import signal
import struct
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from publication import (BATCH, DRAFT, DRAFT_NOW, GMAIL_TEST, IDS, INIT, UPDATE, WRIKE, DispatchGate,
                         Replay, blob_name, empty_journal, record_ref, wait_stopped)
from publication_fixtures import Draft, I64_MAX, confirmation, load


class PublicationObservationTests(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.root = Path(self.stack.enter_context(tempfile.TemporaryDirectory()))
        self.replay = Replay(self.stack, None, self.root)
        self.rid = IDS["A"]
        self.base = self.root / f"h-{self.rid:016x}"
        self.base.mkdir(mode=0o700)
        self.end = "following literal completed"
        source = json.dumps({
            "steps": [{"nodeId": "seed"}, {"nodeId": "native"}, {"nodeId": "end"}],
            "nodes": [{"id": "seed", "kind": "literal", "text": "ready"},
                      {"id": "native", "kind": "native"},
                      {"id": "end", "kind": "literal", "text": self.end}],
        }).encode()
        self.write("source", source)
        digest = record_ref(source)["hash"]
        self.view = dict(id=str(self.rid), definition=digest, policy="12" * 32, snapshot="snapshot",
                         planRevision=digest, active=[], receipts=[
                             self.receipt(["1", "0", "0", "0", "1"], b"ready"),
                         ], terminal=None)
        self.key = ["2", "1", "0", "0", "2"]
        self.replay.f = SimpleNamespace(runs=self.root, snapshot="snapshot", lib=SimpleNamespace(END=self.end))
        self.replay.call = Mock(side_effect=self.public_read)
        self.export = (1, b"", b"noko session: error: result unavailable\n")

    def write(self, name, body):
        path = self.base / name
        path.write_bytes(body)
        path.chmod(0o600)
        return path

    @staticmethod
    def receipt(key, body, disposition="success"):
        return dict(key=key, output=record_ref(body) if body is not None else None, disposition=disposition)

    def public_read(self, label, args):
        if label == "journal-A":
            self.assertEqual(args, ["workflow", "status", "--store", self.root, "--run-id", self.rid])
            return 0, json.dumps(self.view).encode(), b""
        self.assertEqual(args, ["session", "result", self.rid, "--store", self.root])
        return self.export

    def test_gmail_literals_use_saved_source_and_final_export(self):
        self.replay.family = DRAFT
        body = b'{"ok":true,"data":{"id":"observed-draft","status":"created"}}'
        blob = self.write(blob_name(self.view, self.key, record_ref(body)), body)
        end = self.receipt(["3", "2", "0", "0", "3"], self.end.encode())
        self.view["receipts"] += [self.receipt(self.key, body), end]
        self.view["terminal"] = dict(cause="succeeded", decisive=end["key"], sink=end["output"], uncertain=[])
        self.export = (0, self.end.encode(), b"")
        result = self.replay.journal("A")
        self.assertTrue(result["literalReceipt"] and result["followingReceipt"])
        self.assertEqual((result["outputFirst"], result["sink"]), ("observed-draft", "following_literal"))
        self.export = (0, b"different bytes", b"")
        with self.assertRaisesRegex(ValueError, "result export"):
            self.replay.journal("A")
        self.export = (0, self.end.encode(), b"")
        blob.rename(self.base / ("r-" + "0" * 64))
        with self.assertRaisesRegex(ValueError, "exact result blob"):
            self.replay.journal("A")

    def test_literal_reference_must_match_the_saved_source(self):
        self.replay.family = DRAFT
        self.view["receipts"][0]["output"] = record_ref(b"unrelated bytes")
        with self.assertRaisesRegex(ValueError, "literal step 0"):
            self.replay.journal("A")

    def test_synced_result_stays_staged_and_uncommitted_after_ambiguous_recovery(self):
        self.replay.family = BATCH
        body = b'{"state":"accepted_pending","ids":["first","second"]}'
        name = blob_name(self.view, self.key, record_ref(body))
        blob = self.write(name, body)
        self.view["active"] = [dict(key=self.key, phase="dispatched")]
        before = self.replay.journal("A")
        self.assertTrue(before["staged"])
        self.assertEqual(before["nativeOutput"], "")
        self.view["active"] = []
        self.view["receipts"].append(self.receipt(self.key, None, "uncertain"))
        self.view["terminal"] = dict(cause="ambiguous", decisive=None, sink=None, uncertain=[self.key])
        after = self.replay.journal("A")
        self.assertTrue(after["staged"])
        self.assertEqual(after["uncertainKey"], before["activeKey"])
        self.assertEqual((after["sink"], after["nativeOutput"], after["adapter"]), ("", "", ""))
        self.assertIn(name, self.replay.raw["journal"]["A"]["blobs"])
        blob.unlink()
        with self.assertRaisesRegex(ValueError, "previously synced result disappeared"):
            self.replay.journal("A")
        self.write(name, body)
        self.replay.staged_blobs.clear()
        with self.assertRaisesRegex(ValueError, "unrecognized orphan"):
            self.replay.journal("A")

    def test_gmail_failure_blob_is_keyed_to_the_public_diagnostic(self):
        self.replay.family = DRAFT
        body = b'{"reason":"gmail_workflow_failed"}'
        name = blob_name(self.view, self.key, record_ref(body))
        blob = self.write(name, body)
        receipt = self.receipt(self.key, None, "failure")
        receipt["failure"] = "failed"
        self.view["receipts"].append(receipt)
        self.view["stepFailures"] = [dict(key=self.key, result=json.loads(body))]
        self.view["terminal"] = dict(cause="failed", decisive=self.key, sink=None, uncertain=[])
        journal = self.replay.journal("A")
        self.assertEqual((journal["nativeOutput"], journal["adapter"], journal["cause"]), ("", "Failed", "failed"))
        self.assertFalse(journal["staged"])
        blob.rename(self.base / ("r-" + "0" * 64))
        with self.assertRaisesRegex(ValueError, "diagnostic lacks its exact result blob"):
            self.replay.journal("A")
        self.view["stepFailures"][0]["key"] = ["9", *self.key[1:]]
        with self.assertRaisesRegex(ValueError, "unexpected native failure evidence"):
            self.replay.journal("A")

    def test_internal_receipt_needs_connector_evidence_to_attribute_refusal(self):
        self.replay.family = UPDATE
        self.replay.observed_schedule = "original"
        self.replay.f.claim = self.base / "claim"
        journal = self.replay.journals["A"]
        journal.update(cause="internal", disposition="failure")
        self.replay.observe_adapter("A", empty_journal(), [])
        self.assertEqual(journal["adapter"], "")
        self.replay.observe_adapter("A", empty_journal(), [("GET", "/emails/id", b"", "changed")])
        self.assertEqual(journal["adapter"], "Refused")

    def test_gmail_cleanup_is_observed_before_a_status_can_remove_the_body(self):
        body = self.write("body", b"frozen")
        self.replay.f.approval = {"id": "draft"}
        self.replay.f.case = SimpleNamespace(body=Mock(return_value=body))
        with self.assertRaisesRegex(ValueError, "retained the frozen body"):
            self.replay.observe_draft_cleanup()
        body.unlink()
        self.replay.observe_draft_cleanup()
        self.assertTrue(self.replay.raw["draftBodyRemoved"])

    def test_isolated_gmail_clock_probes_clean_up_only_at_expiry(self):
        frozen = b"frozen"
        live = self.write("ready-body", frozen)
        expired = self.write("expired-body", frozen)
        isolated = SimpleNamespace(claim=self.base / "consumed", frozen=frozen, observed_requests=lambda: [])
        self.replay.clock_probes = [(isolated, live, 299), (isolated, expired, 300)]
        with self.assertRaisesRegex(ValueError, "retained its frozen body"):
            self.replay.check_clock_cleanup()
        expired.unlink()
        self.replay.check_clock_cleanup()
        live.unlink()
        with self.assertRaises(FileNotFoundError):
            self.replay.check_clock_cleanup()

    def timed_draft(self):
        fixture = Draft.__new__(Draft)
        fixture.lib = load("publication_observation_draft", "tests/catalogparity/gmail_draft.py")
        fixture.case = case = fixture.lib.Scenario.__new__(fixture.lib.Scenario)
        case.intents = self.root / "nokoapp" / "gmail-draft-intents"
        case.intents.mkdir(mode=0o700, parents=True)
        case.intents.parent.chmod(0o700)
        case.job = SimpleNamespace(runs=self.root)
        case.gmail = SimpleNamespace(port=1, requests=[])
        case.google = SimpleNamespace(port=2, requests=[])
        case.run = SimpleNamespace(pki={host: SimpleNamespace(ca_pem=self.root / host)
                                        for host in (fixture.lib.gmail.GMAIL, fixture.lib.gmail.GOOGLE)})
        fixture.env = {DRAFT_NOW: "1"}
        fixture.cwd = fixture.runs = self.root
        fixture.binary, fixture.tester = "fixture", "test-fixture"
        fixture.snapshot, fixture.fds = "snapshot", ()
        fixture.approval = {"id": "1" * 32, "confirmation": "a" * 64, "expiresAt": 3300}
        fixture.frozen = b"reviewed fixture body"
        fixture.claim = case.intents / (fixture.approval["id"] + ".consumed-v1")
        preview = case.intents / (fixture.approval["id"] + ".preview-v1")
        body = case.body(fixture.approval)
        for path, data in ((preview, b"original preview bytes"), (body, fixture.frozen)):
            path.write_bytes(data)
            path.chmod(0o600)

        def public_read(label, args, env=None):
            if label == "journal-B":
                return 1, b"", b"missing"
            if label == "family-status":
                self.assertEqual(env, {})
                claimed = fixture.claim.exists()
                self.assertEqual(body.exists(), not claimed)
                state = "outcome_unknown" if claimed else "ready"
                return 0, json.dumps(dict(status=state, id=fixture.approval["id"], operation="draft_create",
                                          account=fixture.lib.ACCOUNT)).encode(), b""
            return self.public_read(label, args)

        self.replay.call = Mock(side_effect=public_read)
        with patch("publication.Draft", return_value=fixture), patch("publication.load") as module:
            module.return_value.gmail.Run.return_value = case.run
            self.replay.binaries = SimpleNamespace(gmail_driver="driver", noko="fixture")
            approved = self.replay.step(1, dict(INIT, op="approve", family=DRAFT))
        self.assertEqual(approved["raw"]["approval"], fixture.approval)
        self.assertEqual(approved["raw"]["draftApp"], str(case.intents.parent))
        self.assertIsNone(approved["clock"])
        return fixture, body

    @staticmethod
    def draft_runner_log(now, *, consume=False, result=1):
        start = f"[INFO ] Test #0 {GMAIL_TEST} changed state to Running.\n"
        log = start + f"{DRAFT_NOW}_APPLIED={now}\n"
        if consume:
            log += f"GMAIL_DRAFT_WORKFLOW_CONSUME_NOW={now}\n"
        if result != 42:
            log += (f"GMAIL_DRAFT_WORKFLOW_EXIT={result}\n"
                    f"[INFO ] Test #0 {GMAIL_TEST} changed state to Successful.\n"
                    "Finished 1 test in 1ms. The test was successful.\n")
        child = MagicMock(returncode=42 if result == 42 else 0)
        child.__enter__.return_value = child
        child.communicate.return_value = b"", log.encode()
        return child

    def test_draft_invocation_clock_covers_boundaries_and_keeps_local_status_untimed(self):
        fixture, _ = self.timed_draft()
        for offset, now in ((-1, 2999), (0, 3000), (299, 3299), (300, 3300)):
            for op in ("attempt", "resume"):
                with self.subTest(offset=offset, op=op):
                    self.replay.raw = {}
                    inp = dict(INIT, op=op, contender="B", seconds=offset, confirmation="foreign")
                    child = self.draft_runner_log(now)
                    with patch("publication.subprocess.Popen", return_value=child) as spawn:
                        self.replay.runner(inp, "B")
                    env = spawn.call_args.kwargs["env"]
                    expected_workflow = fixture.case.run_args(202, confirmation(fixture.approval, False),
                                                              fixture.snapshot if op == "attempt" else None)
                    self.assertEqual(env["GMAIL_DRAFT_WORKFLOW_ARGS"], "\n".join(expected_workflow))
                    self.assertEqual(env[DRAFT_NOW], str(now))
                    self.assertEqual(self.replay.invocation_result(child, "B"), 1)
                    self.assertIsNone(self.replay.draft_invocation_receipt(inp))
                    self.assertEqual(self.replay.raw["launch"]["B"]["clock"], {DRAFT_NOW: str(now)})
        self.assertEqual(fixture.clock(300), {})
        fixture.approval["expiresAt"] = I64_MAX
        self.assertEqual(fixture.invocation_clock(300), {DRAFT_NOW: str(I64_MAX)})
        fixture.approval["expiresAt"] = 301
        self.assertEqual(fixture.invocation_clock(0), {DRAFT_NOW: "1"})
        with self.assertRaisesRegex(ValueError, "offset"):
            fixture.invocation_clock(-1)
        for expiry in (True, "3300", 3300.0, 300, I64_MAX + 1):
            fixture.approval["expiresAt"] = expiry
            with self.assertRaisesRegex(ValueError, "expiresAt"):
                fixture.invocation_clock(0)

    def test_draft_time_receipts_reject_clock_owner_argv_and_marker_corruption(self):
        self.timed_draft()
        inp = dict(INIT, op="resume", contender="B", seconds=299, confirmation="exact")
        child = self.draft_runner_log(3299, consume=True)
        with patch("publication.subprocess.Popen", return_value=child):
            self.replay.runner(inp, "B")
        self.replay.invocation_result(child, "B")
        self.assertEqual(self.replay.draft_invocation_receipt(inp), 3299)
        record = self.replay.raw["invocation"]["B"]
        original = record["stderr"]
        applied = f"{DRAFT_NOW}_APPLIED=3299\n"
        consumed = "GMAIL_DRAFT_WORKFLOW_CONSUME_NOW=3299\n"
        for invalid in (original.replace(applied, ""), original.replace(applied, applied * 2),
                        original.replace(applied, applied.replace("3299", "03299")),
                        original.replace(applied, applied.replace("\n", "\r\n")),
                        original.replace(applied, applied.replace("3299", "3300")),
                        original.replace(applied + consumed, consumed + applied),
                        original.replace(consumed, consumed * 2),
                        original.replace(consumed, consumed.replace("3299", "3000")),
                        original.replace(consumed, "") + consumed.rstrip("\n"),
                        original.replace(consumed, "") + consumed):
            with self.subTest(stderr=invalid):
                record["stderr"] = invalid
                with self.assertRaises(ValueError):
                    self.replay.draft_invocation_receipt(inp)
        record["stderr"] = original
        record["stdout"] = applied
        with self.assertRaisesRegex(ValueError, "on stdout"):
            self.replay.draft_invocation_receipt(inp)
        record["stdout"] = ""
        with self.assertRaisesRegex(ValueError, "input contender"):
            self.replay.draft_invocation_receipt(dict(inp, contender="A"))
        with self.assertRaisesRegex(ValueError, "selected run and approval"):
            self.replay.draft_invocation_receipt(dict(inp, confirmation="foreign"))
        launch = self.replay.raw["launch"]["B"]
        launch["clock"] = {DRAFT_NOW: "3000"}
        with self.assertRaisesRegex(ValueError, "launch clock"):
            self.replay.draft_invocation_receipt(inp)
        launch["clock"] = {DRAFT_NOW: "3299"}
        self.replay.raw["unsupportedClock"] = 299
        with self.assertRaisesRegex(ValueError, "unsupportedClock"):
            self.replay.draft_invocation_receipt(inp)

    def test_gmail_time_markers_and_override_are_rejected_outside_invocation(self):
        self.replay.family = WRIKE
        self.replay.f.lib.TOKEN = "fixture-secret"
        child = self.draft_runner_log(3000)
        with self.assertRaisesRegex(ValueError, "outside a draft invocation"):
            self.replay.invocation_result(child, "A")
        with self.assertRaisesRegex(ValueError, "non-invocation path"), patch("publication.subprocess.Popen") as spawn:
            Replay.call(self.replay, "family-status", [], {DRAFT_NOW: "3000"})
        spawn.assert_not_called()

    def test_draft_expired_resume_then_dial_cut_and_terminal_replay_keep_original_claim_time(self):
        fixture, body = self.timed_draft()
        inp = dict(INIT, op="resume", contender="A", confirmation="exact")
        with patch("publication.subprocess.Popen", return_value=self.draft_runner_log(3300)):
            denied = self.replay.step(2, dict(inp, seconds=300))
        self.assertEqual(denied["answer"]["decision"], "denied")
        self.assertEqual(body.read_bytes(), fixture.frozen)
        with patch("publication.subprocess.Popen", return_value=self.draft_runner_log(3299, consume=True, result=42)):
            with self.assertRaisesRegex(ValueError, "first physical claim"):
                self.replay.step(3, dict(inp, seconds=299, barrier="draft_dial"))
        device, inode = self.base.stat().st_dev, self.base.stat().st_ino
        claim = struct.pack(">32sQQQIIII32s", bytes.fromhex(self.view["policy"]), device, inode,
                            self.rid, *map(int, self.key[:4]), b"x" * 32)
        saved = self.root / "body-before-cut"

        def dial(consume):
            def start(*args, **kwargs):
                fixture.claim.write_bytes(claim)
                fixture.claim.chmod(0o600)
                body.rename(saved)
                self.view["active"] = [dict(key=self.key, phase="dispatched")]
                return self.draft_runner_log(3299, consume=consume, result=42)
            return start

        with patch("publication.subprocess.Popen", side_effect=dial(False)):
            with self.assertRaisesRegex(ValueError, "first physical claim"):
                self.replay.step(3, dict(inp, seconds=299, barrier="draft_dial"))
        fixture.claim.unlink()
        saved.rename(body)
        self.view["active"] = []
        with patch("publication.subprocess.Popen", side_effect=dial(True)):
            cut = self.replay.step(3, dict(inp, seconds=299, barrier="draft_dial"))
        self.assertTrue(cut["raw"]["draftBodyRemoved"])
        self.assertEqual(cut["st"]["claim"]["seconds"], 299)
        self.assertEqual(cut["st"]["claim"]["cutAt"], "draft_dial")
        self.assertEqual(len(cut["raw"]["gmailClaim"]), 10)
        self.view["active"] = []
        self.view["receipts"].append(self.receipt(self.key, None, "uncertain"))
        self.view["terminal"] = dict(cause="ambiguous", decisive=None, sink=None, uncertain=[self.key])
        with patch("publication.subprocess.Popen", return_value=self.draft_runner_log(3300)):
            recovered = self.replay.step(4, dict(inp, seconds=300))
        self.assertEqual(recovered["answer"]["decision"], "ambiguous")
        with patch("publication.subprocess.Popen", return_value=self.draft_runner_log(2999)):
            replayed = self.replay.step(5, dict(inp, seconds=-1))
        self.assertEqual(replayed["st"]["claim"], cut["st"]["claim"])
        self.assertNotIn("gmailClaim", replayed["raw"])

    def test_catalog_descriptors_are_named_only_for_starts(self):
        self.replay.family = WRIKE
        self.replay.f = SimpleNamespace(
            env={"NOKO_CATALOG_WRONG_FD": "999", "RH_PAUSE_POINT": "inherited", "NOKO_WRIKE_TEST_CUT": "after_claim"},
            cwd=self.root, runs=self.root, snapshot="snapshot", fds=(91, 92, 93), binary="fixture",
            clock=lambda offset: {"NOKO_WRIKE_TEST_NOW": str(3000 + offset)},
            cut=lambda barrier: {"RH_CRASH_POINT": barrier} if barrier else {},
            approval={"confirmation": "reviewed"},
            rights=lambda exact: ["--connector-confirm", "reviewed" if exact else "foreign"],
        )
        with patch("publication.subprocess.Popen") as spawn:
            self.replay.runner(dict(INIT, op="attempt", confirmation="exact", seconds=299), "A")
            kwargs = spawn.call_args.kwargs
            self.assertEqual(kwargs["pass_fds"], (91, 92, 93))
            self.assertEqual(kwargs["env"], dict(
                NOKO_CATALOG_CONFIG_FD="91", NOKO_CATALOG_STORE_FD="92", NOKO_CATALOG_PROJECT_FD="93",
                NOKO_WRIKE_TEST_NOW="3299"))
            self.assertEqual(self.replay.launches["A"], dict(exact=True, seconds=299, cut={}))
            self.assertEqual(self.replay.raw["launch"]["A"]["argv"],
                             ["fixture", "workflow", "run", "--store", str(self.root), "--run-id", "101",
                              "--catalog-snapshot", "snapshot", "--connector-confirm", "reviewed"])
            self.replay.runner(dict(INIT, op="resume", confirmation="foreign"), "A")
            self.assertEqual(spawn.call_args.kwargs["pass_fds"], ())
            self.assertEqual(spawn.call_args.kwargs["env"], {"NOKO_WRIKE_TEST_NOW": "3000"})
            self.assertFalse(self.replay.launches["A"]["exact"])
            self.replay.stores["B"] = self.root / "peer"
            self.replay.runner(dict(INIT, op="resume", confirmation="exact", seconds=299), "B")
            self.assertEqual(spawn.call_args.args[0][3:7], ["--store", str(self.root / "peer"), "--run-id", "202"])
            self.replay.f.claim = self.write("claim", bytes.fromhex("22" * 16 + "33" * 96))
            self.replay.f.approval = {"id": "22" * 16, "confirmation": "33" * 32}
            self.replay.journals["B"]["activeKey"]["owner"] = "B"
            self.replay.observe_claim("B", "")
            self.assertEqual(self.replay.claim["seconds"], 299)

    def test_exit_42_alone_does_not_prove_result_sync(self):
        self.replay.f.claim = self.write("claim", b"claimed")
        self.replay.launches["A"] = {"cut": {"RH_CRASH_POINT": "after_result_sync"}}
        self.replay.journals["A"].update(literalReceipt=True, activeKey={"owner": "A"})
        delta = [("POST", "/emails/batch", b"reviewed", "")]
        with self.assertRaisesRegex(ValueError, "lacks a staged result"):
            self.replay.observe_cut("A", 42, delta)
        self.replay.journals["A"]["staged"] = True
        with self.assertRaisesRegex(ValueError, "exit 0 for cut"):
            self.replay.observe_cut("A", 0, delta)
        self.assertEqual(self.replay.observe_cut("A", 42, delta), "after_result_sync")

    def test_dispatch_gate_validates_child_and_occurrence(self):
        gate = DispatchGate(self.stack)
        marker = b"ready 987 cut_native_prepared dispatch 1 2 6".ljust(127) + b"\n"
        os.write(gate.child_fds[0], marker)
        self.assertEqual(gate.ready(987), dict(attempt=2, revision=6))
        gate.go()
        self.assertEqual(os.read(gate.child_fds[1], 128).split(),
                         [b"go", b"cut_native_prepared", b"dispatch", b"1", b"-", b"-", b"1", b"0"])
        os.write(gate.child_fds[0], marker)
        with self.assertRaisesRegex(ValueError, "invalid race dispatch gate frame"):
            gate.ready(988)
        for bad in (b"ready 987 cut_native_prepared dispatch 2 2 6",
                    b"ready 987 cut_native_prepared dispatch 1 02 6",
                    b"ready 987 cut_native_prepared dispatch 1 2 0",
                    b"ready 987 cut_native_prepared dispatch 1 2 18446744073709551616",
                    b"ready 987 cut_native_prepared dispatch 1 2  6",
                    b"ready\t987 cut_native_prepared dispatch 1 2 6"):
            os.write(gate.child_fds[0], bad.ljust(127) + b"\n")
            with self.subTest(frame=bad), self.assertRaisesRegex(ValueError, "invalid race dispatch gate frame"):
                gate.ready(987)
        os.write(gate.child_fds[0], marker[:30])
        gate.close_child_ends()
        with self.assertRaisesRegex(ValueError, "exited before"):
            gate.ready(987)

    def test_losing_receipt_requires_the_exact_wire_failure_and_no_output(self):
        for family, cause, disposition, failure in ((BATCH, "ambiguous", "uncertain", "none"),
                                                     (WRIKE, "internal", "failure", "internal")):
            self.replay.family = family
            self.replay.journals["B"].update(cause=cause, disposition=disposition, uncertainKey=self.key,
                                             receiptKey=self.key, staged=False, sink=False)
            check = self.replay.require_race_loser
            receipt = dict(failure=failure, output=None)
            check("B", dict(active=[]), receipt)
            for wrong in ("", None, "internal" if family == BATCH else "none"):
                with self.subTest(family=family, wrong=wrong), self.assertRaisesRegex(ValueError, "race loser"):
                    check("B", dict(active=[]), dict(receipt, failure=wrong))
            with self.assertRaisesRegex(ValueError, "race loser"):
                check("B", dict(active=[]), dict(receipt, output={"size": "5"}))
            with self.assertRaisesRegex(ValueError, "race loser"):
                check("B", dict(active=[self.key]), receipt)

    def test_race_requires_a_real_stop_and_tracks_exit_one(self):
        child = SimpleNamespace(pid=202, returncode=None)
        with patch("publication.os.waitpid", return_value=(202, 1 << 8)):
            with self.assertRaisesRegex(ValueError, "after_create stop"):
                wait_stopped(child)
        self.assertEqual(child.returncode, 1)
        with patch("publication.os.waitpid", return_value=(202, (signal.SIGSTOP << 8) | 0x7f)):
            wait_stopped(SimpleNamespace(pid=202, returncode=None))

    def test_race_raw_files_bind_the_prepared_revision_to_the_contender(self):
        run = self.root / f"{self.rid:016x}"
        run.mkdir()
        image = run / "journal"
        identity = struct.pack("<Q", self.rid) + bytes.fromhex(self.view["definition"] + self.view["policy"])
        tail = struct.pack("<IQQQ", 3, 1, 5000, 0)

        def hashed(prefix):
            return prefix + hashlib.sha256(prefix).digest()

        def header(version):
            return hashed(b"NOKORUN1" + struct.pack("<HH", version, 1088) + identity + tail)

        binding = hashed(b"NOKONAT1" + header(1) + bytes(48))
        self.write("binding", binding)

        def publish(revision):
            journal = header(4)
            chain = journal[-32:]
            for frame_revision in range(2, revision + 1):
                fields = struct.pack("<QQQB", frame_revision - 1, frame_revision, 1, 1)
                key = identity + struct.pack("<QIIIIQ", self.rid, 2, 1, 0, 0, 2)
                body = (identity + fields + key).ljust(1042, b"\0")
                frame = b"NOKOREC1" + struct.pack("<HHH", 1, 1042, 0) + body
                chain = hashlib.sha256(chain + frame).digest()
                journal += frame + chain
            journal += hashed(b"NOKOEND1" + struct.pack("<Q", revision) + chain)
            prefix = (b"NKORCP01" + binding + revision.to_bytes(8, "little") +
                      chain + self.rid.to_bytes(8, "little") + bytes(445))
            self.write("receipt", hashed(prefix))
            image.write_bytes(journal)
            image.chmod(0o600)
            return journal

        publish(1)
        self.replay.race_files("A", 55, "after-create")
        prepared = publish(6)
        with self.assertRaisesRegex(ValueError, "did not advance"):
            self.replay.race_files("A", 55, "native-prepared", 7, 2)
        with self.assertRaisesRegex(ValueError, "did not advance"):
            self.replay.race_files("A", 56, "native-prepared", 6, 2)
        with self.assertRaisesRegex(ValueError, "attempt differs"):
            self.replay.race_files("A", 55, "native-prepared", 6, 3)
        image.write_bytes(prepared[:-1] + bytes([prepared[-1] ^ 1]))
        with self.assertRaisesRegex(ValueError, "seal differs"):
            self.replay.race_files("A", 55, "native-prepared", 6, 2)
        image.write_bytes(prepared)
        self.replay.race_files("A", 55, "native-prepared", 6, 2)
        raw = self.replay.raw["raceFiles"]["A"]
        self.assertEqual((raw["after-create"]["revision"], raw["native-prepared"]["revision"]), (1, 6))
        self.assertEqual(raw["native-prepared"]["key"], self.key)
        self.assertEqual((self.root / "logs/race-A-native-prepared-journal.bin").read_bytes(), prepared)

    def test_race_releases_both_dispatched_contenders_in_claim_order(self):
        self.replay.race_ready = True
        self.replay.f.claim = self.base / "claim"
        with self.assertRaisesRegex(ValueError, "share a store-wide owner lock"):
            self.replay.run_race(dict(INIT, contender="B"))
        peer = self.root / "peer"
        peer.mkdir(mode=0o700)
        self.replay.stores["B"] = peer
        for family, first in ((WRIKE, "A"), (WRIKE, "B"), (BATCH, "A"), (BATCH, "B")):
            with self.subTest(family=family, first=first):
                self.assert_prepared_race(family, first)

    def assert_prepared_race(self, family, first):
        self.replay.race_ready = True
        self.replay.family = family
        self.replay.raw = {}
        self.replay.f.frozen = b"reviewed"
        self.replay.f.requests = []
        other = "B" if first == "A" else "A"
        events = []
        claim_seen, release = Mock(), Mock()
        children = {owner: Mock(pid=rid) for owner, rid in IDS.items()}
        for child in children.values():
            child.poll.return_value = None
        gates = {owner: Mock() for owner in IDS}

        def spawn(_, owner, gate):
            self.assertIs(gate, gates[owner])
            return children[owner]

        def dispatch(owner):
            events.append(f"dispatch {owner}")
            return dict(attempt=2, revision=6)

        def first_claim():
            events.append(f"claim {first}")
            self.write("claim", b"claimed")
            route = "/api/v4/folders/F/tasks" if family == WRIKE else "/emails/batch"
            self.replay.f.requests.append(("POST", route, self.replay.f.frozen, ""))
            self.replay.f.on_write()

        def result(_, owner):
            events.append(f"finish {owner}")
            return 0 if owner == first else 1

        for owner, gate in gates.items():
            gate.ready.side_effect = lambda _, o=owner: dispatch(o)
        gates[first].go.side_effect = first_claim
        gates[other].go.side_effect = lambda: events.append(f"release {other}")
        claim_seen.is_set.return_value = False
        claim_seen.wait.side_effect = lambda _: self.replay.f.claim.exists()
        release.set.side_effect = lambda: events.append(f"release {first} response")
        self.replay.runner = Mock(side_effect=spawn)
        self.replay.invocation_result = Mock(side_effect=result)
        with (patch("publication.DispatchGate", side_effect=[gates[first], gates[other]]),
              patch("publication.Event", side_effect=[claim_seen, release]),
              patch("publication.wait_stopped") as stopped, patch("publication.reap"),
              patch.object(self.replay, "race_files") as files):
            outcome = self.replay.run_race(dict(INIT, contender=first))
        self.replay.f.claim.unlink()
        self.assertEqual([call.args[0] for call in stopped.call_args_list], [children[first], children[other]])
        self.assertEqual(outcome, (0, first, {other: 1}))
        self.assertEqual([call.args for call in files.call_args_list],
                         [(first, IDS[first], "after-create"), (other, IDS[other], "after-create"),
                          (first, IDS[first], "native-prepared", 6, 2), (other, IDS[other], "native-prepared", 6, 2)])
        self.assertEqual(events, [f"dispatch {first}", f"dispatch {other}", f"claim {first}",
                                  f"release {other}", f"finish {other}", f"release {first} response",
                                  f"finish {first}", f"release {first} response"])


if __name__ == "__main__":
    unittest.main()
