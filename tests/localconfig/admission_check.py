"""Independent admission regressions for the built noko executable.

usage: admission_check.py WORK_DIR NOKO [NOKO...]

Complements check.py with disk states it does not build: extended ACLs, FIFO
and directory settings, hand-written stored values (overlap, reserved, nested,
non-canonical), NUL and non-UTF-8 bytes, stale writes leaving bytes identical,
and a secret-looking value that must be neither persisted nor echoed.
Offline, noninteractive, everything under WORK_DIR. FIFO opens are bounded by
a timeout so a blocking open fails the test instead of hanging.
"""
import json
import os
import pathlib
import subprocess
import sys

SECRET = "sk-SENTINEL-admission-secret-9876543210"
failures = []
checked = 0


def check(cond, what, detail=""):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what} {detail}")


def run(binary, home, *args, timeout=20):
    env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "ANTHROPIC_API_KEY": SECRET}
    try:
        return subprocess.run([binary, *map(str, args)], capture_output=True, text=True, timeout=timeout,
                              env=env, cwd=home)
    except subprocess.TimeoutExpired:
        return None


def report(res):
    try:
        return json.loads(res.stdout)
    except (ValueError, AttributeError):
        return None


def priv(path):
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)


def put(root, name, content, mode=0o600):
    d = root / name
    priv(d)
    f = d / "settings"
    f.write_bytes(content)
    f.chmod(mode)
    return f


def acl_add(path):
    r = subprocess.run(["/bin/chmod", "+a", "everyone allow read", str(path)], capture_output=True, text=True)
    return r.returncode == 0


def suite(binary, label, base):
    home = base / "home"
    priv(home)
    root = base / "profile root"
    priv(root)
    root = pathlib.Path(os.path.realpath(root))

    def loc(name):
        return ["--profile-dir", str(root), "--profile", name]

    def validate(name):
        res = run(binary, home, "config", "validate", *loc(name), "--output", "json")
        return res, report(res)

    # Hand-written stored files that are well-formed bytes but violate admission.
    invalid = {
        "overlap": b"format=1\nrevision=1\nrun_store=same\nartifact_root=same\n",
        "default-overlap": b"format=1\nrevision=1\nrun_store=artifacts\n",
        "reserved": b"format=1\nrevision=1\nrun_store=settings\n",
        "nested": b"format=1\nrevision=1\nrun_store=a/b\n",
        "absolute": b"format=1\nrevision=1\nartifact_root=/tmp\n",
        "dotdot": b"format=1\nrevision=1\nrun_store=..\n",
        "upper": b"format=1\nrevision=1\nrun_store=Runs\n",
        "leading-zero": b"format=1\nrevision=01\n",
        "zero": b"format=1\nrevision=0\n",
        "overflow": b"format=1\nrevision=18446744073709551616\n",
        "format2": b"format=2\nrevision=1\n",
        "no-newline": b"format=1\nrevision=1",
        "nul": b"format=1\nrevision=1\nrun_store=a\x00b\n",
        "non-utf8": b"format=1\nrevision=1\nrun_store=\xff\xfe\n",
        "space-key": b"format=1\nrevision=1\nrun_store =a\n",
        "empty-line": b"format=1\n\nrevision=1\n",
        "empty-value": b"format=1\nrevision=1\nartifact_root=\n",
        "secret-key": f"format=1\nrevision=1\nrun_store={SECRET}\n".encode(),
    }
    for name, content in invalid.items():
        put(root, name, content)
        res, doc = validate(name)
        check(res is not None and res.returncode == 1 and doc is not None and doc["reason"] == "invalid"
              and doc["data"]["valid"] is False and doc["data"]["present"] is True,
              f"{label}: hand-written {name} is invalid", repr(res))
        blob = (res.stdout + res.stderr) if res else ""
        check(SECRET not in blob and str(root) not in blob, f"{label}: {name} diagnosis leaks nothing")
        before = (root / name / "settings").read_bytes()
        res = run(binary, home, "config", "set", "run_store", "ok", *loc(name), "--expected-revision", "1")
        check(res is not None and res.returncode == 1, f"{label}: set refuses {name}", repr(res))
        check((root / name / "settings").read_bytes() == before, f"{label}: {name} left unrepaired")

    # A valid hand-written file is admitted and reported with its stored source.
    put(root, "hand", b"format=1\nrevision=5\nrun_store=my runs\n")
    res = run(binary, home, "config", "show", "--effective", *loc("hand"), "--output", "json")
    doc = report(res)
    check(res is not None and res.returncode == 0 and doc["data"]["revision"] == "5"
          and doc["data"]["stored"] == {"run_store": "my runs"}
          and doc["data"]["effective"]["run_store"]["source"] == "settings"
          and doc["data"]["effective"]["artifact_root"]["source"] == "default",
          f"{label}: hand-written file admitted with sources", repr(res))

    # Stale writers leave the file byte-identical and report exit 3.
    before = (root / "hand" / "settings").read_bytes()
    for stale in ("4", "6", "1"):
        res = run(binary, home, "config", "set", "artifact_root", "other", *loc("hand"),
                  "--expected-revision", stale, "--output", "json")
        doc = report(res)
        check(res is not None and res.returncode == 3 and doc["reason"] == "stale_revision",
              f"{label}: stale target {stale} is exit 3", repr(res))
    check((root / "hand" / "settings").read_bytes() == before, f"{label}: stale writes changed nothing")
    check(sorted(p.name for p in (root / "hand").iterdir()) == ["settings"], f"{label}: stale writes left no staging")

    # A rejected secret-looking value is neither echoed nor persisted.
    res = run(binary, home, "config", "set", "run_store", SECRET, *loc("hand"), "--expected-revision", "5",
              "--output", "json")
    check(res is not None and res.returncode == 2 and SECRET not in res.stdout + res.stderr,
          f"{label}: secret value rejected without echo", repr(res))
    check(SECRET.encode() not in (root / "hand" / "settings").read_bytes(), f"{label}: secret never persisted")

    # Settings that is not a regular file: directory and FIFO. A blocking open fails the run.
    d = root / "isdir"
    priv(d)
    priv(d / "settings")
    res, doc = validate("isdir")
    check(res is not None and res.returncode == 1 and doc["reason"] == "unsafe", f"{label}: directory settings", repr(res))
    f = root / "isfifo"
    priv(f)
    os.mkfifo(f / "settings", 0o600)
    res, doc = validate("isfifo")
    check(res is not None, f"{label}: FIFO settings does not block")
    check(res is not None and res.returncode == 1 and doc["reason"] == "unsafe", f"{label}: FIFO settings unsafe", repr(res))
    res = run(binary, home, "doctor", *loc("isfifo"), "--output", "json")
    check(res is not None and res.returncode == 1, f"{label}: doctor on FIFO settings terminates unready")

    # Extended ACLs on settings, profile and run store are refused (skipped loudly if chmod +a is unavailable).
    put(root, "acl-file", b"format=1\nrevision=1\n")
    if acl_add(root / "acl-file" / "settings"):
        res, doc = validate("acl-file")
        check(res is not None and res.returncode == 1 and doc["reason"] == "unsafe", f"{label}: ACL on settings", repr(res))
    else:
        print(f"SKIP: {label}: chmod +a unavailable for settings")
    put(root, "acl-dir", b"format=1\nrevision=1\n")
    if acl_add(root / "acl-dir"):
        res, doc = validate("acl-dir")
        check(res is not None and res.returncode == 1 and doc["reason"] == "unsafe", f"{label}: ACL on profile", repr(res))
    else:
        print(f"SKIP: {label}: chmod +a unavailable for profile")
    put(root, "acl-store", b"format=1\nrevision=1\n")
    store = root / "acl-store" / "runs"
    priv(store)
    if acl_add(store):
        res = run(binary, home, "doctor", *loc("acl-store"), "--output", "json")
        doc = report(res)
        status = {c["id"]: c["status"] for c in doc["data"]["checks"]} if doc else {}
        check(res is not None and res.returncode == 1 and status.get("run_store") == "unsafe",
              f"{label}: ACL on run store is unsafe", str(status))
    else:
        print(f"SKIP: {label}: chmod +a unavailable for run store")

    # The run store must be a direct private directory: a regular file in its place is unsafe, not ready.
    put(root, "filestore", b"format=1\nrevision=1\n")
    (root / "filestore" / "runs").write_bytes(b"x")
    res = run(binary, home, "doctor", *loc("filestore"), "--output", "json")
    doc = report(res)
    status = {c["id"]: c["status"] for c in doc["data"]["checks"]} if doc else {}
    check(res is not None and res.returncode == 1 and status.get("run_store") in ("unsafe", "invalid"),
          f"{label}: file in place of run store is not ready", str(status))


def main():
    work = pathlib.Path(sys.argv[1]).resolve()
    work.mkdir(mode=0o700, exist_ok=True)
    for i, binary in enumerate(sys.argv[2:]):
        base = work / f"admission{i}"
        base.mkdir(mode=0o700)
        suite(str(pathlib.Path(binary).resolve()), f"build{i}", base)
    print(f"checked={checked} failures={len(failures)}")
    sys.exit(1 if failures else 0)


main()
