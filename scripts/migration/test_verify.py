"""Exercise the actual Riela command result with a disposable package."""
import contextlib
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
from unittest import mock


def check():
    here = Path(__file__).resolve()
    with tempfile.TemporaryDirectory(dir=here.parents[2] / ".raven") as tmp:
        root = Path(tmp)
        script = root / "scripts/migration/verify.py"
        script.parent.mkdir(parents=True)
        shutil.copyfile(here.with_name("verify.py"), script)
        shutil.copyfile(here.parents[1] / "check_modes.py", root / "scripts/check_modes.py")
        (root / ".raven").mkdir()
        pkg = root / "odin/flowplan"
        pkg.mkdir(parents=True)
        src = pkg / "local.odin"
        fixture = pkg / "fixtures/test.py"
        fixture.parent.mkdir()
        for case in ("clean", "edit", "delete", "add", "mode", "failure", "restore", "link"):
            src.write_text("original")
            fixture.unlink(missing_ok=True)
            fixture.write_text("fixture")
            fixture.chmod(0o600)
            calls = []

            def run(args, **kwargs):
                calls.append(args)
                if len(calls) == 2:
                    if case in ("edit", "restore"):
                        src.write_text("modified")
                        if case == "restore":
                            src.write_text("original")
                    if case == "delete":
                        src.unlink()
                    if case == "add":
                        (pkg / "new.odin").touch()
                    if case == "mode":
                        fixture.chmod(0o700)
                    if case == "link":
                        fixture.unlink()
                        fixture.symlink_to(src)
                    if case == "failure":
                        return subprocess.CompletedProcess(args, 1)
                return subprocess.CompletedProcess(args, 0)

            output = io.StringIO()
            envelope = {"input": {"_rielaInput": {"workflowExecutionId": "fixture", "stepId": "verify"}}}
            cwd = Path.cwd()
            try:
                with mock.patch.dict(os.environ, RIELA_WORKFLOW_EXECUTION_ID="fixture"), \
                        mock.patch.object(sys, "stdin", io.StringIO(json.dumps(envelope))), \
                        mock.patch.object(sys, "argv", [str(script), "flowplan"]), \
                        mock.patch.object(subprocess, "run", run), contextlib.redirect_stdout(output):
                    runpy.run_path(str(script))
            finally:
                os.chdir(cwd)
            passed = case in ("clean", "restore")
            result = json.loads(output.getvalue())
            assert result["passed"] == passed and result["packageFailed"] != passed, case
            assert not result["proofFailed"] and result["workflowExecutionId"] == "fixture"
            assert result["gate"] == "verify" and (root / result["log"]).is_file()
            assert (calls[-1] == calls[0] and len(calls) > 2) if passed else len(calls) == 2, case
            (pkg / "new.odin").unlink(missing_ok=True)
    print("verification input checks passed")


if __name__ == "__main__":
    check()
