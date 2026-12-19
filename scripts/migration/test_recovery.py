"""Exercise the incomplete-stream recovery loop without a provider."""
import fcntl
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

import durable
import recovery


class Recovery(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(work.name)
        self.name = "noko-flowplan"
        self.sid = self.name + "-session-42"
        self.log = Path("run.jsonl")
        self.start = dict(type="session_started", workflowId=self.name, sessionId=self.sid)
        self.log.write_bytes(json.dumps(self.start).encode()+b'\n{"text":"\xe3')
        self.locks = Path(".riela/sessions/runtime-records/execution-locks")
        self.locks.mkdir(parents=True)

    def test_owner(self):
        self.assertEqual(recovery.tail(self.log), [self.start])
        self.assertEqual(recovery.inspect(self.name, self.sid), ("unknown", None))
        with (self.locks / (self.sid+".lock")).open("w") as owner:
            fcntl.flock(owner, fcntl.LOCK_EX)
            with mock.patch.object(subprocess, "run") as run:
                self.assertEqual(recovery.inspect(self.name, self.sid), ("owned", None))
                run.assert_not_called()
        status = dict(workflowName=self.name, sessionId=self.sid, status="failed", currentStepId="review")
        with mock.patch.object(subprocess, "run") as run:
            run.side_effect = subprocess.TimeoutExpired("riela", 30)
            self.assertEqual(recovery.inspect(self.name, self.sid), ("unknown", None))
            run.side_effect = None
            run.return_value.stdout = json.dumps(status)
            self.assertEqual(recovery.inspect(self.name, self.sid), ("failed", "review"))
            run.return_value.stdout = json.dumps(dict(status, sessionId="other"))
            with self.assertRaises(ValueError):
                recovery.inspect(self.name, self.sid)

    def test_wait_then_restart(self):
        sequence = [("owned",None), ("unknown",None), ("suspended","review"),
                    ("running","review"), ("owned",None), ("running","test"), ("running","test")]
        with mock.patch.object(recovery, "inspect", side_effect=sequence), \
                mock.patch.object(recovery.time, "sleep") as sleep:
            result = recovery.reconcile(self.name, self.log, reaped=False)
            self.assertEqual(result,(self.sid,"design-review"))
            self.assertEqual(sleep.call_count,len(sequence)-1)
        with mock.patch.object(recovery, "inspect", return_value=("cancelled","test")):
            with self.assertRaisesRegex(SystemExit, "cancelled"):
                recovery.reconcile(self.name, self.log, reaped=True)

    def test_no_session(self):
        self.log.write_bytes(b"")
        self.assertEqual(recovery.reconcile(self.name, self.log, reaped=True)[1],"design-revision")
        with self.assertRaises(SystemExit):
            recovery.reconcile(self.name, self.log, reaped=False)

    def test_no_false_accept(self):
        calls = []
        def simulate(args, **kw):
            if args[2] != "run":
                return subprocess.CompletedProcess(args, 0)
            calls.append(args)
            out = kw["stdout"]
            print(json.dumps(self.start), file=out)
            if len(calls) == 1:
                out.write('{"type":"run_res')
                return subprocess.CompletedProcess(args, 1)
            self.assertEqual(args[args.index("--entry-step")+1],"design-review")
            self.assertLessEqual(len(calls),3)
            if len(calls) == 3:
                print(json.dumps(dict(type="run_result", result=dict(workflowId=self.name,
                        status="completed",exitCode=0,rootOutput=dict(accepted=True)))),file=out)
            return subprocess.CompletedProcess(args,0)
        with mock.patch.object(durable,"ROOT",Path.cwd()), mock.patch.object(durable,"JOBS",["flowplan"]), \
                mock.patch.object(durable.evidence,"prepare"), mock.patch.object(durable,"materialize"), \
                mock.patch.object(subprocess,"run",simulate), mock.patch.object(recovery.time,"sleep"), \
                mock.patch.object(recovery,"inspect",side_effect=[("failed","implement"),("completed","accepted")]):
            durable.main()
        self.assertEqual(len(calls),3)


if __name__ == "__main__":
    unittest.main()
