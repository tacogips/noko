"""Shared runner of the provider transport Gate A verification.

Every step runs in the foreground with a complete log file. A step passes only
when its exit status is zero and its own evidence checks hold. A step that
cannot start fails. Nothing is skipped silently, the summary lists the exit
status and log path of each step.
"""

import os
import pathlib
import signal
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
REAP_TIMEOUT = 60  # a killed step
DEPS = ROOT / ".agents" / "skills" / "odin-package-design" / "scripts" / "deps.py"
RAVEN = ROOT / ".raven" / "raven"

# Host packages that must stay unaware of the transport (design, Gate and handoff).
# odin/cmd holds only entry packages, so each entry is checked on its own.
UNCHANGED_HOSTS = ("odin/httpturns", "odin/adapter", "odin/aicli", "odin/cmd/noko-storage", "odin/cliargs")
# Dependencies the transport must never gain.
FORBIDDEN_DEPS = ("odin/httpturns", "odin/adapter", "odin/aicli", "odin/cmd", "odin/cliargs", "vendor/miko")


class Gate:
    def __init__(self, logs, env, spawn=subprocess.Popen, killpg=os.killpg):
        self.spawn = spawn  # the controls inject both
        self.killpg = killpg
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
        proc, timed_out, errors = None, False, []
        try:
            with open(log, "wb") as out:
                proc = self.spawn(
                    [str(a) for a in argv], cwd=cwd, env=merged, stdin=stdin if stdin else subprocess.DEVNULL,
                    stdout=out, stderr=subprocess.STDOUT, start_new_session=True)
                # Supervised before the close of the parent's handle, which can fail.
                timed_out, errors = self.wait(proc)
        except OSError as exc:
            if proc is None:
                try:
                    log.write_text(f"could not run: {type(exc).__name__}\n")
                except OSError as refused:
                    self.lost(name, "written", refused)
                return self.record(name, False, "unstarted", log), ""
            interrupt = exc.__context__
            if interrupt is not None and not isinstance(interrupt, Exception):
                raise interrupt  # a failed close must not swallow it
            errors.append(f"close {type(exc).__name__}")
        # The child holds its own descriptor of the log, and what it wrote stays.
        status = proc.returncode
        if timed_out or errors:
            # A timeout or a supervision error fails whatever was expected.
            final = "unreaped" if status is None else status
            what = f"timed out after {STEP_TIMEOUT} s" if timed_out else "failed after its start"
            seen = f", errors: {', '.join(errors)}" if errors else ""
            text = ""
            self.append(name, log, f"\ngate: {what}{seen}, final status {final}\n")
            try:
                text = log.read_text(errors="replace")
            except OSError as exc:
                self.lost(name, "read", exc)
            kind = "timeout" if timed_out else "error"
            return self.record(name, False, f"{kind}({final})", log), text
        try:
            text = log.read_text(errors="replace")
        except OSError as exc:
            # Missing evidence is not judged: the status stands and the step fails.
            self.lost(name, "read", exc)
            return self.record(name, False, status, log), ""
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
            self.append(name, log, f"\ngate: {problem}\n")
        return self.record(name, not problem, status, log), text

    def lost(self, name, what, exc):
        """Only the operation and the exception type: no path content or detail."""
        print(f"FAIL {name}: evidence not {what}: {type(exc).__name__}", flush=True)

    def append(self, name, log, text):
        try:
            with open(log, "a") as out:
                out.write(text)
        except OSError as exc:
            self.lost(name, "appended", exc)

    def wait(self, proc):
        """(timed out, types of the errors met). proc.returncode is the only
        evidence of the end. The step owns its session, so on a timeout, an error
        or an interrupt its whole group is killed and the leader reaped."""
        timed_out, errors = False, []
        try:
            proc.wait(timeout=STEP_TIMEOUT)
        except subprocess.TimeoutExpired:
            timed_out = True
            self.stop(proc, errors)
        except OSError as exc:
            errors.append(f"wait {type(exc).__name__}")
        finally:
            if proc.returncode is None:  # the second bounded opportunity
                self.stop(proc, errors)
        return timed_out, errors

    def stop(self, proc, errors):
        """Only for an unreaped leader, whose group id is therefore still ours.
        A signal that fails still leaves the bounded wait."""
        try:
            self.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        except OSError as exc:
            errors.append(f"signal {type(exc).__name__}")
        try:
            proc.wait(timeout=REAP_TIMEOUT)
        except subprocess.TimeoutExpired:
            pass  # still unreaped, the status says so
        except OSError as exc:
            errors.append(f"reap {type(exc).__name__}")

    def fail(self, name, why):
        log = self.logs / (name.replace("/", "_") + ".log")
        try:
            log.write_text(why + "\n")
        except OSError as exc:
            self.lost(name, "written", exc)
        return self.record(name, False, "check", log)

    def ok(self, name, note):
        log = self.logs / (name.replace("/", "_") + ".log")
        try:
            log.write_text(note + "\n")
        except OSError as exc:
            # A pass without its evidence is no pass.
            self.lost(name, "written", exc)
            return self.record(name, False, "check", log)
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
