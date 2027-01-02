"""Lightweight self-tests for the frozen expectation data."""

from hashlib import sha256
import re
import unittest

from fixture_oracle import (
    DESKTOP_APP, FILE_BYTES, FORMULA_ARCHIVE, HOST_BYTES, MANIFEST_EDITS, METADATA,
    OFFLINE_CONTROLS, PAYLOADS, ROOT, SETS, Member, kit_inventory, manifest_bytes,
    prefix_inventory, rejected_manifests,
)
from launch_oracle import (
    ABSENT_ROLES, CLOSE, DENIALS, DISCLOSE, ENTRY, GROUP_KILL, LAUNCH_CONTROLS, LEADER_KILL,
    REAP, REJECT_DISCOVERY, RESUME, ROLES, SPAWN, Event, assert_observed, launch_cases,
)


class ManifestOracleTests(unittest.TestCase):
    def test_canonical_bytes_match_literal_inventories_and_content(self):
        expected_counts = {"voice": 7, "apple": 10, "both": 14}
        build_ids = set()
        host_hashes = set()
        for selection in SETS:
            with self.subTest(selection=selection):
                raw = manifest_bytes(selection)
                self.assertLessEqual(len(raw), 65536)
                self.assertTrue(raw.isascii())
                self.assertNotIn(b"\r", raw)
                magic, build, *rows, end = raw.decode("ascii").split("\n")
                self.assertEqual((magic, end), ("noko.companions.v1", ""))
                version, commit, build_id, target, floor, team, selected, protocol = build.split(" ")
                self.assertEqual((version, target, floor, team, selected, protocol),
                                 ("1.2.3", "darwin-arm64", "14.0", "FIXTURE001", selection, "1"))
                self.assertRegex(commit, r"^[0-9a-f]{40}$")
                self.assertRegex(build_id, r"^[0-9a-f]{64}$")
                build_ids.add(build_id)
                observed = []
                for row in rows:
                    path, kind, mode, size, digest, identity, cdhash = row.split(" ")
                    observed.append(Member(path, kind, int(mode, 8)))
                    self.assertRegex(mode, r"^[0-7]{4}$")
                    if kind == "dir":
                        self.assertEqual((size, digest, identity, cdhash), ("0", "-", "-", "-"))
                        continue
                    content = HOST_BYTES[selection] if path == "bin/noko" else FILE_BYTES[path]
                    self.assertEqual(size, str(len(content)))
                    self.assertEqual(digest, sha256(content).hexdigest())
                    if kind == "exe":
                        expected_ids = {
                            "noko": "com.tacogips.noko",
                            "noko-storage": "com.tacogips.noko.storage",
                            "noko-voice-capture": "dev.noko.voice-capture",
                            "NokoAppleNotifier": "com.tacogips.noko-apple.notifier",
                        }
                        self.assertEqual(identity, expected_ids[path.rsplit("/", 1)[-1]])
                        self.assertRegex(cdhash, r"^[0-9a-f]{40}$")
                    else:
                        self.assertEqual((identity, cdhash), ("-", "-"))
                    if path == "bin/noko":
                        host_hashes.add(digest)
                self.assertEqual(tuple(observed), PAYLOADS[selection])
                self.assertEqual(observed, sorted(set(observed)))
                self.assertEqual(len(observed), expected_counts[selection])
        self.assertEqual(len(build_ids), 3)
        self.assertEqual(len(host_hashes), 3)
        self.assertEqual(
            FILE_BYTES["libexec/noko/noko-voice-capture.sha256"],
            sha256(FILE_BYTES["libexec/noko/noko-voice-capture"]).hexdigest().encode() + b"\n",
        )

    def test_kit_prefix_and_ordinary_controls_are_distinct(self):
        self.assertEqual(FORMULA_ARCHIVE, ("noko", "noko-storage"))
        self.assertEqual(len(DESKTOP_APP), 8)
        for selection in SETS:
            with self.subTest(selection=selection):
                prefix = prefix_inventory(selection)
                kit = kit_inventory(selection)
                self.assertEqual(prefix[0], ROOT)
                self.assertEqual(kit[:3], (ROOT, *METADATA))
                self.assertEqual(kit[3:5], (Member("noko-companion-install", "exe", 0o755),
                                             Member("payload", "dir", 0o700)))
                self.assertEqual(
                    tuple(Member(path.removeprefix("payload/"), kind, mode) for path, kind, mode in kit[5:]),
                    tuple(member for member in prefix[1:] if member not in METADATA),
                )

    def test_each_rejection_is_a_distinct_one_site_edit(self):
        self.assertEqual(len(MANIFEST_EDITS), len({edit.name for edit in MANIFEST_EDITS}))
        self.assertEqual(len(OFFLINE_CONTROLS), len({case.name for case in OFFLINE_CONTROLS}))
        for selection in SETS:
            with self.subTest(selection=selection):
                clean = manifest_bytes(selection)
                malformed = rejected_manifests(selection)
                applicable = [edit for edit in MANIFEST_EDITS if selection in edit.sets]
                self.assertEqual(len(malformed), len(applicable) + 4)
                self.assertNotIn(clean, malformed.values())
                self.assertEqual(len(malformed), len(set(malformed.values())))
                for edit in applicable:
                    position = clean.index(edit.before)
                    self.assertEqual(malformed[edit.name],
                                     clean[:position] + edit.after + clean[position + len(edit.before):])
                self.assertEqual(malformed["missing_final_lf"] + b"\n", clean)
                self.assertGreater(len(malformed["manifest_too_large"]), 65536)
                self.assertEqual(sorted(malformed["unsorted_members"].splitlines()),
                                 sorted(clean.splitlines()))
                self.assertRegex(malformed["set_unknown"], rb" neither 1\n")
                self.assertIsNone(re.search(rb" " + selection.encode() + rb" 1\n",
                                            malformed["set_membership_mismatch"]))


class LaunchOracleTests(unittest.TestCase):
    def test_all_sets_cover_present_absent_and_post_routes(self):
        for selection in SETS:
            with self.subTest(selection=selection):
                cases = {(case.role, case.name): case for case in launch_cases(selection)}
                self.assertEqual(len(cases), len(launch_cases(selection)))
                for role in ROLES[selection]:
                    success = cases[role, "verified_success"]
                    for event in (SPAWN, RESUME, ENTRY, REAP, DISCLOSE):
                        self.assertEqual(success.events.count(event), 1)
                    self.assertLess(success.events.index(RESUME), success.events.index(ENTRY))
                    self.assertLess(success.events.index(REAP), success.events.index(DISCLOSE))
                    for name in ("live_guest_swap", "post_spawn_rebind_swap", "setup_close_failure",
                                 "setup_nonblocking_failure", "cancel_before_resume", "expiry_before_resume"):
                        denied = cases[role, name]
                        self.assertEqual(denied.events[-4:], (GROUP_KILL, LEADER_KILL, CLOSE, REAP))
                        self.assertTrue(denied.reaped)
                        self.assertTrue({"sigcont", "sigterm", "grace", "entry", "grant", "request",
                                         "effect", "disclose"}.isdisjoint(event.kind for event in denied.events))
                    failed_resume = cases[role, "failed_resume"]
                    self.assertEqual([event for event in failed_resume.events if event.kind == "sigcont"],
                                     [RESUME._replace(result="failed")])
                    for name in ("lost_wait", "wrong_wait_pid", "wait_budget"):
                        unconfirmed = cases[role, name]
                        self.assertEqual(unconfirmed.outcome, "cleanup_unconfirmed")
                        self.assertFalse(unconfirmed.reaped)
                        self.assertNotIn(REAP, unconfirmed.events)
                for role in ABSENT_ROLES[selection]:
                    absence = cases[role, "absent_role"]
                    self.assertEqual(absence.outcome, "unavailable")
                    self.assertEqual([event.kind for event in absence.events], ["probe"])
                for name in ("helper_absent", "helper_damaged", "helper_present"):
                    self.assertEqual([event.kind for event in cases["apple_post", name].events], ["post_script"])
                self.assertEqual(cases["apple_post", "invalid_post"].events, ())

    def test_precommit_denial_outcomes_follow_role(self):
        for selection in SETS:
            cases = {(case.role, case.name): case for case in launch_cases(selection)}
            for role in ROLES[selection]:
                outcome = "not_dispatched" if role in ("apple_dismiss", "storage_put") else "refused"
                for name in (*DENIALS, *REJECT_DISCOVERY):
                    with self.subTest(selection=selection, role=role, name=name):
                        self.assertEqual(cases[role, name].outcome, outcome)

    def test_apple_resumed_teardown_preserves_signals_and_order(self):
        finish = (Event("close_remaining"), Event("sigkill", -41), Event("wait_terminal", 41, "terminal", 41))
        stop = (finish[0], Event("sigterm", -41), Event("grace"), *finish[1:])
        current = Event("current_before_disclosure")
        revoked = Event("current_before_disclosure", result="revoked")
        reply = Event("complete_reply")
        expectations = (
            ("apple_list", "verified_success", "ok", (reply, *finish, current, DISCLOSE)),
            ("apple_settings", "verified_success", "ok", (reply, *finish, current, DISCLOSE)),
            ("apple_dismiss", "verified_success", "ok", (reply, *finish, DISCLOSE)),
            ("apple_list", "delayed_read_revoked", "refused", (reply, *finish, revoked)),
            ("apple_dismiss", "prepared_grant_revoked", "not_dispatched",
             (Event("current_before_commit", result="revoked"), *stop)),
            ("apple_dismiss", "lost_commit_ack", "unknown", (Event("reply", result="lost"), *stop)),
        )
        for selection in ("apple", "both"):
            cases = {(case.role, case.name): case for case in launch_cases(selection)}
            for role, name, outcome, tail in expectations:
                with self.subTest(selection=selection, role=role, name=name):
                    case = cases[role, name]
                    self.assertIn(RESUME, case.events[:-len(tail)])
                    self.assertEqual(case.events[-len(tail):], tail)
                    self.assertEqual(case.outcome, outcome)
                    self.assertTrue(case.reaped)

    def test_storage_resumed_lifecycle_keeps_closes_on_each_side_of_reap(self):
        request_close = Event("close_storage_request")
        readers_close = Event("close_storage_readers")
        grant_close = Event("close_storage_grant")
        wait = Event("wait_terminal", 41, "terminal", 41)
        reply = Event("complete_reply")
        effect = Event("effect")
        expectations = (
            ("storage_get", "verified_success", "ok",
             (request_close, reply, wait, readers_close, grant_close, DISCLOSE)),
            ("storage_put", "verified_success", "ok",
             (request_close, effect, reply, wait, readers_close, grant_close, DISCLOSE)),
            ("storage_put", "lost_reply_after_effect", "unknown",
             (request_close, effect, Event("reply", result="lost"), grant_close, Event("grace"),
              Event("sigkill", -41), Event("sigkill", 41), wait, readers_close)),
        )
        for selection in SETS:
            cases = {(case.role, case.name): case for case in launch_cases(selection)}
            for role, name, outcome, tail in expectations:
                with self.subTest(selection=selection, role=role, name=name):
                    case = cases[role, name]
                    self.assertEqual(case.events[case.events.index(Event("request")) + 1:], tail)
                    self.assertEqual(case.outcome, outcome)
                    self.assertTrue(case.reaped)
                    if outcome != "ok":
                        self.assertNotIn(DISCLOSE, case.events)

    def test_voice_resumed_lifecycle_kills_group_and_leader_before_reap(self):
        stdout_close = Event("close_voice_stdout")
        stderr_close = Event("close_voice_stderr")
        kills_and_wait = (Event("sigkill", -41), Event("sigkill", 41), Event("wait_terminal", 41, "terminal", 41))
        finish = (stderr_close, *kills_and_wait, stdout_close)
        reply = Event("complete_reply")
        expectations = (
            ("voice_inventory", "verified_success", "ok", (reply, *finish, DISCLOSE)),
            ("voice_listen", "verified_success", "ok", (reply, Event("drain"), *finish, DISCLOSE)),
            ("voice_inventory", "partial_reply_timeout", "refused",
             (Event("reply", result="partial"), stdout_close, Event("sigterm", -41), Event("grace"),
              *kills_and_wait, stderr_close)),
        )
        for selection in ("voice", "both"):
            cases = {(case.role, case.name): case for case in launch_cases(selection)}
            for role, name, outcome, tail in expectations:
                with self.subTest(selection=selection, role=role, name=name):
                    case = cases[role, name]
                    request = Event("listen_request" if role == "voice_listen" else "inventory_request")
                    self.assertEqual(case.events[case.events.index(request) + 1:], tail)
                    self.assertEqual(case.outcome, outcome)
                    self.assertTrue(case.reaped)
                    if outcome != "ok":
                        self.assertNotIn(DISCLOSE, case.events)

    def test_exact_observer_accepts_clean_cases_and_rejects_controls(self):
        self.assertEqual(len(LAUNCH_CONTROLS), len({control.name for control in LAUNCH_CONTROLS}))
        for selection in SETS:
            cases = {(case.role, case.name): case for case in launch_cases(selection)}
            for case in cases.values():
                assert_observed(case, case._replace(events=tuple(list(case.events))))
            for control in LAUNCH_CONTROLS:
                if control.role is not None and control.role not in ROLES[selection]:
                    continue
                for role in ROLES[selection] if control.role is None else (control.role,):
                    with self.subTest(selection=selection, role=role, control=control.name):
                        case = cases[role, control.clean_case]
                        self.assertEqual(case.events.count(control.anchor), 1)
                        index = case.events.index(control.anchor)
                        changed = (*case.events[:index], *control.replacement, *case.events[index + 1:])
                        with self.assertRaises(AssertionError):
                            assert_observed(case, case._replace(events=changed))

    def test_denied_cleanup_closes_and_retries_wait_even_after_failures(self):
        wait = Event("wait_terminal", 41, "terminal", 41)
        unconfirmed_waits = (
            ("lost_wait", Event("wait_terminal", 41, "lost")),
            ("wrong_wait_pid", Event("wait_terminal", 41, "terminal", 42)),
            ("wait_budget", Event("wait_terminal", 41, "exhausted")),
        )
        failed_cleanup = (
            Event("sigkill", -41, "failed"), Event("sigkill", 41, "failed"),
            Event("close_remaining", result="failed"), Event("wait_terminal", 41, "eintr"), wait,
        )
        for selection in SETS:
            cases = {(case.role, case.name): case for case in launch_cases(selection)}
            for role in ROLES[selection]:
                with self.subTest(selection=selection, role=role):
                    spawn = cases[role, "spawn_failure"]
                    self.assertEqual(spawn.events, (
                        Event("probe"), Event("spawn_suspended_new_group", result="failed"), CLOSE,
                    ))
                    self.assertFalse(spawn.reaped)
                    failed = cases[role, "cleanup_failures_and_eintr"]
                    self.assertEqual(failed.events[-len(failed_cleanup):], failed_cleanup)
                    self.assertTrue(failed.reaped)
                    repeated = cases[role, "second_stop_after_reap"]
                    denied = cases[role, "live_guest_swap"]
                    self.assertEqual(repeated, denied._replace(name="second_stop_after_reap"))
                    for name, unconfirmed_wait in unconfirmed_waits:
                        unconfirmed = cases[role, name]
                        self.assertEqual(unconfirmed.events, (*denied.events[:-1], unconfirmed_wait))
                        self.assertEqual(unconfirmed.outcome, "cleanup_unconfirmed")
                        self.assertFalse(unconfirmed.reaped)


if __name__ == "__main__":
    unittest.main()
