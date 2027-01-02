#!/usr/bin/env python3
"""Acceptance for `noko workflow serve --rerun ...` and `--lineage ID ...`.

    .raven/raven builds run -- python -B tests/graphql_rerun/check.py BINARY DRIVER

BINARY is a freshly built `noko`. DRIVER is the same source built with
-define:RUNHOST_DRIVER=true, which alone honors the RH_FAULT_POINT and
RH_CRASH_POINT injection hooks. The gate runs this script once for the checked
build and once for the -o:speed build. Everything runs against the real
executables over fresh private stores in RAVEN_RUN_DIR and real ephemeral
loopback sockets. The only launched program is the offline scripted Claude
fixture, and launches are counted from the fixture's own log, never from the
journal. No network, provider, credential, user data or UI.

Real CLI observations are separate from injected ones. The injected section
prints its own banner.

Cases. Usage forms exit 2 before stdin. A malformed stdin token exits 1 before
any URL. A blocked join shows its tuple to the CLI only. A GraphQL rerun and `workflow rerun`
derive from equivalent private stores (a join after two reverse-finishing
workers, the worker, a second generation and the entry). Fresh processes then
compare the decoded sessionLineage with `session lineage ID --output json`
byte for byte and check receipts independently. Every refusal changes nothing
and launches nothing: wrong, stale and foreign operands, a changed grant, a
missing owner.lock, an existing child, bad Host and bearer, aliases, duplicate
roots, batches, introspection, a second request and the old routes. A race for
one child ID has one winner. Injected faults keep the names and never repeat
work. Stdlib only.
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
FIX = ROOT / "tests" / "rerun_evidence" / "fixtures"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
sys.path.append(str(ROOT / "tests"))
import one_shot  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
if len(sys.argv) != 3 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO ABSOLUTE_PATH_TO_DRIVER")
BIN, DRIVER = sys.argv[1:]
for exe in (BIN, DRIVER):
    if not os.access(exe, os.X_OK):
        sys.exit(f"missing executable {exe}")
RUN = Path(tempfile.mkdtemp(prefix="graphql-rerun.", dir=run_dir(ROOT)))
HOME = RUN / "no-home"
HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAST = 90
ANNOUNCE_SECONDS = 30.0
FAILURES = []
CHECKED = [0]
LEAKS = []
CASES = [0]
PROCS = []
TEXT_L, TEXT_R = 'L"1\\x', 'R"2\\y'
TEXT_L2, TEXT_R2 = 'L"3\\x', 'R"4\\y'
USAGE = (b"usage: noko workflow serve --rerun --once --allow rerun --if-revision R --store ROOT --run-id C --from-run P "
         b"--from-step S GRANT\n       noko workflow serve --lineage C --store ROOT --once\n")
REFUSAL = '{"errors":[{"message":"Resolver failed","extensions":{"code":"RESOLVER"}}]}'


def sha(data):
    return hashlib.sha256(data).hexdigest()


def compact(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


SINK_OLD = sha(compact([TEXT_L, TEXT_R]).encode())
SINK_NEW = sha(compact([TEXT_L2, TEXT_R2]).encode())


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return bool(cond)


def reply(prompt, text):
    return {"prompt": prompt, "action": "reply", "text": text}


def gate(prompt, key, text):
    return {"prompt": prompt, "action": "gate", "key": key, "text": text}


def tree(root):
    """Names, modes and content digests of everything under root, links not followed."""
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            rel = os.path.relpath(path, root)
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isdir(path):
                seen[rel] = ("dir", os.lstat(path).st_mode & 0o7777)
            else:
                seen[rel] = ("file", os.lstat(path).st_mode & 0o7777, sha(Path(path).read_bytes()))
    return seen


def tree_no_lock(root):
    return {k: v for k, v in tree(root).items() if not k.endswith("owner.lock")}


def host_dir(store, rid):
    return Path(store) / ("h-%016x" % rid)


def journal_dir(store, rid):
    return Path(store) / ("%016x" % rid)


def names_absent(store, rid):
    return not host_dir(store, rid).exists() and not journal_dir(store, rid).exists()


def wait_for(path, timeout=30):
    end = time.time() + timeout
    while time.time() < end:
        if Path(path).exists():
            return True
        time.sleep(0.01)
    return False


class Case:
    """A fresh private store, home, workdir and offline scripted provider."""

    def __init__(self, binary, script=None):
        CASES[0] += 1
        self.binary = binary
        self.dir = Path(tempfile.mkdtemp(prefix=f"case{CASES[0]}.", dir=RUN))
        self.store = self.dir / "store"
        self.store.mkdir(mode=0o700)
        self.home = self.dir / "home"
        self.home.mkdir()
        self.home2 = self.dir / "home2"
        self.home2.mkdir()
        self.wd = self.dir / "wd"
        self.wd.mkdir()
        self.claude = self.dir / "claude"
        self.claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        self.claude.chmod(0o755)
        self.files = {}
        if script is not None:
            self.script(script)

    def script(self, rules):
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))

    def grant(self, home=None):
        return ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(self.wd), "--home", str(home or self.home)]

    def wf(self, name):
        if name not in self.files:
            path = self.dir / name
            path.write_bytes((FIX / name).read_bytes())
            self.files[name] = path
        return self.files[name]

    def cli(self, args, binary=None, env=None, timeout=FAST):
        p = subprocess.run([str(binary or self.binary), *map(str, args)], capture_output=True, text=True, cwd=RUN,
                           env={**ENV, **(env or {})}, timeout=timeout, stdin=subprocess.DEVNULL)
        return p

    def launches(self):
        log = self.home / "launches.log"
        return [json.loads(x) for x in log.read_text().splitlines() if x.strip()] if log.exists() else []

    def prompts(self, since=0):
        return [x["prompt"] for x in self.launches()[since:]]

    def run_args(self, rid, name):
        return ["workflow", "run", "--store", self.store, "--run-id", rid, *self.grant(), self.wf(name)]

    def status(self, rid):
        p = self.cli(["workflow", "status", "--store", self.store, "--run-id", rid])
        return json.loads(p.stdout) if p.stdout.startswith("{") else {}

    def revision(self, rid):
        return str(self.status(rid).get("revision"))

    def lineage_raw(self, rid):
        """The CLI result: the raw lineage object text, its decoded form and the process."""
        p = self.cli(["session", "lineage", rid, "--store", self.store, "--output", "json"])
        if p.returncode != 0 or not p.stdout.startswith('{"lineage":'):
            return None, None, p
        raw = p.stdout[len('{"lineage":'):p.stdout.index(',"head":')]
        return raw, json.loads(raw), p

    def cli_rerun(self, child, parent, step):
        return self.cli(["workflow", "rerun", "--store", self.store, "--run-id", child, "--from-run", parent,
                         "--from-step", step, *self.grant()])

    def leaks(self, text):
        bad = [str(self.dir), str(self.store), str(self.home), str(self.wd), str(self.claude)]
        return [b for b in bad if b in text]

    def gated_parent(self, rid=1):
        """A two item fanout whose items finish in reverse order."""
        self.script([gate("left", "L", TEXT_L), gate("right", "R", TEXT_R)])
        p = subprocess.Popen([str(self.binary), *map(str, self.run_args(rid, "join_fanout.json"))], stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, text=True, env=ENV, cwd=RUN, stdin=subprocess.DEVNULL)
        PROCS.append(p)
        both = wait_for(self.home / "launch-L") and wait_for(self.home / "launch-R")
        check(both, f"case{CASES[0]}: both workers launched")
        journal = journal_dir(self.store, rid) / "journal"
        before = journal.stat().st_size if journal.exists() else 0
        (self.home / "release-R").touch()
        end = time.time() + 30
        grew = False
        while time.time() < end:
            if journal.exists() and journal.stat().st_size > before:
                grew = True
                break
            time.sleep(0.01)
        check(grew and p.poll() is None, f"case{CASES[0]}: the right worker settles first while the left waits")
        (self.home / "release-L").touch()
        out, err = p.communicate(timeout=FAST)
        view = json.loads(out) if out.startswith("{") else {}
        check(p.returncode == 0 and view.get("terminal", {}).get("cause") == "succeeded", f"case{CASES[0]}: gated parent {p.returncode} {err!r}")
        return view


class Host(one_shot.Host):
    """One serve process, owned from its launch."""

    def __init__(self, binary, tail, env=None):
        super().__init__([str(binary), *map(str, tail)], {**ENV, **(env or {})}, RUN, seconds=ANNOUNCE_SECONDS)

    def bytes_of(self, body, token=None, host=None, auth=True):
        return one_shot.request_bytes(self.port, body, (token or self.token) if auth else None, host)

    def post(self, body, **kw):
        """One request. Returns the reply. A failed transport is a failed check."""
        reply, failure = self.request(self.bytes_of(body, **kw), FAST)
        check(failure is None, f"the exchange failed: {failure}")
        return reply

    def finish(self, seconds=FAST):
        code, out, err = super().finish(seconds)
        check(not self.echoed, one_shot.ECHOED)
        LEAKS.append((self.token, self.line + out + err))
        return code, out, err


def serve_rerun_tail(case, parent, child, step, revision, grant=None):
    return ["workflow", "serve", "--rerun", "--once", "--allow", "rerun", "--if-revision", revision, "--store", case.store,
            "--run-id", child, "--from-run", parent, "--from-step", step, *(case.grant() if grant is None else grant)]


def serve_lineage_tail(case, child):
    return ["workflow", "serve", "--lineage", child, "--store", case.store, "--once"]


def rerun_doc(parent, child, step, revision):
    return json.dumps({"query": f'mutation {{ workflowRerun(parentId: "{parent}", childId: "{child}", fromStep: "{step}", ifRevision: "{revision}") }}'})


def lineage_doc(child):
    return json.dumps({"query": f'query {{ sessionLineage(childId: "{child}") }}'})


parse = one_shot.parse


def check_listener_closed(port):
    """A collected host no longer accepts a connection."""
    try:
        socket.create_connection(("127.0.0.1", port), timeout=2).close()
        check(False, f"the listener on port {port} is still open after exit")
    except OSError:
        pass


def exchange(srv, body, exits=(0, 1), **kw):
    """Send one request, reap the host and prove the listener is gone. exits
    are the statuses the host may end with: a signal, a timeout and, unless it
    is asked for, the injected crash status are failures."""
    with srv:
        if not check(srv.port is not None, f"no announced URL: {srv.failure}"):
            srv.finish(5)
            return None, "", None
        raw = srv.post(body, **kw)
        code, out, err = srv.finish()
    check(code in exits, f"the one-shot host ended {code}, wanted one of {exits}: {err[:200]!r}")
    check_listener_closed(srv.port)
    status, text = parse(raw)
    LEAKS.append((srv.token, text))
    return status, text, code


def rerun_result(text):
    m = re.search(r'"data"\s*:\s*\{\s*"workflowRerun"\s*:\s*"([0-9]+)"\s*\}', text or "")
    return m.group(1) if m else None


def lineage_result(text):
    """The decoded string of the sessionLineage field, or None."""
    try:
        data = json.loads(text)
        return data["data"]["sessionLineage"]
    except (ValueError, KeyError, TypeError):
        return None


def gql_rerun(case, parent, child, step, revision=None, grant=None):
    rev = revision if revision is not None else case.revision(parent)
    srv = Host(case.binary, serve_rerun_tail(case, parent, child, step, rev, grant))
    status, text, code = exchange(srv, rerun_doc(parent, child, step, rev))
    return rerun_result(text), status, text, code


def gql_lineage(case, child):
    srv = Host(case.binary, serve_lineage_tail(case, child))
    status, text, code = exchange(srv, lineage_doc(child))
    return lineage_result(text), status, text, code


STABLE = ("parent", "child", "parent_definition", "definition", "parent_binding", "kind", "form", "step", "base_used")


def stable_view(lin):
    out = {k: lin.get(k) for k in STABLE}
    out["deliveries"] = [{"slot": d["slot"], "origin_run": d["origin_run"], "destination": d["destination"],
                          "origin": d["origin"]} for d in lin.get("deliveries", [])]
    out["counts"] = lin.get("counts")
    return out


def unchanged(case, before, launches, what):
    check(tree(case.store) == before, f"{what}: the store changed")
    check(len(case.launches()) == launches, f"{what}: launches changed")
    # A changed grant names home2, so a launch under it would be logged there.
    check(not (case.home2 / "launches.log").exists(), f"{what}: launched under the changed grant")


# ---------------------------------------------------------------------------
# Cases
# ---------------------------------------------------------------------------

def case_usage():
    c = Case(BIN)
    code = c.cli(["workflow", "serve", "--rerun", "--help"])
    check(code.returncode == 0 and code.stdout.startswith("usage: noko workflow serve --rerun --once") and code.stderr == "", "rerun help")
    code = c.cli(["workflow", "serve", "--lineage", "--help"])
    check(code.returncode == 0 and code.stdout.startswith("usage: noko workflow serve --rerun --once"), "lineage help")
    base = serve_rerun_tail(c, "1", "2", "end", "5")[2:]
    store = str(c.store)
    bad = [
        base[:-7], base[:3] + base[4:], base + ["--once"], base + ["--rerun"], base + ["--max-steps", "3"],
        ["--lineage", "2", "--store", store], ["--lineage", "2", "--store", "rel", "--once"], ["--lineage", "02", "--store", store, "--once"],
        ["--lineage", "2", "--store", store, "--once", "--control"], ["--rerun", "--lineage", "2", "--store", store, "--once"],
    ]
    mut = list(base)
    mut[3] = "resume"
    bad.append(mut)
    for idx, value in ((5, "0"), (5, "05"), (7, "rel"), (9, "01"), (11, "2"), (13, "")):
        m = list(base)
        m[idx] = value
        bad.append(m)
    for tail in bad:
        held_usage(c, tail)
    lineage = serve_lineage_tail(c, "2")[2:]
    mixed = []
    for selected in (base, lineage):
        for other in (["--managed"], ["--catalog"], ["--catalog", store], ["--runtime", "1"], ["--launch"],
                      ["--execute-workflow"], ["--generation"], ["--session-diff"], ["--control", "1"],
                      ["--rerun-session"], ["--session-views"], ["--rerun"], ["--lineage"]):
            mixed += [selected + other, other + selected]
    for operand in ("--catalog", "--generation", "--session-views", "--control"):
        step = list(base)
        step[13] = operand
        mixed += [step, ["--lineage", "2", "--store", operand, "--once"]]
    mixed += [["--control", "1", "--store", "--lineage", "--once"], ["workflow.json", "--rerun"]]
    for tail in mixed:
        held_usage(c, tail)
    check(tree(c.store) == {}, "usage forms touch no store")


def held_usage(c, tail):
    """Stdin stays open and silent, so only an exit before reading it can pass."""
    code, out, err = one_shot.misuse([str(c.binary), "workflow", "serve", *map(str, tail)], ENV, RUN, seconds=30.0)
    check((code, out, err) == (2, b"", USAGE), f"exit 2 with usage {tail}: {code} {out!r} {err[:80]!r}")


def case_token_framing():
    """Stdin is exactly 64 lowercase hex characters, one LF and EOF. Anything
    else exits 1 before a URL and leaves a valid parent untouched."""
    c = chain_parent()
    rev = c.revision("1")
    before, n = tree(c.store), len(c.launches())
    token = b"ab" * 32
    frames = [("empty", b""), ("no LF", token), ("short", token[:-1] + b"\n"), ("long", token + b"a\n"),
              ("uppercase", token.upper() + b"\n"), ("CRLF", token + b"\r\n"), ("second LF", token + b"\n\n")]
    for tail in (serve_rerun_tail(c, "1", "2", "start", rev), serve_lineage_tail(c, "2")):
        for label, frame in frames:
            p = subprocess.run([str(c.binary), *map(str, tail)], input=frame, capture_output=True, env=ENV, cwd=RUN,
                               timeout=FAST)
            got = (p.returncode, p.stdout, p.stderr)
            check(got == (1, b"", b"noko: workflow serve: secret\n"), f"{tail[2]} token {label}: {got}")
    unchanged(c, before, n, "token framing")
    check(names_absent(c.store, 2), "token framing: child names absent")


def case_derive_and_reopen():
    g = Case(BIN)
    g.gated_parent(1)
    c = Case(BIN)
    c.gated_parent(1)
    source = {n: tree(p) for n, p in (("host", host_dir(g.store, 1)), ("journal", journal_dir(g.store, 1)))}
    base_g, base_c = len(g.launches()), len(c.launches())
    plan = [("2", "1", "end", 0), ("3", "1", "each", 2), ("4", "3", "end", 0), ("5", "1", "start", 2)]
    for child, parent, step, calls in plan:
        g.script([reply("left", TEXT_L2), reply("right", TEXT_R2)])
        c.script([reply("left", TEXT_L2), reply("right", TEXT_R2)])
        n_g, n_c = len(g.launches()), len(c.launches())
        rev = g.revision(parent)
        got, status, text, code = gql_rerun(g, parent, child, step, rev)
        check(got == child and status == 200 and code == 0, f"graphql rerun {child}: {got!r} {status} {code} {text[:80]!r}")
        check(len(g.launches()) - n_g == calls, f"graphql rerun {child} made {len(g.launches()) - n_g} fixture calls, want {calls}")
        check(g.leaks(text) == [], f"graphql rerun {child} response has no path")
        p = c.cli_rerun(child, parent, step)
        check(p.returncode == 0, f"cli rerun {child}: {p.returncode} {p.stderr!r}")
        check(len(c.launches()) - n_c == calls, f"cli rerun {child} made {len(c.launches()) - n_c} fixture calls, want {calls}")
        if calls:
            check(sorted(g.prompts(n_g)) == ["left", "right"], f"graphql rerun {child} launched each worker once")
    check(len(g.launches()) - base_g == len(c.launches()) - base_c, "equal fixture calls on both stores")
    # The source stays unchanged.
    check(tree(host_dir(g.store, 1)) == source["host"] and tree(journal_dir(g.store, 1)) == source["journal"], "the source is unchanged")

    # Reopen in fresh processes and compare with the actual CLI.
    for child in ("2", "3", "4", "5"):
        parent = {"2": "1", "3": "1", "4": "3", "5": "1"}[child]
        for case, label in ((g, "graphql store"), (c, "cli store")):
            raw, lin, proc = case.lineage_raw(child)
            if not check(lin is not None, f"{label} child {child}: CLI lineage {proc.returncode} {proc.stderr!r}"):
                continue
            before = tree_no_lock(case.store)
            got, status, text, code = gql_lineage(case, child)
            check(got == raw, f"{label} child {child}: sessionLineage equals the CLI lineage bytes")
            check(got is not None and json.loads(got) == lin, f"{label} child {child}: decoded parity")
            check(tree_no_lock(case.store) == before, f"{label} child {child}: reads leave the store bytes unchanged")
            check(case.leaks(text) == [], f"{label} child {child}: lineage response has no path")
            # Receipts are checked independently of the report.
            pst, cst = case.status(parent), case.status(child)
            check(lin["head_revision"] == str(pst.get("revision")) and lin["chain"] == pst.get("digest"),
                  f"{label} child {child}: lineage binds the parent receipt")
            check(lin["child"] == child and lin["parent"] == parent, f"{label} child {child}: identities")
            check(cst.get("terminal", {}).get("cause") == "succeeded", f"{label} child {child}: child settled")
            check(lin["definition"] == sha((FIX / "join_fanout.json").read_bytes()), f"{label} child {child}: definition digest")
    for child in ("2", "3", "4", "5"):
        _, gl, _ = g.lineage_raw(child)
        _, cl, _ = c.lineage_raw(child)
        check(gl is not None and cl is not None and stable_view(gl) == stable_view(cl), f"child {child}: stable fields equal across stores")
    lin2 = g.lineage_raw("2")[1] or {}
    check(len(lin2.get("deliveries", [])) == 2 and (lin2.get("counts") or {}).get("imports") == "2", "the join child carries two ordered imports")
    # Declaration order although the right worker finished first.
    for i, d in enumerate(lin2.get("deliveries", [])):
        check(d["slot"] == str(i) and d["origin_run"] == "1" and d["destination"] == ["2", lin2["step"], str(i)],
              f"the join child delivery {i} keeps its slot, origin run and destination")
    check((g.status("2").get("terminal", {}).get("sink") or {}).get("hash") == SINK_OLD, "the join child result bytes equal the parent result")
    check((g.status("3").get("terminal", {}).get("sink") or {}).get("hash") == SINK_NEW, "the worker child regenerated its output")
    check((g.lineage_raw("4")[1] or {}).get("parent_binding") == "derived", "the second generation names its derived parent")
    # A plain run and an absent child have no lineage through either route.
    got, status, text, code = gql_lineage(g, "1")
    check(got is None and '"data"' not in text, "a plain run has no lineage")
    check(g.cli(["session", "lineage", "1", "--store", g.store]).returncode == 1, "the CLI agrees for the plain run")
    got, status, text, code = gql_lineage(g, "99")
    check(got is None and '"data"' not in text, "an absent child has no lineage")
    return g


def chain_parent(binary=None, rules=None):
    c = Case(binary or BIN, rules or [reply("ask", "green")])
    p = c.cli(c.run_args("1", "chain.json"))
    check(p.returncode == 0, f"chain parent: {p.returncode} {p.stderr!r}")
    return c


def case_refusals():
    c = chain_parent()
    rev = c.revision("1")
    before, n = tree(c.store), len(c.launches())
    # The entry step carries nothing. Step "a" follows a literal and cannot.
    ok = ("1", "2", "start", rev)
    docs = [
        ("wrong parent doc", rerun_doc("9", "2", "start", rev)), ("wrong child doc", rerun_doc("1", "3", "start", rev)),
        ("wrong step doc", rerun_doc("1", "2", "stop", rev)), ("stale revision doc", rerun_doc("1", "2", "start", str(int(rev) + 1))),
        ("missing argument", json.dumps({"query": 'mutation { workflowRerun(parentId: "1", childId: "2", fromStep: "start") }'})),
        ("extra argument", json.dumps({"query": f'mutation {{ workflowRerun(parentId: "1", childId: "2", fromStep: "start", ifRevision: "{rev}", home: "/x") }}'})),
        ("alias", json.dumps({"query": f'mutation {{ x: workflowRerun(parentId: "1", childId: "2", fromStep: "start", ifRevision: "{rev}") }}'})),
        ("duplicate root", json.dumps({"query": 'mutation { ' + ' '.join([f'workflowRerun(parentId: "1", childId: "2", fromStep: "start", ifRevision: "{rev}")'] * 2) + ' }'})),
        ("batch", json.dumps([{"query": f'mutation {{ workflowRerun(parentId: "1", childId: "2", fromStep: "start", ifRevision: "{rev}") }}'}])),
        ("introspection", json.dumps({"query": "{ __schema { types { name } } }"})),
        ("lineage root", lineage_doc("2")), ("cancel root", json.dumps({"query": f'mutation {{ workflowCancel(ifRevision: "{rev}") }}'})),
        ("wrong type", json.dumps({"query": f'mutation {{ workflowRerun(parentId: 1, childId: "2", fromStep: "start", ifRevision: "{rev}") }}'})),
        ("malformed", '{"query":'), ("not json", "x"),
    ]
    for label, body in docs:
        srv = Host(c.binary, serve_rerun_tail(c, *ok))
        status, text, code = exchange(srv, body)
        check(rerun_result(text) is None, f"{label}: no success")
        check(c.leaks(text) == [], f"{label}: response has no path")
        unchanged(c, before, n, label)
        check(names_absent(c.store, 2), f"{label}: child names absent")
    # Transport refusals.
    for label, kw in (("bad host", {"host": "evil.example:80"}), ("bad token", {"token": "0" * 64}), ("no auth", {"auth": False})):
        srv = Host(c.binary, serve_rerun_tail(c, *ok))
        status, text, code = exchange(srv, rerun_doc(*ok), **kw)
        check(rerun_result(text) is None, f"{label}: no success")
        unchanged(c, before, n, label)
    with Host(c.binary, serve_rerun_tail(c, *ok)) as srv:
        p = srv.post(b"")
        code, out, err = srv.finish()
    check(rerun_result(parse(p)[1]) is None, "empty body: no success")
    unchanged(c, before, n, "empty body")
    # Operand refusals at the owner. Nothing is created and nothing is launched.
    owner = [
        ("unknown step", ("1", "2", "nosuch", rev)), ("unreached step", ("1", "2", "stop", rev)),
        ("stale low revision", ("1", "2", "start", str(int(rev) - 1))), ("stale high revision", ("1", "2", "start", str(int(rev) + 1))),
        ("missing parent", ("99", "2", "start", rev)), ("foreign parent same revision", ("98", "2", "start", rev)),
        # The CLI refuses the same selection as rerun_unsupported_carry.
        ("literal carry", ("1", "2", "a", rev)),
    ]
    for label, tup in owner:
        got, status, text, code = gql_rerun(c, *tup[:3], revision=tup[3])
        check(got is None and '"data"' not in text, f"{label}: refused")
        unchanged(c, before, n, label)
        check(names_absent(c.store, 2), f"{label}: child names absent")
    # A changed fixture grant never matches the sealed parent.
    got, status, text, code = gql_rerun(c, "1", "2", "start", rev, grant=c.grant(home=c.home2))
    check(got is None and '"data"' not in text, "a changed grant is refused")
    unchanged(c, before, n, "changed grant")
    # Missing complete consent is a usage error before any bind.
    p = c.cli(["workflow", "serve", "--rerun", "--once", "--allow", "rerun", "--if-revision", rev, "--store", c.store,
               "--run-id", "2", "--from-run", "1", "--from-step", "start"])
    check(p.returncode == 2, "a missing grant is a usage error")
    # The old routes keep refusing these roots.
    srv = Host(c.binary, ["workflow", "serve", "--control", "1", "--store", c.store, "--once", "--allow", "cancel", "--if-revision", rev])
    status, text, code = exchange(srv, rerun_doc(*ok))
    check(rerun_result(text) is None, "--control rejects workflowRerun")
    srv = Host(c.binary, ["workflow", "serve", "--runtime", "1", "--store", c.store, "--once"])
    status, text, code = exchange(srv, rerun_doc(*ok))
    check(rerun_result(text) is None, "--runtime rejects workflowRerun")
    unchanged(c, before, n, "old routes")
    # A rerun server rejects the control and lineage roots.
    for body in (json.dumps({"query": f'mutation {{ workflowCancel(ifRevision: "{rev}") }}'}), lineage_doc("2")):
        srv = Host(c.binary, serve_rerun_tail(c, *ok))
        status, text, code = exchange(srv, body)
        check(rerun_result(text) is None and lineage_result(text) is None, "a rerun server mounts only its own root")
    unchanged(c, before, n, "rerun server other roots")
    # A lineage server mounts only the query.
    for body in (rerun_doc(*ok), json.dumps({"query": 'mutation { lineageUnavailable }'}), lineage_doc("3"),
                 json.dumps({"query": 'query { x: sessionLineage(childId: "2") }'})):
        srv = Host(c.binary, serve_lineage_tail(c, "2"))
        status, text, code = exchange(srv, body)
        check(lineage_result(text) is None and rerun_result(text) is None, "a lineage server mounts only sessionLineage")
    unchanged(c, before, n, "lineage server other roots")
    # A second request on one attempt is never served.
    with Host(c.binary, serve_rerun_tail(c, *ok)) as srv:
        # Both go out on their own connection, the second while the host is owned.
        made, failure = srv.each([srv.bytes_of(rerun_doc(*ok))] * 2, FAST)
        code, out, err = srv.finish()
    check(failure is None and len(made) == 2, f"both connections were tried: {failure} {made}")
    first, late = (made[0][0], made[1][0]) if len(made) == 2 else (b"", b"")
    check(rerun_result(parse(late)[1]) is None, "the second request is never served")
    check(rerun_result(parse(first)[1]) == "2" and len(c.launches()) == n + 1, "the one attempt derived one child with one launch")
    # An existing child is never recreated.
    after = tree(c.store)
    n2 = len(c.launches())
    got, status, text, code = gql_rerun(c, "1", "2", "start", rev)
    check(got is None and '"data"' not in text, "an existing child is refused")
    check(tree(c.store) == after and len(c.launches()) == n2, "an existing child is unchanged and launches nothing")
    # Missing owner.lock is unavailable and creates nothing.
    d = chain_parent()
    lock = d.store / "owner.lock"
    # Read the revision first. The status command may create the lock again.
    rev_d = d.revision("1")
    if check(lock.exists(), "the parent store has owner.lock"):
        lock.unlink()
    snap, n3 = tree(d.store), len(d.launches())
    got, status, text, code = gql_rerun(d, "1", "2", "start", rev_d)
    check(got is None and '"data"' not in text, "a missing owner.lock refuses")
    check(tree(d.store) == snap and len(d.launches()) == n3 and not lock.exists(), "a missing owner.lock creates nothing")


def write_parent(c, name, wave=True):
    """start, one agent, then either a serial fail wave and its join or a pass."""
    nodes = [{"id": "seed", "kind": "literal", "text": "ask"}, {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}]
    steps = [{"id": "start", "nodeId": "seed"}, {"id": "a", "nodeId": "ag"}]
    links = [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}}]
    if wave:
        nodes.append({"id": "boom", "kind": "fail"})
        steps.append({"id": "each", "nodeId": "boom"})
        links.append({"fromStepId": "a", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                                    "fanoutDecl": {"items": ["left", "right"], "concurrency": 1}}})
    else:
        links.append({"fromStepId": "a", "target": {"kind": "local", "toStepId": "end"}})
    steps.append({"id": "end", "nodeId": "cp"})
    path = c.dir / name
    path.write_text(json.dumps({"format": "noko-local-v1", "id": "t", "entryStepId": "start", "nodes": nodes,
                                "steps": steps, "transitions": links}))
    c.files[name] = path
    p = c.cli(c.run_args("1", name))
    view = json.loads(p.stdout) if p.stdout.startswith("{") else {}
    want = "failed" if wave else "ambiguous"
    check(p.returncode == 1 and view.get("terminal", {}).get("cause") == want and c.prompts() == ["ask"],
          f"{name}: parent settles {want}: {p.returncode} {p.stderr!r}")


def both_refuse(c, line, what, grant=None):
    """The CLI prints exactly `line` (None allows any line without detail) and
    the mutation for the same join answers the fixed error. Neither changes."""
    before, n = tree(c.store), len(c.launches())
    rev = c.revision("1")
    p = c.cli(["workflow", "rerun", "--store", c.store, "--run-id", "2", "--from-run", "1", "--from-step", "end",
               *(c.grant() if grant is None else grant)])
    check(p.returncode == 1 and p.stdout == "", f"{what}: CLI refuses: {p.returncode} {p.stdout!r}")
    if line is None:
        check("step=" not in p.stderr and p.stderr.count("\n") == 1, f"{what}: no detail: {p.stderr!r}")
    else:
        check(p.stderr == line, f"{what}: exact CLI line: {p.stderr!r}")
    # A damaged parent may have no readable status. Its revision is then any value.
    revisions = (rev, str(int(rev) + 1)) if rev.isdigit() else ("1",)
    for revision in revisions:
        got, status, text, code = gql_rerun(c, "1", "2", "end", revision, grant=grant)
        check(got is None and text == REFUSAL, f"{what}: exact redacted answer: {status} {text[:120]!r}")
    unchanged(c, before, n, what)
    check(names_absent(c.store, 2), f"{what}: child names absent")


def case_blocked():
    """A CLI blocker stays private to the CLI. The mutation shows no tuple."""
    c = Case(BIN, [reply("ask", "green")])
    write_parent(c, "blocked.json")
    # The wave is named by the serial of the agent that opened it.
    line = "noko: workflow rerun: rerun_blocked step=2 wave=2 item=0 reason=latest_failed\n"
    both_refuse(c, line, "blocked join")
    both_refuse(c, "noko: workflow rerun: rerun_blocked\n", "blocked join with changed grant", grant=c.grant(home=c.home2))
    # The failing producer publishes, fails and is never reported as a success.
    n = len(c.launches())
    got, status, text, code = gql_rerun(c, "1", "3", "each")
    check(got is None and text == REFUSAL, f"a failed child is no success: {status} {text[:120]!r}")
    check(host_dir(c.store, 3).is_dir() and journal_dir(c.store, 3).is_dir(), "the published names stay")
    raw, lin, proc = c.lineage_raw("3")
    check(lin is not None and lin["parent"] == "1" and c.status("3").get("terminal", {}).get("cause") == "failed",
          "the retained child is the failed publication")
    after = tree(c.store)
    got, status, text, code = gql_rerun(c, "1", "3", "each")
    check(got is None and text == REFUSAL and tree(c.store) == after and len(c.launches()) == n,
          "a duplicate repeats no work")
    # A damaged receipt releases no detail through either route.
    receipt = host_dir(c.store, 1) / "receipt"
    data = bytearray(receipt.read_bytes())
    data[len(data) // 2] ^= 1
    receipt.write_bytes(bytes(data))
    both_refuse(c, None, "blocked join with damaged receipt")
    # A lost agent is uncertain work, not a settled failure with a blocker.
    d = Case(BIN, [{"prompt": "ask", "action": "exit", "code": 7}])
    write_parent(d, "lost.json", wave=False)
    both_refuse(d, "noko: workflow rerun: rerun_uncertain_work\n", "lost agent")


def case_damage():
    """Damaged durable evidence is refused with no new calls and no child names."""
    c = chain_parent()
    rev = c.revision("1")
    binding = host_dir(c.store, 1) / "binding"
    binding.chmod(0o600)
    binding.write_bytes(b"x" * binding.stat().st_size)
    before, n = tree(c.store), len(c.launches())
    got, status, text, code = gql_rerun(c, "1", "2", "start", rev)
    check(got is None and '"data"' not in text, "a damaged parent binding is refused")
    check(tree(c.store) == before and len(c.launches()) == n and names_absent(c.store, 2), "a damaged binding changes nothing")
    got, status, text, code = gql_lineage(c, "1")
    check(got is None and '"data"' not in text, "lineage of a damaged plain run is unavailable")


def contend(launchers, body, thread_factory=threading.Thread):
    """The contenders of one race: every request is in flight before any reply
    is waited for, over the two workers of one_shot.race(). Every host is owned
    until it is collected, then no announced port may accept a connection.
    Returns a Trip per contender; an error of a worker is raised."""
    hosts = []
    try:
        for launch in launchers:
            hosts.append(launch())
        return one_shot.race(hosts, body, seconds=FAST, thread_factory=thread_factory)
    finally:
        for host in hosts:
            host.close()
        for host in hosts:
            if host.port is not None:
                check_listener_closed(host.port)


def one_winner(trips, child):
    """Whether three complete exchanges gave one derived child and two times the
    fixed refusal. A contender without a clean reply is no loser."""
    if len(trips) != 3 or any(t is None or t.failure is not None or t.status != 200 or t.code != 0 for t in trips):
        return False
    return (sum(rerun_result(t.body) == child for t in trips) == 1
            and sum(t.body == REFUSAL for t in trips) == 2)


def case_race():
    c = chain_parent()
    rev = c.revision("1")
    n = len(c.launches())
    tail = serve_rerun_tail(c, "1", "2", "start", rev)
    trips = contend([lambda: Host(c.binary, tail)] * 3, rerun_doc("1", "2", "start", rev))
    check(one_winner(trips, "2"), f"one winner for one child id: {trips}")
    check(len(c.launches()) - n == 1, "the race launched exactly one provider call")
    raw, lin, proc = c.lineage_raw("2")
    check(lin is not None and lin["parent"] == "1", "the winner is a confirmed child")


def disconnect_after_commit(srv, body, journal):
    """One request on a connection that stays open until journal exists and then
    leaves without reading. Returns (whether it appeared, the failure of the
    host, its exit status); an error while waiting is raised."""
    committed = []

    def disconnect(port):
        with socket.create_connection(("127.0.0.1", port), timeout=FAST) as client:
            client.sendall(srv.bytes_of(body))
            committed.append(wait_for(journal))
        return []

    _, failure = srv.converse(disconnect, FAST)
    code, _, _ = srv.finish()
    return committed, failure, code


def case_injected():
    """Driver builds only. These results come from injected faults, not from the real CLI."""
    print("-- injected faults (driver build, not real CLI observations)", flush=True)
    # A lost acknowledgement of a real publication, then reopen and a duplicate.
    for point in ("rerun_ack_lost", "rerun_failed_sync"):
        c = chain_parent(DRIVER)
        rev = c.revision("1")
        n = len(c.launches())
        source = (tree(host_dir(c.store, 1)), tree(journal_dir(c.store, 1)))
        srv = Host(DRIVER, serve_rerun_tail(c, "1", "2", "start", rev), env={"RH_FAULT_POINT": point})
        status, text, code = exchange(srv, rerun_doc("1", "2", "start", rev))
        check(rerun_result(text) is None and '"data"' not in text, f"{point}: no false success")
        check(c.leaks(text) == [], f"{point}: response has no path")
        check(host_dir(c.store, 2).exists(), f"{point}: the reserved names stay")
        after = tree(c.store)
        got, status, text, code = gql_rerun(c, "1", "2", "start", rev)
        check(got is None and '"data"' not in text, f"{point}: a duplicate submission is refused")
        check(tree(c.store) == after, f"{point}: a duplicate changes nothing")
        check(len(c.launches()) - n <= 1, f"{point}: no repeated work: {len(c.launches()) - n}")
        check((tree(host_dir(c.store, 1)), tree(journal_dir(c.store, 1))) == source, f"{point}: the source is untouched")
        # The reopen read agrees with the CLI whichever way it resolves.
        raw, lin, proc = c.lineage_raw("2")
        got, status, text, code = gql_lineage(c, "2")
        check((got == raw) if raw is not None else (got is None), f"{point}: reopened lineage parity")
    # A crash after the reservation keeps the names and never promotes an orphan.
    c = chain_parent(DRIVER)
    rev = c.revision("1")
    n = len(c.launches())
    srv = Host(DRIVER, serve_rerun_tail(c, "1", "2", "start", rev), env={"RH_CRASH_POINT": "rerun_after_reserve"})
    status, text, code = exchange(srv, rerun_doc("1", "2", "start", rev), exits=(42,))
    check(rerun_result(text) is None, "a crash after reservation: no success")
    check(host_dir(c.store, 2).is_dir() and not journal_dir(c.store, 2).exists(), "a crash after reservation keeps the reservation")
    got, status, text, code = gql_rerun(c, "1", "2", "start", rev)
    check(got is None and len(c.launches()) == n, "a crash after reservation: the name is never reused")
    # A parent change raced before publication leaves both names absent.
    c = chain_parent(DRIVER)
    rev = c.revision("1")
    n = len(c.launches())
    srv = Host(DRIVER, serve_rerun_tail(c, "1", "2", "start", rev), env={"RH_FAULT_POINT": "rerun_binding_race"})
    status, text, code = exchange(srv, rerun_doc("1", "2", "start", rev))
    check(rerun_result(text) is None and names_absent(c.store, 2) and len(c.launches()) == n, "a changed pin is refused before any name")
    # A disconnect after the commit never repeats the work.
    c = chain_parent(DRIVER)
    rev = c.revision("1")
    n = len(c.launches())
    with Host(DRIVER, serve_rerun_tail(c, "1", "2", "start", rev)) as srv:
        committed, failure, code = disconnect_after_commit(srv, rerun_doc("1", "2", "start", rev),
                                                           journal_dir(c.store, 2))
    check(committed == [True], "the disconnected request commits its child")
    check(failure is None and code in (0, 1), f"the host exits after a disconnect: {code} {failure}")
    check(host_dir(c.store, 2).exists(), "the disconnected request was still committed")
    after = tree(c.store)
    got, status, text, code = gql_rerun(c, "1", "2", "start", rev)
    check(got is None and tree(c.store) == after and len(c.launches()) - n <= 1, "a duplicate after a disconnect repeats nothing")


def case_typed_prefix_damage():
    spec = importlib.util.spec_from_file_location("typed_operations", ROOT / "tests/graphql_operations/check.py")
    ops = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ops)
    h = ops.h
    case = h.Case(RUN)
    _, text, _ = ops.serve(BIN, ops.execute_args(case, "1", case.file(h.PURE)),
                           ops.body(ops.MUTATION, {"input": {"workflowName": "demo", "maxSteps": 5}}))
    _, state = h.status(BIN, case.store, "1")
    if not check(state and state.get("terminal", {}).get("cause") == "succeeded", f"typed prefix source: {text}"):
        return
    _, text, data = ops.serve(BIN, ops.rerun_args(case, "2", "1", str(state["revision"]), "--max-steps", "1"),
        ops.body(ops.RERUN, {"input": {"workflowId": "demo-1", "sessionId": "1", "stepId": "end"},
                           "options": {"preserveHistory": True, "maxSteps": 1}}))
    if not check((data.get("data") or {}).get("rerunSession", {}).get("status") == "completed",
                 f"one local budget slot permits the typed suffix: {text}"):
        return
    lineage_args = ["workflow", "serve", "--lineage", "2", "--store", case.store, "--once"]
    _, text, data = ops.serve(BIN, lineage_args, lineage_doc("2"))
    raw = (data.get("data") or {}).get("sessionLineage")
    check(raw is not None and json.loads(raw)["counts"]["imports"] == "1", "V2 GraphQL lineage reads the verified prefix")
    manifest = case.store / "h-0000000000000002" / "lineage"
    original = manifest.read_bytes()
    altered = bytearray(original)
    altered[580 + 140] ^= 1  # issue revision of the first imported closure
    altered[-32:] = hashlib.sha256(altered[:-32]).digest()
    manifest.write_bytes(altered)
    before = h.tree(case.store)
    _, text, data = ops.serve(BIN, lineage_args, lineage_doc("2"))
    check(ops.error_code(data) == "RESOLVER", f"V2 GraphQL lineage refuses the damaged manifest: {text}")
    code, _, _ = h.cli(BIN, ["workflow", "resume", "--store", case.store, "--run-id", "2"])
    after = h.tree(case.store)
    check(code != 0 and all(before.get(path) == after.get(path) for path in before if path != "owner.lock"),
          "damaged imported history is not repaired from original source rows")
    manifest.write_bytes(original)
    _, _, data = ops.serve(BIN, lineage_args, lineage_doc("2"))
    check((data.get("data") or {}).get("sessionLineage") == raw and not h.FAILURES,
          "restoring the exact sealed manifest restores the shared projection")


def cleanup():
    for case_dir in RUN.glob("case*"):
        home = case_dir / "home"
        if home.is_dir():
            for launch in home.glob("launch-*"):
                (home / ("release-" + launch.name[len("launch-"):])).touch(exist_ok=True)
    for p in PROCS:
        if p.poll() is None:
            p.terminate()
    for p in PROCS:
        try:
            p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait(timeout=5)


def main():
    try:
        for name, fn in (("usage", case_usage), ("token_framing", case_token_framing),
                         ("derive_and_reopen", case_derive_and_reopen), ("refusals", case_refusals), ("blocked", case_blocked),
                         ("damage", case_damage), ("typed_prefix_damage", case_typed_prefix_damage),
                         ("race", case_race), ("injected", case_injected)):
            before = len(FAILURES)
            fn()
            print(f"{'ok  ' if len(FAILURES) == before else 'FAIL'} {name} ({Path(BIN).parent.name})", flush=True)
    finally:
        one_shot.close_all()
        cleanup()
    # No launch secret appears in anything a process printed.
    for token, text in LEAKS:
        check(token not in text, "a launch token leaked")
    print(f"{CHECKED[0]} checks, {len(FAILURES)} failures, logs under {RUN}", flush=True)
    if FAILURES:
        print("FAILED:", *FAILURES, sep="\n  ")
        sys.exit(1)
    shutil.rmtree(RUN, ignore_errors=True)
    print("graphql rerun acceptance ok")


if __name__ == "__main__":
    main()
