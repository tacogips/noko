"""Driver wire regressions and coordinator-run native negative controls."""
from contextlib import ExitStack
import os
from pathlib import Path
import re
import select
import signal
import sys
from types import SimpleNamespace
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from publication import (BATCH, IDS, INIT, WRIKE, DispatchGate, Replay, executable,
                         reap, require, wait_stopped)


def frame(payload):
    return payload.ljust(127, b" ") + b"\n"


class PublicationGateTests(unittest.TestCase):
    def test_prepared_wire_fixture(self):
        with ExitStack() as stack:
            gate = DispatchGate(stack)
            event, reply = gate.child_fds
            self.assertEqual(gate.env(), {
                "RH_PAUSE_POINT": "after_create",
                "RH_CUT": f"{event},{reply}",
                "RH_CUT_ARM": "cut_native_prepared/dispatch/1",
            })
            self.assertEqual(os.write(event, frame(b"ready 987 cut_native_prepared dispatch 1 2 6")), 128)
            self.assertEqual(gate.ready(987), {"attempt": 2, "revision": 6})
            gate.go()
            self.assertEqual(os.read(reply, 128), frame(b"go cut_native_prepared dispatch 1 - - 1 0"))

    def test_rejects_exit_or_truncated_ready_frame(self):
        ready = frame(b"ready 987 cut_native_prepared dispatch 1 2 6")
        for prefix in (b"", ready[:-1]):
            with self.subTest(length=len(prefix)), ExitStack() as stack:
                gate = DispatchGate(stack)
                self.assertEqual(os.write(gate.child_fds[0], prefix), len(prefix))
                gate.close_child_ends()
                with self.assertRaises(ValueError):
                    gate.ready(987)

    def test_rejects_foreign_ready_frames(self):
        valid = b"ready 987 cut_native_prepared dispatch 1 2 6"
        frames = (
            frame(valid.replace(b"987", b"988")),
            frame(valid.replace(b"cut_native_prepared", b"cut_after_receipt")),
            frame(valid.replace(b"dispatch", b"reserve")),
            frame(valid.replace(b"1 2 6", b"2 2 6")),
            frame(valid.replace(b"1 2 6", b"1 0 6")),
            frame(valid.replace(b"1 2 6", b"1 2 0")),
            frame(valid)[:-1] + b" ",
        )
        for ready in frames:
            with self.subTest(ready=ready), ExitStack() as stack:
                gate = DispatchGate(stack)
                self.assertEqual(os.write(gate.child_fds[0], ready), 128)
                with self.assertRaises(ValueError):
                    gate.ready(987)


def native_controls(root, service):
    """Use the prepared service driver inside the publication loopback sandbox."""
    root = Path(root)
    binaries = SimpleNamespace(service=executable(service))
    for family, reply, payload, expected_exit in (
        (WRIKE, "matching_200", b"die cut_native_prepared dispatch 1 - - 1 0", 42),
        (BATCH, "full_202", b"go cut_native_prepared reserve 1 - - 1 0", 45),
    ):
        private = root / family
        private.mkdir(mode=0o700)
        with ExitStack() as stack:
            replay = Replay(stack, binaries, private)
            replay.step(0, INIT)
            replay.step(1, dict(INIT, op="approve", family=family))
            replay.step(2, dict(INIT, op="race_ready", confirmation="exact"))
            replay.f.reply = reply
            owner = "A"
            inp = dict(INIT, op="race_claim", contender=owner, confirmation="exact", reply=reply)

            def no_effect():
                peer = (replay.f.observed_requests() if family == BATCH else replay.f.requests)
                require(not replay.f.claim.exists() and not peer, "effect before a valid prepared release")

            gate = DispatchGate(stack)
            child = replay.runner(inp, owner, gate)
            stack.callback(reap, child)
            gate.close_child_ends()
            sent = False
            try:
                wait_stopped(child)
                replay.race_files(owner, child.pid, "after-create")
                child.send_signal(signal.SIGCONT)
                require(select.select([gate.events], [], [], 15)[0], "missing native prepared ready frame")
                # The driver writes the entire 128-byte frame in one pipe write.
                ready = gate.events.read(128)
                (private / "logs" / "prepared-ready.bin").write_bytes(ready)
                prefix = f"ready {child.pid} cut_native_prepared dispatch 1 ".encode("ascii")
                fields = re.fullmatch(re.escape(prefix) + rb"([1-9][0-9]*) ([1-9][0-9]*) +\n", ready)
                require(len(ready) == 128 and fields is not None, f"invalid native prepared frame {ready!r}")
                attempt, revision = map(int, fields.groups())
                replay.race_files(owner, child.pid, "native-prepared", revision)
                no_effect()
                require(gate.replies.write(frame(payload)) == 128, "short prepared control reply")
                sent = True
            finally:
                if not sent and child.poll() is None:
                    child.kill()
                code, out, _ = replay.capture(child, "prepared-negative")

            require(code == expected_exit and not out, f"prepared negative {family} exited {code}")
            no_effect()
            replay.race_files(owner, child.pid, "after-abort", revision)
            snapshots = replay.raw["raceFiles"][owner]
            require(snapshots["after-abort"] == snapshots["native-prepared"], "abort changed prepared evidence")
            journal = replay.journal(owner)
            view = replay.raw["journal"][owner]["view"]
            active, = view["active"]
            require(view["id"] == str(IDS[owner]) and int(view["revision"]) == revision and
                    active["phase"] == "dispatched" and int(active["dispatch_revision"]) == revision and
                    active["key"][1] == "1" and int(active["key"][4]) == attempt and
                    journal["literalReceipt"] and not journal["receiptKey"]["owner"] and
                    view["terminal"] is None and not journal["staged"] and not journal["nativeOutput"],
                    "prepared frame did not name the durable, unclosed native dispatch")
            no_effect()
            print(f"{family}: prepared negative exit {code}, attempt {attempt}, revision {revision}", flush=True)


if __name__ == "__main__":
    unittest.main()
