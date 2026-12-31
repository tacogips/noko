"""Offline regressions for publication launch and durable observation."""
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import signal
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from publication import BATCH, DRAFT, IDS, INIT, UPDATE, WRIKE, DispatchGate, Replay, blob_name, empty_journal, record_ref, wait_stopped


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
        binding = b"b" * 232
        self.write("binding", binding)

        def publish(revision):
            prefix = (b"NKORCP01" + binding + revision.to_bytes(8, "little") +
                      b"d" * 32 + self.rid.to_bytes(8, "little") + bytes(445))
            self.write("receipt", prefix + hashlib.sha256(prefix).digest())
            image.write_bytes(bytes([revision]))
            image.chmod(0o600)

        publish(1)
        self.replay.race_files("A", 55, "after-create")
        publish(6)
        with self.assertRaisesRegex(ValueError, "did not advance"):
            self.replay.race_files("A", 55, "native-prepared", 7)
        self.replay.race_files("A", 55, "native-prepared", 6)
        raw = self.replay.raw["raceFiles"]["A"]
        self.assertEqual((raw["after-create"]["revision"], raw["native-prepared"]["revision"]), (1, 6))
        self.assertEqual((self.root / "logs/race-A-native-prepared-journal.bin").read_bytes(), b"\x06")

    def test_race_releases_both_dispatched_contenders_in_claim_order(self):
        self.replay.race_ready = True
        self.replay.f.claim = self.base / "claim"
        with self.assertRaisesRegex(ValueError, "share a store-wide owner lock"):
            self.replay.run_race(dict(INIT, contender="B"))
        peer = self.root / "peer"
        peer.mkdir(mode=0o700)
        self.replay.stores["B"] = peer
        events = []
        claim_seen, release = Mock(), Mock()
        children = {owner: Mock(pid=rid) for owner, rid in IDS.items()}
        gates = {owner: Mock() for owner in IDS}

        def spawn(_, owner, gate):
            self.assertIs(gate, gates[owner])
            return children[owner]

        def dispatch(owner):
            events.append(f"dispatch {owner}")
            return dict(attempt=2, revision=6)

        def first_claim():
            events.append("claim B")
            self.write("claim", b"claimed")

        def result(_, owner):
            events.append(f"finish {owner}")
            return 0 if owner == "B" else 1

        for owner, gate in gates.items():
            gate.ready.side_effect = lambda _, o=owner: dispatch(o)
        gates["B"].go.side_effect = first_claim
        gates["A"].go.side_effect = lambda: events.append("release A")
        claim_seen.is_set.return_value = False
        claim_seen.wait.side_effect = lambda _: self.replay.f.claim.exists()
        release.set.side_effect = lambda: events.append("release B response")
        self.replay.runner = Mock(side_effect=spawn)
        self.replay.invocation_result = Mock(side_effect=result)
        with (patch("publication.DispatchGate", side_effect=[gates["B"], gates["A"]]),
              patch("publication.Event", side_effect=[claim_seen, release]),
              patch("publication.wait_stopped") as stopped, patch("publication.reap"),
              patch.object(self.replay, "race_files") as files):
            outcome = self.replay.run_race(dict(INIT, contender="B"))
        self.assertEqual([call.args[0] for call in stopped.call_args_list], [children["B"], children["A"]])
        self.assertEqual(outcome, (0, "B", {"A": 1}))
        self.assertEqual([call.args for call in files.call_args_list],
                         [("B", 202, "after-create"), ("A", 101, "after-create"),
                          ("B", 202, "native-prepared", 6), ("A", 101, "native-prepared", 6)])
        self.assertEqual(events, ["dispatch B", "dispatch A", "claim B", "release A", "finish A",
                                  "release B response", "finish B", "release B response"])


if __name__ == "__main__":
    unittest.main()
