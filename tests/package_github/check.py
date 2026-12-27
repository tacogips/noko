"""Gate for `noko package` over GitHub addresses
(docs/migration/noko-package-github.md, section 8).

usage: check.py run <driver> <noko> <dir>
       check.py case <driver> <noko> <dir> <name>...

Two TLS servers on 127.0.0.1 stand for github.com and codeload.github.com.
Repositories are made by the real `git` program and served as its own
`git archive` output. Package digests come from the independent encoder of the
package contract checks, and lock entries are written here by hand. The driver
reaches the servers through transport grants; every other name has no address.
The shipped noko is only given requests that end before the network. Nothing
outside <dir> is written and nothing leaves the machine.
"""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import stat
import subprocess
import sys
import threading
import time
import traceback
import warnings
import zipfile

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT / "tests/connector_base"))
sys.path.insert(0, str(ROOT / "tests/provider_transport/loopback_tls"))
from pki import Pki  # noqa: E402
from server import Server, reply  # noqa: E402

SPEC = importlib.util.spec_from_file_location("package_contracts", ROOT / "tests/local_package_contracts/cli.py")
contracts = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(contracts)
compact, write, inventory = contracts.compact, contracts.write, contracts.inventory

SITE, FILES = "github.com", "codeload.github.com"
BASE = "https://github.com/owner/repo"
PROCESS_LIMIT = 1800
WORKERS = 2
BAD_ARCHIVE = "invalid GitHub archive"
UNSAFE = "unsafe or missing package directory"
NOT_FOUND = "GitHub repository, branch or commit not found, or it is private"


def require(ok, what):
    if not ok:
        raise AssertionError(what)


def equal(got, want, what):
    require(got == want, f"{what}: got {got!r}, want {want!r}")


def literal(workflow_id, text="go"):
    return {"format": "noko-local-v1", "id": workflow_id, "entryStepId": "s",
            "nodes": [{"id": "n", "kind": "literal", "text": text}],
            "steps": [{"id": "s", "nodeId": "n"}], "transitions": []}


def package_files(name, version="1.0.0", text="go", dependencies=(), extra=()):
    """The files of one package as (path, executable, content), and its digest."""
    files = [("workflow.json", 0, compact(literal(name, text)).encode()), *extra]
    manifest = {"name": name, "version": version, "workflowDirectory": "."}
    if dependencies:
        manifest["dependencies"] = list(dependencies)
    digest = contracts.package_digest(manifest, files)
    manifest["integrity"] = {"algorithm": "sha256", "format": contracts.FORMAT, "digest": digest}
    return [*files, ("noko-package.json", 0, compact(manifest).encode())], digest


def lock_entry(name, digest, revision, reference, branch=None, version="1.0.0", dependencies=()):
    """The literal of Appendix B: one line with sorted keys."""
    head = f'"branch":"{branch}",' if branch else ""
    listed = ",".join(f'"{d}"' for d in dependencies)
    return ('{' + head + f'"dependencies":[{listed}],"integrity":{{"algorithm":"sha256","digest":"{digest}",'
            f'"format":"noko-pkg-sha256-v1"}},"kind":"workflow","name":"{name}","plugins":[],'
            f'"source":{{"gitRevision":"{revision}","kind":"GitHub","reference":"{reference}"}},'
            f'"version":"{version}"}}')


class Repo:
    """A repository made by the real git, with no user or system configuration."""

    def __init__(self, directory):
        self.directory = directory
        self.directory.mkdir(parents=True)
        self.env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(directory),
                    "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
                    "GIT_AUTHOR_NAME": "a", "GIT_AUTHOR_EMAIL": "a@example.test",
                    "GIT_COMMITTER_NAME": "a", "GIT_COMMITTER_EMAIL": "a@example.test",
                    "GIT_AUTHOR_DATE": "2026-01-02T03:04:05Z", "GIT_COMMITTER_DATE": "2026-01-02T03:04:05Z"}
        self.git("init", "-q", "-b", "main")

    def git(self, *args):
        done = subprocess.run(["git", *args], cwd=self.directory, env=self.env, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=PROCESS_LIMIT)
        require(done.returncode == 0, f"git {args}: {done.stderr!r}")
        return done.stdout

    def put(self, folder, files):
        for path, executable, content in files:
            write(self.directory / folder / path, content, 0o755 if executable else 0o644)

    def link(self, path, target):
        link = self.directory / path
        link.parent.mkdir(parents=True, exist_ok=True)
        os.symlink(target, link)

    def commit(self, message="change"):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.head()

    def head(self, ref="HEAD"):
        return self.git("rev-parse", "--verify", ref + "^{commit}").decode().strip()

    def resolve(self, ref):
        """The commit a download ref names, or None."""
        if ref == "HEAD":
            name = "HEAD"
        elif re.fullmatch(r"refs/(heads|tags)/[A-Za-z0-9._-]+", ref) or re.fullmatch(r"[0-9a-f]{40}", ref):
            name = ref
        else:
            return None
        done = subprocess.run(["git", "rev-parse", "-q", "--verify", name + "^{commit}"], cwd=self.directory,
                              env=self.env, stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)
        return name if done.returncode == 0 else None

    def archive(self, name, ref):
        return self.git("archive", "--format=zip", f"--prefix={name}-{ref.replace('/', '-')}/", ref)


class Hub:
    """github.com redirects a known ref to codeload.github.com, which serves it."""

    def __init__(self, run):
        self.repos, self.bytes, self.queued = {}, {}, {}
        self.site = Server(*run.pki[SITE].leaves["good"], script=self.answer_site)
        self.files = Server(*run.pki[FILES].leaves["good"], script=self.answer_files)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.site.close()
        self.files.close()

    def known(self, key, ref):
        return (key, ref) in self.bytes or key in self.repos and self.repos[key].resolve(ref) is not None

    def answer_site(self, request):
        if self.queued.get(request["path"]):
            return self.queued[request["path"]].pop(0)
        found = re.fullmatch(r"/([^/]+/[^/]+)/archive/(.+)\.zip", request["path"])
        if not found or not self.known(found[1], found[2]):
            return reply(404, b"Not Found")
        return reply(302, headers=[("Location", f"https://{FILES}/{found[1]}/zip/{found[2]}")])

    def answer_files(self, request):
        if self.queued.get(request["path"]):
            return self.queued[request["path"]].pop(0)
        found = re.fullmatch(r"/([^/]+/[^/]+)/zip/(.+)", request["path"])
        if not found or not self.known(found[1], found[2]):
            return reply(404, b"Not Found")
        key, ref = found[1], found[2]
        body = self.bytes[(key, ref)] if (key, ref) in self.bytes else self.repos[key].archive(key.split("/")[1], ref)
        return reply(200, body)

    def paths(self):
        return [r["path"] for r in self.site.requests], [r["path"] for r in self.files.requests]

    def forget(self):
        del self.site.requests[:]
        del self.files.requests[:]


class Run:
    def __init__(self, driver, noko, directory):
        self.driver, self.noko = Path(driver).resolve(), Path(noko).resolve()
        self.dir = Path(directory).resolve()
        self.dir.mkdir(parents=True, mode=0o700, exist_ok=False)
        self.pki = {}
        for name in (SITE, FILES):
            home = self.dir / ("pki-" + name)
            home.mkdir(mode=0o700)
            self.pki[name] = Pki.generate(home, domain=name)
        self.roots = [str(p.ca_pem) for p in self.pki.values()]


class Result:
    def __init__(self, code, out, err):
        self.code, self.out = code, out
        lines = err.splitlines(keepends=True)
        self.dialed = [line.split(" ", 1)[1].strip() for line in lines if line.startswith("dialed ")]
        self.err = "".join(line for line in lines if not line.startswith("dialed "))


class Case:
    def __init__(self, run, name):
        self.run, self.name = run, name
        self.dir = run.dir / name
        self.dir.mkdir(mode=0o700)
        self.calls = 0
        self.repos = 0
        self.use("project")

    def use(self, name):
        """A fresh or an earlier project with its own home and temporary folder."""
        base = self.dir / name
        self.project, self.home, self.tmp = base / "work", base / "home", base / "tmp"
        for directory in (self.project, self.home, self.tmp):
            directory.mkdir(parents=True, exist_ok=True)
        self.store = self.project / ".noko" / "packages"
        self.lockfile = self.project / "noko-lock.json"
        self.database = self.home / ".noko" / "noko.db"

    def repo(self, hub, key="owner/repo"):
        self.repos += 1
        repo = Repo(self.dir / f"repo-{self.repos}")
        hub.repos[key] = repo
        return repo

    def environment(self):
        return {"HOME": str(self.home), "TMPDIR": str(self.tmp), "PATH": "/usr/bin:/bin"}

    def drive(self, hub, *args, cut_published=False):
        self.calls += 1
        grants = [{"host": SITE, "port": hub.site.port}, {"host": FILES, "port": hub.files.port}]
        config = self.dir / f"config-{self.calls}.json"
        config.write_text(json.dumps({"cwd": str(self.project), "home": str(self.home), "db": str(self.database),
                                      "grants": grants, "roots": self.run.roots, "cut_published": cut_published}))
        done = subprocess.run([str(self.run.driver), str(config), *args], cwd=self.project, env=self.environment(),
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)
        require(done.returncode != 70 and done.returncode >= 0, f"driver exit {done.returncode}: {done.stderr[-800:]!r}")
        return Result(done.returncode, done.stdout.decode(), done.stderr.decode())

    def noko(self, *args):
        done = subprocess.run([str(self.run.noko), "package", *args], cwd=self.project, env=self.environment(),
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)
        return done.returncode, done.stdout.decode(), done.stderr.decode()

    def leftovers(self):
        return sorted(p.name for p in self.tmp.glob("noko-package.*"))

    def ok(self, hub, *args, out=None, err="", admit=True):
        """A successful driver run; the shipped noko must then admit the store."""
        r = self.drive(hub, *args)
        equal((r.code, r.err), (0, err), f"{args}")
        if out is not None:
            equal(r.out, out, f"{args}: output")
        equal(self.leftovers(), [], f"{args}: staging removed")
        if admit:
            code, _, stderr = self.noko("list")
            equal((code, stderr), (0, ""), f"{args}: package list admits the store")
        return r

    def rows(self):
        if not self.database.exists():
            return None
        db = sqlite3.connect(f"file:{self.database}?mode=ro", uri=True)
        try:
            return (db.execute("select * from package_sync_state order by 1, 2").fetchall(),
                    db.execute("select * from package_workflows order by 1, 2, 3, 5").fetchall())
        finally:
            db.close()

    def state(self):
        lock = self.lockfile.read_bytes() if self.lockfile.exists() else None
        return lock, inventory(self.store) if self.store.exists() else None, self.rows()

    def refused(self, hub, message, *args):
        """A refusal leaves lockfile, store and database and no staging folder."""
        before = self.state()
        r = self.drive(hub, *args)
        equal((r.code, r.out, r.err), (1, "", f"package: {message}\n"), f"{args}")
        equal(self.state(), before, f"{args}: a refusal wrote something")
        equal(self.leftovers(), [], f"{args}: staging removed")
        return r

    def locked(self, name, entry):
        text = self.lockfile.read_text()
        require(f'"{name}":{entry}' in text, f"lock entry of {name}: {text} does not hold {entry}")


def publish(c, hub, name="tool", folder=".", key="owner/repo", **options):
    repo = c.repo(hub, key)
    files, digest = package_files(name, **options)
    repo.put(folder, files)
    return repo, repo.commit(), digest


def whole_repository(c):
    with Hub(c.run) as hub:
        _, revision, digest = publish(c, hub)
        r = c.ok(hub, "install", BASE, out=f"installed tool 1.0.0 {digest}\n")
        equal(hub.paths(), (["/owner/repo/archive/HEAD.zip"], ["/owner/repo/zip/HEAD"]), "requests")
        equal(r.dialed, [f"127.0.0.1:{hub.site.port}", f"127.0.0.1:{hub.files.port}"], "dials")
        c.locked("tool", lock_entry("tool", digest, revision, BASE + ".git"))
        equal(sorted((row[2], row[4]) for row in c.rows()[1]), [("tool", "tool")], "workflow in the database")
        for server in (hub.site, hub.files):
            names = {k.lower() for request in server.requests for k, _ in request["headers"]}
            require(not names & {"authorization", "cookie"}, f"credential headers {names}")
            equal(server.header_values("user-agent"), [["noko-package/1"]], "agent")
        code, stdout, stderr = c.noko("run", "tool")
        equal((code, stderr), (0, ""), "package run")
        equal(json.loads(stdout)["terminal"]["cause"], "succeeded", "installed run")
    published_download(c)


def published_download(c):
    c.use("published-download")
    with Hub(c.run) as hub:
        paths = (["/owner/repo/archive/HEAD.zip"], ["/owner/repo/zip/HEAD"])
        c.refused(hub, NOT_FOUND, "install", BASE)
        equal(hub.paths(), (paths[0], []), "prepublication refusal")
        repo, revision, digest = publish(c, hub)
        archive = repo.archive("repo", "HEAD")
        hub.bytes["owner/repo", "HEAD"] = archive
        before = c.state()
        hub.forget()
        result = c.drive(hub, "install", BASE, cut_published=True)
        equal(hub.paths(), paths, "published download requests")
        require("; an unverified directory was left at " in result.err, "published download recovery diagnostic")
        stages = c.leftovers()
        equal(len(stages), 1, "retained published stage")
        stage = c.tmp / stages[0]
        source = stage / "source.zip"
        equal((result.code, result.out, result.err), (
            1, "", "package: the GitHub download was saved but its folder was not synced; "
            f"it may be lost in a crash; an unverified directory was left at {stage}\n"), "published download refusal")

        def retained():
            directory = stage.lstat()
            require(stat.S_ISDIR(directory.st_mode), "retained stage is a real directory")
            equal([p.name for p in stage.iterdir()], ["source.zip"], "retained stage contents")
            saved = source.lstat()
            require(stat.S_ISREG(saved.st_mode), "retained ZIP is a regular file")
            equal(source.read_bytes(), archive, "retained ZIP bytes")
            return directory.st_dev, directory.st_ino, saved.st_dev, saved.st_ino

        identity = retained()
        equal(c.state(), before, "published refusal preserves package state")
        require(not (c.store / ".pkg-txn.json").exists(), "published refusal left a journal")

        hub.forget()
        c.use("published-download")
        result = c.drive(hub, "install", BASE)
        equal((result.code, result.out, result.err), (0, f"installed tool 1.0.0 {digest}\n", ""), "retry after reopen")
        equal(hub.paths(), paths, "retry fetches a fresh ZIP")
        c.locked("tool", lock_entry("tool", digest, revision, BASE + ".git"))
        equal(sorted((row[2], row[4]) for row in c.rows()[1]), [("tool", "tool")], "retry workflow rows")
        code, listed, err = c.noko("list")
        equal((code, err), (0, ""), "shipped package list after retry")
        require("tool" in listed, "shipped package list contains the installed package")
        equal(c.leftovers(), stages, "retry leaves only the original stage")
        equal(retained(), identity, "retry preserves the original stage and ZIP identities")


def one_folder(c):
    with Hub(c.run) as hub:
        repo = c.repo(hub)
        script = ("run.sh", 1, b"#!/bin/sh\n")
        files, digest = package_files("tool", extra=(script,))
        repo.put("pkg/sub", files)
        repo.put(".", [("README", 0, b"read\n")])
        repo.link("other/l", "../pkg")
        revision = repo.commit()
        r = c.ok(hub, "checkout", BASE + "/tree/main/pkg/sub", "--json")
        equal(json.loads(r.out), {"command": "checkout", "dryRun": False, "packages": [
            {"name": "tool", "version": "1.0.0", "digest": digest, "revision": revision}]}, "report")
        equal(hub.paths()[0], ["/owner/repo/archive/refs/heads/main.zip"], "requests")
        installed = c.store / "tool"
        equal(sorted(str(p.relative_to(installed)) for p in installed.rglob("*")),
              ["noko-package.json", "run.sh", "workflow.json"], "only that folder")
        require((installed / "run.sh").stat().st_mode & 0o100, "executable bit kept")
        require(not (installed / "workflow.json").stat().st_mode & 0o100, "plain file")
        c.locked("tool", lock_entry("tool", digest, revision, BASE + ".git/tree/main/pkg/sub", "main"))


def tag(c):
    with Hub(c.run) as hub:
        repo, tagged, digest = publish(c, hub, folder="pkg")
        repo.git("tag", "-a", "v1", "-m", "release")
        files, _ = package_files("tool", version="2.0.0")
        repo.put("pkg", files)
        require(repo.commit() != tagged, "main moved past the tag")
        c.ok(hub, "install", BASE + "/tree/v1/pkg", out=f"installed tool 1.0.0 {digest}\n")
        equal(hub.paths(), (["/owner/repo/archive/refs/heads/v1.zip", "/owner/repo/archive/refs/tags/v1.zip"],
                            ["/owner/repo/zip/refs/tags/v1"]), "branch first, then tag")
        c.locked("tool", lock_entry("tool", digest, tagged, BASE + ".git/tree/v1/pkg", "v1"))


def update(c):
    url = BASE + "/tree/main/pkg/sub"
    with Hub(c.run) as hub:
        repo, _, _ = publish(c, hub, folder="pkg/sub")
        c.ok(hub, "install", url)
        files, newer = package_files("tool", version="1.1.0", text="newer")
        repo.put("pkg/sub", files)
        revision = repo.commit()
        hub.forget()
        before = c.state()
        c.ok(hub, "update", "tool", "--dry-run", out=f"would update tool 1.1.0 {newer}\n")
        equal(c.state(), before, "a dry run writes nothing")
        c.ok(hub, "update", url, out=f"updated tool 1.1.0 {newer}\n")
        c.locked("tool", lock_entry("tool", newer, revision, BASE + ".git/tree/main/pkg/sub", "main", "1.1.0"))
        equal(hub.paths()[0], ["/owner/repo/archive/refs/heads/main.zip"] * 2, "the branch is followed")
        hub.forget()
        c.refused(hub, "package URL is not installed", "update", "https://github.com/owner/absent")
        equal(hub.paths(), ([], []), "no request")


def replay(c):
    with Hub(c.run) as hub:
        repo = c.repo(hub)
        one, first = package_files("one")
        two, second = package_files("two")
        repo.put("pkg/one", one)
        repo.put("pkg/two", two)
        revision = repo.commit()
        c.ok(hub, "install", BASE + "/tree/main/pkg/one")
        c.ok(hub, "install", BASE + "/tree/main/pkg/two")
        repo.put("pkg/one", package_files("one", version="9.0.0")[0])
        repo.commit()
        saved = c.lockfile.read_bytes()
        shutil.rmtree(c.store / "one")
        shutil.rmtree(c.store / "two")
        hub.forget()
        c.ok(hub, "ci", out=f"replayed one 1.0.0 {first}\nreplayed two 1.0.0 {second}\n")
        equal(hub.paths(), ([f"/owner/repo/archive/{revision}.zip"], [f"/owner/repo/zip/{revision}"]),
              "the locked commit, once")
        equal(c.lockfile.read_bytes(), saved, "lockfile bytes")
        require((c.store / "one" / "workflow.json").is_file(), "restored")
        c.ok(hub, "install", BASE + "/tree/main/pkg/one", "--locked", out=f"replayed one 1.0.0 {first}\n")

        c.use("dependencies")
        _, _, lib = publish(c, hub, "lib", key="owner/lib")
        c.ok(hub, "install", "https://github.com/owner/lib")
        _, _, tool = publish(c, hub, "tool", key="owner/tool", dependencies=("lib",))
        c.ok(hub, "install", "https://github.com/owner/tool")
        publish(c, hub, "other", key="owner/other")
        c.ok(hub, "install", "https://github.com/owner/other")
        saved = c.lockfile.read_bytes()
        shutil.rmtree(c.store / "lib")
        shutil.rmtree(c.store / "tool")
        c.ok(hub, "install", "https://github.com/owner/tool", "--locked",
             out=f"replayed lib 1.0.0 {lib}\nreplayed tool 1.0.0 {tool}\n")
        equal(c.lockfile.read_bytes(), saved, "lockfile bytes")
        c.ok(hub, "install", "https://github.com/owner/tool", "--locked", "--no-dependencies",
             out=f"replayed tool 1.0.0 {tool}\n")
        hub.forget()
        c.refused(hub, "package ci lock mismatch for tool", "ci", "tool", "--source", "https://github.com/owner/lib")
        equal(hub.paths(), ([], []), "selectors are checked before any request")

        c.use("local")
        sources = c.dir / "local-sources"
        digests = {}
        for name, dependencies in (("base", ()), ("app", ("base",))):
            files, digests[name] = package_files(name, dependencies=dependencies)
            for path, executable, content in files:
                write(sources / name / path, content, 0o755 if executable else 0o644)
        c.ok(hub, "install", str(sources / "base"))
        c.ok(hub, "install", str(sources / "app"))
        c.ok(hub, "install", str(sources / "app"), "--locked",
             out=f"replayed base 1.0.0 {digests['base']}\nreplayed app 1.0.0 {digests['app']}\n")


def revision_pinned(c):
    with Hub(c.run) as hub:
        repo, revision, _ = publish(c, hub)
        c.ok(hub, "install", BASE)
        other = repo.commit("same tree")
        require(other != revision, "another commit")
        hub.bytes[("owner/repo", revision)] = repo.archive("repo", other)
        c.refused(hub, "package ci lock mismatch for tool", "ci")


def digest_pinned(c):
    with Hub(c.run) as hub:
        repo, revision, _ = publish(c, hub)
        c.ok(hub, "install", BASE)
        repo.put(".", package_files("tool", text="changed")[0])
        other = repo.commit()
        body = repo.archive("repo", other)
        require(body.endswith(other.encode()), "the comment ends the archive")
        hub.bytes[("owner/repo", revision)] = body[:-len(other)] + revision.encode()
        c.refused(hub, "package ci lock mismatch for tool", "ci")


def links(c):
    with Hub(c.run) as hub:
        repo = c.repo(hub)
        # The digest holds the link as an executable file with the target as
        # content, so a reader that took it for a file would install it.
        files, _ = package_files("tool", extra=(("alias", 1, b"workflow.json"),))
        repo.put("pkg/sub", [f for f in files if f[0] != "alias"])
        repo.link("pkg/sub/alias", "workflow.json")
        repo.link("through", "pkg")
        repo.commit()
        c.refused(hub, UNSAFE, "install", BASE + "/tree/main/pkg/sub")
        c.refused(hub, UNSAFE, "install", BASE + "/tree/main/through/sub")
        require(not c.lockfile.exists(), "nothing installed")


def zipped(comment, files, folders=("repo-HEAD/",)):
    """A hand-made archive in the layout of git, stored entries only."""
    out = io.BytesIO()
    with warnings.catch_warnings(), zipfile.ZipFile(out, "w") as archive:
        warnings.simplefilter("ignore")
        for name, content in [(folder, b"") for folder in folders] + list(files):
            info = zipfile.ZipInfo(name)
            info.create_system = 0
            info.external_attr = 16 if name.endswith("/") else 0
            archive.writestr(info, content)
        archive.comment = comment.encode()
    return out.getvalue()


def damaged(c):
    revision = "0123456789012345678901234567890123456789"
    files, digest = package_files("tool")
    listed = [("repo-HEAD/" + path, content) for path, _, content in files]
    good = zipped(revision, listed)
    flipped = bytearray(good)
    at = good.index(files[0][2])
    flipped[at] ^= 1
    rows = [
        ("no comment", zipped("", listed), BAD_ARCHIVE),
        ("truncated", good[:-60], BAD_ARCHIVE),
        ("wrong CRC", bytes(flipped), BAD_ARCHIVE),
        ("dot dot", zipped(revision, listed + [("repo-HEAD/../x", b"x")]), UNSAFE),
        ("two wrappers", zipped(revision, listed + [("other/x", b"x")]), BAD_ARCHIVE),
        ("duplicate name", zipped(revision, listed + [listed[0]]), BAD_ARCHIVE),
    ]
    with Hub(c.run) as hub:
        for label, body, message in rows:
            hub.bytes[("owner/repo", "HEAD")] = body
            try:
                c.refused(hub, message, "install", BASE)
            except AssertionError as error:
                raise AssertionError(f"{label}: {error}") from None
        # The control: the same hand-made layout, undamaged, installs.
        hub.bytes[("owner/repo", "HEAD")] = good
        c.ok(hub, "install", BASE, out=f"installed tool 1.0.0 {digest}\n")


def answers(c):
    with Hub(c.run) as hub:
        rows = [
            (reply(404), NOT_FOUND),
            (reply(403), "GitHub answered with HTTP 403"),
            (reply(500), "GitHub answered with HTTP 500"),
            (reply(429, headers=[("Retry-After", "3600")]), "GitHub is limiting requests; try again in 3600 seconds"),
            (reply(302, headers=[("Location", "https://evil.test/archive.zip")]), "GitHub sent an unexpected answer"),
        ]
        _, _, digest = publish(c, hub)
        path = "/owner/repo/archive/HEAD.zip"
        for action, message in rows:
            hub.queued[path] = [action]
            hub.forget()
            r = c.refused(hub, message, "install", BASE)
            equal(r.dialed, [f"127.0.0.1:{hub.site.port}"], f"{message}: dials")
            equal(hub.paths(), ([path], []), f"{message}: requests")
        body = hub.repos["owner/repo"].archive("repo", "HEAD")
        hub.queued["/owner/repo/zip/HEAD"] = [reply(200, body, cut_after=len(body) // 2)]
        hub.forget()
        c.ok(hub, "install", BASE, out=f"installed tool 1.0.0 {digest}\n")
        equal(len(hub.files.requests), 2, "the cut download is repeated")


def conflicts(c):
    with Hub(c.run) as hub:
        _, _, digest = publish(c, hub)
        c.ok(hub, "install", BASE)
        hub.forget()
        c.refused(hub, "package tool is already installed; use --overwrite", "install", BASE + ".git")
        equal(hub.paths(), ([], []), "refused before the download")
        c.ok(hub, "install", BASE, "--overwrite", out=f"installed tool 1.0.0 {digest}\n")

        _, _, app = publish(c, hub, "app", key="owner/app", dependencies=("absent",))
        c.refused(hub, "missing dependency: absent", "install", "https://github.com/owner/app")
        c.use("without-dependencies")
        c.ok(hub, "install", "https://github.com/owner/app", "--no-dependencies",
             out=f"installed app 1.0.0 {app}\n", admit=False,
             err="package: store committed; database not synced: unresolved package dependencies: app\n")

        c.use("project")
        journal = c.store / ".pkg-txn.json"
        write(journal, b"{}", 0o600)
        hub.forget()
        for args in (("install", BASE, "--overwrite"), ("checkout", BASE, "--overwrite"), ("update", BASE), ("ci",)):
            c.refused(hub, "package store has an interrupted transaction", *args)
        equal(hub.paths(), ([], []), "refused before the download")


def shipped(c):
    """The shipped binary. Every request here ends before the network."""
    def refused(message, *args):
        before = c.state()
        equal(c.noko(*args), (1, "", f"package: {message}\n"), f"{args}")
        equal(c.state(), before, f"{args}: a refusal wrote something")
        equal(c.leftovers(), [], f"{args}: staging removed")

    for url in ("https://github.com/owner", "git@github.com:o/r", "https://gitlab.com/o/r",
                "https://github.com/owner/repo/tree/main"):
        for verb in ("install", "checkout", "update"):
            refused("invalid GitHub package URL", verb, url)
    refused("--destination needs the name of an installed package", "checkout", BASE, "--destination", "copy")
    digest = "sha256:" + hashlib.sha256(b"x").hexdigest()
    entry = {"name": "tool", "version": "1.0.0", "kind": "workflow",
             "source": {"kind": "GitHub", "reference": BASE + ".git"},
             "integrity": {"algorithm": "sha256", "format": contracts.FORMAT, "digest": digest},
             "dependencies": [], "plugins": []}
    write(c.lockfile, compact({"lockfileVersion": 1, "generatedBy": "noko", "packages": {"tool": entry}}))
    refused("package ci lock mismatch for tool", "ci")
    refused("package tool is already installed; use --overwrite", "install", BASE)
    refused("locked source does not uniquely match the lockfile", "ci", "--source", "https://github.com/owner/other")


CASES = [whole_repository, one_folder, tag, update, replay, revision_pinned, digest_pinned, links, damaged, answers,
         conflicts, shipped]


def driver_rules(source=None):
    """The driver opens the transport itself: the shipped opener names no test setup."""
    text = (HERE / "driver" / "main.odin").read_text() if source is None else source
    require(re.search(r"\bconnector_github\.open\b", text) is None, LEGACY_OPENER)
    require(re.search(r"\btransport\.client_open\(", text) is not None, NO_TRANSPORT)


LEGACY_OPENER = "the driver depends on the GitHub opener again"
NO_TRANSPORT = "the driver does not open the transport"


def driver_rule_controls():
    """Each rule alone rejects its own sample, with its own diagnosis."""
    opened = "transport.client_open(&c, &setup)"
    driver_rules(opened)
    for wrong, diagnosis in ((f"connector_github.open(&c, &setup)\n{opened}", LEGACY_OPENER), ("die()", NO_TRANSPORT)):
        try:
            driver_rules(wrong)
        except AssertionError as refused:
            equal(str(refused), diagnosis, f"the driver rule for {wrong!r}")
            continue
        raise AssertionError(f"the driver rule accepted {wrong!r}")


def pooled(work, items):
    """work over items with at most WORKERS at once, results in item order."""
    with ThreadPoolExecutor(WORKERS) as pool:
        return list(pool.map(work, items))


def pool_control():
    """Stand-in cases meet in pairs: two run at once and never a third."""
    lock, pair = threading.Lock(), threading.Barrier(2, timeout=PROCESS_LIMIT)
    running, peak = [0], [0]

    def stand_in(_):
        with lock:
            running[0] += 1
            peak[0] = max(peak[0], running[0])
        try:
            pair.wait()
        finally:
            with lock:
                running[0] -= 1

    pooled(stand_in, range(4))
    equal((peak[0], running[0]), (2, 0), "peak and remaining cases")


def run_cases(driver, noko, directory, names=None):
    """Runs the cases with at most WORKERS at once; returns {name: error} of the failed ones."""
    driver_rule_controls()
    pool_control()
    driver_rules()
    run = Run(driver, noko, directory)
    chosen = [f for f in CASES if names is None or f.__name__ in names]

    def one(case):
        start = time.monotonic()
        try:
            case(Case(run, case.__name__))
            error = None
        except Exception:
            error = traceback.format_exc()
        print(f"{'ok  ' if error is None else 'FAIL'} {case.__name__} {time.monotonic() - start:.1f}s", flush=True)
        return case.__name__, error

    return {name: error for name, error in pooled(one, chosen) if error is not None}


def main():
    mode, driver, noko, directory, *names = sys.argv[1:]
    require(mode in ("run", "case"), "usage: check.py run|case <driver> <noko> <dir> [name...]")
    failed = run_cases(driver, noko, directory, names or None)
    for name, error in failed.items():
        print(f"--- {name}\n{error}")
    total = len(names) if names else len(CASES)
    print(f"{total - len(failed)} of {total} cases passed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
