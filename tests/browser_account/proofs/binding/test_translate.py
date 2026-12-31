"""Mapping controls. Mutations are in memory and never replace the Quint file."""

import copy
import unittest

from translate import Compiler, Rejected, SOURCE, lean_target, parse, parse_pinned


class MappingControls(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = SOURCE.read_bytes()
        cls.parsed = parse_pinned(cls.source)

    def edit(self, before, after):
        self.assertIn(before, self.source)
        return self.source.replace(before, after, 1)

    def reject_drift(self, before, after):
        changed = self.edit(before, after)
        with self.assertRaisesRegex(Rejected, "reviewed byte pin"):
            parse_pinned(changed)
        # Deliberately bypass the byte pin in the test to exercise structural
        # comparison independently. Both source versions must still parse.
        altered_tree = parse(changed)
        with self.assertRaisesRegex(Rejected, "structural mismatch"):
            lean_target(self.parsed, altered_tree)

    def test_pinned_tree_translates(self):
        generated = lean_target(self.parsed, copy.deepcopy(self.parsed))
        for declaration in ("init", "step", "safe", "applyInput", "commitCuts"):
            self.assertIn(f"def «{declaration}»", generated)

    def test_reviewed_shapes(self):
        declarations = {node[1]: node for node in self.parsed}
        _, step_arms = declarations["step"][-1]
        self.assertEqual(len(step_arms), 2)
        self.assertEqual([len(arm[1][1][1]) for arm in step_arms], [5, 16])
        self.assertEqual(len(declarations["commitCuts"][-1][2]), 13)
        self.assertEqual(len(declarations["safe"][-1][1]), 18)
        for action in ("init", "applyInput"):
            body = declarations[action][-1]
            if action == "applyInput":
                body = body[2]
            writes = [node[1] for node in body[1] if node[0] == "assign"]
            self.assertEqual(writes, ["s", "inp", "result", "effect", "observed"])

    def test_missing_stopped_case(self):
        self.reject_drift(b"        deletionStep,\n        crashRestart,", b"        crashRestart,")

    def test_changed_running_case(self):
        self.reject_drift(b'observeExistingRow("device"),', b'observeExistingRow("prior"),')

    def test_missing_commit_cut(self):
        self.reject_drift(
            b'    { ceremonyTime: "equal", inviteTime: "equal", storeLock: "busy", hostLock: "uncertain" },\n',
            b"",
        )

    def test_changed_record_field(self):
        self.reject_drift(b"priorCommits: int", b"priorCommits: str")

    def test_changed_observable(self):
        self.reject_drift(b"observed' = facts,", b"observed' = noEvidence,")

    def test_missing_observable(self):
        self.reject_drift(b"      effect' = emitted,\n", b"")

    def test_omitted_safe_conjunct(self):
        self.reject_drift(b"deliveryBeforeActivation, authorityLossSafe,", b"authorityLossSafe,")

    def test_unsupported_token(self):
        altered = self.edit(b"s.highWater >= 0", b"s.highWater % 2 >= 0")
        with self.assertRaisesRegex(Rejected, "unsupported token"):
            parse(altered)

    def test_unsupported_method(self):
        altered = self.edit(b'slot.with("phase", "retired")', b'slot.patch("phase", "retired")')
        with self.assertRaisesRegex(Rejected, "unsupported method"):
            Compiler(parse(altered)).generate()

    def test_unresolved_name(self):
        altered = self.edit(b"evictLiveSafe, reviveLogoutSafe,", b"missingName, reviveLogoutSafe,")
        with self.assertRaisesRegex(Rejected, "unresolved or recursive declaration"):
            Compiler(parse(altered)).generate()

    def test_step_cannot_read_old_observable(self):
        altered = self.edit(b"      s.stopped,\n      any", b'      result == "stopped",\n      any')
        with self.assertRaisesRegex(Rejected, "result"):
            Compiler(parse(altered)).generate()

    def test_incomplete_record(self):
        altered = self.edit(b'    priorCommits: 0, priorRedemptions: 0, invite: "none",',
                            b'    priorCommits: 0, invite: "none",')
        with self.assertRaisesRegex(Rejected, "incomplete or unexpected fields"):
            Compiler(parse(altered)).generate()


if __name__ == "__main__":
    unittest.main()
