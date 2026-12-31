"""Primitive reader and parent harness controls without native child execution."""

from copy import deepcopy
from dataclasses import replace
import hmac
import os
import unittest
from unittest.mock import Mock, call, patch

from submission_witness import Trial
from submission_witness_reader import (
    AuditError, BASELINE, Binding, EXCLUSIVE, FILE_SIZE, HEADER, LOOKUP, SLOT,
    prove_pair, prove_refusal, read,
)

NONCE = b"n" * 32
LEAF = "social-v1-" + "ab" * 16 + "-7"
DIR = (3, 80, 0o40700, 501, 1, 0)
FILE = (3, 81, 0o100600, 501, 1, 0)
COMMIT = hmac.digest(NONCE, b"\x01" + LEAF.encode(), "sha256")
ZERO = bytes(32)


class Stream:
    def __init__(self, role, grammar):
        self.binding = Binding(role, NONCE, bytes([role]) * 32, b"d" * 32,
                               DIR[:2], 11, (11, 12, 13, 14, 15), grammar, LEAF, 501)
        self.slots = []
        self.stack = []

    def slot(self, code, stage, args=(), result=0, error=0, lifetime=0, commit=ZERO):
        index = len(self.slots) + 1
        operation = self.stack.pop() if stage == 2 else index
        parent = self.stack[-1] if self.stack else 0
        self.slots.append([index, index, operation, parent, lifetime, code, stage, result,
                           error, *args, *([0] * (6 - len(args))), commit, bytes(16)])
        if stage == 1:
            self.stack.append(index)
        return index

    def scope(self, code, args, lifetime=0, result=0, error=0, data=()):
        self.slot(code, 1, args, lifetime=lifetime)
        self.slot(code, 2, data, result, error, lifetime)

    def metadata(self, directory, data):
        code, fd, life = (6, 11, 0) if directory else (7, 16, self.opened)
        self.slot(code, 1, (fd,) if directory else (fd, 0), lifetime=life)
        if data is None:
            self.scope(9, (fd,), life, result=-1, error=5)
            self.slot(code, 2, lifetime=life)
            return False
        self.scope(9, (fd,), life, data=data)
        _, _, mode, uid, links, size = data
        checks = ((4, mode, 0o40700), (1, uid, 501)) if directory else (
            (1, uid, 501), (2, links, 1), (3, size, 0), (4, mode, 0o100600))
        for check in checks:
            passed = int(check[1] == check[2])
            self.slot(10, 3, check, passed)
            if not passed:
                self.slot(code, 2, lifetime=life)
                return False
        self.scope(11, (fd, 256), life, error=2)
        self.slot(code, 2, result=1, lifetime=life)
        return True

    def open(self, mask, mode, error, fd=16):
        op = self.slot(8, 1, (11, mask, mode), commit=COMMIT)
        life = 0 if error else op
        self.slot(8, 2, result=-1 if error else fd, error=error, lifetime=life)
        self.opened = life

    def pack(self):
        b = self.binding
        raw = HEADER.pack(b"NXRAUD01", 1, b.role, b.nonce, b.invocation, b.digest,
                          *b.pin, len(self.slots), 0, 1, bytes(40))
        return (raw + b"".join(SLOT.pack(*slot) for slot in self.slots)).ljust(FILE_SIZE, b"\0")

    def decode(self):
        return read(self.pack(), self.binding, (self.directory,), self.file, self.outcome)


def sample(role, grammar=2, *, first=17, lookup=0, flock=35, close=0, directory=DIR, file=FILE):
    stream = Stream(role, grammar)
    stream.directory, stream.file = directory, file
    stream.slot(5, 1, (1,), commit=COMMIT)
    held = -1
    if stream.metadata(True, directory):
        stream.open(EXCLUSIVE if grammar == 2 else BASELINE, 0o600, first)
        if grammar == 2 and first == 17:
            stream.open(LOOKUP, 0, lookup)
        if stream.opened:
            life = stream.opened
            if stream.metadata(False, file):
                stream.scope(13, (16, 6), life, -1 if flock else 0, flock)
                if not flock:
                    held = 16
            if held < 0:
                stream.scope(18, (16,), life, -1 if close else 0, close)
    stream.slot(5, 2, result=held)
    if held >= 0:
        stream.scope(18, (16,), stream.opened, -1 if close else 0, close)
    stream.outcome = (-1, 0, 0, 0) if held < 0 else (held, 0, *file[:2])
    return stream


def causal_pair(holder):
    streams = {holder: sample(holder, first=0, flock=0), 3 - holder: sample(3 - holder)}
    protocol, calls = {}, {}
    ticket = 0

    def next_ticket():
        nonlocal ticket
        ticket += 1
        return ticket

    def frame(role, stage):
        protocol[role, stage] = {"ticket": next_ticket()}

    def parent(name, args, result, error=0):
        calls[name] = {"begin": next_ticket(), "end": next_ticket(), "args": args,
                       "result": result, "errno": error}

    for stage in ("ready", "start"):
        for role in streams:
            frame(role, stage)
    for role, stream in streams.items():
        for slot in stream.slots:
            if role == holder and slot[3] == 0 and slot[5] == 18:
                continue
            slot[1] = next_ticket()
        frame(role, "outcome")
    parent("inspect-open", (11, LEAF, 0), 30)
    parent("conflict", (30, 6), -1, 35)
    for role in streams:
        frame(role, "finish")
    for slot in streams[holder].slots[-2:]:
        slot[1] = next_ticket()
    for role in streams:
        frame(role, "cleanup")
    parent("reacquire", (30, 6), 0)
    parent("inspect-close", (30,), 0)
    return {role: stream.decode() for role, stream in streams.items()}, protocol, calls, ticket


class ParentCheckpointTest(unittest.TestCase):
    def reverse_trial(self, role, gap):
        trial = Trial(None, {(2, True): Mock(digest=b"d" * 32)}, None, None,
                      (2, True, "absent", "reverse", role))
        trial.record["initial"] = {}
        info = (*FILE[:3], os.geteuid(), *FILE[4:])
        created = {trial.leaf: {"stat": info, "bytes": ""}}
        trial.snapshot = Mock(side_effect=({}, created, created))
        trial.pin = Mock()
        trial.open_inspector = Mock()
        trial.flock = Mock()
        trial.inspect_inode = Mock()
        actor = Mock(role=role, result=None)
        peer = Mock(role=3 - role, result=None)

        def observe_actor(stage):
            if stage == "gap":
                return gap
            if stage == "outcome":
                actor.result = (-1, 0, 0, 0)

        def observe_peer(stage):
            if stage == "outcome":
                peer.result = (16, 0, *info[:2])

        actor.observe.side_effect = observe_actor
        peer.observe.side_effect = observe_peer
        trial.children = {role: actor, 3 - role: peer}
        return trial, actor, peer, created

    @patch("submission_witness.expect_eof")
    def test_reversed_creator_checkpoint_accepts_valid_descriptors(self, _expect_eof):
        for role in (1, 2):
            for fd in (3, 16):
                with self.subTest(role=role, fd=fd):
                    trial, actor, peer, created = self.reverse_trial(role, (fd, 0, 0, 0))
                    trial.run_pair()
                    self.assertEqual(trial.record["checkpoint"], created)
                    self.assertEqual(trial.record["errors"], [])
                    self.assertEqual(actor.grant.call_args_list,
                                     [call("start"), call("resume"), call("finish")])
                    self.assertEqual(peer.grant.call_args_list, [call("start"), call("finish")])

    def test_reversed_creator_checkpoint_rejects_each_invalid_field(self):
        for role in (1, 2):
            for field, gap in (("fd", (2, 0, 0, 0)), ("error", (3, 5, 0, 0)),
                               ("device", (3, 0, 1, 0)), ("inode", (3, 0, 0, 1))):
                with self.subTest(role=role, field=field):
                    trial, actor, peer, _created = self.reverse_trial(role, gap)
                    with self.assertRaisesRegex(AuditError, "^creator checkpoint$"):
                        trial.run_pair()
                    actor.grant.assert_called_once_with("start")
                    peer.grant.assert_not_called()
                    self.assertNotIn("checkpoint", trial.record)


class PrimitiveWitnessTest(unittest.TestCase):
    def test_baseline_one_open_and_candidate_two(self):
        for role in (1, 2):
            baseline = sample(role, 1, first=0).decode()
            self.assertEqual([op.begin.args[1] for op in baseline.attempts], [BASELINE])
            candidate = sample(role).decode()
            self.assertEqual([op.begin.args[1] for op in candidate.attempts], [EXCLUSIVE, LOOKUP])
            self.assertEqual(candidate.record()["first_open_error"]["errno"], 17)
            self.assertEqual(candidate.first_failure["errno"], 35)

    def test_first_open_errors_remain_terminal_and_lookup_error_stays_separate(self):
        for role in (1, 2):
            for error in (2, 4, 5, 13):
                stream = sample(role, first=error)
                ledger = stream.decode()
                self.assertEqual((ledger.cause, ledger.first_failure["errno"]), ("first-open", error))
                attempt = sample(role)
                first_end = next(i for i, slot in enumerate(attempt.slots) if slot[5:7] == [8, 2])
                attempt.slots[first_end][8] = error
                with self.assertRaisesRegex(AuditError, "summary|extra operations"):
                    attempt.decode()
            lookup = sample(role, lookup=2).decode()
            self.assertEqual(lookup.first_failure["site"], "lookup")
            self.assertEqual(lookup.record()["first_open_error"]["errno"], 17)
            prove_refusal(lookup, "existing", "disappear")

    def test_refusals_and_cleanup_preserve_the_original_failure(self):
        for role in (1, 2):
            for fixture, index, value in (("mode", 2, 0o100644), ("fifo", 2, 0o10600),
                                          ("hardlink", 4, 2), ("nonempty", 5, 1)):
                changed = list(FILE)
                changed[index] = value
                prove_refusal(sample(role, file=tuple(changed)).decode(), fixture, "pair")
            prove_refusal(sample(role, lookup=62).decode(), "symlink", "pair")
            wrong_dir = (*DIR[:2], 0o40755, *DIR[3:])
            prove_refusal(sample(role, directory=wrong_dir).decode(), "directory", "pair")
            uid = (*FILE[:3], 502, *FILE[4:])
            self.assertEqual(sample(role, file=uid).decode().cause, "file-metadata-1")
            self.assertEqual(sample(role, file=None).decode().cause, "file-stat")
            failed = sample(role, close=5).decode()
            self.assertEqual(failed.cause, "cleanup-uncertain")
            self.assertEqual(failed.first_failure["errno"], 35)
            self.assertEqual(failed.cleanup[0]["errno"], 5)

    def test_open_operands_bindings_and_scope_mutations(self):
        for role in (1, 2):
            original = sample(role)
            begins = [i for i, x in enumerate(original.slots) if x[5:7] == [8, 1]]
            for index in begins:
                for column, value, message in (
                    (3, 0, "parent"), (4, 9, "lifetime"), (9, 99, "operands"),
                    (10, 0, "operands"), (11, 1, "operands"), (15, b"x" * 32, "leaf binding"),
                    (5, 2, "event code"), (1, 0, "ticket"),
                ):
                    mutant = deepcopy(original)
                    mutant.slots[index][column] = value
                    with self.subTest(role=role, index=index, column=column):
                        with self.assertRaisesRegex(AuditError, message):
                            mutant.decode()
                mutant = deepcopy(original)
                del mutant.slots[index:index + 2]
                with self.assertRaisesRegex(AuditError, "publication"):
                    mutant.decode()
                mutant = deepcopy(original)
                mutant.slots[index:index] = deepcopy(mutant.slots[index:index + 2])
                with self.assertRaisesRegex(AuditError, "publication"):
                    mutant.decode()
            reordered = deepcopy(original)
            for i, j in zip(begins, reversed(begins)):
                reordered.slots[i][10:12] = original.slots[j][10:12]
            with self.assertRaisesRegex(AuditError, "operands"):
                reordered.decode()
            for mutation in ({"digest": b"e" * 32}, {"pin": (3, 90)}, {"role": 3 - role},
                             {"invocation": b"e" * 32}, {"nonce": b"e" * 32}):
                with self.assertRaisesRegex(AuditError, "foreign header"):
                    read(original.pack(), replace(original.binding, **mutation), (DIR,), FILE, original.outcome)
            with self.assertRaisesRegex(AuditError, "operands"):
                read(original.pack(), replace(original.binding, grammar=1), (DIR,), FILE, original.outcome)
            with self.assertRaisesRegex(AuditError, "metadata|inventory"):
                read(original.pack(), original.binding, (DIR,), (3, 90, *FILE[2:]), original.outcome)

    def test_capability_alias_and_outcome_binding(self):
        for role in (1, 2):
            stream = sample(role, flock=0)
            with self.assertRaisesRegex(AuditError, "live capability"):
                read(stream.pack(), replace(stream.binding, capabilities=(11, 16)),
                     (DIR,), FILE, stream.outcome)
            with self.assertRaisesRegex(AuditError, "outcome mismatch"):
                read(stream.pack(), stream.binding, (DIR,), FILE, (16, 0, 3, 90))

    def test_pair_rejects_forged_busy_grants_cleanup_and_creation(self):
        for holder in (1, 2):
            ledgers, protocol, calls, total = causal_pair(holder)
            prove_pair(ledgers, protocol, calls, total, "absent", "pair", 0)
            with self.assertRaisesRegex(AuditError, "creation count"):
                prove_pair(ledgers, protocol, calls, total, "existing", "pair", 0)
            loser = 3 - holder
            forged = deepcopy(ledgers)
            flock = forged[loser].flock
            flock.end = replace(flock.end, error=5)
            with self.assertRaisesRegex(AuditError, "prove Busy"):
                prove_pair(forged, protocol, calls, total, "absent", "pair", 0)
            forged = deepcopy(ledgers)
            forged[loser].cause = "cleanup-uncertain"
            with self.assertRaisesRegex(AuditError, "cleanup uncertainty"):
                prove_pair(forged, protocol, calls, total, "absent", "pair", 0)
            grants = deepcopy(protocol)
            a, b = (loser, "start"), (loser, "finish")
            grants[a]["ticket"], grants[b]["ticket"] = grants[b]["ticket"], grants[a]["ticket"]
            with self.assertRaisesRegex(AuditError, "causal edges"):
                prove_pair(ledgers, grants, calls, total, "absent", "pair", 0)
            with self.assertRaisesRegex(AuditError, "ticket accounting"):
                prove_pair(ledgers, protocol, calls, total + 1, "absent", "pair", 0)


if __name__ == "__main__":
    unittest.main()
