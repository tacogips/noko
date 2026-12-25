"""Shared runner of the provider transport Gate A verification.

Every step runs in the foreground with a complete log file. A step passes only
when its exit status is zero and its own evidence checks hold. A step that
cannot start fails. Nothing is skipped silently, the summary lists the exit
status and log path of each step.
"""

import os
import pathlib
import subprocess
import sys
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[3]
PT = ROOT / "tests" / "provider_transport"
PKG = ROOT / "odin" / "providertransport"
MODES = check_modes.select(("none", "speed"))
STEP_TIMEOUT = 3600
DEPS = ROOT / ".agents" / "skills" / "odin-package-design" / "scripts" / "deps.py"
RAVEN = ROOT / ".raven" / "raven"

# Host packages that must stay unaware of the transport (design, Gate and handoff).
# odin/cmd holds only entry packages, so each entry is checked on its own.
UNCHANGED_HOSTS = ("odin/httpturns", "odin/adapter", "odin/aicli", "odin/cmd/noko-storage", "odin/cliargs")
# Dependencies the transport must never gain.
FORBIDDEN_DEPS = ("odin/httpturns", "odin/adapter", "odin/aicli", "odin/cmd", "odin/cliargs", "vendor/miko")


class Gate:
    def __init__(self, logs, env):
        self.logs = logs
        self.env = env
        self.results = []  # (name, ok, status, log)
        self.required = []  # step names that finish must find recorded

    def require(self, *names):
        self.required.extend(names)

    def record(self, name, ok, status, log):
        self.results.append((name, ok, status, log))
        print(f"{'PASS' if ok else 'FAIL'} {name} exit={status} log={log}", flush=True)
        return ok

    def run(self, name, argv, *, expect_fail=None, env=None, cwd=ROOT, stdin=None, check=None):
        """Run argv. With expect_fail the step passes only on a nonzero exit
        whose combined output contains every text of expect_fail, which makes
        the negative control fail on its intended evidence. check receives the
        output and returns a problem text or empty."""
        log = self.logs / (name.replace("/", "_").replace(" ", "_") + ".log")
        merged = dict(self.env if env is None else env)
        try:
            with open(log, "wb") as out:
                proc = subprocess.run(
                    [str(a) for a in argv], cwd=cwd, env=merged, stdin=stdin if stdin else subprocess.DEVNULL,
                    stdout=out, stderr=subprocess.STDOUT, timeout=STEP_TIMEOUT, check=False)
            status = proc.returncode
        except (OSError, subprocess.TimeoutExpired) as exc:
            log.write_text(f"could not run: {type(exc).__name__}\n")
            return self.record(name, False, "unstarted", log), ""
        text = log.read_text(errors="replace")
        problem = ""
        if expect_fail is not None:
            if status == 0:
                problem = "control passed but had to fail"
            else:
                problem = "".join(f"missing evidence {t!r}; " for t in expect_fail if t not in text)
        elif status != 0:
            problem = "nonzero exit"
        if not problem and check is not None:
            problem = check(text)
        if problem:
            with open(log, "a") as out:
                out.write(f"\ngate: {problem}\n")
        return self.record(name, not problem, status, log), text

    def fail(self, name, why):
        log = self.logs / (name.replace("/", "_") + ".log")
        log.write_text(why + "\n")
        return self.record(name, False, "check", log)

    def ok(self, name, note):
        log = self.logs / (name.replace("/", "_") + ".log")
        log.write_text(note + "\n")
        return self.record(name, True, 0, log)

    def finish(self):
        recorded = {r[0] for r in self.results}
        for name in self.required:
            if name not in recorded:
                self.fail(name, "required evidence was not produced")
        bad = [r for r in self.results if not r[1]]
        print(f"provider-transport gate: {len(self.results) - len(bad)} of {len(self.results)} steps passed", flush=True)
        for name, _, status, log in bad:
            print(f"  FAILED {name} exit={status} log={log}", flush=True)
        if bad:
            print("Gate A stays open. Do not release the public transport.", flush=True)
        return 1 if bad else 0


def need_env(name):
    value = os.environ.get(name)
    if not value:
        sys.exit(f"provider-transport gate: {name} is not set, run through the pinned raven builds runner")
    return value
