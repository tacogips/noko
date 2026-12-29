"""Offline Google Service consumer, mutation control and shipped help."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes

SUITE = Path("tests/google_service")
SERVICE = Path("odin/connectors/googleservice")
SOURCE = SERVICE / "intent/apply.odin"
GUIDES = Path("odin/guides")
CONTROL = """before_send := boundary.live(boundary.ctx)
	if !policy.admitted(expected_op, grant, account, admitted_binding, before_send.binding,
	                    before_send.cancelled, before_send.monotonic_time, deadline) ||
	   before_send.monotonic_time < before_consumption.monotonic_time ||
	   before_send.unix_time < before_consumption.unix_time || before_send.unix_time >= confirmed.expires {
		return .Outcome_Unknown
	}
	"""
PROBE = b"expected fixture.sends to be 0, got 1"


# Exact public help order, independent of the implementation table.
HELP_OPERATIONS = b"""
projects.list projects.get services.list services.get keys.list keys.get
iam.test quotas.list overrides.list services.enable overrides.create
overrides.update overrides.delete keys.create keys.restrict projects.delete
projects.restore keys.delete keys.restore billing.get billing.link billing.unlink
""".split()


def help_matches(output):
    prefix = b"noko connector google-service "
    operations = [line[len(prefix):].split(b" ", 1)[0]
                  for line in output.splitlines() if line.startswith(prefix)]
    return operations == HELP_OPERATIONS


def run(args, work, log, limit=60, *, shipped=False):
    with tempfile.TemporaryDirectory(prefix="child.", dir=work) as scratch:
        child = Path(scratch)
        home = child / "home"
        home.mkdir(mode=0o700)
        base_env = ({"PATH": os.defpath} if shipped else os.environ)
        env = dict(base_env, HOME=str(home), TMPDIR=str(child), TMP=str(child), TEMP=str(child),
                   XDG_CONFIG_HOME=str(home / ".config"), XDG_CACHE_HOME=str(home / ".cache"),
                   XDG_DATA_HOME=str(home / ".local/share"), XDG_STATE_HOME=str(home / ".local/state"))
        with log.open("wb") as out:
            proc = subprocess.Popen(args, cwd=child, env=env, process_group=0,
                                    stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT)
            timed_out = False
            try:
                proc.wait(timeout=limit)
            except subprocess.TimeoutExpired:
                timed_out = True
            finally:
                # Reap the owned process and kill any descendants still holding its log.
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                status = proc.wait(timeout=10)
            out.write(f"\nexit={status}, timeout={timed_out}\n".encode())
    print(f"{log} (exit {status}, timeout={timed_out})", flush=True)
    return status, timed_out


def odin_test(path, out, *extra):
    return ["odin", "test", str(path), "-vet", "-vet-nil-deref", "-vet-uninitialized",
            "-vet-atomic-access", *check_modes.plain(), "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
            "-define:ODIN_TEST_THREADS=1", f"-out:{out}", *extra]


def mutant(output, scratch):
    with tempfile.TemporaryDirectory(prefix="mutant.", dir=scratch) as tmp:
        stage = Path(tmp)
        for path in (SERVICE, GUIDES, Path("odin/connectors/registry")):
            shutil.copytree(ROOT / path, stage / path)
        staged_tests = stage / SUITE
        staged_tests.mkdir(parents=True)
        for source in (ROOT / SUITE).glob("*.odin"):
            shutil.copy2(source, staged_tests / source.name)
        source = stage / SOURCE
        body = source.read_text()
        if body.count(CONTROL) != 1:
            raise AssertionError(f"expected one final live recheck in {SOURCE}")
        source.write_text(body.replace(CONTROL, "", 1))
        log = output / "mutant.log"
        status, timed_out = run(
            odin_test(staged_tests, output / "mutant",
                      "-define:ODIN_TEST_NAMES=google_service_consumer.live_admission_and_consumption"),
            scratch, log,
        )
        if status != 1 or timed_out or PROBE not in log.read_bytes():
            raise AssertionError(f"mutant must fail on an observed extra send: {log}")
        print("final live recheck mutation triggered an extra send", flush=True)


def marker_race(output, scratch):
    source = ROOT / SUITE / "marker_race"
    executable = output / "marker-race"
    log = output / "marker-race-build.log"
    status, timed_out = run(
        ["odin", "build", source, "-vet", *check_modes.plain(), f"-out:{executable}"],
        scratch, log,
    )
    if status != 0 or timed_out:
        return [str(log)]
    shared = scratch / "race"
    shared.mkdir(mode=0o700)

    def contender(name):
        log = output / f"marker-race-{name}.log"
        status, timed_out = run([executable, shared, name], scratch, log, limit=15, shipped=True)
        return log, status, timed_out

    with ThreadPoolExecutor(max_workers=2) as workers:
        results = list(workers.map(contender, ("a", "b")))
    failures = [str(log) for log, status, timed_out in results if status != 0 or timed_out]
    if failures:
        return failures
    outcomes = [log.read_bytes().splitlines()[0] for log, _, _ in results]
    if sorted(outcomes) != [b"Already_Consumed", b"Durable"]:
        return [str(log) for log, _, _ in results]
    return []


def main():
    output = Path(sys.argv[1]).resolve()
    output.mkdir(parents=True, exist_ok=True)
    base = Path(subprocess.check_output(
        [sys.executable, "-B", ROOT / "scripts/odin_paths.py"], cwd=ROOT, text=True, timeout=10,
    ).strip())
    with tempfile.TemporaryDirectory(prefix="run.", dir=base) as tmp:
        scratch = Path(tmp)
        if sys.argv[2:] == ["marker-race"]:
            if failures := marker_race(output, scratch):
                sys.exit("failed: " + ", ".join(failures))
            return
        if sys.argv[2:] == ["mutant"]:
            mutant(output, scratch)
            return
        source = ROOT / SUITE
        cases = [
            ("consumer", odin_test(source, output / "consumer")),
            ("address", odin_test(source, output / "address", "-debug", "-sanitize:address")),
            ("thread", odin_test(source, output / "thread", "-debug", "-sanitize:thread")),
            ("workflow", odin_test(source / "workflow", output / "workflow")),
            ("family-help", [check_modes.noko(), "connector", "google-service", "--help"]),
        ]
        failed = []
        for label, args in cases:
            log = output / f"{label}.log"
            status, timed_out = run(args, scratch, log, shipped=label == "family-help")
            if status != 0 or timed_out:
                failed.append(str(log))
            elif label == "family-help" and not help_matches(log.read_bytes()):
                failed.append(str(log))
        for label, args, expected, diagnostic in (
            ("wrong-grant", ["services.get", "--account", "demo", "--grant",
                             "projects.get", "--project", "123", "--service", "api.example"],
             2, b"noko: google-service: invalid arguments"),
            ("missing-account", ["keys.get", "--account", "demo", "--grant",
                                 "keys.get", "--project", "123", "--key", "key1"],
             3, b"noko: google-service: account unavailable"),
        ):
            log = output / f"{label}.log"
            status, timed_out = run([check_modes.noko(), "connector", "google-service", *args],
                                    scratch, log, shipped=True)
            if status != expected or timed_out or diagnostic not in log.read_bytes():
                failed.append(str(log))
        failed.extend(marker_race(output, scratch))
        mutant(output, scratch)
        if failed:
            sys.exit("failed: " + ", ".join(failed))


if __name__ == "__main__":
    main()
