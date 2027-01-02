"""Independent oracle for `noko connector`.

It never reads the Odin implementation. Pins are recomputed here from the documented
manifest layout and the linked source files. Receipts are recomputed from the fixture bytes
and the exact result object bytes. Every fixture is synthetic and lives in private
directories under the caller's scratch. No network, no account, no user data."""
import concurrent.futures
import copy
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/anydoc"))
import fixtures  # noqa: E402

HOST = ROOT / "odin/connectors/host"
POLICY = b"read-private-directory;one-file;json-only;stop"
# One deadline for every child. It only ends a hang: a slow machine is not a failure.
TIMEOUT = 1800
ROUTES = {
    "noko.document.detect": dict(handler=1, request=1, result=1, output=256, impl="anydoc"),
    "noko.document.convert": dict(handler=2, request=2, result=2, output=1_000_000, impl="anydoc"),
    "noko.pdf.info": dict(handler=3, request=3, result=3, output=256, impl="pdf"),
}
INPUT = {1: 500_000, 2: 1_000_000}
ANYDOC_FILES = ["admit", "convert", "detect", "rtf", "types"]
PDF_FILES = ["odin/pdfcli/info_bytes_darwin.odin", "odin/pdfcli/select.odin"]
SOURCES = [f"odin/connectors/host/adapter_r{n}.odin" for n in (1, 2)] + \
          [f"odin/anydoc/{n}.odin" for n in ANYDOC_FILES] + PDF_FILES


def lp(data):
    return struct.pack("<I", len(data)) + data


def fingerprint(files):
    h = hashlib.sha256()
    h.update(lp(b"noko.connector.fingerprint/1"))
    for name in files:
        data = (ROOT / name).read_bytes()
        h.update(lp(name.encode()))
        h.update(struct.pack("<Q", len(data)))
        h.update(data)
    return h.digest()


def lock_lines():
    pins, vendor = {}, None
    for raw in (HOST / "pins.lock").read_text().splitlines():
        f = raw.split()
        if not f or f[0].startswith("#"):
            continue
        if f[0] == "vendor":
            vendor = f[2]
        elif f[0] == "pin":
            pins[(f[1], int(f[2]))] = f[3]
    return pins, vendor


def expected_pin(op, release, vendor):
    r = ROUTES[op]
    adapter = fingerprint([f"odin/connectors/host/adapter_r{release}.odin"])
    if r["impl"] == "pdf":
        impl = fingerprint(PDF_FILES)
        pinned_vendor = vendor.encode()
    else:
        impl = fingerprint([f"odin/anydoc/{n}.odin" for n in ANYDOC_FILES])
        pinned_vendor = b"none"
    h = hashlib.sha256()
    h.update(lp(b"noko.connector.pin/1"))
    h.update(lp(b"noko.connector.manifest/1"))
    h.update(lp(op.encode()))
    h.update(struct.pack("<IIII", release, 1, 1, 1))
    h.update(bytes([r["handler"], r["request"], r["result"], 1, 1, 1, 0]))
    h.update(lp(POLICY))
    h.update(struct.pack("<QQQ", INPUT[release], r["output"], 8_000_000))
    h.update(lp(adapter))
    h.update(lp(impl))
    h.update(lp(pinned_vendor))
    return h.hexdigest()


def expected_lock(vendor):
    lines = [f"vendor odin-pdf {vendor}"]
    for op in ROUTES:
        for release in (1, 2):
            lines.append(f"pin {op} {release} {expected_pin(op, release, vendor)}")
    lines.extend([
        "old noko.pdf.info 1 c3b2be1e2e4474cfac536f61907de80286fad04cfe5912784075760cbf3b7eca",
        "old noko.pdf.info 2 cf9b3845f145524ac499524c6cbd8f4f6931745219165d35410f4801c956b448",
    ])
    return lines


def sha(data):
    return hashlib.sha256(data).hexdigest()


def utc(t):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))


class Lab:
    def __init__(self, binary, base, log, store_name="store"):
        self.binary, self.base, self.log = binary, Path(base), log
        self.fails = []
        # The process calls, replaced by the scripted checks.
        self.runner, self.popen = subprocess.run, subprocess.Popen
        for name in ("home", "tmp", "cwd", "input", store_name):
            (self.base / name).mkdir(mode=0o700, parents=True, exist_ok=True)
        self.env = {"HOME": str(self.base / "home"), "TMPDIR": str(self.base / "tmp"), "TMP": str(self.base / "tmp"),
                    "TEMP": str(self.base / "tmp"), "PATH": "/usr/bin:/bin"}
        self.store = str(self.base / store_name)
        self.input = str(self.base / "input")
        self.store_id = None
        self.vendor = lock_lines()[1]

    def check(self, ok, detail):
        if not ok:
            self.fails.append(detail)
            if self.log:
                print("FAIL", detail, file=self.log, flush=True)

    def cmd(self, args):
        return [str(self.binary), *args]

    def run(self, args, timeout=TIMEOUT):
        p = self.runner(self.cmd(args), capture_output=True, cwd=self.base / "cwd", env=self.env, timeout=timeout)
        if self.log:
            print("RUN", args[:3], "exit", p.returncode, file=self.log, flush=True)
        return p

    def spawn(self, args):
        return self.popen(self.cmd(args), stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=self.base / "cwd", env=self.env)

    def put(self, name, data, mode=0o600):
        path = Path(self.input) / name
        if path.exists() or path.is_symlink():
            path.unlink()
        path.write_bytes(data)
        os.chmod(path, mode)
        return path

    def pin(self, op, release):
        return expected_pin(op, release, self.vendor)

    def base_args(self, verb, op, gen, pin):
        return ["connector", verb, "--store", self.store, "--store-id", self.store_id, "--operation", op,
                "--generation", str(gen), "--pin", pin]

    def inspect(self, op):
        q = self.run(["connector", "inspect", "--store", self.store, "--store-id", self.store_id, "--operation", op])
        return json.loads(q.stdout) if q.returncode == 0 else {}

    def install(self, op, release, gen=None):
        gen = self.inspect(op).get("generation", 0) if gen is None else gen
        return self.run(["connector", "install", "--store", self.store, "--store-id", self.store_id, "--operation", op,
                         "--release", str(release), "--generation", str(gen), "--pin", self.pin(op, release)])

    def activate(self, op, gen, release, leaf, content, ttl=3600, extra=()):
        return self.run(self.base_args("activate", op, gen, self.pin(op, release)) +
                        ["--authorize-read", "--directory", self.input, "--file", leaf, "--content-digest", sha(content),
                         "--expires", utc(int(time.time()) + ttl), *extra])

    def use(self, verb, op, gen, release, leaf, extra=()):
        return self.run(self.base_args(verb, op, gen, self.pin(op, release)) + ["--directory", self.input, "--file", leaf, *extra])

    def simple(self, verb, op, gen, release, extra=()):
        return self.run(self.base_args(verb, op, gen, self.pin(op, release)) + list(extra))

    def doc(self, p, what, schema):
        self.check(p.returncode == 0 and p.stderr == b"", f"{what}: exit {p.returncode} stderr {p.stderr[:120]!r}")
        try:
            doc = json.loads(p.stdout)
        except ValueError:
            self.check(False, f"{what}: stdout is not JSON: {p.stdout[:120]!r}")
            return {}
        self.check(doc.get("schema") == schema and p.stdout.endswith(b"}\n") and p.stdout.count(b"\n") == 1,
                   f"{what}: shape {p.stdout[:160]!r}")
        return doc

    def refused(self, p, what, code, exit_code=1):
        self.check(p.returncode == exit_code and p.stdout == b"" and p.stderr.endswith(f": {code}\n".encode()),
                   f"{what}: exit {p.returncode} want {exit_code}, stdout {p.stdout[:60]!r}, stderr {p.stderr!r} want {code}")
        self.check(self.store.encode() not in p.stderr and self.input.encode() not in p.stderr, f"{what}: stderr leaks a path")


def invoke_parts(stdout):
    """The exact result object bytes and the parsed receipt of one envelope."""
    start = stdout.index(b'"result":') + len(b'"result":')
    end = stdout.index(b',"receipt":')
    return stdout[start:end], json.loads(stdout)["receipt"]


CSV = b"name,value\nalpha,42\n"
SERVICE_LINE = b"    effect:  compiles built-in connectors or reads private DIR once and prints JSON; executes nothing, writes nothing\n"
MD = "| name | value |\n| --- | --- |\n| alpha | 42 |"


def routes_end_to_end(lab, pdf):
    check = lab.check
    inputs = {"noko.document.detect": ("report.csv", CSV), "noko.document.convert": ("report.csv", CSV),
              "noko.pdf.info": ("doc.pdf", pdf)}
    for op, (leaf, content) in inputs.items():
        for release in (1, 2):
            pin = lab.pin(op, release)
            slot = lab.doc(lab.install(op, release), f"install {op} {release}", "noko.connector.change/1")
            check(slot.get("state") == "inactive" and slot.get("release") == release and slot.get("pin") == pin, f"install {slot}")
            gen = slot.get("generation", 0)
            ins = lab.doc(lab.run(["connector", "inspect", "--store", lab.store, "--store-id", lab.store_id, "--operation", op]),
                          f"inspect {op}", "noko.connector.inspect/1")
            check(ins.get("authority") == "none" and ins.get("pinVerified") is True and ins.get("generation") == gen, f"inspect {ins}")
            before = int(time.time())
            act = lab.doc(lab.activate(op, gen, release, leaf, content), f"activate {op} {release}", "noko.connector.change/1")
            check(act.get("state") == "active" and act.get("generation") == gen + 1, f"activate {act}")
            gen = act.get("generation", gen + 1)
            ins = lab.doc(lab.run(["connector", "inspect", "--store", lab.store, "--store-id", lab.store_id, "--operation", op]),
                          f"inspect active {op}", "noko.connector.inspect/1")
            check(ins.get("authority") == "live" and ins.get("inputCap") == INPUT[release] and ins.get("expiresUnix", 0) >= before + 3600,
                  f"inspect {ins}")
            res = lab.doc(lab.use("resolve", op, gen, release, leaf), f"resolve {op} {release}", "noko.connector.resolve/1")
            check(res.get("inputBytes") == len(content) and "result" not in res and "receipt" not in res, f"resolve {res}")
            q = lab.use("invoke", op, gen, release, leaf)
            check(q.returncode == 0 and q.stderr == b"" and q.stdout.endswith(b"}\n") and q.stdout.count(b"\n") == 1,
                  f"invoke {op} {release}: {q.returncode} {q.stderr[:120]!r}")
            if q.returncode != 0:
                continue
            body, receipt = invoke_parts(q.stdout)
            result = json.loads(body)
            if op == "noko.document.detect":
                check(result == {"format": "csv"}, f"detect result {result}")
            elif op == "noko.document.convert":
                check(result == {"format": "csv", "markdown": MD}, f"convert result {result}")
                direct = json.loads(lab.run(["document", "convert", "--authorize-read", "--directory", lab.input, "--file", leaf]).stdout)
                check(direct["items"][0]["markdown"] == result["markdown"], "host convert differs from `noko document convert`")
            else:
                direct = json.loads(lab.run(["pdf", "info", str(Path(lab.input) / leaf)]).stdout)
                check(result == {"pageCount": 2, "version": "1.7"} and direct["pageCount"] == result["pageCount"]
                      and direct["version"] == result["version"], f"pdf result {result} direct {direct}")
            want = {"status": "confirmed", "owner": os.getuid(), "store": lab.store_id, "generation": gen, "operation": op,
                    "release": release, "pin": pin, "inputDigest": sha(content), "resultDigest": sha(body), "resultBytes": len(body)}
            for key, value in want.items():
                check(receipt.get(key) == value, f"receipt {op} {release}: {key} {receipt.get(key)!r} want {value!r}")
            check(re.fullmatch("[0-9a-f]{32}", receipt.get("attempt", "")) is not None, "attempt id")
            rv = lab.doc(lab.simple("revoke", op, gen, release), f"revoke {op}", "noko.connector.change/1")
            check(rv.get("state") == "revoked", f"revoke {rv}")
            if release == 1:
                up_pin = lab.pin(op, 2)
                up = lab.doc(lab.simple("upgrade", op, rv.get("generation", 0), 1, ["--release", "2", "--new-pin", up_pin]),
                             f"upgrade {op}", "noko.connector.change/1")
                check(up.get("state") == "inactive" and up.get("release") == 2 and up.get("pin") == up_pin, f"upgrade {up}")
                rm = lab.doc(lab.simple("remove", op, up.get("generation", 0), 2), f"remove {op}", "noko.connector.change/1")
            else:
                rm = lab.doc(lab.simple("remove", op, rv.get("generation", 0), 2), f"remove {op}", "noko.connector.change/1")
            check(rm.get("state") == "absent" and rm.get("floor") == 2, f"remove {rm}")
    # Downgrade after remove, then a reinstall at the floor gets a fresh generation.
    op = "noko.document.convert"
    gen = lab.inspect(op).get("generation", 0)
    lab.refused(lab.install(op, 1), "reinstall below the floor", "downgrade")
    again = lab.doc(lab.install(op, 2), "reinstall at the floor", "noko.connector.change/1")
    check(again.get("generation") == gen + 1, f"fresh generation {again}")


def input_dependence_and_refusals(lab):
    check = lab.check
    op = "noko.document.convert"
    leaf = "dep.csv"
    first, second = b"name,value\nalpha,42\n", b"name,value\nbeta,7\n"
    lab.put(leaf, first)
    gen = lab.inspect(op).get("generation", 0)
    state = lab.inspect(op).get("state")
    if state == "absent":
        gen = lab.doc(lab.install(op, 2), "install", "noko.connector.change/1").get("generation", gen)
    act = lab.doc(lab.activate(op, gen, 2, leaf, first), "activate first", "noko.connector.change/1")
    gen = act.get("generation", gen)
    out = lab.use("invoke", op, gen, 2, leaf)
    check(out.returncode == 0 and json.loads(invoke_parts(out.stdout)[0])["markdown"].endswith("| alpha | 42 |"), "first content")
    old_gen = gen
    # Changed bytes without a new approval are a different target and run nothing.
    lab.put(leaf, second)
    lab.refused(lab.use("invoke", op, gen, 2, leaf), "changed bytes", "target_changed")
    lab.refused(lab.use("resolve", op, gen, 2, leaf), "changed bytes resolve", "target_changed")
    # Reapproval with a wrong digest changes nothing, with the right one it depends on the new input.
    lab.refused(lab.activate(op, gen, 2, leaf, first), "activate on an active slot", "bad_state")
    rv = lab.doc(lab.simple("revoke", op, gen, 2), "revoke", "noko.connector.change/1")
    gen = rv.get("generation", gen)
    lab.refused(lab.activate(op, gen, 2, leaf, first), "wrong digest", "target_changed")
    check(lab.inspect(op).get("generation") == gen and lab.inspect(op).get("state") == "revoked", "failed activation changed the slot")
    act = lab.doc(lab.activate(op, gen, 2, leaf, second), "reactivate", "noko.connector.change/1")
    gen = act.get("generation", gen)
    out = lab.use("invoke", op, gen, 2, leaf)
    check(out.returncode == 0 and json.loads(invoke_parts(out.stdout)[0])["markdown"].endswith("| beta | 7 |"), "second content")
    # The old approval cannot follow the new generation.
    lab.refused(lab.use("invoke", op, old_gen, 2, leaf), "stale approval", "stale", 3)
    # Wrong pin, swapped operation, wrong store identity.
    bad_pin = "0" * 63 + "1"
    lab.refused(lab.run(lab.base_args("invoke", op, gen, bad_pin) + ["--directory", lab.input, "--file", leaf]), "wrong pin", "substituted")
    lab.refused(lab.use("invoke", "noko.document.detect", gen, 2, leaf), "swapped operation", "not_active")
    wrong = lab.run(["connector", "invoke", "--store", lab.store, "--store-id", "1" * 64, "--operation", op, "--generation", str(gen),
                     "--pin", lab.pin(op, 2), "--directory", lab.input, "--file", leaf])
    lab.refused(wrong, "wrong store id", "wrong_store")
    # Widened limits are refused before any read.
    lab.refused(lab.use("invoke", op, gen, 2, leaf, ["--max-input-bytes", "1000001"]), "widened input cap", "limit")
    lab.refused(lab.use("invoke", op, gen, 2, leaf, ["--max-output-bytes", "1000001"]), "widened output cap", "limit")
    lab.refused(lab.use("invoke", op, gen, 2, leaf, ["--max-input-bytes", str(len(second) - 1)]), "cap minus one", "limit")
    ok = lab.use("invoke", op, gen, 2, leaf, ["--max-input-bytes", str(len(second))])
    check(ok.returncode == 0, f"cap equals size: {ok.stderr!r}")
    # Links, loose modes, replacement and a stored-name alias are refused.
    path = Path(lab.input) / leaf
    path.rename(Path(lab.input) / "moved.csv")
    path.symlink_to("moved.csv")
    lab.refused(lab.use("invoke", op, gen, 2, leaf), "symlink", "unsafe")
    path.unlink()
    (Path(lab.input) / "moved.csv").rename(path)
    os.link(path, Path(lab.input) / "hard.csv")
    lab.refused(lab.use("invoke", op, gen, 2, leaf), "hard link", "unsafe")
    (Path(lab.input) / "hard.csv").unlink()
    os.chmod(path, 0o644)
    lab.refused(lab.use("invoke", op, gen, 2, leaf), "loose mode", "unsafe")
    os.chmod(path, 0o600)
    # The change time is part of the target, so the links and modes above ended the approval.
    lab.refused(lab.use("invoke", op, gen, 2, leaf), "restored target", "target_changed")
    gen = lab.doc(lab.simple("revoke", op, gen, 2), "revoke restored", "noko.connector.change/1").get("generation", gen)
    gen = lab.doc(lab.activate(op, gen, 2, leaf, second), "reapprove restored", "noko.connector.change/1").get("generation", gen)
    check(lab.use("invoke", op, gen, 2, leaf).returncode == 0, "reapproved target runs again")
    lab.refused(lab.use("invoke", op, gen, 2, "missing.csv"), "missing leaf", "missing")
    lab.refused(lab.use("invoke", op, gen, 2, "../x"), "dotted leaf", "invalid_request", 2)
    lab.put("replacement.csv", second)
    (Path(lab.input) / "replacement.csv").rename(path)
    lab.refused(lab.use("invoke", op, gen, 2, leaf), "same bytes, new file", "target_changed")
    # The store and the input must be disjoint.
    lab.refused(lab.run(lab.base_args("resolve", op, gen, lab.pin(op, 2)) + ["--directory", lab.store, "--file", "connectors.store"]),
                "input inside the store", "unsafe")


def expiry_and_limits(lab):
    check = lab.check
    op = "noko.document.convert"
    gen = lab.inspect(op).get("generation", 0)
    if lab.inspect(op).get("state") == "active":
        gen = lab.doc(lab.simple("revoke", op, gen, 2), "revoke", "noko.connector.change/1").get("generation", gen)
    # Expiry: a one-second approval is expired after two.
    lab.put("short.csv", CSV)
    act = lab.doc(lab.activate(op, gen, 2, "short.csv", CSV, ttl=2), "short activate", "noko.connector.change/1")
    gen = act.get("generation", gen)
    time.sleep(3)
    lab.refused(lab.use("resolve", op, gen, 2, "short.csv"), "expired resolve", "expired")
    lab.refused(lab.use("invoke", op, gen, 2, "short.csv"), "expired invoke", "expired")
    check(lab.inspect(op).get("authority") == "expired", "inspect reports expired authority")
    gen = lab.doc(lab.simple("revoke", op, gen, 2), "revoke expired", "noko.connector.change/1").get("generation", gen)
    lab.refused(lab.activate(op, gen, 2, "short.csv", CSV, ttl=-5), "past expiry", "expired")
    # Release boundaries around 500,000 bytes.
    exact = b"b" * 500_000
    beyond = b"c" * 500_001
    lab.put("exact.txt", exact)
    lab.put("beyond.txt", beyond)
    gen = lab.doc(lab.simple("remove", op, gen, 2), "remove revoked", "noko.connector.change/1").get("generation", gen)
    lab.refused(lab.install(op, 1), "downgrade after remove", "downgrade")
    gen = lab.doc(lab.install(op, 2), "reinstall release 2", "noko.connector.change/1").get("generation", gen)
    gen = lab.doc(lab.simple("upgrade", op, gen, 2, ["--release", "2", "--new-pin", lab.pin(op, 2)]), "noop upgrade", "noko.connector.change/1").get("generation", gen) \
        if False else gen
    # Release 1 for the boundary. Every operation of this store has the floor 2, so detect
    # starts in a store of its own.
    first = Lab(lab.binary, lab.base / "limits", lab.log)
    first.vendor = lab.vendor
    first.store_id = first.doc(first.run(["connector", "create", "--store", first.store]), "create limits", "noko.connector.create/1").get("store")
    first.put("exact.txt", exact)
    first.put("beyond.txt", beyond)
    d = "noko.document.detect"
    dgen = first.inspect(d).get("generation", 0)
    dgen = first.doc(first.install(d, 1), "install detect r1", "noko.connector.change/1").get("generation", dgen)
    first.refused(first.activate(d, dgen, 1, "beyond.txt", beyond), "release 1 beyond 500000", "limit")
    first.check(first.inspect(d).get("state") == "inactive" and first.inspect(d).get("generation") == dgen, "refused activation changed the slot")
    act = first.doc(first.activate(d, dgen, 1, "exact.txt", exact), "release 1 at 500000", "noko.connector.change/1")
    dgen = act.get("generation", dgen)
    ok = first.use("invoke", d, dgen, 1, "exact.txt")
    first.check(ok.returncode == 0 and json.loads(invoke_parts(ok.stdout)[0]) == {"format": "text"}, "release 1 admits exactly 500000")
    first.refused(first.use("invoke", d, dgen, 1, "exact.txt", ["--max-input-bytes", "499999"]), "cap minus one", "limit")
    dgen = first.doc(first.simple("revoke", d, dgen, 1), "revoke", "noko.connector.change/1").get("generation", dgen)
    up = first.doc(first.simple("upgrade", d, dgen, 1, ["--release", "2", "--new-pin", first.pin(d, 2)]), "upgrade", "noko.connector.change/1")
    dgen = up.get("generation", dgen)
    act = first.doc(first.activate(d, dgen, 2, "beyond.txt", beyond), "release 2 beyond 500000", "noko.connector.change/1")
    dgen = act.get("generation", dgen)
    ok = first.use("invoke", d, dgen, 2, "beyond.txt")
    first.check(ok.returncode == 0 and json.loads(ok.stdout)["release"] == 2, "release 2 admits the file beyond release 1")
    # Handler failures run once and print nothing.
    lab.put("bad.txt", b"ab\xff")
    act = first.doc(first.simple("revoke", d, dgen, 2), "revoke", "noko.connector.change/1")
    lab.fails.extend(first.fails)
    c = "noko.document.convert"
    cgen = lab.inspect(c).get("generation", 0)
    cact = lab.doc(lab.activate(c, cgen, 2, "bad.txt", b"ab\xff"), "activate bad text", "noko.connector.change/1")
    lab.refused(lab.use("invoke", c, cact.get("generation", cgen), 2, "bad.txt"), "invalid text", "handler")
    # A failed or short stdout write is a failure, never a delivery.
    lab.put("wide.csv", b"a,b\n" + b"1,2\n" * 20_000)
    wgen = lab.doc(lab.simple("revoke", c, cact.get("generation", cgen), 2), "revoke", "noko.connector.change/1").get("generation")
    wide = lab.doc(lab.activate(c, wgen, 2, "wide.csv", (Path(lab.input) / "wide.csv").read_bytes()), "activate wide", "noko.connector.change/1")
    wgen = wide.get("generation", wgen)
    unwritable_stdout(lab, lab.base_args("invoke", c, wgen, lab.pin(c, 2)) + ["--directory", lab.input, "--file", "wide.csv"])


def reap(child):
    """Stops a child that still runs, waits for it and closes the parent's ends of its pipes."""
    try:
        if child.poll() is None:
            child.kill()
            child.wait()
    finally:
        for pipe in (child.stdout, child.stderr):
            if pipe is not None and not pipe.closed:
                pipe.close()


def stderr_with_stdout(lab, args, out):
    """The exit status and stderr of one bounded, reaped child. A child past the deadline has no status."""
    p = lab.popen(lab.cmd(args), stdout=out, stderr=subprocess.PIPE, cwd=lab.base / "cwd", env=lab.env)
    try:
        err = p.communicate(timeout=TIMEOUT)[1]
        return p.returncode, err
    except subprocess.TimeoutExpired:
        return None, b""
    finally:
        reap(p)


def run_pair(lab, first, second):
    """Starts both commands, then drains both children at once. Returns (status, stdout, stderr) in argument
    order. A failed spawn, a failed read or the deadline stops and reaps every started child and raises."""
    children = []
    try:
        for args in (first, second):
            children.append(lab.spawn(args))
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            jobs = [pool.submit(child.communicate, timeout=TIMEOUT) for child in children]
            done = concurrent.futures.wait(jobs, return_when=concurrent.futures.FIRST_EXCEPTION).done
            if any(job.exception() is not None for job in done):
                # The other reader ends once its child is gone.
                for child in children:
                    child.kill()
            outputs = [job.result() for job in jobs]
        return [(child.returncode, out, err) for child, (out, err) in zip(children, outputs)]
    finally:
        for child in children:
            reap(child)


class ScriptedPipe:
    closed = False

    def close(self):
        self.closed = True


class ScriptedChild:
    """A child that answers one communicate as scripted and records how it was released."""

    def __init__(self, out=b"", err=b"", fails=None, together=None):
        self.out, self.err, self.fails, self.together = out, err, fails, together
        self.returncode, self.deadline, self.killed, self.reaped = None, None, False, False
        self.stdout, self.stderr = ScriptedPipe(), ScriptedPipe()

    def communicate(self, timeout=None):
        self.deadline = timeout
        if self.together is not None:
            # Passes only while the other child is being drained too.
            self.together.wait()
        if self.fails is not None:
            raise self.fails
        self.returncode, self.reaped = 0, True
        self.stdout.close()
        self.stderr.close()
        return self.out, self.err

    def poll(self):
        return self.returncode

    def kill(self):
        self.killed = True

    def wait(self, timeout=None):
        self.returncode, self.reaped = -9, True
        return self.returncode

    def released(self):
        return self.reaped and self.stdout.closed and self.stderr.closed


def scripted_processes(lab):
    """The deadlines and the cleanup of the harness itself, with no real child and no sleep."""
    fake, children, deadlines = copy.copy(lab), [], []
    fake.log = None

    def runner(argv, **options):
        deadlines.append(options.get("timeout"))
        return subprocess.CompletedProcess(argv, 0, b"", b"")

    def popen(argv, **options):
        child = children.pop(0)
        if isinstance(child, BaseException):
            raise child
        return child

    fake.runner, fake.popen = runner, popen
    fake.run(["connector", "list"])
    lab.check(deadlines == [TIMEOUT] and TIMEOUT >= 1800, f"run deadline {deadlines}")

    # Past the deadline there is no status, whatever the child would have printed.
    want = b"noko: connector: output: io\n"
    for name in ("saturated", "closed"):
        stalled = ScriptedChild(err=want, fails=subprocess.TimeoutExpired("noko", TIMEOUT))
        children[:] = [stalled]
        got = stderr_with_stdout(fake, [], None)
        lab.check(got == (None, b"") and stalled.deadline == TIMEOUT and stalled.killed and stalled.released(),
                  f"{name} pipe past the deadline: {got}")

    first = ScriptedChild()
    children[:] = [first, OSError("second spawn")]
    try:
        run_pair(fake, [], [])
        lab.check(False, "a failed second spawn was reported as a result")
    except OSError:
        lab.check(first.killed and first.released(), "a failed second spawn left the first child")

    writer = ScriptedChild(fails=subprocess.TimeoutExpired("noko", TIMEOUT))
    other = ScriptedChild()
    children[:] = [writer, other]
    try:
        run_pair(fake, [], [])
        lab.check(False, "a stalled writer was reported as a result")
    except subprocess.TimeoutExpired:
        lab.check(writer.killed and writer.released() and other.released(), "a stalled writer left a child")

    both = threading.Barrier(2, timeout=TIMEOUT)
    loud = ScriptedChild(out=b"loud", err=b"e" * 1_000_000, together=both)
    quiet = ScriptedChild(out=b"quiet", together=both)
    children[:] = [loud, quiet]
    got = run_pair(fake, [], [])
    lab.check(got == [(0, b"loud", b"e" * 1_000_000), (0, b"quiet", b"")] and loud.released() and quiet.released(),
              "a full stderr stream or the pairing of results")


def saturate(fd):
    """Fills a nonblocking pipe until a single byte is refused."""
    os.set_blocking(fd, False)
    for chunk in (b"x" * 65536, b"x"):
        try:
            while True:
                os.write(fd, chunk)
        except BlockingIOError:
            pass


def refuses(fd):
    try:
        os.write(fd, b"x")
    except BlockingIOError:
        return True
    return False


def unwritable_stdout(lab, args):
    """An invocation that converts fails with exactly the output diagnostic when stdout takes nothing."""
    control = lab.run(args)
    lab.check(control.returncode == 0 and control.stderr == b"" and control.stdout.endswith(b"}\n"),
              f"output control: {control.returncode} {control.stderr[:120]!r}")
    if control.returncode != 0:
        return
    want = (1, b"noko: connector: output: io\n")

    reader, writer = os.pipe()
    try:
        saturate(writer)
        lab.check(refuses(writer), "the pipe fixture is not saturated")
        got = stderr_with_stdout(lab, args, writer)
        lab.check(got == want, f"saturated pipe: {got}")
    finally:
        os.close(writer)
        os.close(reader)

    reader, writer = os.pipe()
    os.close(reader)
    try:
        got = stderr_with_stdout(lab, args, writer)
        lab.check(got == want, f"closed pipe: {got}")
    finally:
        os.close(writer)


def races(lab):
    check = lab.check
    op = "noko.pdf.info"
    pdf = fixtures.text_pdf([b"One"])
    lab.put("race.pdf", pdf)
    gen = lab.inspect(op).get("generation", 0)
    if lab.inspect(op).get("state") == "absent":
        gen = lab.doc(lab.install(op, 2), "install", "noko.connector.change/1").get("generation", gen)
    gen = lab.doc(lab.activate(op, gen, 2, "race.pdf", pdf), "activate", "noko.connector.change/1").get("generation", gen)
    # Two real writers at one generation: exactly one wins, the other sees the new generation.
    revoke = lab.base_args("revoke", op, gen, lab.pin(op, 2))
    outs = [(code, err) for code, _, err in run_pair(lab, revoke, revoke)]
    codes = sorted(code for code, _ in outs)
    check(codes[0] == 0 and codes[1] in (1, 3), f"two writers at one generation: {outs}")
    check(lab.inspect(op).get("generation") == gen + 1 and lab.inspect(op).get("state") == "revoked", "exactly one mutation published")
    gen += 1
    gen = lab.doc(lab.activate(op, gen, 2, "race.pdf", pdf), "reactivate", "noko.connector.change/1").get("generation", gen)
    # An invocation racing a revoke: no dispatch follows the revoke.
    (icode, iout, ierr), (rcode, rout, rerr) = run_pair(
        lab, lab.base_args("invoke", op, gen, lab.pin(op, 2)) + ["--directory", lab.input, "--file", "race.pdf"],
        lab.base_args("revoke", op, gen, lab.pin(op, 2)))
    if icode == 0:
        check(json.loads(iout)["receipt"]["generation"] == gen, "an invocation that won ran at the approved generation")
    else:
        check(icode in (1, 3) and iout == b"", f"losing invocation: {icode} {ierr!r}")
    check(rcode == 0 or (rcode in (1, 3) and rout == b""), f"revoke: {rcode} {rerr!r}")
    check(lab.inspect(op).get("state") in ("revoked", "active"), "state after the race")


def tampering(lab, base):
    """Heads that are corrupt, truncated, missing, loose or from another store never run anything."""
    check = lab.check
    head = Path(lab.store) / "connectors.store"
    good = head.read_bytes()
    probe = ["connector", "inspect", "--store", lab.store, "--store-id", lab.store_id, "--operation", "noko.pdf.info"]
    cases = [("flipped byte", lambda: head.write_bytes(good[:100] + bytes([good[100] ^ 1]) + good[101:]), "corrupt", 1),
             ("truncated", lambda: head.write_bytes(good[:-1]), "corrupt", 1),
             ("trailing byte", lambda: head.write_bytes(good + b"\x00"), "corrupt", 1),
             ("empty", lambda: head.write_bytes(b""), "corrupt", 1),
             ("loose mode", lambda: (head.write_bytes(good), os.chmod(head, 0o644)), "unsafe", 1),
             ("missing", lambda: head.unlink(), "missing", 1)]
    for name, mutate, code, exit_code in cases:
        if head.exists():
            os.chmod(head, 0o600)
        mutate()
        lab.refused(lab.run(probe), f"tamper {name}", code, exit_code)
        if head.exists():
            os.chmod(head, 0o600)
    # A byte-identical copy in another private directory is a different store.
    other = Path(base) / "copy"
    other.mkdir(mode=0o700)
    (other / "connectors.store").write_bytes(good)
    os.chmod(other / "connectors.store", 0o600)
    q = lab.run(["connector", "inspect", "--store", str(other), "--store-id", lab.store_id, "--operation", "noko.pdf.info"])
    lab.refused(q, "copied head", "wrong_store")
    head.write_bytes(good)
    os.chmod(head, 0o600)
    check(lab.run(probe).returncode == 0, "the restored head works again")
    # A foreign file inside a new store blocks creation. Nothing is repaired or adopted.
    fresh = Path(base) / "fresh"
    fresh.mkdir(mode=0o700)
    (fresh / "stray").write_bytes(b"x")
    lab.refused(lab.run(["connector", "create", "--store", str(fresh)]), "create in a non-empty directory", "exists", 3)
    loose = Path(base) / "loose"
    loose.mkdir(mode=0o755)
    lab.refused(lab.run(["connector", "create", "--store", str(loose)]), "create in a public directory", "unsafe")


def second_store(lab):
    """The identical target under a different store gives a different identity and no shared authority."""
    other = Lab(lab.binary, lab.base / "second", lab.log)
    other.vendor = lab.vendor
    q = other.run(["connector", "create", "--store", other.store])
    other.store_id = json.loads(q.stdout)["store"]
    lab.check(other.store_id != lab.store_id, "two stores share an identity")
    op = "noko.document.detect"
    other.put("report.csv", CSV)
    g = json.loads(other.install(op, 2, 0).stdout)["generation"]
    g = json.loads(other.activate(op, g, 2, "report.csv", CSV).stdout)["generation"]
    ok = other.use("invoke", op, g, 2, "report.csv")
    lab.check(ok.returncode == 0, "second store invocation")
    receipt = invoke_parts(ok.stdout)[1]
    lab.check(receipt["store"] == other.store_id and receipt["store"] != lab.store_id, "receipt names its own store")
    # The first store's identity cannot be used against the second store.
    bad = lab.run(["connector", "invoke", "--store", other.store, "--store-id", lab.store_id, "--operation", op,
                   "--generation", str(g), "--pin", lab.pin(op, 2), "--directory", other.input, "--file", "report.csv"])
    lab.refused(bad, "wrong store with identical target", "wrong_store")
    return other.fails


def suite(binary, work, label, log=None):
    lab = Lab(binary, Path(work) / f"connector-{label}", log)
    check = lab.check
    pins, vendor = lock_lines()
    scripted_processes(lab)
    # ---- discovery of the closed set, help and refusals before any IO ------------------------------------------
    p = lab.run(["connector", "list"])
    doc = lab.doc(p, "list", "noko.connector.list/1")
    rows = doc.get("operations", [])
    check(len(rows) == 6, f"list rows {len(rows)}")
    for row in rows:
        want = expected_pin(row["id"], row["release"], vendor)
        check(row["pin"] == want, f"pin {row['id']} {row['release']}: {row['pin']} want {want}")
        check(row["pinVerified"] is True, f"pin {row['id']} {row['release']} is not verified")
        check(pins.get((row["id"], row["release"])) == want, f"pins.lock line for {row['id']} {row['release']} must read {want}")
        check(row["effect"] == "read" and row["schema"] == 1, f"row {row}")
    check({r["id"] for r in rows} == set(ROUTES), "unexpected operation ids")
    check(b"gmail" not in p.stdout and b"provider" not in p.stdout, "list advertises a provider")
    check(lab.run(["connector", "list"]).stdout == p.stdout, "list is not deterministic")
    h = lab.run(["connector", "--help"])
    check(h.returncode == 0 and h.stderr == b"" and b"noko connector" in h.stdout and h.stdout == lab.run(["connector", "-h"]).stdout, "help")
    root = lab.run(["--help"])
    # The service discovery help names its built-in connectors.
    lines = root.stdout.splitlines(keepends=True)
    others = b"".join(line for line in lines if line != SERVICE_LINE)
    check(root.returncode == 0 and lines.count(SERVICE_LINE) == 1
          and b"connector" not in others and b"gmail" not in others, "root discovery changed unexpectedly")
    check(lab.run(["--help"]).stdout == root.stdout, "root discovery is not deterministic")
    zero = "0" * 64
    for args in (["connector"], ["connector", "bogus"], ["connector", "list", "x"], ["connector", "create"],
                 ["connector", "invoke", "--store", lab.store], ["connector", "activate", "--store", lab.store],
                 ["connector", "inspect", "--store=" + lab.store], ["connector", "create", "--store", "relative"],
                 ["connector", "create", "--store", lab.store, "--store", lab.store],
                 ["connector", "revoke", "--store", lab.store, "--store-id", zero, "--operation", "noko.pdf.info",
                  "--generation", "1", "--pin", zero, "--authorize-read"]):
        q = lab.run(args)
        check(q.returncode == 2 and q.stdout == b"" and q.stderr.startswith(b"noko: connector: "),
              f"refusal {args[:3]}: {q.returncode} {q.stderr[:80]!r}")
    for args in (["connector", "inspect", "--store", lab.store, "--store-id", zero, "--operation", "noko.gmail.send"],
                 ["connector", "install", "--store", lab.store, "--store-id", zero, "--operation", "noko.pdf.info",
                  "--release", "3", "--generation", "0", "--pin", zero]):
        q = lab.run(args)
        check((q.returncode, q.stdout, q.stderr) == (2, b"", b"noko: connector: refused: unsupported\n"),
              f"refusal {args[:3]}: {q.returncode} {q.stderr[:80]!r}")
    check(list(Path(lab.store).iterdir()) == [], "refusals touched the store directory")

    # ---- the store ------------------------------------------------------------------------------------------------
    q = lab.run(["connector", "create", "--store", lab.store])
    lab.store_id = lab.doc(q, "create", "noko.connector.create/1").get("store")
    check(re.fullmatch("[0-9a-f]{64}", lab.store_id or "") is not None, "store id")
    lab.refused(lab.run(["connector", "create", "--store", lab.store]), "create twice", "exists", 3)
    check(sorted(x.name for x in Path(lab.store).iterdir()) == ["connectors.store"], "store layout")
    if not lab.store_id:
        return lab.fails
    check(oct(os.stat(Path(lab.store) / "connectors.store").st_mode & 0o777) == "0o600", "head mode")
    check((Path(lab.store) / "connectors.store").stat().st_size < 65536, "head size")

    pdf = fixtures.text_pdf([b"Alpha One", b"Beta Two"])
    lab.put("report.csv", CSV)
    lab.put("doc.pdf", pdf)
    routes_end_to_end(lab, pdf)
    input_dependence_and_refusals(lab)
    expiry_and_limits(lab)
    races(lab)
    tampering(lab, lab.base)
    lab.fails.extend(second_store(lab))
    check(sorted(x.name for x in Path(lab.store).iterdir()) == ["connectors.store"], "scratch files left in the store")
    return lab.fails
