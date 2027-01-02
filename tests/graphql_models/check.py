#!/usr/bin/env python3
"""Loopback acceptance for `noko workflow serve --runtime N --store ROOT --once --models`.

Run through `.raven/raven builds run -- python -B tests/graphql_models/check.py BIN...`
so RAVEN_RUN_DIR names private scratch. Each binary gets fresh synthetic private
stores, disposable tokens and ephemeral loopback listeners. Every sessionModels
answer is compared with the output of a separate
`noko workflow model inspect --store ROOT --run-id N` process on the same
quiescent image, after an independent normalization of the CLI shape.
Providers are the offline scripted fakes of the model and launch-profile gates.
Foreground processes only. Standard library only.
"""
from contextlib import contextmanager
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "tests"))
import one_shot  # noqa: E402
import owned  # noqa: E402

FAILURES = []
CHECKED = [0]
LEAKS = []


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL: {what}", flush=True)
    return bool(cond)


def load(path, name, binary, prepare):
    """Execute a sibling gate as a module with its own scratch and binary."""
    saved = sys.argv
    sys.argv = [str(path), binary]
    try:
        spec = importlib.util.spec_from_file_location(name, path)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        prepare(mod)
        return mod
    finally:
        sys.argv = saved


def snapshot(root):
    """Names, modes, inodes, sizes, mtimes and content digests of a tree."""
    out = {}
    for p in sorted(Path(root).rglob("*")):
        st = p.lstat()
        digest = hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() and not p.is_symlink() else ""
        out[str(p.relative_to(root))] = (st.st_mode, st.st_ino, st.st_size, st.st_mtime_ns, digest)
    return out


def token():
    return hashlib.sha256(os.urandom(32)).hexdigest()


class Gate:
    """One binary, one scratch environment."""

    def __init__(self, binary, env, cwd):
        self.binary, self.env, self.cwd = binary, env, cwd

    def cli(self, args, timeout=60):
        r = subprocess.run([self.binary, *args], capture_output=True, text=True, timeout=timeout, env=self.env, cwd=self.cwd)
        return r.returncode, r.stdout, r.stderr

    def one(self, store, rid, document=None, variables=None, tail=None, bearer=None, auth=True, label="", operation=None):
        args = tail if tail is not None else ["workflow", "serve", "--runtime", str(rid), "--store", str(store), "--once", "--models"]
        payload = {"query": document}
        if variables is not None:
            payload["variables"] = variables
        if operation is not None:
            payload["operationName"] = operation
        with one_shot.Host([self.binary, *args], self.env, self.cwd, token=token()) as host:
            trip = host.round_trip(json.dumps(payload), bearer=bearer, auth=auth)
        LEAKS.append((host.token, trip.reply + trip.out + trip.err))
        check(trip.failure is None and not host.echoed, f"{label}: the exchange failed: {trip.failure}")
        check(trip.code is not None, f"{label}: host never exited")
        try:
            parsed = json.loads(trip.body)
        except ValueError:
            parsed = None
        return trip.status, parsed, trip.code


CHOICE = "adapter model profile effort"
FIELDS = (f"sessionId journalRevision modelRevision terminal mode default {{ {CHOICE} }} choices {{ {CHOICE} }} "
          f"steps {{ step desired {{ {CHOICE} }} lastDispatched {{ {CHOICE} }} dispatches }}")
QUERY = f"{{ sessionModels {{ {FIELDS} }} }}"


def refused(parsed):
    return parsed is not None and parsed.get("data") in (None, {}) and bool(parsed.get("errors"))


def normalize(view):
    """The independent shape of a CLI inspect view, in the GraphQL key order."""
    profiles = view.get("mode") == "profiles"

    def choice(x):
        if x is None:
            return None
        if profiles:
            return {"adapter": x["adapter"], "model": x["model"], "profile": x["profile"], "effort": x["effort"]}
        return {"adapter": "claude_code", "model": x, "profile": None, "effort": None}

    if profiles:
        default, choices = choice(view["default"]), [choice(t) for t in view["profiles"]]
    else:
        default, choices = choice(view["base"]), [choice(view["base"]), choice(view["alternate"])]
    steps = [{"step": s["step"], "desired": choice(s["desired"]), "lastDispatched": choice(s["last_dispatched"]),
              "dispatches": s["dispatches"]} for s in view["steps"]]
    return {"sessionId": view["id"], "journalRevision": view["journal_revision"], "modelRevision": view["model_revision"],
            "terminal": view["terminal"], "mode": "profiles" if profiles else "models",
            "default": default, "choices": choices, "steps": steps}


def compare(g, store, rid, label):
    """HTTP data equals the independent CLI view on the same image, reads change nothing."""
    code, out, _ = g.cli(["workflow", "model", "inspect", "--store", str(store), "--run-id", str(rid)])
    if not check(code == 0 and out.startswith("{"), f"{label}: CLI inspect failed"):
        return None
    view = json.loads(out)
    want = normalize(view)
    before = snapshot(store)
    status, parsed, host_code = g.one(store, rid, QUERY, label=label)
    ok = status == 200 and parsed is not None and "errors" not in parsed and host_code == 0
    check(ok, f"{label}: answer {status} {parsed}")
    if ok:
        got = parsed["data"]["sessionModels"]
        check(got == want and json.dumps(got) == json.dumps(want), f"{label}: parity\n got {got}\nwant {want}")
    check(snapshot(store) == before, f"{label}: store identical after the read")
    return view


def v2_case(g, mc):
    c = mc.Case()
    c.script([
        {"prompt": "ask", "action": "gate", "key": "A", "text": "second"},
        {"prompt": "second", "action": "gate", "key": "B", "text": "done"},
    ])
    wf = c.write_wf(mc.TWO)
    p = mc.spawn(["workflow", "run", *c.base(7), *c.grant(), str(wf)])
    check(mc.wait_for(c.home / "launch-A"), "v2: step a launches")
    view = compare(g, c.store, 7, "v2 initial")
    if view:
        check(view["model_revision"] == "0" and mc.BASE == view["base"], "v2: revision zero")
    r, v = c.set(7, 0, ["b"], mc.ALT)
    check(r.returncode == 0 and v["result"]["revision"] == "1", "v2: set b accepted")
    view = compare(g, c.store, 7, "v2 after set b")
    if view:
        steps = {s["step"]: s for s in view["steps"]}
        check(steps["a"]["last_dispatched"] == mc.BASE and steps["b"]["last_dispatched"] is None
              and steps["b"]["desired"] == mc.ALT and steps["a"]["desired"] == mc.BASE, "v2: a in flight b undispatched")
    r, v = c.set(7, 1, ["a"], mc.ALT)
    check(r.returncode == 0, "v2: set a accepted")
    compare(g, c.store, 7, "v2 after set a")
    # Refusals leave the inventory unchanged.
    for rev, steps, model, code in [(0, ["b"], mc.BASE, "stale_revision"), (9, ["b"], mc.BASE, "future_revision"),
                                    (2, ["b"], "no-such-model", "unauthorized_model"), (2, ["start"], mc.BASE, "not_agent_step"),
                                    (2, ["zzz"], mc.BASE, "unknown_step")]:
        r, _ = c.set(7, rev, steps, model)
        check(r.returncode == 1 and r.stderr == mc.err("model set", code), f"v2: refusal {code}: {r.stderr!r}")
        compare(g, c.store, 7, f"v2 after refusal {code}")
    (c.home / "release-A").touch()
    check(mc.wait_for(c.home / "launch-B"), "v2: step b launches")
    check(c.models() == [mc.BASE, mc.ALT], f"v2: b launched with the alternate: {c.models()}")
    view = compare(g, c.store, 7, "v2 after b dispatch")
    if view:
        steps = {s["step"]: s for s in view["steps"]}
        check(steps["b"]["last_dispatched"] == mc.ALT and steps["a"]["last_dispatched"] == mc.BASE
              and steps["a"]["desired"] == mc.ALT, "v2: later set changed desired only")
    (c.home / "release-B").touch()
    code, _, _ = mc.finish(p)
    check(code == 0, "v2: run succeeds")
    view = compare(g, c.store, 7, "v2 terminal")
    if view:
        check(view["terminal"] is True, "v2: terminal")
    r, _ = c.set(7, 2, ["b"], mc.BASE)
    check(r.returncode == 1 and r.stderr == mc.err("model set", "terminal"), "v2: terminal refusal")
    compare(g, c.store, 7, "v2 after terminal refusal")
    r = mc.run(["workflow", "resume", *c.base(7), *c.grant()])
    check(r.returncode == 0, "v2: restart")
    compare(g, c.store, 7, "v2 after owner restart")
    # A second distinct run in the same store is selected only by the launch.
    p9 = mc.spawn(["workflow", "run", *c.base(9), *c.grant(), str(wf)])
    code, _, _ = mc.finish(p9)
    check(code == 0, "v2: second run succeeds")
    view9 = compare(g, c.store, 9, "v2 second run")
    if view9:
        check(view9["id"] == "9", "v2: second run id")
    return c


def v3_cases(g, lp, spawn=None):
    if spawn is None:
        def spawn(_case, _role, args):
            return lp.spawn(args)

    def finish(p):
        result = p.communicate(timeout=60)
        lp.procs.remove(p)
        return result

    # Non-first default with all three adapters.
    c = lp.Case()
    c.hold("codex")
    p = spawn(c, "codex", ["workflow", "run", *c.base(7), *c.grant(default="codex"), str(c.wf)])
    check(lp.wait_for(c.rec / "launch-codex"), "v3: default codex launches")
    view = compare(g, c.store, 7, "v3 initial")
    if view:
        check(view["default"]["profile"] == "codex" and [t["profile"] for t in view["profiles"]] == ["claude", "codex", "agy"],
              "v3: default comes later in catalog order")
    r, _ = c.set(7, 0, ["b"], "agy")
    check(r.returncode == 0, "v3: set b to agy")
    compare(g, c.store, 7, "v3 after set")
    r, _ = c.set(7, 1, ["b"], "agy")
    # Accepted or refused, the CLI must answer cleanly and never crash.
    check(r.returncode in (0, 1) and (r.returncode == 0 or r.stderr.startswith("noko")
          or r.stderr.endswith("\n")), f"v3: repeat set answers cleanly {r.returncode} {r.stderr!r}")
    # Whatever the CLI decided, the service must show the same committed state.
    compare(g, c.store, 7, "v3 after repeat")
    c.release("codex")
    out, e = finish(p)
    check(p.returncode == 0, f"v3: run completes {e!r}")
    check([x["role"] for x in c.launches()] == ["codex", "agy"], "v3: launch records")
    compare(g, c.store, 7, "v3 terminal")
    # Subset catalog.
    c2 = lp.Case()
    p = spawn(c2, "agy",
              ["workflow", "run", *c2.base(3), *c2.grant(default="agy", roles=("codex", "agy")), str(c2.wf)])
    out, e = finish(p)
    check(p.returncode == 0, f"v3 subset: run completes {e!r}")
    view = compare(g, c2.store, 3, "v3 subset")
    if view:
        check([t["profile"] for t in view["profiles"]] == ["codex", "agy"] and view["default"]["profile"] == "agy", "v3: subset catalog")
    r, _ = c2.set(3, 0, ["b"], "claude")
    check(r.returncode == 1 and r.stderr.endswith("unauthorized_profile\n"), "v3: unsealed profile refused")
    return c


def surface_cases(g, store, rid, mc_case):
    tail = ["workflow", "serve", "--runtime", str(rid), "--store", str(store), "--once"]
    ok_docs = [
        ("{ a: sessionModels { s: sessionId t: sessionId } }", "alias", "a"),
        ("{ ...F } fragment F on Query { sessionModels { sessionId steps { step } } }", "fragment", "sessionModels"),
        ("query A { sessionModels { sessionId } }", "named", "sessionModels"),
        ("query($s: Boolean! = false) { sessionModels @skip(if: $s) { sessionId } }", "directive default", "sessionModels"),
    ]
    for doc, label, key in ok_docs:
        op = "A" if label == "named" else None
        status, parsed, _ = g.one(store, rid, doc, label=f"surface {label}", operation=op)
        data = (parsed or {}).get("data") or {}
        check(status == 200 and parsed is not None and "errors" not in parsed and key in data, f"surface {label}: {parsed}")
    status, parsed, _ = g.one(store, rid, "query($s: Boolean!) { sessionModels @skip(if: $s) { sessionId } }", {"s": True}, label="skip")
    check(status == 200 and parsed is not None and parsed.get("data") == {} and "errors" not in parsed, f"skipped sole root answers empty data: {parsed}")
    for doc, variables in [
        ("{ sessionModels(id: 8) { sessionId } }", None), ("{ sessionModels { path } }", None),
        ("{ sessionModels { steps { prompt } } }", None), ("{ sessionModels { requests } }", None),
        ("{ sessionModels { journalDigest } }", None), ("{ sessionStatus { sessionId } }", None),
        ("{ sessionEvents { headRevision } }", None), ("mutation { sessionModels { sessionId } }", None),
        ("subscription { sessionModels { sessionId } }", None),
        ("{ a: sessionModels { sessionId } b: sessionModels { sessionId } }", None),
        ("{ sessionModels { sessionId } sessionStatus { sessionId } }", None),
        ("{ sessionModels { sessionId } sessionModels { journalRevision } }", None),
        ("{ providers { id } }", None), ("{ modelCatalog { id } }", None),
        ("query($s: Boolean!) { sessionModels @skip(if: $s) { sessionId } }", None),
        ("query($s: Boolean!) { sessionModels @skip(if: $s) { sessionId } }", {"s": None}),
        ("query($s: Boolean!) { sessionModels @skip(if: $s) { sessionId } }", {"s": "yes"}),
        ("{ ...F } fragment F on Query { ...F }", None), ("{ sessionModels { ... on Nope { x } } }", None),
        ("{ sessionModels { sessionId } ", None),
        ("query A { sessionModels { sessionId } } query B { sessionStatus { sessionId } }", None),
        ("query A { sessionModels { sessionId } } query B { sessionModels { terminal } }", None),
    ]:
        _, parsed, _ = g.one(store, rid, doc, variables, label=f"refuse {doc[:40]}")
        check(refused(parsed), f"refused {doc!r} {variables!r}: {parsed}")
    # Authentication. Denial consumes the attempt and reads nothing.
    for kw in ({"auth": False}, {"bearer": "0" * 64}):
        status, parsed, _ = g.one(store, rid, QUERY, label=f"auth {kw}", **kw)
        check(status == 401 and (parsed is None or not parsed.get("data")), f"unauthenticated {kw} status {status}")
    # Reciprocal isolation of the mounts.
    _, parsed, _ = g.one(store, rid, QUERY, tail=tail, label="status launch")
    check(refused(parsed), "status launch refuses sessionModels")
    _, parsed, _ = g.one(store, rid, QUERY, tail=[*tail, "--events"], label="events launch")
    check(refused(parsed), "events launch refuses sessionModels")
    _, parsed, _ = g.one(store, rid, "{ sessionStatus { sessionId } }", label="models launch status")
    check(refused(parsed), "models launch refuses sessionStatus")
    status, parsed, _ = g.one(store, rid, "{ sessionStatus { sessionId revision terminal { cause } } }", tail=tail, label="status launch ok")
    check(status == 200 and "sessionStatus" in (parsed or {}).get("data", {}), "status launch unchanged")
    # Launch forms exit 2 before stdin or bind.
    base = tail[:-1]
    for extra in [["--once", "--models", "--models"], ["--models", "--once"], ["--once", "--model"], ["--once", "--models", "--events"],
                  ["--once", "--events", "--models"], ["--once", "--models", "--catalog"], ["--models", "--once", "--models"]]:
        code, out, err = g.cli([*base, *extra])
        check(code == 2 and out == "" and err.startswith("usage:"), f"launch {extra} exit {code} {err!r}")
    # Damaged storage fails closed on both surfaces, and the root is never created.
    bad = Path(str(store) + "-bad")
    shutil.copytree(store, bad, symlinks=True)
    hist = bad / ("h-%016x" % rid) / "models.hist"
    os.chmod(hist, 0o600)
    data = bytearray(hist.read_bytes())
    data[12] ^= 0xFF
    hist.write_bytes(bytes(data))
    code, _, _ = g.cli(["workflow", "model", "inspect", "--store", str(bad), "--run-id", str(rid)])
    check(code == 1, "CLI refuses damaged history")
    _, parsed, _ = g.one(bad, rid, QUERY, label="damaged history")
    check(refused(parsed) and "RESOLVER" in json.dumps(parsed) and not (parsed or {}).get("data"), "damaged history is a resolver failure")
    missing = Path(str(store) + "-missing")
    _, parsed, _ = g.one(missing, rid, QUERY, label="missing root")
    check(refused(parsed) or parsed is None, "missing root fails closed")
    check(not missing.exists(), "missing root never created")
    _, parsed, _ = g.one(store, rid + 100, QUERY, label="unknown run")
    check(refused(parsed), "unknown run fails closed")


def private_home(module):
    module.ENV["HOME"] = str(module.WORK)


def stop_fixtures(lp):
    (lp.WORK / "closed").touch()


class ProfileCleanupFailed(Exception):
    def __init__(self, errors):
        self.errors = errors
        super().__init__("; ".join(errors))


def drain_profiles(lp, drain_owners, publish_stop):
    errors = []
    registered = lp.procs[:]
    owned.guarded(errors, "publish fixture stop", lambda: publish_stop(lp))
    # returncode is set only after collection. Never poll an unreaped
    # owner here, since drain needs the session leader's PID reserved.
    lp.procs[:] = [p for p in registered if p.returncode is None]
    outlived = owned.guarded(errors, "owner drain", drain_owners)
    for p in registered:
        if p.returncode is None:
            errors.append("owner drain left an uncollected child")
            owned.guarded(errors, "kill uncollected owner", p.kill)
            owned.guarded(errors, "reap uncollected owner", lambda: p.wait(timeout=5))
        for stream in (p.stdin, p.stdout, p.stderr):
            if stream is not None and not stream.closed:
                owned.guarded(errors, "close owner pipe", stream.close)
    lp.procs[:] = [p for p in registered if p.returncode is None]
    owned.guarded(errors, "fixtures", lambda: owned.wait_unlocked(lp.WORK, 5))
    if errors:
        if outlived:
            check(False, "an owner process outlived its case")
        raise ProfileCleanupFailed(errors)
    return outlived


def prepare_profiles(lp, publish_stop=stop_fixtures, drain_owners=None):
    private_home(lp)
    lookup = 'os.environ.get("HOME", "/")'
    if owned.FIXTURE_PRELUDE.count(lookup) != 1:
        raise RuntimeError("fixture prelude HOME binding changed")
    lp.FAKE = owned.FIXTURE_PRELUDE.replace(lookup, repr(str(lp.WORK))) + lp.FAKE
    drain = lp.drain if drain_owners is None else drain_owners
    lp.drain = lambda: drain_profiles(lp, drain, publish_stop)


def modules(binary, tag, configure_profiles=prepare_profiles):
    mc = load(ROOT / "odin" / "runhost" / "tests" / "model_check.py", f"model_check_{tag}", binary, private_home)
    lp = load(ROOT / "tests" / "launch_profiles" / "check.py", f"launch_profiles_{tag}", binary, configure_profiles)
    return mc, lp


@contextmanager
def model_processes(mc, lp):
    primary = None
    try:
        yield
    except BaseException as error:
        primary = error
        raise
    finally:
        errors = []
        try:
            if lp.drain():
                check(False, "an owner process outlived its case")
        except ProfileCleanupFailed as error:
            errors.extend(error.errors)
        except Exception as error:
            errors.append(f"owner drain: {error!r}")
        finally:
            owned.guarded(errors, "model check cleanup", mc.cleanup)
        if primary is not None:
            for error in errors:
                primary.add_note(error)
        elif errors:
            raise owned.RaceFailed("cleanup failed: " + "; ".join(errors))


def run_binary(binary):
    tag = Path(binary).parent.name
    mc, lp = modules(binary, tag)
    g = Gate(binary, mc.ENV, mc.WORK)
    before = len(FAILURES)
    with model_processes(mc, lp):
        c = v2_case(g, mc)
        before_tree = snapshot(c.store)
        surface_cases(g, c.store, 7, c)
        check(snapshot(c.store) == before_tree, f"{tag}: store identical after every surface request")
        v3_cases(g, lp)
        for tok, blob in LEAKS:
            check(tok not in blob and mc.WORK.name not in blob and str(c.claude) not in blob and "canary" not in blob.lower(),
                  f"{tag}: no token, path or canary in any output")
    print(f"{tag}: {len(FAILURES) - before} failures")


def require(condition, what):
    if not condition:
        raise AssertionError(what)


def present(pid):
    require(pid > 1, "invalid provider PID")
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def absent(pids, seconds=5):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        live = [pid for pid in pids if present(pid)]
        if not live:
            return
        time.sleep(0.02)
    raise AssertionError(f"offline fixtures still present: {live}")


def cleanup_fault(binary, selected, *, omit_stop=False, fail_drain=False):
    sentinel = RuntimeError("synthetic fault after v3 spawn")
    events, owners, cases = [], [], []
    held_pid = None

    def configure(lp):
        drain = lp.drain

        def traced_drain():
            events.append("drain")
            require(lp.procs == owners[-1:], "drain received a retired owner")
            if fail_drain:
                raise OSError("synthetic drain error")
            return drain()

        publish_stop = (lambda _lp: None) if omit_stop else stop_fixtures
        prepare_profiles(lp, publish_stop, traced_drain)

    mc, lp = modules(binary, f"fault_{selected}", configure)
    g = Gate(binary, mc.ENV, mc.WORK)
    cleanup = mc.cleanup

    def spawn(case, role, args):
        nonlocal held_pid
        cases.append(case)
        if role == selected:
            case.hold(role)
        p = lp.spawn(args)
        owners.append(p)
        if role == selected:
            require(lp.procs == [p], "new owner unregistered or an earlier owner was not retired")
            marker = owned.wait_marker(case.rec / f"launch-{role}", p, limit=10)
            launches = case.launches()
            require(len(launches) == 1 and launches[0]["role"] == role and
                    marker == str(launches[0]["pid"]), "incomplete v3 launch witness")
            held_pid = int(marker)
            require(present(held_pid) and os.getpgid(held_pid) != p.pid, "separate provider group was not held")
            try:
                owned.wait_unlocked(lp.WORK, 0)
            except owned.RaceFailed:
                pass
            else:
                raise AssertionError("live provider did not hold its shared lock")
            raise sentinel
        return p

    def traced_cleanup():
        events.append("mc.cleanup")
        cleanup()

    mc.cleanup = traced_cleanup
    try:
        try:
            with model_processes(mc, lp):
                v3_cases(g, lp, spawn)
        except RuntimeError as error:
            require(error is sentinel, "cleanup replaced the primary exception")
        else:
            raise AssertionError("fault did not propagate")
        require(events == ["drain", "mc.cleanup"] and not lp.procs, f"incomplete owner cleanup: {events}")
        require([p.returncode for p in owners] == ([0, -9] if selected == "agy" else [-9]), "wrong owner exits")
        for p in owners:
            require(p.stdout.closed and p.stderr.closed, "owner pipes stayed open")
            try:
                os.waitpid(p.pid, os.WNOHANG)
            except ChildProcessError:
                pass
            else:
                raise AssertionError("owner was not reaped")
        notes = getattr(sentinel, "__notes__", [])
        require(held_pid is not None, "missing held provider")
        if omit_stop:
            require(len(notes) == 1 and notes[0].startswith("fixtures:") and present(held_pid),
                    "missing stop was accepted or the held fake ended before the verdict")
        else:
            if fail_drain:
                require(notes == ["owner drain: OSError('synthetic drain error')",
                                  "owner drain left an uncollected child"], f"drain error lost: {notes}")
            else:
                require(not notes, f"fault cleanup failed: {notes}")
            owned.wait_unlocked(lp.WORK, 0)
            absent([launch["pid"] for case in cases for launch in case.launches()])
        print(f"v3 fault {selected}: owner statuses {[p.returncode for p in owners]}, {events}, "
              f"{'missing stop rejected before release' if omit_stop else 'providers gone'}"
              f"{', drain error preserved' if fail_drain else ''}", flush=True)
    finally:
        for case in cases:
            for role in case.exe:
                case.release(role)
        try:
            for p in owners:
                if p.returncode is None:
                    p.kill()
                    p.wait(timeout=5)
                for stream in (p.stdout, p.stderr):
                    stream.close()
        finally:
            owned.wait_unlocked(lp.WORK, 5)
            absent([launch["pid"] for case in cases for launch in case.launches()])


def late_fixture(binary):
    mc, lp = modules(binary, "late_fixture")
    with model_processes(mc, lp):
        case = lp.Case()
    late = subprocess.run([str(case.exe["codex"])], env=lp.ENV, cwd=case.wd, stdin=subprocess.DEVNULL,
                          capture_output=True, timeout=5)
    require((late.returncode, late.stdout, late.stderr) == (143, b"", b"") and not case.launches(),
            "late fixture entered the protocol after closure")
    owned.wait_unlocked(lp.WORK, 0)
    print("late v3 fixture exited 143 without protocol output or a launch record", flush=True)


def main():
    binaries = sys.argv[1:]
    if not binaries or not all(os.path.isabs(b) for b in binaries):
        sys.exit("usage: check.py ABSOLUTE_BIN...")
    for b in binaries:
        if not Path(b).is_file():
            sys.exit(f"missing binary {b}")
    for b in binaries:
        run_binary(b)
        cleanup_fault(b, "codex")
        cleanup_fault(b, "agy")
        cleanup_fault(b, "codex", fail_drain=True)
        cleanup_fault(b, "codex", omit_stop=True)
        late_fixture(b)
    print(f"checked {CHECKED[0]} conditions, {len(FAILURES)} failures")
    sys.exit(1 if FAILURES else 0)


if __name__ == "__main__":
    main()
