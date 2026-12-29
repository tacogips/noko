"""Independent owner provisioning and real-binary bound completion cases."""
import fcntl
import json
import os
import secrets
import select
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import closing, contextmanager
from pathlib import Path

LEAF = "routine-deactivation.grant"
LOCK = "routine-deactivation.lock"
SETTER = b"routine bound setter\n"


def key(number):
    return f"{number:032x}"


def identity(path):
    st = path.stat(follow_symlinks=False)
    return f"{st.st_dev},{st.st_ino}"


@contextmanager
def owner_lock(config):
    fd = os.open(config / LOCK, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def sync_dir(config):
    fd = os.open(config, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def publish(config, line):
    with owner_lock(config):
        with tempfile.NamedTemporaryFile(dir=config, delete=False) as staged:
            path = Path(staged.name)
            try:
                staged.write(line)
                staged.flush()
                os.fsync(staged.fileno())
                os.replace(path, config / LEAF)
                sync_dir(config)
            finally:
                path.unlink(missing_ok=True)


def revoke(config):
    with owner_lock(config):
        (config / LEAF).unlink(missing_ok=True)
        sync_dir(config)


def approval_line(project, config, catalog, registry, routine_id, expected, request, token, grant, secret):
    return (" ".join(("v1", "complete-and-deactivate", "local", str(os.geteuid()), identity(project),
                      identity(config), identity(catalog), identity(catalog / "catalog.sqlite"), identity(registry),
                      identity(registry / "routines.db"), routine_id, str(expected), request, token, "active",
                      grant, secret.decode("ascii"))) + "\n").encode("ascii")


def approve(project, config, catalog, registry, routine_id, expected, request, token):
    grant, secret = secrets.token_hex(16), secrets.token_hex(32).encode("ascii")
    line = approval_line(project, config, catalog, registry, routine_id, expected, request, token, grant, secret)
    publish(config, line)
    return grant, secret + b"\n"


def workflow(workflow_id, text):
    return {"format": "noko-local-v1", "id": workflow_id, "entryStepId": "s",
            "nodes": [{"id": "n", "kind": "literal", "text": text}],
            "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}


class Project:
    def __init__(self, base, normal, fault):
        base.mkdir(mode=0o700)
        self.project, self.config, self.store, self.home, self.routines, self.tmp = (
            base / name for name in ("project", "config", "catalog", "home", "routines", "tmp"))
        for path in (self.project, self.config, self.store, self.home, self.routines, self.tmp):
            path.mkdir(mode=0o700)
        self.normal, self.fault = normal, fault
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.tmp),
                    "TMP": str(self.tmp), "TEMP": str(self.tmp), "NOKO_CATALOG_CONFIG": str(self.config),
                    "NOKO_CATALOG_PROJECT": str(self.project), "NOKO_CATALOG_STORE": str(self.store)}
        self.catalog("init")
        self.token = self.import_workflow("example", "original", 1)
        self.import_workflow("unrelated", "other", 2)

    def call(self, args, *, pipe=None, fault=None, env=None, pass_fds=()):
        command = [self.fault if fault else self.normal, *map(str, args)]
        environment = dict(self.env, **(env or {}))
        if fault:
            environment["NOKO_ROUTINE_FAULT"] = fault
        options = {"input": pipe} if pipe is not None else {"stdin": subprocess.DEVNULL}
        return subprocess.run(command, capture_output=True, cwd=self.project, env=environment,
                              pass_fds=pass_fds, timeout=20, **options)

    def catalog(self, *args):
        done = self.call(("workflow", "catalog", *args))
        assert done.returncode == 0, (args, done)
        return done.stdout

    def import_workflow(self, workflow_id, text, request, *, update=False):
        source = self.project / f"{workflow_id}.json"
        source.write_text(json.dumps(workflow(workflow_id, text)))
        source.chmod(0o600)
        mode = ("update", workflow_id, source.name, "--expected", self.token) if update else (
            "import", workflow_id, source.name)
        return json.loads(self.catalog(*mode, "--request", key(request), "--reason", "fixture"))["snapshots"][0]

    def create_args(self, request=10, *, intent=True):
        return ("routine", "create", "--routine-store", self.routines, "--name", "bound",
                "--task", "synthetic task", "--workflow", "example", "--catalog-token", self.token,
                "--every", "1m", "--request-id", key(request)) + (
                    ("--deactivate-workflow-on-completion",) if intent else ())

    def create(self, request=10, *, intent=True):
        done = self.call(self.create_args(request, intent=intent))
        assert done.returncode == 0, done
        row = json.loads(done.stdout)
        assert row.get("deactivateWorkflowOnCompletion", False) == intent, row
        return row

    def inspect(self, rid):
        done = self.call(("routine", "inspect", rid, "--routine-store", self.routines))
        assert done.returncode == 0, done
        return json.loads(done.stdout)

    def complete_args(self, rid, request, grant, *, token=None, expected=1, note="finished"):
        return ("routine", "complete", rid, "--routine-store", self.routines, "--request-id", key(request),
                "--expected-revision", str(expected), "--note", note, "--bound-deactivation",
                "--grant-id", grant, "--catalog-token", token or self.token)

    def approve(self, rid, request):
        return approve(self.project, self.config, self.store, self.routines, rid, 1, key(request), self.token)

    def routine_state(self):
        return tables(self.routines / "routines.db")

    def catalog_state(self):
        return tables(self.store / "catalog.sqlite")

    def active(self):
        return {row[0]: row[6] if len(row) > 6 else 1 for row in self.catalog_state()["heads"]}

    @contextmanager
    def pause(self, args, pipe, edge):
        ready, ready_child = os.pipe()
        resume_child, resume = os.pipe()
        child = None
        try:
            child = subprocess.Popen([self.fault, *map(str, args)], cwd=self.project, stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, pass_fds=(ready_child, resume_child),
                                     env=dict(self.env, NOKO_ROUTINE_FAULT=edge, NOKO_ROUTINE_READY_FD=str(ready_child),
                                              NOKO_ROUTINE_RESUME_FD=str(resume_child)))
            child.stdin.write(pipe)
            child.stdin.close()
            child.stdin = None
            assert select.select([ready], [], [], 10)[0] and os.read(ready, 1) == b"\x01", edge
            yield child, resume
        finally:
            if child is not None:
                if child.poll() is None:
                    child.kill()
                child.communicate(timeout=10)
            for fd in (ready, ready_child, resume_child, resume):
                os.close(fd)


def tables(path):
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
        names = [name for (name,) in db.execute("SELECT name FROM sqlite_master WHERE type='table'")]
        return {name: sorted(db.execute(f'SELECT * FROM "{name}"').fetchall(), key=repr) for name in names}


def output(done, effect, *, replayed=False, calls=0, reason=None):
    assert done.returncode == 0 and done.stderr.count(SETTER) == calls, done
    row = json.loads(done.stdout)
    assert row["status"] == "completed" and row["deactivateWorkflowOnCompletion"], row
    assert row["completionNote"] == "finished" and row["revision"] == "2", row
    assert row["completedAt"] == row["updatedAt"] and row["updatedAt"] >= row["createdAt"], row
    assert row["workflowDeactivation"] == effect and row["replayed"] is replayed, row
    if reason:
        assert row["workflowDeactivationReason"] == reason, row
    return row


def denied(job, args, **options):
    routine_before, catalog_before = job.routine_state(), job.catalog_state()
    result = job.call(args, **options)
    assert result.returncode == 1 and not result.stdout and SETTER not in result.stderr, result
    assert job.routine_state() == routine_before and job.catalog_state() == catalog_before, result
    return result


def success_and_refusals(job, foreign):
    row = job.create()
    rid = row["id"]
    assert job.inspect(rid) == row and job.create() == row
    assert denied(job, job.create_args(intent=False)).stderr == b"noko: routine: request-conflict\n"
    assert denied(job, job.create_args(), env={"NOKO_CATALOG_PROJECT": str(foreign.project)}).stderr.endswith(
        b"request-conflict\n")
    grant, pipe = job.approve(rid, 11)
    args = job.complete_args(rid, 11, grant)
    ordinary = args[:-5]
    assert denied(job, ordinary, pipe=pipe).stderr.endswith(b"unapproved\n")
    assert denied(job, args).stderr.endswith(b"unapproved\n")
    with tempfile.TemporaryFile(dir=job.tmp) as file:
        file.write(pipe)
        file.seek(0)
        done = subprocess.run([job.normal, *map(str, args)], stdin=file, capture_output=True,
                              env=job.env, cwd=job.project, timeout=10)
        assert done.returncode == 1 and SETTER not in done.stderr, done
    for bad in (b"", pipe[:-1], pipe + b"extra", b"f" * 64 + b"\n", b"A" * 64 + b"\n"):
        denied(job, args, pipe=bad)
    denied(job, args, pipe=pipe, env={"NOKO_CATALOG_PROJECT": str(foreign.project)})
    denied(job, args, pipe=pipe, env={"NOKO_CATALOG_CONFIG": str(foreign.config),
                                    "NOKO_CATALOG_STORE": str(foreign.store)})
    with owner_lock(job.config):
        denied(job, args, pipe=pipe)

    leaf = job.config / LEAF
    good = leaf.read_bytes()
    fields = good.rstrip(b"\n").split(b" ")
    assert len(fields) == 17
    replacements = (b"v2", b"activate", b"bob", str(os.geteuid() + 1).encode(),
                    b"1,1", b"1,1", b"1,1", b"1,1", b"1,1", b"1,1", key(99).encode(), b"2",
                    key(99).encode(), foreign.token.encode(), b"inactive", key(99).encode(), b"1" * 64)
    for index, replacement in enumerate(replacements):
        edited = list(fields)
        edited[index] = replacement
        publish(job.config, b" ".join(edited) + b"\n")
        denied(job, args, pipe=pipe)
    for malformed in (good[:-1], good + b"\n", good.replace(b" ", b"  ", 1), good.replace(b" ", b"\t", 1),
                      b"x" * 2048):
        publish(job.config, malformed)
        denied(job, args, pipe=pipe)
    revoke(job.config)
    denied(job, args, pipe=pipe)
    publish(job.config, good)
    leaf.chmod(0o644)
    denied(job, args, pipe=pipe)
    leaf.chmod(0o600)
    hardlink = job.config / "hardlink"
    os.link(leaf, hardlink)
    denied(job, args, pipe=pipe)
    leaf.unlink()
    leaf.symlink_to(hardlink)
    denied(job, args, pipe=pipe)
    leaf.unlink()
    hardlink.unlink()
    publish(job.config, good)
    catalog_before = job.catalog_state()
    result = output(job.call(args, pipe=pipe), "deactivated")
    assert not leaf.exists() and job.active() == {"example": 0, "unrelated": 1}
    for table in ("history", "content", "receipts", "receipt_items"):
        assert job.catalog_state()[table] == catalog_before[table], table
    assert foreign.active() == {"example": 1, "unrelated": 1}
    reopened = job.inspect(rid)
    assert reopened == {k: v for k, v in result.items() if k not in ("workflowDeactivation", "replayed")}
    assert len(job.routine_state()["receipts"]) == 2
    assert job.call(("workflow", "activate", "example")).returncode == 0
    replay = output(job.call(args), "unknown", replayed=True)
    assert replay["completedAt"] == result["completedAt"] and job.active()["example"] == 1
    other_note = list(args)
    other_note[other_note.index("--note") + 1] = "other"
    assert denied(job, other_note).stderr.endswith(b"request-conflict\n")
    deleted = job.call(("routine", "delete", rid, "--routine-store", job.routines, "--request-id",
                        key(12), "--expected-revision", "2"))
    assert deleted.returncode == 0, deleted
    assert output(job.call(args), "unknown", replayed=True)["deleted"] is False


def cuts(job):
    rid = job.create()["id"]
    grant, pipe = job.approve(rid, 11)
    args = job.complete_args(rid, 11, grant)
    denied(job, args, pipe=pipe, fault="fail-receipt")
    denied(job, args, pipe=pipe, fault="bound-cancel-first")
    denied(job, args, pipe=pipe, fault="bound-cancel-commit")
    before = job.routine_state()
    cut = job.call(args, pipe=pipe, fault="exit-before-commit")
    assert cut.returncode == 91 and SETTER not in cut.stderr, cut
    assert job.routine_state() == before and job.active()["example"] == 1
    cut = job.call(args, pipe=pipe, fault="exit-after-commit")
    assert cut.returncode == 92 and SETTER not in cut.stderr, cut
    assert job.inspect(rid)["status"] == "completed" and (job.config / LEAF).exists()
    output(job.call(args), "unknown", replayed=True)
    assert job.active()["example"] == 1


def stale_routine(job):
    rid = job.create()["id"]
    grant, pipe = job.approve(rid, 11)
    args = job.complete_args(rid, 11, grant)
    disabled = job.call(("routine", "disable", rid, "--routine-store", job.routines,
                         "--request-id", key(12), "--expected-revision", "1"))
    assert disabled.returncode == 0 and json.loads(disabled.stdout)["deactivateWorkflowOnCompletion"], disabled
    denied(job, args, pipe=pipe)
    row = job.inspect(rid)
    assert row["status"] == "disabled" and row["revision"] == "2", row


def swapped_registry(job, args, pipe):
    def replace():
        db = job.routines / "routines.db"
        saved = job.home / "saved-routines.db"
        db.rename(saved)
        shutil.copy2(saved, db)
        assert identity(db) != identity(saved)

    at_gap(job, args, pipe, replace, "binding-changed")


def first_release_failure(job):
    rid = job.create()["id"]
    grant, pipe = job.approve(rid, 11)
    args = job.complete_args(rid, 11, grant)
    done = job.call(args, pipe=pipe, fault="fail-close")
    assert done.returncode == 1 and b"committed-unreleased" in done.stderr and SETTER not in done.stderr, done
    assert job.active()["example"] == 1
    output(job.call(args), "unknown", replayed=True)


def before_first(job):
    rid = job.create()["id"]
    grant, pipe = job.approve(rid, 11)
    args = job.complete_args(rid, 11, grant)
    before = job.routine_state(), job.catalog_state()
    with job.pause(args, pipe, "bound-before-first-lock") as (child, resume):
        revoke(job.config)
        os.write(resume, b"\x01")
        out, err = child.communicate(timeout=20)
        assert child.returncode == 1 and not out and SETTER not in err, (out, err)
    assert (job.routine_state(), job.catalog_state()) == before


def descriptor_configuration(job):
    rid = job.create()["id"]
    grant, pipe = job.approve(rid, 11)
    args = job.complete_args(rid, 11, grant)
    with closing_fds(job.project, job.config, job.store) as fds:
        env = {k: v for k, v in job.env.items() if not k.startswith("NOKO_CATALOG_")}
        keys = ("NOKO_CATALOG_PROJECT", "NOKO_CATALOG_CONFIG", "NOKO_CATALOG_STORE")
        env.update({k + "_FD": str(fd) for k, fd in zip(keys, fds)})
        mixed = dict(env, NOKO_CATALOG_PROJECT=str(job.project))
        done = subprocess.run([job.normal, *map(str, args)], input=pipe, env=mixed, cwd=job.project,
                              pass_fds=fds, capture_output=True, timeout=20)
        assert done.returncode == 1 and job.inspect(rid)["status"] == "active", done
        done = subprocess.run([job.normal, *map(str, args)], input=pipe, env=env, cwd=job.project,
                              pass_fds=fds, capture_output=True, timeout=20)
        output(done, "deactivated")


@contextmanager
def closing_fds(*directories):
    fds = []
    try:
        for path in directories:
            fds.append(os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW))
        yield tuple(fds)
    finally:
        for fd in fds:
            os.close(fd)


def effect_case_deleted(job):
    rid = job.create()["id"]
    grant, pipe = job.approve(rid, 11)
    gap_delete(job, job.complete_args(rid, 11, grant), pipe)


def gap_delete(job, args, pipe):
    with job.pause(args, pipe, "bound-between-commits") as (child, resume):
        rid = args[2]
        done = job.call(("routine", "delete", rid, "--routine-store", job.routines, "--expected-revision", "2",
                         "--request-id", key(12)))
        assert done.returncode == 0 and json.loads(done.stdout)["deleted"], done
        os.write(resume, b"\x01")
        out, err = child.communicate(timeout=20)
        output(subprocess.CompletedProcess(child.args, child.returncode, out, err), "deactivated", calls=1)
    output(job.call(args), "unknown", replayed=True)
    assert job.active()["example"] == 0 and len(job.routine_state()["receipts"]) == 3


def effect_case(job, action):
    rid = job.create()["id"]
    grant, pipe = job.approve(rid, 11)
    args = job.complete_args(rid, 11, grant)
    action(job, args, pipe)
    assert job.inspect(rid)["status"] == "completed"
    before = job.active()
    output(job.call(args, fault="no-fault"), "unknown", replayed=True)
    assert job.active() == before


def at_gap(job, args, pipe, action, diagnostic, calls=0):
    with job.pause(args, pipe, "bound-between-commits") as (child, resume):
        action()
        os.write(resume, b"\x01")
        out, err = child.communicate(timeout=20)
        result = subprocess.CompletedProcess(child.args, child.returncode, out, err)
        return output(result, "failed", reason=diagnostic, calls=calls)


def pin(job, args, pipe):
    fd = os.open(job.store / "0001", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        output(job.call(args, pipe=pipe, fault="no-fault"), "failed", reason="catalog-pinned", calls=1)
    finally:
        os.close(fd)


def crash(job, args, pipe, fault, code, active, calls):
    done = job.call(args, pipe=pipe, fault=fault)
    assert done.returncode == code and not done.stdout and done.stderr.count(SETTER) == calls, done
    assert job.active()["example"] == active


def lost_output(job, args, pipe):
    read_fd, write_fd = os.pipe()
    os.close(read_fd)
    try:
        done = subprocess.run([job.fault, *map(str, args)], input=pipe, stdout=write_fd, stderr=subprocess.PIPE,
                              env=job.env, cwd=job.project, timeout=20)
    finally:
        os.close(write_fd)
    assert done.returncode != 0 and done.stderr.count(SETTER) == 1 and job.active()["example"] == 0, done
    assert job.call(("workflow", "activate", "example")).returncode == 0


def compete(job, args, pipe):
    with job.pause(args, pipe, "bound-between-commits") as (first, resume):
        output(job.call(args, pipe=pipe, fault="no-fault"), "unknown", replayed=True)
        changed = list(args)
        changed[changed.index("--request-id") + 1] = key(999)
        denied(job, changed, pipe=pipe, fault="no-fault")
        os.write(resume, b"\x01")
        out, err = first.communicate(timeout=20)
        output(subprocess.CompletedProcess(first.args, first.returncode, out, err), "deactivated", calls=1)
    assert job.call(("workflow", "activate", "example")).returncode == 0


def run(normal, fault):
    with tempfile.TemporaryDirectory(prefix="bound-routine-", dir=os.environ["TMPDIR"]) as path:
        base = Path(path).resolve()

        def job(name):
            return Project(base / name, normal, fault)

        success_and_refusals(job("success"), job("foreign"))
        cuts(job("cuts"))
        stale_routine(job("stale-routine"))
        first_release_failure(job("first-release-failure"))
        before_first(job("revoked-before-commit"))
        descriptor_configuration(job("descriptors"))
        effect_case_deleted(job("routine-deleted"))
        effect_case(job("reconcile"), lambda j, a, p: output(j.call(a, pipe=p, fault="reconcile-commit"), "unknown"))
        effect_case(job("revoked"), lambda j, a, p: at_gap(j, a, p, lambda: revoke(j.config),
                                                         "approval-unavailable"))
        effect_case(job("replaced"), lambda j, a, p: at_gap(j, a, p, lambda: publish(j.config, (j.config / LEAF).read_bytes()),
                                                           "approval-unavailable"))
        effect_case(job("cancel-second"), lambda j, a, p: output(j.call(a, pipe=p, fault="bound-cancel-second"),
                                                                 "failed", reason="approval-unavailable"))
        effect_case(job("edited"), lambda j, a, p: at_gap(j, a, p, lambda: j.import_workflow("example", "changed", 3,
                                                                                           update=True), "catalog-conflict"))
        effect_case(job("deleted-head"), lambda j, a, p: at_gap(j, a, p, lambda: j.catalog(
            "delete", "example", "--expected", j.token, "--request", key(3), "--reason", "fixture"), "catalog-conflict"))
        effect_case(job("inactive"), lambda j, a, p: at_gap(j, a, p, lambda: j.call(
            ("workflow", "deactivate", "example")).check_returncode(), "catalog-conflict"))
        effect_case(job("pinned"), pin)
        effect_case(job("swapped-registry"), swapped_registry)
        effect_case(job("finish-failure"), lambda j, a, p: output(j.call(a, pipe=p, fault="fail-finish"),
                                                                  "failed", reason="release-failed"))
        effect_case(job("consumed-failure"), lambda j, a, p: output(j.call(a, pipe=p, fault="bound-fail-after-consume"),
                                                                    "failed", reason="catalog-unavailable"))
        effect_case(job("cancel-setter"), lambda j, a, p: output(j.call(a, pipe=p, fault="bound-cancel-setter"),
                                                                 "failed", reason="cancelled", calls=1))
        effect_case(job("consumed-crash"), lambda j, a, p: crash(j, a, p, "bound-exit-after-consume", 93, 1, 0))
        effect_case(job("setter-crash"), lambda j, a, p: crash(j, a, p, "bound-exit-after-setter", 94, 0, 1))
        effect_case(job("lost-output"), lost_output)
        effect_case(job("competing"), compete)
    print("bound routine real-binary cases passed")


if __name__ == "__main__":
    run(*map(os.path.abspath, sys.argv[1:]))
