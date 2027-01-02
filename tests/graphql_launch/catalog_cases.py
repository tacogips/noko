"""Catalog launch discriminators for the existing GraphQL launch gate."""
from contextlib import closing, contextmanager
from functools import partial
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import sqlite3
import struct
import subprocess
import tempfile
import time

import check_modes
import fault_controls

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("catalog_run_oracles", ROOT / "tests/catalog_durable/process_check.py")
durable = importlib.util.module_from_spec(spec)
spec.loader.exec_module(durable)

SELECTOR = ["--read", "--source", "--catalog-snapshot"]
NATIVE_CASES = (
    "execute_rejects_catalog_selector",
    "catalog_launch_requires_recognized_principal_and_both_rights",
    "catalog_launch_input_backing_is_committed",
    "catalog_launch_selection_requires_expected_digest_pair",
    "catalog_launch_retained_owner_keeps_roots",
    "catalog_launch_expiry_at_final_hook",
)
VET = ["-vet", "-vet-packages:main", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access"]


class Fixture(durable.Job):
    """Use the durable catalog fixture and its independent on-disk oracles."""

    def __init__(self, suite, binary, name, fd=False):
        super().__init__(suite, "catalog-launch", str(binary), None, name)
        self.fd_mode = fd
        if not fd:
            self.env = {**self.bare_env, "NOKO_CATALOG_CONFIG": str(self.config),
                        "NOKO_CATALOG_STORE": str(self.store), "NOKO_CATALOG_PROJECT": str(self.project)}
        self.cat_ok("init")

    def cat_ok(self, *args):
        result = self.cat(*args)
        if result.returncode != 0:
            raise RuntimeError(f"catalog {args[0]} exited {result.returncode}: {result.stderr}")
        return result

    def put(self, name, source, flags=(), expected=None):
        path = self.write(name + ".json", source)
        verb, selection = ("import", []) if expected is None else ("update", ["--expected", expected])
        result = self.cat_ok(verb, name, path, *selection, *flags, "--request", self.key(), "--reason", "launch")
        return json.loads(result.stdout)["snapshots"][0]

    def toggle(self, operation, key):
        result = self.noko(["workflow", operation, key.split("/")[1], "--expected", key])
        if result.returncode != 0:
            raise RuntimeError(f"{operation} exited {result.returncode}: {result.stderr}")

    def argv(self, key, rid, flags=(), root=None):
        return ["workflow", "serve", "--launch", str(rid), "--store", str(root or self.runs), "--once",
                *SELECTOR, key, *flags]

    def trees(self, harness):
        return tuple(harness.tree(root) for root in (self.config, self.store, self.runs))


@contextmanager
def fixture(suite, binary, name, fd=False):
    job = Fixture(suite, binary, name, fd)
    try:
        yield job
    finally:
        job.close()


def product_env(job, overrides=None):
    env = dict(job.env)
    for name, value in (overrides or {}).items():
        if value is None:
            env.pop(name, None)
        else:
            env[name] = str(value)
    return env


def host(h, job, args, *, binary=None, overrides=None, refusable=False, extra_fds=()):
    fds = tuple(job.fds) if job.fd_mode else ()
    if overrides and any(key.endswith("_FD") for key in overrides):
        fds = tuple(job.fds)
    return h.one_shot.Host([str(binary or job.binary), *args], product_env(job, overrides), job.dir,
                           popen=partial(subprocess.Popen, pass_fds=(*fds, *extra_fds)), refusable=refusable)


def request(h, server, rid, *, body=None, token=None, headers=(), read=True):
    raw = h.one_shot.request_bytes(server.port, body or h.mutation(rid), token or server.token, extra=headers)
    reply, problem = server.request(raw, read=read)
    h.check(problem is None, f"catalog request completes: {problem}")
    h.check(not server.echoed, "catalog request kept bearer private")
    return h.parse(reply)[2]


def finish(h, server):
    code, extra, err = server.finish()
    h.check(not server.echoed and extra == "", "catalog host reports at most one endpoint with no bearer")
    return code, err


def credentials_refused(h, job, argv, code=1, **kwargs):
    before = job.trees(h)
    starts = job.launches()
    with host(h, job, argv, refusable=True, **kwargs) as server:
        h.check(server.port is None and server.line == "", f"no endpoint on preflight exit {code}")
        got, _ = finish(h, server)
        h.check(got == code, f"preflight exit {code}, got {got}")
    h.check(job.trees(h) == before and job.launches() == starts, "preflight refusal leaves all trees and starts unchanged")


def http_launch(h, job, key, rid, flags=()):
    before = job.trees(h)
    with host(h, job, job.argv(key, rid, flags)) as server:
        if not h.check(server.port is not None, f"catalog launch {rid} announces: {server.failure}"):
            return {}
        h.check(job.trees(h) == before, "read-only preparation leaves catalog and runstore byte-identical")
        body = request(h, server, rid)
        code, err = finish(h, server)
        h.check(code == 0 and err == "", f"catalog launch {rid} transport exits cleanly")
    result = (body.get("data") or {}).get("launchWorkflow") or {}
    h.check(bool(result), f"catalog launch {rid} projects a confirmed result: {body.get('errors', [])}")
    return result


def journal_matches(job, rid, binding, revision, digest):
    """Independently check the normal V1 journal chain and receipt envelope."""
    raw = (job.journal(rid) / "journal").read_bytes()
    header_size, frame_size, seal_size = 144, 1088, 80
    if revision < 1 or len(raw) != header_size + (revision - 1) * frame_size + seal_size:
        return False
    header, seal = raw[:header_size], raw[-seal_size:]
    chain = durable.sha(header[:112])
    if header[:8] != b"NOKORUN1" or header != binding[durable.HDR] or header[112:] != chain:
        return False
    for offset in range(header_size, len(raw) - seal_size, frame_size):
        frame = raw[offset:offset + frame_size]
        chain = durable.sha(chain + frame[:-32])
        if frame[:8] != b"NOKOREC1" or frame[-32:] != chain:
            return False
    if (seal[:8] != b"NOKOEND1" or seal[8:16] != struct.pack("<Q", revision) or
            seal[16:48] != chain or seal[48:] != durable.sha(seal[:48]) or chain.hex() != digest):
        return False
    receipt = (job.host(rid) / "receipt").read_bytes()
    return (len(receipt) == 765 and receipt[:8] == b"NKORCP01" and receipt[8:240] == binding and
            receipt[240:248] == struct.pack("<Q", revision) and receipt[248:280] == chain and
            receipt[280:288] == struct.pack("<Q", rid) and receipt[733:] == durable.sha(receipt[:733]))


def reopened(h, job, rid, key, source, pairs, limit, deadline, fingerprint):
    # Full catalog views with a required parameter are reopened using the
    # existing terminal resume grammar. The independent receipt reader needs
    # only the durable ID. A pure run also supports workflow status by ID.
    argv = job.resume_args(pairs, [durable.DEP], rid=rid) if pairs else job.status_args(rid)
    r = job.noko(argv, catalog=False)
    s = job.noko(["session", "status", str(rid), "--store", str(job.runs), "--output", "json"], catalog=False)
    if not h.check(r.returncode == s.returncode == 0,
                   f"both readers reopen run {rid} without the catalog: {r.stderr} {s.stderr}"):
        return {}
    view, session = json.loads(r.stdout), json.loads(s.stdout)["session"]
    binding = (job.host(rid) / "binding").read_bytes()
    h.check(view["id"] == str(rid) and view["revision"] == session["revision"] and
            view["digest"] == session["digest"] and view["policy"] == session["policy"],
            "journal digest and policy agree with a second confirmed receipt read")
    h.check(view["snapshot"] == key and view["definition"] == view["planRevision"] == durable.sha(source).hex() and
            view["planInstance"] == durable.instance_of(source, pairs).hex(), "readback binds key, source and inputs")
    h.check(binding[:8] == durable.MAGIC_ORDINARY and
            binding[durable.CHECKED_LEN:] == durable.sha(binding[:durable.CHECKED_LEN]) and
            binding[durable.HDR_SUM_AT] == durable.sha(binding[durable.HDR_BODY]) and
            struct.unpack("<Q", binding[durable.RUN_ID_AT]) == (rid,), "each persisted binding is independently sealed")
    h.check(journal_matches(job, rid, binding, int(view["revision"]), view["digest"]),
            "independent journal chain and receipt checks match this run's binding and readback")
    h.check(binding[durable.FP_AT] == fingerprint and
            view["policy"] == durable.catalog_policy(binding, durable.MAGIC_ORDINARY, key, source, pairs, fingerprint).hex(),
            "each policy hashes the selected inputs, local grant and its own start")
    start, duration, _ = struct.unpack("<QQQ", binding[durable.TIMES_AT])
    actual_limit, = struct.unpack("<I", binding[durable.LIMIT_AT])
    h.check(actual_limit == limit and start > 0 and duration == deadline,
            f"effective limit and duration {(actual_limit, duration)} match {(limit, deadline)}")
    h.check((job.host(rid) / "source").read_bytes() == source and
            (job.host(rid) / "snapshot").read_bytes() == durable.snapshot_bytes(key) and
            (job.host(rid) / "instance").read_bytes() == durable.instance_of(source, pairs),
            "persisted source, snapshot and bound instance match independent vectors")
    return view


def parity(h, job, key, source, flags=(), pairs=(), agent=False, rids=(1, 2)):
    limit_flags = ["--max-steps", "5", "--deadline-ms", "20000"]
    grant = job.grant() if agent else []
    if agent:
        prompt = pairs[1][1] + pairs[0][1]
        job.script([{"prompt": prompt, "action": "reply", "text": "answer"}])
    cli_id, http_id = rids
    ran = job.noko(job.start_args(key, (), (), rid=cli_id, grant=grant, extra=[*limit_flags, *flags]))
    if not h.check(ran.returncode == 0, f"CLI starts the snapshot: {ran.returncode} {ran.stderr}"):
        return
    projected = http_launch(h, job, key, http_id, [*limit_flags, *flags, *grant])
    if not projected:
        h.check(False, "authenticated catalog launch returns the confirmed result")
        return
    fingerprint = durable.grant_fingerprint_of(
        dict(executable=job.claude, workdir=job.wd, home=job.agent, model="") if agent else None)
    # An omitted maxIssues uses the specified 256 ceiling, independent of
    # step count. The explicit bounded fixture exercises the other operand.
    effective = min(5, json.loads(source).get("maxIssues", 256))
    first, second = [reopened(h, job, rid, key, source, pairs, effective, 20000, fingerprint) for rid in rids]
    if not first or not second:
        return
    fields = ("snapshot", "definition", "planRevision", "planInstance", "used", "revision",
              "highest_attempt", "active", "receipts", "terminal")
    h.check(all(first[k] == second[k] for k in fields), "fresh CLI and HTTP IDs have matching receipt sequences and output")
    h.check(projected == {"sessionId": str(http_id), "revision": second["revision"],
                          "waiting": False, "cause": "succeeded"}, "the response projects this run's confirmed receipt")
    h.check(job.prompts() == ([prompt, prompt] if agent else []), "only the expected offline agent starts occurred")
    return first, second


def inactive_after_announcement(h, suite, binary, *, mutant=False, driver=False):
    with fixture(suite, binary, "inactive") as job, tempfile.TemporaryFile(dir=suite) as count:
        key = job.put("lit1", durable.plan_literal_only("lit1"))
        opts = {"RH_COUNT_FD": count.fileno()} if driver else {}
        before = job.trees(h)
        with host(h, job, job.argv(key, 3), overrides=opts, extra_fds=(count.fileno(),)) as server:
            if not h.check(server.port is not None, "inactive discriminator announces with a live head"):
                return
            h.check(job.trees(h) == before, "announcement holds no writer and creates no pin")
            job.toggle("deactivate", key)
            h.check(job.trees(h)[2] == before[2], "deactivation while waiting leaves runstore unchanged")
            body = request(h, server, 3)
            code, _ = finish(h, server)
        count.seek(0)
        counters = count.read().decode().splitlines()
        claimed = job.host(3).is_dir() and job.journal(3).is_dir()
        if mutant:
            h.check(code == 0 and claimed and (body.get("data") or {}).get("launchWorkflow"),
                    "host mutant demonstrates an unauthorized persisted run")
        else:
            h.check(code == 0 and h.resolver_failure(body) and not claimed and job.trees(h)[2] == before[2],
                    "inactive_same_sequence: resolver refuses with no host or journal entry")
            ran = job.noko(job.start_args(key, (), (), rid=4, grant=[]))
            h.check(ran.returncode == 1 and job.trees(h)[2] == before[2], "CLI also refuses the same inactive snapshot")
        if driver:
            expected = ["resolver", "begin", "owner_open"]
            if mutant:
                expected += ["snapshot_read", "release", "commit", "claim", "dispatch"]
            h.check(counters == expected, f"current-head discriminator counters: {counters}")
        h.check(not job.launches(), "inactive literal starts no fixture agent")
        print(f"inactive head after announcement: exit {code}, host mutant={mutant}, "
              f"persisted run={claimed}, counters={counters}", flush=True)


def catalog_launch_after_reactivation(h, suite, binary):
    with fixture(suite, binary, "reactivation") as job:
        source = durable.plan_literal_only("lit1")
        key = job.put("lit1", source)
        other = job.put("lit2", durable.plan_literal_only("lit2"))
        job.toggle("deactivate", key)
        result = http_launch(h, job, other, 3)
        h.check(result.get("cause") == "succeeded", "an active head launches while another head is inactive")
        credentials_refused(h, job, job.argv(key, 2))
        job.toggle("activate", key)
        parity(h, job, key, source)
        db_path = job.store / "catalog.sqlite"
        with closing(sqlite3.connect(db_path)) as db, db:
            marker, = db.execute("SELECT authority FROM activation_format").fetchone()
            db.execute("UPDATE activation_format SET authority=zeroblob(16)")
        credentials_refused(h, job, job.argv(key, 4))
        with closing(sqlite3.connect(db_path)) as db, db:
            db.execute("UPDATE activation_format SET authority=?", (marker,))
            db.execute("CREATE TABLE unexpected_layout_marker (id INTEGER)")
        credentials_refused(h, job, job.argv(key, 4))
        with closing(sqlite3.connect(db_path)) as db, db:
            db.execute("DROP TABLE unexpected_layout_marker")
        recovery = job.store / "catalog.sqlite-journal"
        recovery.write_bytes(b"synthetic recovery sidecar")
        recovery.chmod(0o600)
        credentials_refused(h, job, job.argv(key, 4))
        recovery.unlink()
        result = http_launch(h, job, key, 4)
        h.check(result.get("cause") == "succeeded", "supported activation layout reopens after removing sidecar")

        # Add a supported retention extension via a real public operation on a
        # separate workflow; it must leave the launched key current and active.
        seq = other.rsplit("/", 1)[1]
        for i in range(1, 5):
            edited = job.noko(["workflow", "definition", "update-prompt", "lit2",
                               "--expected-version", seq, "--expected-revision", seq,
                               "--yes", "--request-id", job.key(), "--output", "json",
                               "--node", "n", "--text", f"leaf{i}"])
            if not h.check(edited.returncode == 0, f"definition edit creates a retained ancestor: {edited.stderr}"):
                return
            seq = json.loads(edited.stdout)["version"]
        cleaned = job.noko(["workflow", "definition", "prune", "lit2", "--keep", "2",
                             "--expected-version", seq, "--expected-revision", seq, "--yes", "--request-id", job.key()])
        h.check(cleaned.returncode == 0, f"the catalog creates the retention extension: {cleaned.stderr}")
        with closing(sqlite3.connect(db_path)) as db:
            version, = db.execute("SELECT version FROM meta").fetchone()
        h.check(version >= 4, "the fixture has a supported extended layout")
        result = http_launch(h, job, key, 5)
        h.check(result.get("cause") == "succeeded", "extended layout launches the unchanged active key")


def execute_refuses_before_stdin(h, job, operands):
    argv = [job.binary, "workflow", "serve", "--execute-workflow", "9", "--workflow-name", "lit1",
            "--workflow-id", "lit1", "--store", str(job.runs), "--once", *operands]
    before = job.trees(h)
    p = subprocess.Popen(argv, env=job.env, cwd=job.dir, stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        # Leave stdin open. An attempted read would never reach the usage exit.
        code = p.wait(timeout=10)
        h.check(code == 2 and p.stdout.read() == b"", "execute rejects catalog spelling before reading stdin")
    finally:
        if p.poll() is None:
            p.kill()
        p.communicate()
    h.check(job.trees(h) == before, "execute usage leaves the catalog and runstore untouched")


def refusals(h, suite, binary):
    with fixture(suite, binary, "refusals") as job:
        source = durable.plan_literal_only("lit1")
        key = job.put("lit1", source)
        prefix = job.argv(key, 9)[:-4]
        file = str(job.project / "lit1.json")
        selector = ["--catalog-snapshot", key]
        bad = [selector, ["--read", *selector], ["--source", *selector], [*SELECTOR, "bad"],
               ["--read", *SELECTOR, key], [*SELECTOR, key, file], [file, *SELECTOR, key],
               [*SELECTOR, key, *selector]]
        for flags in bad:
            credentials_refused(h, job, [*prefix, *flags], 2)
        for operands in [selector, ["--read", *selector], ["--source", *selector], [*SELECTOR, key]]:
            execute_refuses_before_stdin(h, job, operands)
        for env in [{"NOKO_CATALOG_STORE": None}, {"NOKO_CATALOG_CONFIG": None,
                     "NOKO_CATALOG_CONFIG_FD": job.fds[0]}, {"NOKO_CATALOG_STORE_FD": job.fds[1]}]:
            credentials_refused(h, job, job.argv(key, 9), overrides=env)
        for root in (job.store, job.config, job.dir):
            credentials_refused(h, job, job.argv(key, 9, root=root))
        foreign = "ff" * 16 + "/" + key.split("/", 1)[1]
        credentials_refused(h, job, job.argv(foreign, 9))
        credentials_refused(h, job, job.argv(key, 9, job.grant()))
        before = job.trees(h)
        for body, token, headers in (
            (None, h.tok(), ()), (h.mutation(10), None, ()),
            (None, None, ("Origin: http://127.0.0.1",)),
            (json.dumps({"query": 'mutation { launchWorkflow(runId: "9", snapshot: "injected") { sessionId } }'}), None, ()),
            (json.dumps({"query": 'mutation { launchWorkflow(runId: "9", grant: "injected") { sessionId } }'}), None, ()),
        ):
            with host(h, job, job.argv(key, 9)) as server:
                if not h.check(server.port is not None, "negative request reaches a prepared listener"):
                    continue
                got = request(h, server, 9, body=body, token=token, headers=headers)
                finish(h, server)
                h.check(got.get("data") is None and got.get("errors"), "request data cannot select a snapshot or grant")
            h.check(job.trees(h) == before and not job.launches(), "request refusal leaves all trees and starts unchanged")
        parity(h, job, key, source)
        credentials_refused(h, job, job.argv(key, 2))


def drift(h, suite, binary):
    for cut in ("replaced head", "swapped root", "rival ID"):
        with fixture(suite, binary, cut.replace(" ", "-")) as job:
            source = durable.plan_literal_only("lit1")
            key = job.put("lit1", source)
            with host(h, job, job.argv(key, 9)) as server:
                if not h.check(server.port is not None, f"{cut}: prepared listener"):
                    continue
                if cut == "replaced head":
                    job.put("lit1", source.replace(b"seed", b"another"), expected=key)
                elif cut == "swapped root":
                    job.runs.rename(job.dir / "previous-runs")
                    job.runs.mkdir(mode=0o700)
                else:
                    won = job.noko(job.start_args(key, (), (), rid=9, grant=[]))
                    h.check(won.returncode == 0, "rival CLI won the reserved ID during the wait")
                expected = job.trees(h)[2]
                got = request(h, server, 9)
                finish(h, server)
                h.check(h.resolver_failure(got) and job.trees(h)[2] == expected and not job.launches(),
                        f"{cut}: denial preserves all prior runstore bytes and starts no fixture")


def catalog_launch_same_snapshot(h, suite, binary):
    with fixture(suite, binary, "literal") as job:
        source = durable.plan_literal_only("lit1")
        key = job.put("lit1", source)
        parity(h, job, key, source)
        saved = job.trees(h)[2]
        job.toggle("deactivate", key)
        h.check(job.noko(job.start_args(key, (), (), rid=3, grant=[])).returncode == 1, "CLI inactive same sequence")
        h.check(job.noko(job.status_args(1), catalog=False).returncode == 0 and job.trees(h)[2] == saved,
                "the previous run reopens after deactivation")
    with fixture(suite, binary, "parameterized", fd=True) as job:
        pairs = [("topic", "nondefault input"), ("lead", "nondefault:")]
        flags = durable.input_flags(pairs, [durable.DEP])
        bounded_plan = json.loads(durable.plan_v1("bound"))
        bounded_plan["maxIssues"] = 3
        source = durable.dumps(bounded_plan)
        key = job.put("bound", source, flags)
        credentials_refused(h, job, job.argv(key, 8, flags))
        credentials_refused(h, job, job.argv(key, 8, [*flags, *job.grant()[1:]]), 2)
        parity(h, job, key, source, flags, pairs, True)
        changed = [("topic", "changed"), pairs[1]]
        credentials_refused(h, job, job.argv(key, 6, [*durable.input_flags(changed, [durable.DEP]), *job.grant()]))
        saved = job.trees(h)[2]
        resupplied = job.noko(job.resume_args(changed, [durable.DEP], rid=2), catalog=False)
        h.check(resupplied.returncode != 0 and job.trees(h)[2] == saved and len(job.launches()) == 2,
                "changed inputs cannot reinterpret a prior receipt or start another worker")
        argv = job.argv(key, 7, [*flags, *job.grant()])
        with host(h, job, argv) as server:
            if not h.check(server.port is not None, "approved executable prepared"):
                return
            with job.claude.open("a") as f:
                f.write("\n# changed executable\n")
            before, starts = job.trees(h)[2], job.launches()
            got = request(h, server, 7)
            finish(h, server)
            h.check(h.resolver_failure(got) and job.trees(h)[2] == before and job.launches() == starts,
                    "changed executable invalidates the prepared grant")


def run(h, suite, binary):
    catalog_launch_same_snapshot(h, suite, binary)
    catalog_launch_after_reactivation(h, suite, binary)
    inactive_after_announcement(h, suite, binary)
    refusals(h, suite, binary)
    drift(h, suite, binary)


def tool(h, label, command, *, env=None, cwd=ROOT, timeout=600):
    log = h.RUN / f"catalog-{label}.log"
    command = list(map(str, command))
    with log.open("wb") as out:
        out.write(("$ " + " ".join(command) + "\n").encode())
        out.flush()
        try:
            status = subprocess.run(command, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=out,
                                    stderr=subprocess.STDOUT, timeout=timeout).returncode
        except subprocess.TimeoutExpired:
            status = 124
        out.write(f"\n[exit {status}]\n".encode())
    print(f"{label}: exit {status}, complete log {log}", flush=True)
    h.check(status == 0, f"{label}: exit {status}")
    return status == 0, log


def source_copy(path):
    path.mkdir(mode=0o700)
    ignored = [".raven", "*.bin", "proofs", "*_test.odin"]
    shutil.copytree(ROOT / "odin", path / "odin", symlinks=True, ignore=shutil.ignore_patterns(*ignored))
    for shared in ("vendor", "examples", "tests"):
        (path / shared).symlink_to(ROOT / shared)
    return path


def native_tests(h):
    env = dict(os.environ)
    env.update({key: value for key, value in h.ENV.items() if key != "PATH"})
    flags = [*VET, "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
             "-define:ODIN_TEST_NAMES=" + ",".join("main." + name for name in NATIVE_CASES)]
    # The existing command tests still run from the entire package in mise.
    # Compile this named invocation with just its own tests and shared fixture
    # so full atomic vet also applies to the new tests.
    scratch = source_copy(h.RUN / "catalog-native")
    package = scratch / "odin/cmd/noko"
    for name in ("launch_catalog_darwin_test.odin", "catalog_selection_darwin_test.odin",
                 "records_owner_darwin_test.odin"):
        shutil.copy2(ROOT / "odin/cmd/noko" / name, package / name)
    for mode in check_modes.select(("none", "speed")):
        built, log = tool(h, f"native-{mode}", ["odin", "test", package, f"-o:{mode}",
                                               *flags, f"-out:{h.RUN}/catalog-native-{mode}"], env=env)
        h.check(built and f"Finished {len(NATIVE_CASES)} tests" in log.read_text(),
                f"native catalog tests finish exactly {len(NATIVE_CASES)} cases")
    # The webcollect dependency supplies the Darwin ASan version marker.
    for sanitizer in ("address", "thread"):
        if sanitizer == "address":
            env["ASAN_OPTIONS"] = "detect_stack_use_after_return=1"
        built, log = tool(h, f"native-{sanitizer}", ["odin", "test", package,
                *check_modes.plain(), *flags, f"-sanitize:{sanitizer}", f"-out:{h.RUN}/catalog-native-{sanitizer}"], env=env)
        h.check(built and f"Finished {len(NATIVE_CASES)} tests" in log.read_text(),
                f"{sanitizer} sanitizer links and completes all catalog tests")


def driver_case(h, driver, label, options, *, selected, committed, claim, journal, agent_starts,
                dropped=False, code=0, mutate=None):
    with fixture(h.RUN, driver, label) as job, tempfile.TemporaryFile(dir=h.RUN) as count:
        pairs = durable.pairs_of(topic="fixture", lead="local:")
        flags = durable.input_flags(pairs, [durable.DEP])
        source = durable.plan_v1("bound")
        key = job.put("bound", source, flags)
        job.script([{"prompt": "local:fixture", "action": "reply", "text": "offline"}])
        options = {**options, "RH_COUNT_FD": count.fileno()}
        argv = job.argv(key, 9, [*flags, *job.grant()])
        if mutate:
            # An ordinary run initializes owner.lock. Exercise the late cut
            # against a populated runstore and verify its existing run survives.
            other = job.put("prior", durable.plan_literal_only("prior"))
            prior = job.noko(job.start_args(other, (), (), rid=1, grant=[]))
            if not h.check(prior.returncode == 0, f"{label}: prior run initializes the owner lock"):
                return
        before = job.trees(h)[2]
        with host(h, job, argv, overrides=options, extra_fds=(count.fileno(),)) as server:
            if not h.check(server.port is not None, f"{label}: listener prepared"):
                return
            if mutate:
                raw = h.one_shot.request_bytes(server.port, h.mutation(9), server.token)
                connection, problem = h.one_shot.dispatch(server.port, raw, 10)
                if not h.check(problem is None and connection is not None, f"{label}: request delivered"):
                    return
                with connection:
                    pid, status = os.waitpid(server.proc.pid, os.WUNTRACED)
                    stopped = os.WIFSTOPPED(status)
                    if not stopped:
                        server.proc.returncode = os.waitstatus_to_exitcode(status)
                    if not h.check(pid == server.proc.pid and stopped, f"{label}: final reservation barrier reached"):
                        return
                    try:
                        mutate(job, server)
                    finally:
                        server.proc.send_signal(signal.SIGCONT)
                    ((reply, problem),) = h.one_shot.gather([connection], time.monotonic() + 10)
                    h.check(problem is None, f"{label}: stopped request completes")
                got = h.parse(reply)[2]
            else:
                got = request(h, server, 9, read=not dropped)
            rc, _ = finish(h, server)
        count.seek(0)
        events = count.read().decode().splitlines()
        h.check(rc == code, f"{label}: host exit {rc}")
        h.check(events.count("resolver") == 1 and events.count("begin") == 1 and events.count("owner_open") == 1,
                f"{label}: resolver and owner counters {events}")
        h.check(events.count("snapshot_read") == selected and events.count("release") == selected and
                events.count("commit") == committed and events.count("claim") == claim,
                f"{label}: selection, release, commit and claim counters {events}")
        h.check(events.count("dispatch") == 2 * agent_starts and events.count("joined_result") == agent_starts,
                f"{label}: acknowledged dispatch and post-join result counters {events}")
        h.check(job.host(9).exists() == bool(claim) and job.journal(9).exists() == journal and
                len(job.launches()) == agent_starts, f"{label}: private entry and fixture start evidence")
        if not claim:
            h.check(h.tree(job.runs) == before, f"{label}: precommit refusal creates neither entry")
        if not dropped:
            h.check(h.resolver_failure(got), f"{label}: return a fixed resolver failure")
        if dropped and agent_starts:
            saved = job.noko(["session", "status", "9", "--store", str(job.runs), "--output", "json"], catalog=False)
            h.check(saved.returncode == 0 and json.loads(saved.stdout)["session"]["terminal"]["cause"] == "succeeded",
                    "uncertain response requires readback of the committed run")
            credentials_refused(h, job, argv)
            h.check(len(job.launches()) == 1, "uncertain response cannot dispatch a second worker")


ACTIVE_CHECK = "if !detail.head.active { return .Denied }"


def controls(h, clean_binary):
    faults = fault_controls.wanted("verify:graphql-launch", [
        ("catalog active head", "odin/cmd/noko/catalog_run_darwin.odin", ACTIVE_CHECK),
    ])
    driver = h.RUN / "catalog-driver"
    flags = [*check_modes.plain(), "-define:RUNHOST_DRIVER=true"]
    built, _ = tool(h, "driver-build", ["odin", "build", "odin/cmd/noko", *flags, f"-out:{driver}"])
    if built:
        driver_case(h, driver, "late-revalidate", {"RH_FAIL_PROBE": "revalidate_fail"},
                    selected=1, committed=1, claim=1, journal=False, agent_starts=0)
        driver_case(h, driver, "failed-release", {"RH_FAIL_PROBE": "release_fail"},
                    selected=1, committed=1, claim=1, journal=True, agent_starts=0)
        driver_case(h, driver, "dropped-reply", {}, selected=1, committed=1, claim=1,
                    journal=True, agent_starts=1, dropped=True)
        driver_case(h, driver, "stop-before-commit", {"RH_CUT_PAUSE": "observed"}, selected=1,
                    committed=0, claim=0, journal=False, agent_starts=0,
                    mutate=lambda job, server: server.proc.send_signal(signal.SIGTERM))
        driver_case(h, driver, "owner-lost-at-commit", {"RH_CUT_PAUSE": "observed"}, selected=1,
                    committed=0, claim=0, journal=False, agent_starts=0,
                    mutate=lambda job, server: job.config.rename(job.dir / "former-config"))
        inactive_after_announcement(h, h.RUN, driver, driver=True)
    if not faults:
        return
    path = source_copy(h.RUN / "catalog-host-mutant")
    mutated = path / "odin/cmd/noko/catalog_run_darwin.odin"
    production = ROOT / mutated.relative_to(path)
    before = hashlib.sha256(production.read_bytes()).digest()
    original = mutated.read_text()
    old = ACTIVE_CHECK
    if not h.check(original.count(old) == 1, "host mutant targets the unique active-head predicate"):
        return
    exe = path / "noko"
    mutated.write_text(original.replace(old, "if !true { return .Denied }"))
    try:
        built, _ = tool(h, "host-mutant-build", ["odin", "build", path / "odin/cmd/noko", *flags, f"-out:{exe}"])
        if built:
            inactive_after_announcement(h, h.RUN, exe, mutant=True, driver=True)
    finally:
        mutated.write_text(original)
    h.check(hashlib.sha256(production.read_bytes()).digest() == before and
            hashlib.sha256(mutated.read_bytes()).digest() == before, "catalog active check restored byte-for-byte")
    inactive_after_announcement(h, h.RUN, clean_binary)
