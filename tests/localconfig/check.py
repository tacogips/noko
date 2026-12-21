"""Drive the built noko executable through the local profile commands.

usage: check.py WORK_DIR NOKO [NOKO...]

Every binary (checked and optimized builds) runs offline with a synthetic
private HOME, spaced paths and ambient traps. Nothing outside WORK_DIR is
read or written. A failure prints the evidence and exits 1.
"""
import hashlib
import json
import os
import pathlib
import subprocess
import sys

SECRET = "sk-SENTINEL-localconfig-secret-0123456789"
failures = []
checked = 0


def check(cond, what, detail=""):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what} {detail}")


def tree_digest(root):
    h = hashlib.sha256()
    for p in sorted(pathlib.Path(root).rglob("*")):
        h.update(str(p.relative_to(root)).encode())
        if p.is_file() and not p.is_symlink():
            h.update(p.read_bytes())
        h.update(oct(p.lstat().st_mode).encode())
    return h.hexdigest()


class Env:
    def __init__(self, work, binary, label):
        self.bin = binary
        self.base = pathlib.Path(work) / label
        self.base.mkdir(mode=0o700)
        self.home = self.base / "home dir"
        self.home.mkdir(mode=0o700)
        self.traps = self.base / "trap bin"
        self.traps.mkdir()
        self.trap_log = self.base / "trap.log"
        for tool in ("docker", "podman", "sandbox-exec", "container", "sh-trap"):
            t = self.traps / tool
            t.write_text(f"#!/bin/sh\necho {tool} >> '{self.trap_log}'\n")
            t.chmod(0o755)
        self.root = self.base / "zone cfg"
        self.root.mkdir(mode=0o700)
        os.chmod(self.root, 0o700)
        self.root = pathlib.Path(os.path.realpath(self.root))
        self.env = {
            "PATH": f"{self.traps}:/usr/bin:/bin",
            "HOME": str(self.home),
            "XDG_CONFIG_HOME": str(self.home / "xdg"),
            "NOKO_PROFILE": "ambient",
            "NOKO_PROFILE_DIR": str(self.home / "ambient"),
            "NOKO_CONFIG": str(self.home / "ambient" / "settings"),
            "ANTHROPIC_API_KEY": SECRET,
            "OPENAI_API_KEY": SECRET,
            "http_proxy": "http://127.0.0.1:9",
            "https_proxy": "http://127.0.0.1:9",
        }
        self.home_before = tree_digest(self.home)

    def run(self, *args, cwd=None, timeout=60):
        return subprocess.run([self.bin, *map(str, args)], capture_output=True, text=True,
                              timeout=timeout, env=self.env, cwd=cwd or self.base)

    def spawn(self, *args):
        return subprocess.Popen([self.bin, *map(str, args)], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, env=self.env, cwd=self.base)

    def loc(self, name="dev", root=None):
        return ["--profile-dir", str(root or self.root), "--profile", name]


def jsonl(res):
    """One ordered JSON object on stdout; returns (pairs, mapping)."""
    out = res.stdout
    if not out.endswith("\n") or out.count("\n") != 1:
        return None, None
    try:
        pairs = json.loads(out, object_pairs_hook=list)
        return pairs, json.loads(out)
    except ValueError:
        return None, None


def expect_report(e, label, res, code, op, reason, ok):
    pairs, doc = jsonl(res)
    good = (res.returncode == code and pairs is not None and [k for k, _ in pairs] ==
            ["schema", "operation", "ok", "reason", "data"] and doc["schema"] == 1
            and doc["operation"] == op and doc["ok"] is ok and doc["reason"] == reason)
    check(good, f"{label}: ordered JSON report {op}/{reason}/{code}",
          f"rc={res.returncode} out={res.stdout!r} err={res.stderr!r}")
    return doc or {"data": {}, "reason": "", "ok": None}


def mkpriv(path):
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)


def no_leaks(e, label, res, allow_paths=False):
    blob = res.stdout + res.stderr
    check(SECRET not in blob, f"{label}: no secret sentinel")
    check(str(e.home) not in blob and "ambient" not in blob, f"{label}: no ambient paths")
    if not allow_paths:
        check(str(e.root) not in blob and "zone cfg" not in blob, f"{label}: no selected path leak")


def literal_fanout(items):
    return {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "copy", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "copy"},
                      {"id": "end", "nodeId": "copy"}],
            "transitions": [{"fromStepId": "start", "target": {
                "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                "fanoutDecl": {"items": items, "concurrency": 2}}}]}


def run_suite(e, label):
    # ---- help and version are offline and need no locator ----
    v = e.run("version")
    check(v.returncode == 0 and v.stdout == e.run("--version").stdout and v.stdout.startswith("noko ")
          and v.stdout.endswith(" (odin)\n") and not v.stderr, f"{label}: version text equals --version", repr(v))
    vj = expect_report(e, label, e.run("version", "--output", "json"), 0, "version", "ok", True)
    check(vj["data"]["version"] in v.stdout, f"{label}: version json uses the same constant")
    for group in ("config", "environment", "doctor", "version"):
        h = e.run(group, "--help", cwd=e.base)
        check(h.returncode == 0 and h.stdout.startswith("usage: noko ") and not h.stderr,
              f"{label}: {group} --help offline", repr(h))
    check(e.run("config", "show", "--help").returncode == 0, f"{label}: subcommand help exact")
    check(e.run("config", "show", "--help", "--profile", "x").returncode == 2, f"{label}: help is exact")

    # ---- path never opens ----
    p = e.run("config", "path", *e.loc())
    expect_report(e, label, e.run("config", "path", *e.loc(), "--output", "json"), 0, "config.path", "ok", True)
    check(p.returncode == 0 and p.stdout == f"{e.root}/dev/settings\n", f"{label}: path text", repr(p))
    check(not (e.root / "dev").exists(), f"{label}: path creates nothing")

    # ---- usage and locator rejections, before any I/O ----
    rejected = [
        ("missing profile-dir", ["config", "path", "--profile", "dev"]),
        ("missing profile", ["config", "path", "--profile-dir", str(e.root)]),
        ("duplicate profile", ["config", "path", *e.loc(), "--profile", "dev"]),
        ("duplicate root", ["config", "path", *e.loc(), "--profile-dir", str(e.root)]),
        ("duplicate output", ["config", "path", *e.loc(), "--output", "text", "--output", "json"]),
        ("bad output", ["config", "path", *e.loc(), "--output", "yaml"]),
        ("force", ["config", "init", *e.loc(), "--force"]),
        ("store override", ["environment", "status", *e.loc(), "--store", "/x"]),
        ("server", ["environment", "status", *e.loc(), "--server", "x"]),
        ("instance", ["environment", "reload", *e.loc(), "--instance", "x"]),
        ("extra positional", ["config", "show", *e.loc(), "extra"]),
        ("unknown sub", ["config", "wipe", *e.loc()]),
        ("terminator", ["config", "show", *e.loc(), "--"]),
        ("set no expected", ["config", "set", "run_store", "alpha", *e.loc()]),
        ("set missing value", ["config", "set", "run_store", *e.loc(), "--expected-revision", "1"]),
        ("effective on init", ["config", "init", *e.loc(), "--effective"]),
        ("session no id", ["environment", "session", *e.loc()]),
        ("no sub", ["config"]),
    ]
    for what, argv in rejected:
        r = e.run(*argv)
        check(r.returncode == 2 and r.stdout == "" and "usage" in r.stderr,
              f"{label}: usage rejection {what}", repr(r))
        no_leaks(e, f"{label}: {what}", r)
    locator_bad = [
        ("relative root", ["config", "path", "--profile-dir", "relative/dir", "--profile", "dev"]),
        ("dot component", ["config", "path", "--profile-dir", f"{e.root}/./x", "--profile", "dev"]),
        ("dotdot component", ["config", "path", "--profile-dir", f"{e.root}/../x", "--profile", "dev"]),
        ("trailing slash", ["config", "path", "--profile-dir", f"{e.root}/", "--profile", "dev"]),
        ("double slash", ["config", "path", "--profile-dir", f"{e.root}//x", "--profile", "dev"]),
        ("root only", ["config", "path", "--profile-dir", "/", "--profile", "dev"]),
        ("control byte", ["config", "path", "--profile-dir", f"{e.root}/a\x01b", "--profile", "dev"]),
        ("empty root", ["config", "path", "--profile-dir", "", "--profile", "dev"]),
        ("uppercase profile", ["config", "path", *e.loc("Dev")]),
        ("dotted profile", ["config", "path", *e.loc("a.b")]),
        ("empty profile", ["config", "path", *e.loc("")]),
        ("long profile", ["config", "path", *e.loc("a" * 33)]),
        ("traversal profile", ["config", "path", *e.loc("../x")]),
        ("too long path", ["config", "path", "--profile-dir", "/" + "/".join(["a" * 200] * 5), "--profile", "dev"]),
    ]
    for what, argv in locator_bad:
        r = e.run(*argv)
        check(r.returncode == 2, f"{label}: locator rejection {what}", repr(r))
        r = e.run(*argv, "--output", "json")
        pairs, doc = jsonl(r)
        check(r.returncode == 2 and doc is not None and doc["ok"] is False
              and doc["reason"] in ("bad_locator", "bad_profile"), f"{label}: json locator rejection {what}", repr(r))
        check(str(e.root) not in r.stdout + r.stderr and "relative/dir" not in r.stdout + r.stderr,
              f"{label}: rejected input not echoed {what}", repr(r))
    check(not any(e.root.iterdir()), f"{label}: rejections touched nothing")

    # ---- missing: read, validate and doctor diagnose without creating ----
    for sub in (["show"], ["show", "--effective"]):
        r = e.run("config", *sub, *e.loc())
        check(r.returncode == 1 and r.stdout == "", f"{label}: show of missing profile", repr(r))
    val = expect_report(e, label, e.run("config", "validate", *e.loc(), "--output", "json"), 1,
                        "config.validate", "missing", False)
    check(val["data"] == {"present": False, "valid": False, "revision": None}, f"{label}: validate missing data")
    r = e.run("config", "set", "run_store", "alpha", *e.loc(), "--expected-revision", "1")
    check(r.returncode == 1, f"{label}: set on missing profile fails, no create", repr(r))
    r = e.run("environment", "status", *e.loc(), "--output", "json")
    expect_report(e, label, r, 1, "environment.status", "missing", False)
    doc = expect_report(e, label, e.run("doctor", *e.loc(), "--output", "json"), 1, "doctor", "not_ready", False)
    ids = [c["id"] for c in doc["data"]["checks"]]
    check(ids == ["profile_root", "profile", "settings", "run_store", "artifact_root", "platform",
                  "sandbox_tool", "container_tool"], f"{label}: doctor check order", str(ids))
    st = {c["id"]: c["status"] for c in doc["data"]["checks"]}
    check(st["profile_root"] == "ready" and st["profile"] == "missing" and st["settings"] == "unchecked"
          and st["run_store"] == "unchecked" and st["platform"] == "ready", f"{label}: doctor missing", str(st))
    check(not (e.root / "dev").exists(), f"{label}: read-only diagnosis created nothing")
    check(e.run("doctor", *e.loc(), "--output", "json").stdout == e.run("doctor", *e.loc(), "--output", "json").stdout,
          f"{label}: deterministic doctor")

    # ---- init, exclusive and private ----
    r = e.run("config", "init", *e.loc(), "--output", "json")
    expect_report(e, label, r, 0, "config.init", "ok", True)
    no_leaks(e, f"{label}: init", r)
    prof = e.root / "dev"
    check(oct(prof.stat().st_mode & 0o7777) == "0o700" and oct((prof / "settings").stat().st_mode & 0o7777) == "0o600",
          f"{label}: private profile and settings modes")
    check((prof / "settings").read_text() == "format=1\nrevision=1\n", f"{label}: revision 1 settings")
    r = e.run("config", "init", *e.loc(), "--output", "json")
    expect_report(e, label, r, 3, "config.init", "exists", False)
    check((prof / "settings").read_text() == "format=1\nrevision=1\n", f"{label}: init never replaces")
    # Retry in an already private directory with no settings is allowed.
    mkpriv(e.root / "retry")
    check(e.run("config", "init", *e.loc("retry")).returncode == 0, f"{label}: init retry in private directory")

    # ---- show / effective / validate ----
    show = expect_report(e, label, e.run("config", "show", *e.loc(), "--output", "json"), 0, "config.show", "ok", True)
    check(show["data"] == {"profile": "dev", "revision": "1", "stored": {}}, f"{label}: show data", str(show))
    eff = expect_report(e, label, e.run("config", "show", "--effective", *e.loc(), "--output", "json"), 0,
                        "config.show", "ok", True)
    check(eff["data"]["effective"]["run_store"] == {"value": "runs", "source": "default",
                                                    "path": f"{e.root}/dev/runs"}, f"{label}: effective run store")
    check(list(eff["data"]["effective"]) == ["run_store", "artifact_root"], f"{label}: effective order")
    val = expect_report(e, label, e.run("config", "validate", *e.loc(), "--output", "json"), 0,
                        "config.validate", "ok", True)
    check(val["data"] == {"present": True, "valid": True, "revision": "1"}, f"{label}: validate ok")
    check(e.run("config", "validate", *e.loc()).stdout == "present: yes\nvalid: yes\nreason: ok\n",
          f"{label}: validate text")

    # ---- set: expected revision, preservation, rejection ----
    r = e.run("config", "set", "run_store", "alpha store", *e.loc(), "--expected-revision", "1", "--output", "json")
    doc = expect_report(e, label, r, 0, "config.set", "ok", True)
    check(doc["data"] == {"key": "run_store", "revision": "2"}, f"{label}: set data")
    r = e.run("config", "set", "artifact_root", "beta", *e.loc(), "--expected-revision", "1", "--output", "json")
    expect_report(e, label, r, 3, "config.set", "stale_revision", False)
    r = e.run("config", "set", "artifact_root", "beta", *e.loc(), "--expected-revision", "2")
    check(r.returncode == 0 and r.stdout == "updated artifact_root; revision 3\n", f"{label}: set artifact", repr(r))
    check((prof / "settings").read_text() == "format=1\nrevision=3\nrun_store=alpha store\nartifact_root=beta\n",
          f"{label}: set preserves the rest in canonical form")
    for what, argv, code in [
        ("unknown key", ["set", "colour", "red"], 2),
        ("path value", ["set", "run_store", "../x"], 2),
        ("absolute value", ["set", "run_store", "/etc"], 2),
        ("upper value", ["set", "run_store", "Alpha"], 2),
        ("settings leaf", ["set", "run_store", "settings"], 2),
        ("long value", ["set", "run_store", "a" * 33], 2),
        ("overlap", ["set", "run_store", "beta"], 2),
    ]:
        extra = ["--expected-revision", "3"]
        r = e.run("config", *argv, *e.loc(), *extra, "--output", "json")
        pairs, doc = jsonl(r)
        check(r.returncode == code and doc is not None and doc["ok"] is False, f"{label}: set rejects {what}", repr(r))
    for bad in ("0", "03", "-1", "+1", "1.0", "x", "", "18446744073709551616"):
        r = e.run("config", "set", "run_store", "alpha", *e.loc(), "--expected-revision", bad)
        check(r.returncode == 2, f"{label}: invalid target revision {bad!r}", repr(r))
    check((prof / "settings").read_text().startswith("format=1\nrevision=3\n"), f"{label}: rejections wrote nothing")
    check(sorted(x.name for x in prof.iterdir()) == ["settings"], f"{label}: no staging debris")
    # Exhausted revision.
    mkpriv(e.root / "top")
    top = e.root / "top" / "settings"
    top.write_text("format=1\nrevision=18446744073709551615\n")
    top.chmod(0o600)
    r = e.run("config", "set", "run_store", "alpha", *e.loc("top"), "--expected-revision", "18446744073709551615",
              "--output", "json")
    expect_report(e, label, r, 1, "config.set", "revision_exhausted", False)

    # ---- unsafe and malformed inputs ----
    def broken(name, content=None, mode=0o600, link=None):
        d = e.root / name
        mkpriv(d)
        s = d / "settings"
        if link:
            s.symlink_to(link)
        elif content is not None:
            s.write_bytes(content)
            s.chmod(mode)
        return name

    cases = [
        ("mode644", dict(content=b"format=1\nrevision=1\n", mode=0o644), "unsafe"),
        ("garbage", dict(content=b"nonsense\n"), "invalid"),
        ("unknown", dict(content=b"format=1\nrevision=1\ntoken=x\n"), "invalid"),
        ("secret", dict(content=f"format=1\nrevision=1\napi_key={SECRET}\n".encode()), "invalid"),
        ("dup", dict(content=b"format=1\nrevision=1\nrevision=2\n"), "invalid"),
        ("crlf", dict(content=b"format=1\r\nrevision=1\r\n"), "invalid"),
        ("big", dict(content=b"format=1\nrevision=1\n" + b"#" * 4100), "invalid"),
        ("empty", dict(content=b""), "invalid"),
        ("symlink", dict(link="../dev/settings"), "unsafe"),
    ]
    for name, kw, reason in cases:
        broken(name, **kw)
        for argv, op in ([["config", "show"], "config.show"], [["config", "validate"], "config.validate"],
                         [["environment", "status"], "environment.status"]):
            r = e.run(*argv, *e.loc(name), "--output", "json")
            expect_report(e, label, r, 1, op, reason, False)
            no_leaks(e, f"{label}: {name}", r)
        r = e.run("config", "set", "run_store", "alpha", *e.loc(name), "--expected-revision", "1")
        check(r.returncode == 1, f"{label}: set refuses {name}", repr(r))
        r = e.run("doctor", *e.loc(name), "--output", "json")
        d = expect_report(e, label, r, 1, "doctor", "not_ready", False)
        status = {c["id"]: c["status"] for c in d["data"]["checks"]}
        check(status["settings"] == reason and status["run_store"] == "unchecked", f"{label}: doctor {name}", str(status))
        no_leaks(e, f"{label}: doctor {name}", r)
    check((e.root / "garbage" / "settings").read_bytes() == b"nonsense\n", f"{label}: diagnosis never repairs")
    hard = e.root / "hard"
    mkpriv(hard)
    (hard / "settings").write_text("format=1\nrevision=1\n")
    (hard / "settings").chmod(0o600)
    os.link(hard / "settings", hard / "alias")
    expect_report(e, label, e.run("config", "validate", *e.loc("hard"), "--output", "json"), 1,
                  "config.validate", "unsafe", False)
    os.symlink(prof, e.root / "linkdir")
    expect_report(e, label, e.run("config", "validate", *e.loc("linkdir"), "--output", "json"), 1,
                  "config.validate", "unsafe", False)
    os.chmod(prof, 0o755)
    expect_report(e, label, e.run("config", "validate", *e.loc(), "--output", "json"), 1,
                  "config.validate", "unsafe", False)
    os.chmod(prof, 0o700)
    loose = e.base / "loose root"
    loose.mkdir(mode=0o755)
    os.chmod(loose, 0o755)
    expect_report(e, label, e.run("config", "validate", *e.loc(root=loose), "--output", "json"), 1,
                  "config.validate", "unsafe", False)
    ghost = e.base / "no such root"
    expect_report(e, label, e.run("config", "validate", *e.loc(root=ghost), "--output", "json"), 1,
                  "config.validate", "missing", False)
    check(not ghost.exists(), f"{label}: absent root never created")
    os.symlink(e.root, e.base / "root link")
    expect_report(e, label, e.run("config", "validate", *e.loc(root=e.base / "root link"), "--output", "json"), 1,
                  "config.validate", "unsafe", False)

    # ---- doctor readiness: missing, ready, unsafe ----
    d = expect_report(e, label, e.run("doctor", *e.loc(), "--output", "json"), 1, "doctor", "not_ready", False)
    status = {c["id"]: c["status"] for c in d["data"]["checks"]}
    check(status["settings"] == "ready" and status["run_store"] == "missing", f"{label}: doctor store missing", str(status))
    advice = {c["id"]: c["advice"] for c in d["data"]["checks"]}
    check("0700" in advice["run_store"] and "does not provision" in advice["run_store"], f"{label}: actionable advice")
    store = prof / "alpha store"
    mkpriv(store)
    r = e.run("doctor", *e.loc(), "--output", "json")
    d = expect_report(e, label, r, 0, "doctor", "ok", True)
    status = {c["id"]: c["status"] for c in d["data"]["checks"]}
    check(status["run_store"] == "ready" and status["artifact_root"] == "missing" and d["data"]["ready"] is True
          and d["data"]["scope"] == "local", f"{label}: doctor ready", str(status))
    no_leaks(e, f"{label}: doctor ready", r)
    text = e.run("doctor", *e.loc())
    check(text.returncode == 0 and text.stdout.startswith("doctor: ready\n") and "profile_root: ready - " in text.stdout
          and not text.stderr, f"{label}: doctor text", repr(text))
    os.chmod(store, 0o755)
    r = e.run("doctor", *e.loc(), "--output", "json")
    d = expect_report(e, label, r, 1, "doctor", "not_ready", False)
    check({c["id"]: c["status"] for c in d["data"]["checks"]}["run_store"] == "unsafe", f"{label}: doctor unsafe store")
    t = e.run("doctor", *e.loc())
    check(t.returncode == 1 and "doctor: not ready" in t.stdout and "not ready" in t.stderr, f"{label}: doctor text failure")
    os.chmod(store, 0o700)
    store.rmdir()
    os.symlink(e.root / "retry", store)
    d = expect_report(e, label, e.run("doctor", *e.loc(), "--output", "json"), 1, "doctor", "not_ready", False)
    check({c["id"]: c["status"] for c in d["data"]["checks"]}["run_store"] == "unsafe", f"{label}: linked store unsafe")
    store.unlink()
    mkpriv(store)
    check(not e.trap_log.exists(), f"{label}: no tool was executed")

    # ---- environment, and the real read-only session path on fixtures ----
    r = e.run("environment", "status", *e.loc(), "--output", "json")
    doc = expect_report(e, label, r, 0, "environment.status", "ok", True)
    check(doc["data"]["scope"] == "local" and doc["data"]["live"] is False and doc["data"]["revision"] == "3"
          and doc["data"]["run_store"] == {"value": "alpha store", "source": "settings"}, f"{label}: status data", str(doc))
    no_leaks(e, f"{label}: status", r)
    doc = expect_report(e, label, e.run("environment", "reload", *e.loc(), "--output", "json"), 0,
                        "environment.reload", "ok", True)
    check(doc["data"]["reloaded"] is True, f"{label}: reload reports reread")
    t = e.run("environment", "status", *e.loc())
    check(t.returncode == 0 and "scope: local" in t.stdout and "revision: 3\n" in t.stdout and not t.stderr,
          f"{label}: status text is local scope", repr(t))

    run_ids = {}
    for name, items in (("dev", ["left", "right"]), ("qa", ["one", "two", "three"])):
        if name == "qa":
            check(e.run("config", "init", *e.loc("qa")).returncode == 0, f"{label}: init qa")
            check(e.run("config", "set", "run_store", "qa store", *e.loc("qa"), "--expected-revision", "1").returncode == 0,
                  f"{label}: set qa store")
            mkpriv(e.root / "qa" / "qa store")
        wf = e.base / f"{name} wf.json"
        wf.write_text(json.dumps(literal_fanout(items)))
        store_dir = e.root / name / ("alpha store" if name == "dev" else "qa store")
        r = e.run("workflow", "run", "--store", store_dir, "--run-id", "7", wf)
        check(r.returncode == 0, f"{label}: fixture run {name}", repr(r))
        run_ids[name] = store_dir
    before = {n: tree_digest(p) for n, p in run_ids.items()}
    direct = {n: e.run("session", "status", "7", "--store", p) for n, p in run_ids.items()}
    for n in ("dev", "qa"):
        via = e.run("environment", "session", "7", *e.loc(n))
        check(via.returncode == 0 and via.stdout == direct[n].stdout and via.stderr == "",
              f"{label}: environment session equals native receipt for {n}", repr(via))
        viaj = e.run("environment", "session", "7", *e.loc(n), "--output", "json")
        directj = e.run("session", "status", "7", "--store", run_ids[n], "--output", "json")
        check(viaj.returncode == 0 and viaj.stdout == directj.stdout, f"{label}: native json forwarded for {n}")
    check(direct["dev"].stdout != direct["qa"].stdout, f"{label}: the two stores differ")
    check(e.run("environment", "session", "7", *e.loc("dev")).stdout != e.run("environment", "session", "7", *e.loc("qa")).stdout,
          f"{label}: profile selection changes the result")
    r = e.run("environment", "session", "8", *e.loc("dev"))
    check(r.returncode == 1 and r.stdout == "" and "unavailable" in r.stderr, f"{label}: native error preserved", repr(r))
    r = e.run("environment", "session", "07", *e.loc("dev"), "--output", "json")
    pairs, doc = jsonl(r)
    check(r.returncode == 2 and doc and doc["reason"] == "bad_run_id", f"{label}: non-canonical id rejected", repr(r))
    # Switching the configured store changes what the same action reads.
    other = e.root / "qa" / "qa other"
    mkpriv(other)
    wf3 = e.base / "qa other wf.json"
    wf3.write_text(json.dumps(literal_fanout(["only", "pair"])))
    third = e.run("workflow", "run", "--store", other, "--run-id", "7", wf3)
    check(third.returncode == 0, f"{label}: third fixture run", repr(third))
    prior = e.run("environment", "session", "7", *e.loc("qa")).stdout
    sw = e.run("config", "set", "run_store", "qa other", *e.loc("qa"), "--expected-revision", "2")
    check(sw.returncode == 0, f"{label}: switch qa store", repr(sw))
    switched = e.run("environment", "session", "7", *e.loc("qa"))
    check(switched.returncode == 0 and switched.stdout != prior and prior == direct["qa"].stdout
          and switched.stdout == e.run("session", "status", "7", "--store", other).stdout,
          f"{label}: switching stores changes the receipt", repr(switched))
    after = {n: tree_digest(p) for n, p in run_ids.items()}
    check(before == after, f"{label}: session reads leave fixtures unchanged")

    # ---- races: init and same-revision setters ----
    for attempt in range(3):
        name = f"race{attempt}"
        procs = [e.spawn("config", "init", *e.loc(name)) for _ in range(2)]
        codes = sorted(p.wait(timeout=60) for p in procs)
        for p in procs:
            p.stdout.close()
            p.stderr.close()
        check(codes == [0, 3], f"{label}: two init processes, one winner", str(codes))
        check((e.root / name / "settings").read_text() == "format=1\nrevision=1\n", f"{label}: whole init winner")
        procs = [e.spawn("config", "set", "run_store", leaf, *e.loc(name), "--expected-revision", "1")
                 for leaf in ("one", "two")]
        codes = sorted(p.wait(timeout=60) for p in procs)
        for p in procs:
            p.stdout.close()
            p.stderr.close()
        check(codes == [0, 3], f"{label}: two same-revision setters, one winner", str(codes))
        text = (e.root / name / "settings").read_text()
        check(text in ("format=1\nrevision=2\nrun_store=one\n", "format=1\nrevision=2\nrun_store=two\n"),
              f"{label}: reopen sees one whole winner", repr(text))
        check(sorted(x.name for x in (e.root / name).iterdir()) == ["settings"], f"{label}: race leaves no debris")

    # ---- ambient traps, tools and home ----
    check(not e.trap_log.exists(), f"{label}: still no tool invocation")
    check(tree_digest(e.home) == e.home_before, f"{label}: synthetic HOME untouched")
    check(not (e.base / "xdg").exists() and not (e.home / "ambient").exists(), f"{label}: ambient locations unused")


def main():
    work = pathlib.Path(sys.argv[1]).resolve()
    work.mkdir(mode=0o700, exist_ok=True)
    for i, binary in enumerate(sys.argv[2:]):
        label = f"build{i}"
        e = Env(work, str(pathlib.Path(binary).resolve()), label)
        run_suite(e, label)
    print(f"checked={checked} failures={len(failures)}")
    sys.exit(1 if failures else 0)


main()
