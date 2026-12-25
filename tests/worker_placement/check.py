#!/usr/bin/env python3
"""Real process acceptance for bounded offline worker placement.

usage: check.py ABS_DEBUG_NOKO ABS_SPEED_NOKO

Design: docs/migration/noko-worker-placement.md. Runs the actual debug and
-o:speed noko executables through `noko worker`. Workers are real child
processes of the same executable. There is no network, provider, credential
or user data. Every batch lives in a private directory under the run scratch.

Checks per executable
  admission   no --allow-native, a bare `__child`, an unknown option and a
              non-fresh root are rejected with exit 2 and a stable reason
  classify    eight document headers give ordered receipts in input order,
              at most two children at once, empty child environment, only
              descriptors 0 to 5, the fixed limits, and charges equal to
              the number of accepted attempts
  inspect     read-only: the root bytes are identical before and after, a
              missing store and a damaged store are rejected, and the output
              never contains a private path or raw input
  cancel      a durable request on a finished batch is recorded and repeats
  recovery    a controller and its children are killed during a run, then
              `resume` converges with one receipt per job and no refund
  link        the binary embeds Hako's pinned SQLite

A failed check is printed and the script exits 1. A pass claims only what is
listed here.
"""
import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ARGS = sys.argv[1:]
if len(ARGS) != 2 or not any(ARGS) or not all(os.path.isabs(a) for a in ARGS if a):
    sys.exit("usage: check.py ABS_DEBUG_NOKO ABS_SPEED_NOKO")
BINS = check_modes.given({"debug": ARGS[0], "speed": ARGS[1]})
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "odin" / "catalog"))
from odin_paths import build_dir  # noqa: E402

WORK = Path(os.path.realpath(tempfile.mkdtemp(prefix="worker-placement-", dir=build_dir(ROOT))))
ENV = {"PATH": "/usr/bin:/bin"}
FORMATS = {"Unknown", "Csv", "Text", "Markdown", "Rtf", "Pdf", "Epub"}

failures = []
checked = 0
live = []


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL {what}", flush=True)


def headers():
    """Eight items whose names put the input order beyond doubt."""
    samples = [
        ("a-pdf", b"%PDF-1.7\n1 0 obj\n<< >>\nendobj\n"),
        ("b-rtf", b"{\\rtf1\\ansi hello}"),
        ("c-text", b"plain words in a plain file\n"),
        ("d-pdf", b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n"),
        ("e-rtf", b"{\\rtf1\\ansi\\deff0 {\\fonttbl}}"),
        ("f-text", b"another line of text\nand a second line\n"),
        ("g-csv", b"id,name\n1,ada\n2,bob\n"),
        ("h-md", b"# Title\n\nSome *markdown* body.\n"),
    ]
    return samples


def stdin_for(samples):
    return json.dumps([{"name": n, "head": base64.b64encode(h).decode()} for n, h in samples]).encode()


def run(exe, args, data=b"", timeout=120):
    proc = subprocess.run([exe, "worker", *args], input=data, capture_output=True, env=ENV, cwd=WORK, timeout=timeout)
    return proc.returncode, proc.stdout, proc.stderr


def parse(out):
    lines = out.decode("utf-8", "replace").splitlines()
    if len(lines) != 1:
        return None
    try:
        return json.loads(lines[0])
    except ValueError:
        return None


def private_root(name):
    path = WORK / name
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def tree_digest(root):
    h = hashlib.sha256()
    for path in sorted(Path(root).rglob("*")):
        h.update(str(path.relative_to(root)).encode())
        if path.is_file():
            h.update(path.read_bytes())
    return h.hexdigest()


def expect_reject(exe, label, args, reason, data=b""):
    code, out, err = run(exe, args, data)
    doc = parse(out)
    check(code == 2 and doc is not None and doc.get("outcome") == "rejected" and doc.get("reason") == reason,
          f"{label}: exit {code} {out[:200]!r} wanted rejected {reason}")
    check(err == b"", f"{label}: standard error must stay empty")
    return doc


def stage_admission(mode, exe):
    root = private_root(f"{mode}-admit")
    samples = headers()
    expect_reject(exe, f"{mode} no native grant", ["classify", "--root", str(root)], "missing-native-authorization", stdin_for(samples))
    check(not any(root.iterdir()), f"{mode} a denied admission must leave the root empty")
    expect_reject(exe, f"{mode} repeated root", ["classify", "--root", str(root), "--root", str(root), "--allow-native"], "usage")
    expect_reject(exe, f"{mode} unknown option", ["classify", "--root", str(root), "--allow-native", "--fast"], "usage")
    expect_reject(exe, f"{mode} relative root", ["classify", "--root", "relative", "--allow-native"], "root-not-private", stdin_for(samples))
    expect_reject(exe, f"{mode} bad json", ["classify", "--root", str(root), "--allow-native"], "input is not one closed JSON array", b"not json")
    expect_reject(exe, f"{mode} unknown command", ["frobnicate"], "usage")
    open_root = private_root(f"{mode}-open")
    wide = WORK / f"{mode}-wide"
    wide.mkdir(mode=0o755)
    os.chmod(wide, 0o755)
    expect_reject(exe, f"{mode} root not private", ["classify", "--root", str(wide), "--allow-native"], "root-not-private", stdin_for(samples))
    (open_root / "stray").write_bytes(b"x")
    expect_reject(exe, f"{mode} root not fresh", ["classify", "--root", str(open_root), "--allow-native"], "root-not-fresh", stdin_for(samples))
    # The private entry never runs outside a controller.
    proc = subprocess.run([exe, "worker", "__child"], input=b"", capture_output=True, env=ENV, cwd=WORK, timeout=60)
    check(proc.returncode != 0, f"{mode} a bare __child must fail")
    check(b"__child" not in subprocess.run([exe, "worker", "--help"], capture_output=True, env=ENV, timeout=60).stdout,
          f"{mode} help must not list the private entry")


def stage_classify(mode, exe):
    root = private_root(f"{mode}-batch")
    samples = headers()
    code, out, err = run(exe, ["classify", "--root", str(root), "--allow-native"], stdin_for(samples))
    doc = parse(out)
    check(code == 0 and doc is not None, f"{mode} classify exit {code}: {out[:300]!r} {err[:200]!r}")
    if doc is None:
        return None
    check(doc["v"] == 1 and doc["op"] == "classify" and doc["outcome"] == "complete", f"{mode} classify outcome {doc.get('outcome')}")
    jobs = doc["jobs"]
    if doc.get("outcome") != "complete" or not all("format" in j for j in jobs):
        print(f"{mode} batch did not complete: reason {doc.get('reason')!r} {json.dumps(doc)[:1500]}", flush=True)
        return None
    check([j["name"] for j in jobs] == [n for n, _ in samples], f"{mode} jobs are not in input order")
    check(all(j["state"] == "done" and j["format"] in FORMATS and len(j["sha256"]) == 64 for j in jobs), f"{mode} every job needs a done receipt")
    wanted = {"a-pdf": "Pdf", "d-pdf": "Pdf", "b-rtf": "Rtf", "e-rtf": "Rtf"}
    check(all(j["format"] == wanted[j["name"]] for j in jobs if j["name"] in wanted), f"{mode} detected formats differ from the headers")
    check(all(j["attempts"] >= 1 and j["charged"] >= 1 and j["charged"] <= j["attempts"] for j in jobs), f"{mode} charges outside attempts")
    check(doc["charges"] == sum(j["charged"] for j in jobs) and doc["launches"] == sum(j["attempts"] for j in jobs), f"{mode} totals differ from the jobs")
    check(doc["pending"] == {"stop": 0, "ack": 0}, f"{mode} deliveries still pending {doc['pending']}")
    check(1 <= doc["peak_children"] <= 2, f"{mode} peak children {doc['peak_children']}")
    check(doc["peak_children"] == 2, f"{mode} two children were never live together")
    kids = doc["children"]
    check(len(kids) >= len(samples), f"{mode} evidence for {len(kids)} children")
    check(len({k["pid"] for k in kids}) == len(kids), f"{mode} child pids are not distinct")
    check(all(k["pid"] > 1 for k in kids), f"{mode} child pids")
    parents = {k["ppid"] for k in kids}
    check(len(parents) == 1 and not parents & {k["pid"] for k in kids} and 1 not in parents,
          f"{mode} every child must report the one controller as parent {parents}")
    check(all(k["env"] == 0 for k in kids), f"{mode} a child saw an environment")
    check(all(set(k["fds"]) == {0, 1, 2, 3, 4, 5} for k in kids), f"{mode} child descriptors {[k['fds'] for k in kids][:2]}")
    check(all((k["cpu"], k["nofile"], k["fsize"], k["core"]) == (10, 32, 65536, 0) for k in kids), f"{mode} child limits")
    text = out.decode()
    check(str(root) not in text and "%PDF" not in text and "rtf1" not in text, f"{mode} report leaks a path or an input")
    return root, doc


def stage_inspect(mode, exe, root, first):
    before = tree_digest(root)
    code, out, _ = run(exe, ["inspect", "--root", str(root)])
    doc = parse(out)
    check(code == 0 and doc is not None and doc["op"] == "inspect" and doc["outcome"] == "complete", f"{mode} inspect {code} {out[:200]!r}")
    check(tree_digest(root) == before, f"{mode} inspect changed the batch root")
    if doc is not None:
        check(doc["jobs"] == first["jobs"], f"{mode} inspect jobs differ from the run report")
        check(doc["batch"] == first["batch"] and doc["pending"] == {"stop": 0, "ack": 0}, f"{mode} inspect batch or pending")
    expect_reject(exe, f"{mode} inspect missing", ["inspect", "--root", str(private_root(f"{mode}-missing"))], "missing")
    broken = private_root(f"{mode}-broken")
    shutil.copy(root / "state.db", broken / "state.db")
    os.chmod(broken / "state.db", 0o600)
    with open(broken / "state.db", "r+b") as f:
        f.seek(0)
        f.write(b"this is not a database at all")
    code, out, _ = run(exe, ["inspect", "--root", str(broken)])
    doc = parse(out)
    check(code == 2 and doc is not None and doc["outcome"] == "rejected" and doc["reason"] in ("corrupt", "unsupported-version"),
          f"{mode} damaged store {code} {out[:200]!r}")


def stage_cancel(mode, exe, root):
    code, out, _ = run(exe, ["cancel", "--root", str(root)])
    doc = parse(out)
    check(code == 0 and doc is not None and doc["cancel_requested"] is True, f"{mode} cancel {code} {out[:200]!r}")
    code, out, _ = run(exe, ["cancel", "--root", str(root)])
    again = parse(out)
    check(code == 0 and again is not None and again["jobs"] == doc["jobs"], f"{mode} a repeated cancel changed the jobs")
    check(all(j["state"] == "done" for j in doc["jobs"]), f"{mode} cancel must not undo a published receipt")
    expect_reject(exe, f"{mode} cancel without store", ["cancel", "--root", str(private_root(f"{mode}-cancel-none"))], "store-unavailable")


def stage_recovery(mode, exe):
    root = private_root(f"{mode}-recover")
    samples = headers()
    proc = subprocess.Popen([exe, "worker", "classify", "--root", str(root), "--allow-native"], stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, cwd=WORK, start_new_session=True)
    live.append(proc)
    proc.stdin.write(stdin_for(samples))
    proc.stdin.close()
    # Loss is injected at a confirmed committed point. The read-only inspect command
    # must report a durable launch before the kill. An empty or half created store
    # never counts, so the kill cannot land at the creation of the file.
    committed = None
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline and proc.poll() is None:
        code, out, _ = run(exe, ["inspect", "--root", str(root)])
        seen = parse(out)
        if code == 0 and seen is not None and seen.get("launches", 0) >= 1:
            committed = seen
            break
        time.sleep(0.005)
    check(committed is not None, f"{mode} no durable launch was observed before the kill")
    # The controller and its children share one session. Kill all of them at once.
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except PermissionError:
        # Darwin refuses killpg once the leader has exited and only a reaped
        # zombie group remains. Any other cause leaves the leader running, which
        # the bounded wait below turns into a failure.
        if proc.poll() is None:
            proc.kill()
    proc.wait(timeout=30)
    proc.stdout.read()
    proc.stderr.read()
    live.remove(proc)
    if committed is None:
        return
    code, out, _ = run(exe, ["inspect", "--root", str(root)])
    killed = parse(out)
    check(code == 0 and killed is not None and killed["launches"] >= committed["launches"], f"{mode} the committed state is not readable after the kill {out[:200]!r}")
    check(killed is not None and killed["outcome"] != "complete", f"{mode} the batch finished before the kill took effect")
    code, out, err = run(exe, ["resume", "--root", str(root), "--allow-native"])
    doc = parse(out)
    check(code == 0 and doc is not None and doc["outcome"] == "complete", f"{mode} resume {code} {out[:300]!r} {err[:200]!r}")
    if doc is None:
        return
    jobs = doc.get("jobs")
    if jobs is None:
        check(False, f"{mode} resume report has no jobs {json.dumps(doc)[:300]}")
        return
    check([j["name"] for j in jobs] == [n for n, _ in samples] and all(j["state"] == "done" for j in jobs), f"{mode} resume left unfinished jobs")
    check(doc["charges"] == sum(j["charged"] for j in jobs), f"{mode} charges differ after recovery")
    check(doc["epoch"] >= 1 and doc["pending"] == {"stop": 0, "ack": 0}, f"{mode} recovery epoch or pending")
    again = run(exe, ["resume", "--root", str(root), "--allow-native"])
    check(again[0] == 0 and parse(again[1]) is not None and parse(again[1])["jobs"] == jobs, f"{mode} a second resume changed the receipts")
    code, out, _ = run(exe, ["inspect", "--root", str(root)])
    check(code == 0 and parse(out) is not None and parse(out)["jobs"] == jobs, f"{mode} inspect differs after recovery")


def stage_link(mode, exe):
    import check_link
    try:
        check_link.check(exe, ROOT)
    except AssertionError as e:
        check(False, f"{mode} link: {e}")


def main():
    try:
        for mode, exe in BINS.items():
            print(f"== {mode} {exe}", flush=True)
            check(os.access(exe, os.X_OK), f"{mode} executable missing")
            stage_admission(mode, exe)
            done = stage_classify(mode, exe)
            if done is not None:
                root, doc = done
                stage_inspect(mode, exe, root, doc)
                stage_cancel(mode, exe, root)
            stage_recovery(mode, exe)
            stage_link(mode, exe)
    finally:
        for proc in live:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        shutil.rmtree(WORK, ignore_errors=True)
    if failures:
        print(f"{len(failures)} of {checked} worker placement checks failed", file=sys.stderr)
        return 1
    print(f"worker placement: {checked} checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
