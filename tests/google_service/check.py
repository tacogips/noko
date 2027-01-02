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
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "odin/catalog"))
import check_modes
import fault_controls
from fixture_fds import fd_env, fixture_fds
from stored import (
    ENABLE_BASE,
    ENABLE_RECOVERY_EVENTS,
    ENABLE_STALE_EVENTS,
    ENABLE_SUCCEEDED,
    ENABLE_SUCCESS_EVENTS,
    ENABLE_TARGET,
    assert_enable_checkpoint,
    assert_enable_preview,
    stored_mutations,
)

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


def run(args, work, log, limit=60, *, shipped=False, journey_home=None, catalog_fds=(),
        receipt_cut=None, crash_point=None):
    with tempfile.TemporaryDirectory(prefix="child.", dir=work) as scratch:
        child = Path(scratch)
        home = journey_home or child / "home"
        home.mkdir(mode=0o700, exist_ok=True)
        base_env = ({"PATH": os.defpath} if shipped else os.environ)
        env = dict(base_env, HOME=str(home), TMPDIR=str(child), TMP=str(child), TEMP=str(child),
                   XDG_CONFIG_HOME=str(home / ".config"), XDG_CACHE_HOME=str(home / ".cache"),
                   XDG_DATA_HOME=str(home / ".local/share"), XDG_STATE_HOME=str(home / ".local/state"))
        if catalog_fds:
            fd_env(env, catalog_fds)
        if receipt_cut is not None:
            assert crash_point is None
            crash_point = f"after_receipt_commit:{receipt_cut}"
        if crash_point is not None:
            env["RH_CRASH_POINT"] = crash_point
        with log.open("wb") as out:
            proc = subprocess.Popen(args, cwd=child, env=env, process_group=0,
                                    pass_fds=catalog_fds,
                                    stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT)
            deadline = time.monotonic() + limit
            exited = False
            try:
                # Keep the group leader waitable until cleanup so its PID
                # cannot be reused between observing exit and killing descendants.
                while time.monotonic() < deadline:
                    if os.waitid(os.P_PID, proc.pid, os.WEXITED | os.WNOWAIT | os.WNOHANG):
                        exited = True
                        break
                    time.sleep(0.02)
            finally:
                # Reap the owned process and kill any descendants still holding its log.
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                except PermissionError:
                    # Darwin can return EPERM when the retained leader is a zombie.
                    if not exited:
                        proc.kill()
                        raise
                finally:
                    status = proc.wait(timeout=10)
            timed_out = not exited
            out.write(f"\nexit={status}, timeout={timed_out}\n".encode())
    print(f"{log} (exit {status}, timeout={timed_out})", flush=True)
    return status, timed_out


def odin_test(path, out, *extra):
    return ["odin", "test", str(path), "-vet", "-vet-nil-deref", "-vet-uninitialized",
            "-vet-atomic-access", *check_modes.plain(), "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
            "-define:ODIN_TEST_THREADS=1", f"-out:{out}", *extra]


def mutant(output, scratch):
    if not fault_controls.wanted("verify:google-service", [("final live recheck", SOURCE, CONTROL)]):
        return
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


def direct_enable_pending(operation, scratch, *, stale=False):
    label = "direct-enable-pending-stale" if stale else "direct-enable-pending-success"
    home = scratch / label
    operation(home, f"{label}-seed", ["fixture-seed"], 0)
    base = [*ENABLE_BASE, *ENABLE_TARGET]
    approval = operation(home, f"{label}-plan", [*base, "--plan"], 0)
    assert_enable_preview(home, f"{label}-plan", approval)
    (home / "pending-first").touch()
    if stale:
        (home / "swap-poll").touch()

    events = ENABLE_STALE_EVENTS if stale else ENABLE_SUCCESS_EVENTS
    approval_id = approval["id"]
    approved = [*base, "--apply", approval_id, "--confirm", approval["confirmation"]]
    applied = operation(home, f"{label}-apply", approved, 4 if stale else 0, raw=True)
    assert_enable_checkpoint(home, f"{label}-apply", approval_id, events,
                             saved=False, terminal=not stale)
    assert applied == (b'{"status":"outcome_unknown"}\n' if stale else ENABLE_SUCCEEDED)

    refused = operation(home, f"{label}-replay", approved, 3, raw=True)
    assert_enable_checkpoint(home, f"{label}-replay", approval_id, events,
                             saved=False, terminal=not stale)
    assert refused == b"noko: google-service: intent already consumed or unavailable\n"

    if stale:
        (home / "swap-poll").unlink()
        events = ENABLE_RECOVERY_EVENTS
    status_args = [*ENABLE_BASE, "--status", approval_id]
    reply = operation(home, f"{label}-intent-status", status_args, 0, raw=True)
    assert_enable_checkpoint(home, f"{label}-intent-status", approval_id, events,
                             saved=False, terminal=True)
    assert reply == ENABLE_SUCCEEDED
    if stale:
        reply = operation(home, f"{label}-intent-status-cached", status_args, 0, raw=True)
        assert_enable_checkpoint(home, f"{label}-intent-status-cached", approval_id, events,
                                 saved=False, terminal=True)
        assert reply == ENABLE_SUCCEEDED


def shipped_mutations(output, scratch, *, workflow_only=False):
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
    status, timed_out = run(["odin", "build", cmd, "-vet", "-vet-packages:main", "-define:RUNHOST_DRIVER=true",
                             *check_modes.plain(), f"-out:{binary}"],
                            scratch, build, limit=180)
    if status != 0 or timed_out:
        return [str(build)]

    def operation(home, label, args, expected, *, catalog_fds=(), raw=False, receipt_cut=None,
                  crash_point=None):
        log = output / f"{label}.log"
        status, timed_out = run([binary, *args], scratch, log, shipped=True,
                                journey_home=home, catalog_fds=catalog_fds, receipt_cut=receipt_cut,
                                crash_point=crash_point)
        data = log.read_bytes()
        codes = expected if isinstance(expected, tuple) else (expected,)
        if status not in codes or timed_out or b"fixture-token" in data:
            raise AssertionError(str(log))
        if raw:
            return data.removesuffix(f"\nexit={status}, timeout=False\n".encode())
        return json.loads(data.splitlines()[0]) if data.startswith(b"{") else None

    home = scratch / "stored-workflow"
    home.mkdir(mode=0o700)
    for name in ("config", "store", "project", "runs"):
        (home / name).mkdir(mode=0o700)
    source = json.dumps({
        "format": "noko-plan-2", "id": "service-read", "entryStepId": "start",
        "nodes": [{"id": "start", "kind": "literal", "text": "ready"},
                  {"id": "read", "kind": "native",
                   "native": {"op": "google-service.projects.list", "account": "reader"}}],
        "steps": [{"id": "start", "nodeId": "start"}, {"id": "read", "nodeId": "read"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "read"}}],
    }, separators=(",", ":")).encode() + b"\n"
    definition = home / "project/service-read.json"
    definition.write_bytes(source)
    definition.chmod(0o600)
    operation(home, "native-seed", ["fixture-seed"], 0)
    with fixture_fds(home) as fds:
        def workflow(label, args, expected=0, receipt_cut=None):
            return operation(home, "native-" + label, ["workflow", *args], expected,
                             catalog_fds=fds, raw=True, receipt_cut=receipt_cut)

        workflow("catalog-init", ["catalog", "init"])
        workflow("register", ["register", definition.name])
        snapshot = json.loads(workflow("show", ["catalog", "show", "service-read"]))["snapshot"]
        assert workflow("export", ["catalog", "export", "service-read"]) == source
        store = ["--store", home / "runs", "--run-id", "1"]
        grant = ["--authorize-launch", "--connector-grant", "google-service.projects.list@reader"]
        workflow("interrupt", ["run", *store, "--catalog-snapshot", snapshot, *grant],
                 expected=42, receipt_cut=1)
        assert not (home / "transcript").exists()
        workflow("resume", ["resume", *store, *grant])
    results = list((home / "runs/h-0000000000000001").glob("r-*"))
    json_results = [json.loads(data) for result in results
                    if (data := result.read_bytes()).startswith(b"{")]
    assert json_results == [{
        "projects": [{"name": "projects/123", "projectId": "demo", "state": "ACTIVE"}],
    }]
    assert (home / "transcript").read_text().splitlines() == ["projects"]
    stored_mutations(operation, scratch, mutation_cases())
    if workflow_only:
        return []

    direct_enable_pending(operation, scratch)
    direct_enable_pending(operation, scratch, stale=True)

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

    def service_rows(start, stop, parent="123456789", state="ENABLED"):
        return [{"name": f"projects/{parent}/services/api{i:03d}.example",
                 "state": state} for i in range(start, stop)]

    def service_page(rows, cursor=None):
        payload = {"services": rows}
        if cursor is not None:
            payload["nextPageToken"] = cursor
        return json.dumps(payload)

    first_page = service_page(service_rows(0, 50), "abc+/=")
    boundary_cases = [
        ("empty", [service_page([])], []),
        ("three-short", [service_page(service_rows(0, 1), "abc+/="),
                         service_page(service_rows(1, 2), "third"),
                         service_page(service_rows(2, 3))], service_rows(0, 3)),
        ("full", [first_page, service_page(service_rows(50, 100))], service_rows(0, 100)),
        ("full-cursor", [first_page, service_page(service_rows(50, 100), "third")], None),
        ("lost-mask", [service_page([{"name": service_rows(0, 1)[0]["name"]}])], None),
        ("disabled", [service_page(service_rows(0, 1, state="DISABLED"))], None),
        ("foreign-last", [first_page, service_page(service_rows(50, 51, parent="987"))], None),
        ("oversized", [" " * (1 << 20) + service_page([])], None),
    ]
    for case, pages, expected_rows in boundary_cases:
        test_home = scratch / ("services-" + case)
        operation(test_home, case + "-seed", ["fixture-seed"], 0)
        labels = ["services-first", "services-next", "services-third"][:len(pages)]
        for label, page in zip(labels, pages):
            (test_home / f"{label}.json").write_text(page)
        result = operation(test_home, "services-" + case, [*listing, "123456789"],
                           1 if expected_rows is None else 0)
        assert result == (None if expected_rows is None else
                          {"filter": "state:ENABLED", "services": expected_rows})
        assert (test_home / "transcript").read_text().splitlines() == labels

    project = ["--project", "123"]
    service = [*project, "--service", "api.example"]
    key = [*project, "--key", "key1"]
    quota = [*service, "--metric", "metric", "--limit", "limit"]
    read_home = scratch / "service-reads"
    operation(read_home, "reads-seed", ["fixture-seed"], 0)
    read_cases = [
        ("projects.get", "reader", project, "project-read",
         {"name": "projects/123", "projectId": "demo", "state": "ACTIVE"}),
        ("services.get", "reader", service, "state", {"state": "DISABLED"}),
        ("keys.list", "reader", project, "keys", {"keys": []}),
        ("keys.get", "reader", key, "key-read",
         {"name": "projects/123/locations/global/keys/key1",
          "apiTargets": [{"service": "old.example"}]}),
        ("iam.test", "reader", [*project, "--permissions", "resourcemanager.projects.get"],
         "iam-test", {"permissions": ["resourcemanager.projects.get"]}),
        ("quotas.list", "reader", service, "metrics-read",
         {"metrics": [{"name": "projects/123/services/api.example/consumerQuotaMetrics/metric",
                       "metric": "metric"}]}),
        ("overrides.list", "reader", quota, "quota-read", {"overrides": []}),
        ("billing.get", "admin", ["--project", "demo"], "billing-read",
         {"billingEnabled": False, "billingAccountName": ""}),
    ]
    for name, role, target, _, expected in read_cases:
        result = operation(read_home, name, ["connector", "google-service", name,
                           "--account", role, "--grant", name, *target], 0)
        assert result == expected, (name, result)
    assert (read_home / "transcript").read_text().splitlines() == [row[3] for row in read_cases]
    for case, name, role, target, initial, read, send, poll in mutation_cases():
        lost = case == "enable-lost"
        final = "key" if case == "key-create" else read
        events = [read, read, send, *([poll] if poll else []), *([] if lost else [final])]
        home = scratch / case
        operation(home, case + "-seed", ["fixture-seed"], 0)
        if initial:
            (home / "resource-state").write_text(initial)
        if lost:
            (home / "drop-reply").touch()
        base = ["connector", "google-service", name, "--account", role, "--grant", name]
        plan = operation(home, case + "-plan", [*base, *target, "--plan"], 0)
        assert plan["status"] == "planned", plan
        for flag, value in zip(target[::2], target[1::2]):
            assert plan[flag.removeprefix("--")] == (int(value) if flag == "--value" else value)
        approve = [*base, *target, "--apply", plan["id"], "--confirm", plan["confirmation"]]
        applied = operation(home, case + "-apply", approve, 4 if lost else 0)
        assert applied["status"] == ("outcome_unknown" if lost else "succeeded"), applied
        operation(home, case + "-replay", approve, 3)
        checked = operation(home, case + "-status", [*base, "--status", plan["id"]], 4 if lost else 0)
        assert checked == applied, checked
        assert (home / "transcript").read_text().splitlines() == events, case
    return []


def mutation_cases():
    project = ["--project", "123"]
    service = [*project, "--service", "api.example"]
    key = [*project, "--key", "key1"]
    quota = [*service, "--metric", "metric", "--limit", "limit"]
    return [
        ("enable", "services.enable", "writer", service, None, "state", "enable", "poll-enable"),
        ("key-create", "keys.create", "writer", service, None, "keys", "create", "poll-create"),
        ("enable-lost", "services.enable", "writer", service, None, "state", "enable", None),
        ("restrict", "keys.restrict", "writer", [*key, "--service", "api.example"], None, "key-read", "key-restrict", "poll-key"),
        ("delete-key", "keys.delete", "deleter", key, None, "key-read", "key-delete", "poll-key"),
        ("restore-key", "keys.restore", "deleter", key, "key-delete", "key-read", "key-restore", "poll-key"),
        ("delete-project", "projects.delete", "deleter", project, None, "project-read", "project-delete", "poll-project"),
        ("restore-project", "projects.restore", "deleter", project, "project-delete", "project-read", "project-restore", "poll-project"),
        ("create-override", "overrides.create", "writer", [*quota, "--value", "7"], None, "quota-read", "quota-create", "poll-quota"),
        ("update-override", "overrides.update", "writer", [*quota, "--override", "ov1", "--value", "7"], "quota-prior", "quota-read", "quota-update", "poll-quota"),
        ("delete-override", "overrides.delete", "deleter", [*quota, "--override", "ov1"], "quota-prior", "quota-read", "quota-delete", "poll-quota"),
        ("link-billing", "billing.link", "admin", ["--project", "demo", "--billing-account", "b1"], None, "billing-read", "billing-link", None),
        ("unlink-billing", "billing.unlink", "admin", ["--project", "demo"], "linked", "billing-read", "billing-unlink", None),
    ]


def main():
    output = Path(sys.argv[1]).resolve()
    output.mkdir(parents=True, exist_ok=True)
    base = Path(subprocess.check_output(
        [sys.executable, "-B", ROOT / "scripts/odin_paths.py"], cwd=ROOT, text=True, timeout=10,
    ).strip())
    with tempfile.TemporaryDirectory(prefix="run.", dir=base) as tmp:
        scratch = Path(tmp)
        if sys.argv[2:] in (["shipped-mutations"], ["stored-workflow"]):
            if failures := shipped_mutations(output, scratch, workflow_only=sys.argv[2] == "stored-workflow"):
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
