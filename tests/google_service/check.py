"""Offline Google Service consumer, mutation control and shipped help."""
from concurrent.futures import ThreadPoolExecutor
import os
import json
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


def run(args, work, log, limit=60, *, shipped=False, journey_home=None):
    with tempfile.TemporaryDirectory(prefix="child.", dir=work) as scratch:
        child = Path(scratch)
        home = journey_home or child / "home"
        home.mkdir(mode=0o700, exist_ok=True)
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


def shipped_mutations(output, scratch):
    stage = scratch / "staged"
    cmd = stage / "odin/cmd/noko"
    cmd.mkdir(parents=True)
    for parent, skip in ((Path("."), "odin"), (Path("odin"), "cmd"), (Path("odin/cmd"), "noko")):
        for item in (ROOT / parent).iterdir():
            if item.name != skip and item.name != ".git":
                (stage / parent / item.name).symlink_to(item)
    for item in (ROOT / "odin/cmd/noko").iterdir():
        target = cmd / item.name
        if item.name in ("connector_mutation_darwin.odin", "connector_routes_darwin.odin"):
            original = item.read_text()
            if original.count("transport.perform(") != 1:
                raise AssertionError(f"expected one transport boundary in {item.name}")
            target.write_text(original.replace("transport.perform(", "fixture_service_perform("))
        elif item.name == "main.odin":
            original = item.read_text()
            anchor = "main :: proc() {"
            if original.count(anchor) != 1:
                raise AssertionError("fixture main anchor")
            target.write_text(original.replace(anchor, anchor +
                '\n\tif len(os.args) == 2 && os.args[1] == "fixture-seed" {os.exit(fixture_seed())}'))
        else:
            target.symlink_to(item)
    shutil.copy2(ROOT / SUITE / "fixture/transport_darwin.odin.txt", cmd / "fixture_transport_darwin.odin")
    binary = output / "noko-fixture"
    build = output / "noko-fixture-build.log"
    status, timed_out = run(["odin", "build", cmd, "-vet", "-vet-packages:main",
                             *check_modes.plain(), f"-out:{binary}"],
                            scratch, build, limit=180)
    if status != 0 or timed_out:
        return [str(build)]

    def operation(home, label, args, expected):
        log = output / f"{label}.log"
        status, timed_out = run([binary, *args], scratch, log, shipped=True, journey_home=home)
        data = log.read_bytes()
        if status != expected or timed_out or b"fixture-token" in data:
            raise AssertionError(str(log))
        return json.loads(data.splitlines()[0]) if data.startswith(b"{") else None

    discovery = scratch / "project-discovery"
    operation(discovery, "projects-seed", ["fixture-seed"], 0)
    found = operation(discovery, "projects-list", ["connector", "google-service", "projects.list",
                      "--account", "reader", "--grant", "projects.list"], 0)
    assert found["projects"] == [{"name": "projects/123", "projectId": "demo", "state": "ACTIVE"}]
    listing = ["connector", "google-service", "services.list", "--account", "reader",
               "--grant", "services.list", "--project"]
    operation(discovery, "services-text-project", [*listing, "demo"], 2)
    enabled = operation(discovery, "services-list", [*listing, "123456789"], 0)
    assert enabled == {"filter": "state:ENABLED", "services": [
        {"name": f"projects/123456789/services/api{i:02d}.example", "state": "ENABLED"}
        for i in range(52)
    ]}
    assert (discovery / "transcript").read_text().splitlines() == ["projects", "services-first", "services-next"]

    for case, name, events, lost in (
        ("enable", "services.enable", ["state", "state", "enable", "poll-enable", "state"], False),
        ("key-create", "keys.create", ["keys", "keys", "create", "poll-create", "key"], False),
        ("enable-lost", "services.enable", ["state", "state", "enable"], True),
    ):
        home = scratch / case
        operation(home, case + "-seed", ["fixture-seed"], 0)
        if lost:
            (home / "drop-reply").touch()
        base = ["connector", "google-service", name, "--account", "writer", "--grant", name]
        target = ["--project", "123", "--service", "api.example"]
        plan = operation(home, case + "-plan", [*base, *target, "--plan"], 0)
        assert plan["status"] == "planned", plan
        approve = [*base, *target, "--apply", plan["id"], "--confirm", plan["confirmation"]]
        applied = operation(home, case + "-apply", approve, 4 if lost else 0)
        assert applied["status"] == ("outcome_unknown" if lost else "succeeded"), applied
        operation(home, case + "-replay", approve, 3)
        checked = operation(home, case + "-status", [*base, "--status", plan["id"]], 4 if lost else 0)
        assert checked == applied, checked
        assert (home / "transcript").read_text().splitlines() == events, case
    return []


def main():
    output = Path(sys.argv[1]).resolve()
    output.mkdir(parents=True, exist_ok=True)
    base = Path(subprocess.check_output(
        [sys.executable, "-B", ROOT / "scripts/odin_paths.py"], cwd=ROOT, text=True, timeout=10,
    ).strip())
    with tempfile.TemporaryDirectory(prefix="run.", dir=base) as tmp:
        scratch = Path(tmp)
        if sys.argv[2:] == ["shipped-mutations"]:
            if failures := shipped_mutations(output, scratch):
                sys.exit("failed: " + ", ".join(failures))
            return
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
        failed.extend(shipped_mutations(output, scratch))
        mutant(output, scratch)
        if failed:
            sys.exit("failed: " + ", ".join(failed))


if __name__ == "__main__":
    main()
