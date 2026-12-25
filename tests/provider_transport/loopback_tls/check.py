"""Offline loopback TLS check of the Odin provider transport.

Run from the repository root:

    python -B tests/provider_transport/loopback_tls/check.py

Design and the frozen case table: adapter-design.md and cases.json. The check
stages a disposable, mechanically verified copy of odin/providertransport under
.raven (never edits the real package), builds one host per optimization mode
(-o:none and -o:speed) with the pinned compiler, serves every case from the
synthetic loopback fixture (fixture.py, pki.py) and judges the paired host and
peer records against the frozen rows. No live DNS, no provider, no token, no
traffic beyond 127.0.0.1, no installed root: each case trusts only its own
disposable CA, on one trust object inside the private helper.

Exit status 0 only when every cell of the (mode x case) matrix passed. Any
missing case, timeout, leak, source drift or missing prerequisite fails with a
bounded message naming mode, case and phase. Only this run's own scratch
directory is removed.
"""

from __future__ import annotations

import hashlib
import ipaddress
import json
import os
import pathlib
import queue
import re
import select
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(HERE))

import fixture  # noqa: E402
from pki import Pki, PkiError  # noqa: E402
from selfcheck import BLOCKED_SNDBUF_BYTES  # noqa: E402
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

# ---- named bounds and names ------------------------------------------------

MODES = check_modes.select(("none", "speed"))
SRC_REL = "odin/providertransport"
VENDOR_REL = "vendor/odin-http-client/odin/http"
VENDOR_COLLECTION_REL = "vendor/odin-http-client/odin"
COLLECTION_NAME = "nkhttp"
RUN_PREFIX = "loopback_adapter_"
EXPECTED_FILE_COUNT = 16
EXPECTED_CASE_COUNT = 24
TEMPLATE_NAMES = ("harness_resolve.odin", "harness_net.odin", "harness_anchor.odin", "host_main.odin")
STAGED_TEMPLATES = {
    "harness_resolve.odin": "harness_resolve.odin",
    "harness_net.odin": "harness_net.odin",
    "harness_anchor.odin": "harness_anchor.odin",
}
VENDOR_IMPORT = 'import "../../vendor/odin-http-client/odin/http"\n'
COLLECTION_IMPORT = f'import "{COLLECTION_NAME}:http"\n'
VENDOR_IMPORT_FILES = ("dialer.odin", "policy.odin", "launch_darwin.odin", "reserve.odin", "trace_adapter.odin")
JSON_MAX_BYTES = 256 * 1024
BUILD_TIMEOUT_S = 900
VERSION_TIMEOUT_S = 60
PREFLIGHT_TIMEOUT_S = 30
CASE_TIMEOUT_S = 90.0
HOST_EXIT_S = 15.0
KILL_WAIT_S = 5.0
SYNC_REPLY = b"go\n"
LINE_MAX = 80_000
OUTPUT_MAX = 1_000_000
RECORD_KEY = re.compile(r"[A-Za-z0-9_.]{1,48}\Z")
SHOW_TEXT_MAX = 240
BUILD_TAIL_LINES = 40
BUILD_TAIL_BYTES = 8000
FIXTURE_LIFETIME_S = 60.0
DECOY_POLL_S = 0.02
DECOY_MAX_CONNECTIONS = 4
DECOY_JOIN_S = 3.0
PS_TIMEOUT_S = 10
PUBLIC_PORT = 443
BUILD_ENV_ALLOW = (
    "PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "SHELL", "TERM",
    "SDKROOT", "DEVELOPER_DIR", "ODIN_ROOT", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME",
)
LOOPBACK_V4_HEX = "7f000001"

# S1..S6 (adapter-design.md). Each `old` must occur exactly once in its file.
S1_START = "native_resolve :: proc(st: ^State, host: string) -> (n: int, op: Op) {\n"
S1_END = "\n}\n"
S1_NEW = (
    "native_resolve :: proc(st: ^State, host: string) -> (n: int, op: Op) {\n"
    "\treturn harness_native_resolve(st, host)\n"
    "}\n"
)
LINE_SUBS = (
    ("S2", "fd_darwin.odin",
     "\tfamily: c.int = AF_INET if pin.family == .V4 else AF_INET6\n",
     "\tfamily: c.int = AF_INET\n"),
    ("S3", "fd_darwin.odin",
     "\tss, sl := sockaddr_of(pin, PUBLIC_PORT)\n",
     "\tss, sl, hop := harness_map_connect(st, pin); if hop != .Ok { return hop }\n"),
    ("S4", "fd_darwin.odin",
     "native_peer :: proc(st: ^State) -> (a: Addr, port: u16, ok: bool) {\n",
     "native_peer_physical :: proc(st: ^State) -> (a: Addr, port: u16, ok: bool) {\n"),
    ("S6", "trust_child_darwin.odin",
     "\tdefer CFRelease(trust)\n",
     "\tdefer CFRelease(trust)\n\tif !harness_set_anchor(trust) { return .Failed }\n"),
)


class CheckError(Exception):
    """A failed prerequisite or verdict. Carries bounded text only."""

    def __init__(self, phase, text, mode="-", case="-"):
        super().__init__(text)
        self.phase = phase
        self.text = text
        self.mode = mode
        self.case = case


def show(value):
    text = value if isinstance(value, str) else repr(value)
    if len(text) > SHOW_TEXT_MAX:
        text = text[:SHOW_TEXT_MAX] + "...(+%d)" % (len(text) - SHOW_TEXT_MAX)
    return text


def say(text):
    print(text, flush=True)


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def read_json(path):
    size = path.stat().st_size
    if size > JSON_MAX_BYTES:
        raise CheckError("prerequisite", f"{path.name} too large")
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise CheckError("prerequisite", f"{path.name} unreadable: {type(exc).__name__}") from None


def no_symlink(path, what):
    if path.is_symlink():
        raise CheckError("prerequisite", f"{what} is a symlink: {path.name}")


# ---- prerequisites, manifest and source drift --------------------------------


def require_prerequisites():
    if sys.platform != "darwin":
        raise CheckError("prerequisite", "the Darwin native adapter needs macOS")
    for rel in ("mise.toml", SRC_REL, VENDOR_REL, "tests/provider_transport/loopback_tls/adapter-design.md"):
        if not (ROOT / rel).exists():
            raise CheckError("prerequisite", f"missing {rel}")
    for name in ("adapter-manifest.json", "cases.json", "fixture.py", "pki.py", "selfcheck.py", "README.md"):
        if not (HERE / name).is_file():
            raise CheckError("prerequisite", f"missing fixture prerequisite {name}")
    for name in TEMPLATE_NAMES:
        if not (HERE / "templates" / name).is_file():
            raise CheckError("prerequisite", f"missing template {name}")
    if not os.access("/usr/bin/openssl", os.X_OK):
        raise CheckError("prerequisite", "missing /usr/bin/openssl for the synthetic PKI")
    if shutil.which("mise") is None:
        raise CheckError("prerequisite", "mise is not on PATH (the pinned compiler is run through mise exec)")
    if not (ROOT / ".raven").is_dir():
        raise CheckError("prerequisite", ".raven is missing or not a directory")


def verify_sources(manifest):
    """Digest every input against the reviewed manifest; any extra or missing file fails."""
    src = ROOT / SRC_REL
    vendor = ROOT / VENDOR_REL
    for directory, rel in ((src, SRC_REL), (vendor, VENDOR_REL)):
        if directory.resolve() != (ROOT.resolve() / rel):
            raise CheckError("drift", f"{rel} does not resolve to itself")
    src_files = sorted(p.name for p in src.glob("*.odin") if not p.name.endswith("_test.odin"))
    want_src = sorted(pathlib.PurePosixPath(k).name for k in manifest["inputs"])
    if src_files != want_src or len(src_files) != EXPECTED_FILE_COUNT:
        raise CheckError("drift", "package file set differs from the manifest", case=show(sorted(set(src_files) ^ set(want_src))))
    vendor_files = sorted(p.name for p in vendor.glob("*.odin"))
    want_vendor = sorted(pathlib.PurePosixPath(k).name for k in manifest["vendor_http"])
    if vendor_files != want_vendor:
        raise CheckError("drift", "vendored http file set differs from the manifest", case=show(sorted(set(vendor_files) ^ set(want_vendor))))
    for group in ("inputs", "vendor_http"):
        for rel, digest in manifest[group].items():
            path = ROOT / rel
            no_symlink(path, "input")
            if sha256_bytes(path.read_bytes()) != digest:
                raise CheckError("drift", f"digest differs: {rel}")
    for rel, digest in manifest["templates"].items():
        path = HERE / rel
        no_symlink(path, "template")
        if sha256_bytes(path.read_bytes()) != digest:
            raise CheckError("drift", f"template digest differs: {rel}")
    for rel in ("cases.json",):
        if sha256_bytes((HERE / rel).read_bytes()) != manifest["frozen"][rel]:
            raise CheckError("drift", f"frozen file digest differs: {rel}")
    # The whole-file greps of the design: no trust evaluation call outside the
    # trust child, and resolver_cancel keeps its live guard.
    for name in src_files:
        text = (src / name).read_text(encoding="utf-8")
        for line in text.splitlines():
            if "SecTrustEvaluate" in line and ":: proc" not in line and name != "trust_child_darwin.odin":
                raise CheckError("drift", f"trust evaluation call outside the trust child: {name}")
    resolve = (src / "resolve_darwin.odin").read_text(encoding="utf-8")
    cancel = resolve.split("resolver_cancel :: proc(st: ^State) {", 1)
    if len(cancel) != 2 or "if r.live[i] {" not in cancel[1].split("\n}\n", 1)[0]:
        raise CheckError("drift", "resolver_cancel lost its live guard")


def read_text(path):
    return path.read_text(encoding="utf-8")


def span_of_s1(text):
    if text.count(S1_START) != 1:
        raise CheckError("drift", "S1 anchor is not a single match")
    start = text.index(S1_START)
    end = text.index(S1_END, start) + len(S1_END)
    return start, end


def apply_substitutions(name, text, manifest):
    """Apply every listed edit of one file. Each old text must match exactly once."""
    out = text
    if name in VENDOR_IMPORT_FILES:
        if out.count(VENDOR_IMPORT) != 1:
            raise CheckError("drift", f"S0 anchor is not a single match in {name}")
        out = out.replace(VENDOR_IMPORT, COLLECTION_IMPORT)
    if name == "resolve_darwin.odin":
        start, end = span_of_s1(out)
        if sha256_bytes(out[start:end].encode("utf-8")) != manifest["substitution_old"]["S1"]:
            raise CheckError("drift", "S1 old span digest differs")
        out = out[:start] + S1_NEW + out[end:]
    for ident, file_name, old, new in LINE_SUBS:
        if file_name != name:
            continue
        if out.count(old) != 1:
            raise CheckError("drift", f"{ident} anchor is not a single match in {name}")
        out = out.replace(old, new)
    return out


def reverse_substitutions(name, text):
    """Undo the listed edits of one staged file (used to prove nothing else changed)."""
    out = text
    for ident, file_name, old, new in reversed(LINE_SUBS):
        if file_name != name:
            continue
        if out.count(new) != 1:
            raise CheckError("stage", f"{ident} replacement is not a single match in staged {name}")
        out = out.replace(new, old)
    if name == "resolve_darwin.odin":
        if out.count(S1_NEW) != 1:
            raise CheckError("stage", "S1 replacement is not a single match in staged resolve_darwin.odin")
        # The old span is restored from the original below; mark it for the caller.
        out = out.replace(S1_NEW, "\x00S1\x00")
    if name in VENDOR_IMPORT_FILES:
        if out.count(COLLECTION_IMPORT) != 1:
            raise CheckError("stage", f"S0 replacement is not a single match in staged {name}")
        out = out.replace(COLLECTION_IMPORT, VENDOR_IMPORT)
    return out


def import_lines(text):
    return {line for line in text.splitlines() if line.startswith("import ") or line.startswith("foreign import ")}


def stage_package(run_dir, manifest):
    """Copy the 16 files, apply S0-S6, add the harness files, then re-verify the stage."""
    src = ROOT / SRC_REL
    names = sorted(pathlib.PurePosixPath(k).name for k in manifest["inputs"])
    originals = {}
    for name in names:
        path = src / name
        no_symlink(path, "package file")
        originals[name] = read_text(path)
    staged_expected = {}
    for name in names:
        staged_expected[name] = apply_substitutions(name, originals[name], manifest)
        write_private(run_dir / name, staged_expected[name])
    for template, staged_name in STAGED_TEMPLATES.items():
        write_private(run_dir / staged_name, read_text(HERE / "templates" / template))
    (run_dir / "host").mkdir(mode=0o700)
    write_private(run_dir / "host" / "main.odin", read_text(HERE / "templates" / "host_main.odin"))

    # Re-read the stage: exact file set, each file equal to the expected edit of
    # the original, every edit reversible back to the original bytes, and an
    # import set that changed only by the vendor collection swap.
    on_disk = sorted(p.name for p in run_dir.glob("*.odin"))
    want = sorted(list(names) + list(STAGED_TEMPLATES.values()))
    if on_disk != want:
        raise CheckError("stage", "staged file set differs", case=show(sorted(set(on_disk) ^ set(want))))
    for name in names:
        staged = read_text(run_dir / name)
        if staged != staged_expected[name]:
            raise CheckError("stage", f"staged bytes differ from the edit of the original: {name}")
        back = reverse_substitutions(name, staged)
        if name == "resolve_darwin.odin":
            start, end = span_of_s1(originals[name])
            back = back.replace("\x00S1\x00", originals[name][start:end])
        if back != originals[name]:
            raise CheckError("stage", f"a change outside the listed edits: {name}")
        added = import_lines(staged) - import_lines(originals[name])
        removed = import_lines(originals[name]) - import_lines(staged)
        allowed_add = {COLLECTION_IMPORT.strip()} if name in VENDOR_IMPORT_FILES else set()
        allowed_del = {VENDOR_IMPORT.strip()} if name in VENDOR_IMPORT_FILES else set()
        if added != allowed_add or removed != allowed_del:
            raise CheckError("stage", f"unexpected import change in {name}")
    for template, staged_name in STAGED_TEMPLATES.items():
        if read_text(run_dir / staged_name) != read_text(HERE / "templates" / template):
            raise CheckError("stage", f"staged template differs: {staged_name}")
    if read_text(run_dir / "host" / "main.odin") != read_text(HERE / "templates" / "host_main.odin"):
        raise CheckError("stage", "staged host differs")
    for path in run_dir.rglob("*"):
        if path.is_symlink():
            raise CheckError("stage", "symlink inside the run directory")


def write_private(path, text):
    descriptor = os.open(str(path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
        handle.write(text)


# ---- toolchain ---------------------------------------------------------------


def build_env(tmp):
    env = {k: v for k, v in os.environ.items() if k in BUILD_ENV_ALLOW or k.startswith("MISE_")}
    env["TMPDIR"] = env["TMP"] = env["TEMP"] = str(tmp)
    return env


def run_bounded(argv, cwd, env, timeout, log_path=None):
    try:
        result = subprocess.run(
            argv, cwd=str(cwd), env=env, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout, check=False,
        )
    except subprocess.TimeoutExpired:
        raise CheckError("toolchain", f"{pathlib.Path(argv[0]).name} timed out after {timeout}s") from None
    except OSError as exc:
        raise CheckError("toolchain", f"{pathlib.Path(argv[0]).name}: {type(exc).__name__}") from None
    text = result.stdout.decode("utf-8", "replace")
    if log_path is not None:
        log_path.write_text(text, encoding="utf-8")
    return result.returncode, text


def tail(text):
    lines = text.splitlines()[-BUILD_TAIL_LINES:]
    out = "\n".join(lines)
    return out[-BUILD_TAIL_BYTES:]


def pinned_odin(env):
    toml = read_text(ROOT / "mise.toml")
    match = re.search(r'^odin\s*=\s*"([^"]+)"', toml, re.M)
    if not match:
        raise CheckError("toolchain", "mise.toml does not pin odin")
    pinned = match.group(1)
    code, text = run_bounded(["mise", "exec", "--", "odin", "version"], ROOT, env, VERSION_TIMEOUT_S)
    if code != 0 or pinned not in text:
        raise CheckError("toolchain", f"odin does not match the pin {pinned}: {show(text.strip())}")
    return pinned


def build_host(run_dir, mode, env):
    out_dir = run_dir / "bin" / mode
    out_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
    binary = out_dir / "host"
    argv = [
        "mise", "exec", "--", "odin", "build", str(run_dir / "host"),
        f"-out:{binary}", f"-o:{mode}",
        "-define:NOKO_LAUNCH_ACCEPTANCE=true",
        f"-collection:{COLLECTION_NAME}={(ROOT / VENDOR_COLLECTION_REL).resolve()}",
    ]
    code, text = run_bounded(argv, ROOT, env, BUILD_TIMEOUT_S, run_dir / "logs" / f"build-{mode}.log")
    if code != 0 or not binary.is_file():
        say(tail(text))
        raise CheckError("build", f"odin build failed (exit {code})", mode=mode)
    return binary


# ---- the frozen case table ---------------------------------------------------


def load_cases(design_text):
    table = read_json(HERE / "cases.json")
    defaults = table["defaults"]
    cases = []
    for entry in table["cases"]:
        merged = json.loads(json.dumps(defaults))
        merged.update(entry)
        merged["timing"] = {**defaults["timing"], **entry.get("timing", {})}
        cases.append(merged)
    names = [c["name"] for c in cases]
    if len(names) != EXPECTED_CASE_COUNT or len(set(names)) != len(names):
        raise CheckError("table", "case table has missing or duplicate names", case=show(names))
    scenarios = {c["scenario"] for c in cases}
    if scenarios != set(fixture.SCENARIOS):
        raise CheckError("table", "fixture scenarios not all covered", case=show(sorted(scenarios ^ set(fixture.SCENARIOS))))
    in_doc = set()
    for line in design_text.splitlines():
        if line.startswith("| `"):
            first = line.split("|")[1]
            in_doc.update(re.findall(r"`([a-z_]+)`", first))
    if not set(names) <= in_doc:
        raise CheckError("table", "case missing in adapter-design.md", case=show(sorted(set(names) - in_doc)))
    for c in cases:
        if c["dest"] not in table["dests"]:
            raise CheckError("table", f"unknown destination in {c['name']}")
        pinned_equal = c["script_a"] == "pin"
        if pinned_equal == (c["name"] == "selection_mismatch"):
            raise CheckError("table", "only selection_mismatch may script a tuple that differs from the pin")
    return table, cases


def hex_v4(text):
    return ipaddress.IPv4Address(text).packed.hex()


def hex_v6(text):
    return ipaddress.IPv6Address(text).packed.hex()


# ---- loopback decoy listener (physical_peer_mismatch and the zero-accept rows) --


class Decoy:
    """A plain TCP listener on 127.0.0.1 that counts connections and bytes."""

    def __init__(self):
        self.accepted = 0
        self.bytes_in = 0
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            self._listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            self._listener.bind(("127.0.0.1", 0))
            self._listener.listen(4)
        except BaseException:
            self._listener.close()
            raise
        self.port = self._listener.getsockname()[1]
        self._thread = threading.Thread(target=self._loop, name="decoy", daemon=True)
        self._thread.start()

    def _loop(self):
        conns = []
        try:
            while not self._stop.is_set():
                ready, _, _ = select.select([self._listener] + conns, [], [], DECOY_POLL_S)
                for sock in ready:
                    if sock is self._listener:
                        conn, _peer = self._listener.accept()
                        with self._lock:
                            self.accepted += 1
                        if len(conns) >= DECOY_MAX_CONNECTIONS:
                            conn.close()
                        else:
                            conns.append(conn)
                        continue
                    try:
                        data = sock.recv(4096)
                    except OSError:
                        data = b""
                    if data:
                        with self._lock:
                            self.bytes_in += len(data)
                    else:
                        conns.remove(sock)
                        sock.close()
        finally:
            for sock in conns:
                sock.close()

    def stop(self):
        self._stop.set()
        self._thread.join(DECOY_JOIN_S)
        alive = self._thread.is_alive()
        self._listener.close()
        if alive:
            raise CheckError("cleanup", "decoy thread did not join")
        with self._lock:
            return self.accepted, self.bytes_in


# ---- one host process --------------------------------------------------------


class Reader(threading.Thread):
    def __init__(self, stream, out):
        super().__init__(name="host-stdout", daemon=True)
        self.stream = stream
        self.out = out

    def run(self):
        total = 0
        try:
            while True:
                line = self.stream.readline(LINE_MAX + 1)
                if not line:
                    break
                total += len(line)
                if len(line) > LINE_MAX or total > OUTPUT_MAX:
                    self.out.put(("overflow", ""))
                    break
                self.out.put(("line", line.decode("utf-8", "replace").rstrip("\n")))
        except (ValueError, OSError):
            pass  # the pipe was closed under the reader during teardown
        finally:
            self.out.put(("eof", ""))


def children_of(pid):
    code = subprocess.run(
        ["/bin/ps", "-axo", "pid=,ppid="], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, timeout=PS_TIMEOUT_S, check=False,
    )
    if code.returncode != 0:
        raise CheckError("cleanup", "ps failed while counting children")
    kids = []
    for line in code.stdout.decode("ascii", "replace").splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1] == str(pid):
            kids.append(parts[0])
    return kids


def kill_group(proc):
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError, OSError):
        pass
    try:
        proc.wait(KILL_WAIT_S)
    except subprocess.TimeoutExpired:
        raise CheckError("cleanup", "host process did not die") from None


def run_host(binary, args, case_dir, tmp, fx, case, mode, log_path):
    """Run one case process to completion. Returns the key=value records."""
    needs_sync = case["trigger"] != "none" or case["stream"] == "stop_first"
    env = {"TMPDIR": str(tmp), "TMP": str(tmp), "TEMP": str(tmp)}
    err_file = open(log_path, "wb")
    proc = subprocess.Popen(
        [str(binary)] + args, cwd=str(case_dir), env=env, stdin=subprocess.PIPE,
        stdout=subprocess.PIPE, stderr=err_file, start_new_session=True,
    )
    q = queue.Queue()
    reader = Reader(proc.stdout, q)
    reader.start()
    records = {}
    seen = {"streamed": 0, "final": 0, "result": False}

    def reply():
        proc.stdin.write(SYNC_REPLY)
        proc.stdin.flush()

    try:
        deadline = time.monotonic() + CASE_TIMEOUT_S
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                raise CheckError("watchdog", f"no completion within {CASE_TIMEOUT_S}s", mode, case["name"])
            try:
                kind, line = q.get(timeout=min(left, 0.5))
            except queue.Empty:
                continue
            if kind == "eof":
                break
            if kind == "overflow":
                raise CheckError("record", "host output exceeded its bound", mode, case["name"])
            if line.startswith("FAIL "):
                raise CheckError("host", show(line), mode, case["name"])
            if line.startswith("SYNC "):
                label = line[5:]
                if label == "streamed":
                    if not needs_sync or not case["mark"] or seen["streamed"]:
                        raise CheckError("sync", "unexpected SYNC streamed", mode, case["name"])
                    seen["streamed"] += 1
                    fx.mark(case["mark"])  # first, so zero application bytes after it is judged
                    reply()
                elif label == "final":
                    seen["final"] += 1
                    kids = children_of(proc.pid)
                    records["children"] = str(len(kids))
                    reply()
                else:
                    raise CheckError("sync", f"unknown SYNC {show(label)}", mode, case["name"])
                continue
            if line == "RESULT done":
                seen["result"] = True
                continue
            key, sep, value = line.partition("=")
            if not sep or not RECORD_KEY.match(key):
                raise CheckError("record", f"malformed record {show(line)}", mode, case["name"])
            if key in records:
                raise CheckError("record", f"duplicate record {key}", mode, case["name"])
            records[key] = value
        try:
            code = proc.wait(HOST_EXIT_S)
        except subprocess.TimeoutExpired:
            raise CheckError("watchdog", "host did not exit", mode, case["name"]) from None
        if code != 0:
            raise CheckError("host", f"host exit status {code}", mode, case["name"])
        if not seen["result"] or seen["final"] != 1:
            raise CheckError("record", "host ended without its final records", mode, case["name"])
        if needs_sync and seen["streamed"] != 1:
            raise CheckError("sync", "the streamed sync point never happened", mode, case["name"])
        return records
    finally:
        try:
            if proc.poll() is None:
                kill_group(proc)
            else:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)  # any helper left in the group
                except (ProcessLookupError, PermissionError, OSError):
                    pass
        finally:
            for stream in (proc.stdin, proc.stdout):
                try:
                    stream.close()
                except OSError:
                    pass
            reader.join(KILL_WAIT_S)
            err_file.close()


# ---- judging -----------------------------------------------------------------


class Judge:
    def __init__(self):
        self.fails = []

    def eq(self, code, expected, actual):
        if expected != actual:
            self.fails.append(f"{code}: expected {show(expected)} actual {show(actual)}")

    def true(self, code, value):
        if not value:
            self.fails.append(f"{code}: not satisfied")


def expected_origin(table, case):
    return table["dests"][case["dest"]]["origin"].replace("{model}", case["model"])


def client_sndbuf_bytes(case):
    """Client send buffer of a blocked transfer. Zero keeps the OS default."""
    return BLOCKED_SNDBUF_BYTES if case["scenario"] in fixture.HEAD_ONLY_SCENARIOS else 0


def judge_case(table, case, rec, obs, fx, decoy, port, decoy_port, body):
    j = Judge()
    tup = table["tuples"]
    authority = table["dests"][case["dest"]]["authority"]
    origin = expected_origin(table, case)
    chunks = fx.chunks
    total = sum(len(c) for c in chunks)
    pin_hex = hex_v4(tup["pin"])
    kind = case["check"]

    # ---- client side, from the host records
    j.eq("open", "Ok", rec.get("open"))
    j.eq("reserve", "Ok", rec.get("reserve"))
    j.eq("authority", authority, rec.get("authority"))
    j.eq("R.err", case["err"], rec.get("R.err"))
    j.eq("R.phase", case["phase"], rec.get("R.phase"))
    j.eq("R.status", str(case["status"]), rec.get("R.status"))
    j.eq("PRE.ok", "true", rec.get("PRE.ok"))
    j.eq("PRE.fault", case["fault"], rec.get("PRE.fault"))
    j.eq("PRE.stage", "Secure" if case["fault"] == "None" else "Terminal", rec.get("PRE.stage"))
    j.eq("PRE.dials", "1", rec.get("PRE.dials"))
    j.eq("PRE.connects", "1", rec.get("PRE.connects"))
    j.eq("PRE.resolver_starts", "1", rec.get("PRE.resolver_starts"))
    j.eq("PRE.pin_set", "true", rec.get("PRE.pin_set"))
    for key in ("alloc_failed", "cleanup_failed", "reentry"):
        j.eq(f"PRE.{key}", "false", rec.get(f"PRE.{key}"))
    j.eq("PRE.io_failed", "true" if case.get("io_failed") else "false", rec.get("PRE.io_failed"))
    j.eq("PRE.clock", "None", rec.get("PRE.clock"))
    if case["writes"] == "none":
        j.eq("PRE.writes", "0", rec.get("PRE.writes"))
        j.eq("PRE.possible_write", "false", rec.get("PRE.possible_write"))
    else:
        j.true("PRE.writes>0", rec.get("PRE.writes", "0").isdigit() and int(rec["PRE.writes"]) > 0)
        j.eq("PRE.possible_write", "true", rec.get("PRE.possible_write"))

    # ---- resource ownership
    j.eq("POST.handle_nil", "true", rec.get("POST.handle_nil"))
    j.eq("POST.inspect_ok", "false", rec.get("POST.inspect_ok"))
    j.eq("POST.supervised", "true", rec.get("POST.supervised"))
    j.eq("FD.after", rec.get("FD.before"), rec.get("FD.after"))
    j.eq("ALLOC.live", "0", rec.get("ALLOC.live"))
    j.eq("ALLOC.bad_free", "0", rec.get("ALLOC.bad_free"))
    j.eq("children", "0", rec.get("children"))

    # ---- scripted resolver, mapped connect, peer check
    j.eq("T.resolve_calls", "1", rec.get("T.resolve_calls"))
    j.eq("T.events_total", "2", rec.get("T.events_total"))
    j.eq("T.events_consumed", "2", rec.get("T.events_consumed"))
    j.eq("T.records_delivered", "2", rec.get("T.records_delivered"))
    j.eq("T.resolve_refused", "false", rec.get("T.resolve_refused"))
    j.eq("T.query_mismatch", "false", rec.get("T.query_mismatch"))
    j.eq("T.map_calls", "1", rec.get("T.map_calls"))
    j.eq("T.sndbuf_bytes", str(0 if kind == "no_connection" else client_sndbuf_bytes(case)), rec.get("T.sndbuf_bytes"))
    if kind == "no_connection":
        j.eq("T.map_refused", "true", rec.get("T.map_refused"))
        j.eq("T.map_pin", hex_v4(tup["wrong_selection"]), rec.get("T.map_pin"))
        j.eq("T.map_target_port", "0", rec.get("T.map_target_port"))
        j.eq("T.peer_calls", "0", rec.get("T.peer_calls"))
    else:
        j.eq("T.map_refused", "false", rec.get("T.map_refused"))
        j.eq("T.map_pin", pin_hex, rec.get("T.map_pin"))
        j.true("T.peer_calls>0", rec.get("T.peer_calls", "0").isdigit() and int(rec["T.peer_calls"]) > 0)
        j.eq("T.physical_ok", "true", rec.get("T.physical_ok"))
        j.eq("T.physical_addr", LOOPBACK_V4_HEX, rec.get("T.physical_addr"))
        if kind == "decoy_peer":
            j.eq("T.map_target_port", str(decoy_port), rec.get("T.map_target_port"))
            j.eq("T.physical_port", str(decoy_port), rec.get("T.physical_port"))
            j.eq("T.physical_mismatch", "true", rec.get("T.physical_mismatch"))
            j.eq("T.returned_ok", "false", rec.get("T.returned_ok"))
        else:
            j.eq("T.map_target_port", str(port), rec.get("T.map_target_port"))
            j.eq("T.physical_port", str(port), rec.get("T.physical_port"))
            j.eq("T.physical_mismatch", "false", rec.get("T.physical_mismatch"))
            j.eq("T.returned_ok", "true", rec.get("T.returned_ok"))
            j.eq("T.returned_addr", hex_v4(tup["logical_other_addr"]) if case["peer"] == "wrong_address" else pin_hex, rec.get("T.returned_addr"))
            j.eq("T.returned_port", str(tup["logical_other_port"]) if case["peer"] == "wrong_port" else str(PUBLIC_PORT), rec.get("T.returned_port"))

    # ---- stream, response and control records
    stream_total = rec.get("S.total", "")
    stream_hex = rec.get("S.hex", "")
    j.eq("S.overflow", "false", rec.get("S.overflow"))
    j.eq("C.cancel", "1" if case["trigger"] == "cancel" else "0", rec.get("C.cancel"))
    j.eq("C.revoke", "1" if case["trigger"] == "revoke" else "0", rec.get("C.revoke"))
    joined = b"".join(chunks)
    rule = case["committed"]
    if case["err"] == "None":
        j.eq("R.committed", "0", rec.get("R.committed"))
        j.eq("R.resp_status", str(case["resp_status"]), rec.get("R.resp_status"))
        if case["check"] == "redirect":
            j.eq("R.resp_count", "0", rec.get("R.resp_count"))
            j.eq("S.total", "0", stream_total)
            j.eq("S.calls", "0", rec.get("S.calls"))
        else:
            j.eq("R.resp_count", str(total), rec.get("R.resp_count"))
            j.eq("S.total", str(total), stream_total)
            j.eq("S.hex", joined.hex(), stream_hex)
        j.eq("R.decided", "1", rec.get("R.decided"))
        j.eq("R.head_status", str(case["resp_status"]), rec.get("R.head_status"))
    else:
        j.eq("R.resp_status", "0", rec.get("R.resp_status"))
        committed = rec.get("R.committed", "")
        if rule == "zero":
            j.eq("R.committed", "0", committed)
            j.eq("S.total", "0", stream_total)
        elif rule == "first_chunk":
            j.eq("R.committed", str(len(chunks[0])), committed)
            j.eq("S.total", str(len(chunks[0])), stream_total)
            j.eq("S.hex", chunks[0].hex(), stream_hex)
        elif rule == "prefix":
            sums = [sum(len(c) for c in chunks[:k]) for k in range(1, len(chunks))]
            j.true("R.committed is an exact chunk prefix", committed.isdigit() and int(committed) in sums)
            j.eq("S.total", committed, stream_total)
            if committed.isdigit() and int(committed) <= len(joined):
                j.eq("S.hex", joined[: int(committed)].hex(), stream_hex)
        else:
            j.fails.append(f"unknown committed rule {show(rule)}")

    # ---- peer side, from the final fixture evidence
    expect_accepted = 0 if kind in ("no_connection", "decoy_peer") else 1
    j.eq("peer.accepted", expect_accepted, obs["accepted"])
    j.eq("peer.second_dial", False, obs["second_dial"])
    d_accepted, d_bytes = decoy
    j.eq("decoy.accepted", 1 if kind == "decoy_peer" else 0, d_accepted)
    j.eq("decoy.bytes", 0, d_bytes)
    conns = obs["connections"]
    if expect_accepted == 0:
        j.eq("peer.connections", 0, len(conns))
        return j.fails, summary(case, rec, obs, decoy)
    if len(conns) != 1:
        j.fails.append(f"peer.connections: expected 1 actual {len(conns)}")
        return j.fails, summary(case, rec, obs, decoy)
    c = conns[0]
    if kind != "logical_peer":  # no ClientHello was ever sent there
        j.eq("peer.sni", authority, c["sni"])
    app_zero = kind in ("refused", "stall", "sni_denied", "logical_peer")
    if app_zero:
        j.eq("peer.handshake_completed", False, c["handshake_completed"])
        j.eq("peer.app_bytes_in", 0, c["app_bytes_in"])
        j.eq("peer.request_head_complete", False, c["request_head_complete"])
    if kind in ("refused", "stall"):
        j.eq("fixture.evaluate", [], fx.evaluate())
    if kind == "logical_peer":
        j.eq("peer.handshake_bytes_in", 0, c["handshake_bytes_in"])
        j.eq("peer.bytes_out", 0, c["bytes_out"])
    if kind == "stall":
        j.true("peer.client hello read", c["handshake_bytes_in"] > 0)
        j.eq("peer.handshake_bytes_sent", 0, c["handshake_bytes_sent"])
    if kind == "sni_denied":
        j.eq("peer.sni_denied", True, c["sni_denied"])
    if app_zero:
        return j.fails, summary(case, rec, obs, decoy)

    # A request reached the peer: method, target, Host and body are exact.
    j.eq("peer.handshake_completed", True, c["handshake_completed"])
    j.eq("peer.method", "POST", c["request_method"])
    j.eq("peer.path", origin, c["request_target"])
    j.eq("peer.host", [authority], c["host_values"])
    j.eq("peer.content_length", len(body), c["content_length"])
    j.eq("peer.request_error", None, c["request_error"])
    if kind == "blocked":
        j.eq("peer.request_head_complete", True, c["request_head_complete"])
        j.eq("peer.request_complete", False, c["request_complete"])
        j.true("peer.partial body", c["body_bytes_in"] < len(body))
        return j.fails, summary(case, rec, obs, decoy)
    j.eq("peer.request_complete", True, c["request_complete"])
    j.eq("peer.body_bytes_in", len(body), c["body_bytes_in"])
    j.eq("peer.body_sha256", sha256_bytes(body), c["body_sha256"])
    if kind in ("stream_ok", "redirect"):
        j.eq("fixture.evaluate", [], fx.evaluate())
    if kind == "stream_ok":
        j.eq("peer.close_kind", "close_notify", c["close_kind"])
        j.eq("peer.chunks_sent", len(chunks), c["chunks_sent"])
        j.eq("peer.terminal_sent", True, c["terminal_sent"])
    elif kind == "redirect":
        j.eq("peer.redirect_sent", True, c["redirect_sent"])
    elif kind == "delayed":
        j.eq("peer.bytes_out", 0, c["bytes_out"])
    elif kind == "trickle":
        j.true("peer.bytes_out within the trickle bound", c["bytes_out"] <= fixture.Timing().trickle_max_bytes)
        j.eq("peer.terminal_sent", False, c["terminal_sent"])
        j.eq("peer.chunks_sent", 0, c["chunks_sent"])
    elif kind == "slow":
        j.true("peer.chunks_sent counted", 1 <= c["chunks_sent"] <= len(chunks))
        j.eq("peer.app_bytes_after_request", 0, c["app_bytes_after_request"])
    elif kind == "late":
        j.eq("peer.chunks_sent", 1, c["chunks_sent"])
        j.eq("peer.app_bytes_after_request", 0, c["app_bytes_after_request"])
    elif kind == "hold_stopped":
        j.eq("peer.app_bytes_after_mark", 0, fx.app_bytes_in_after(case["mark"], 1))
        j.eq("peer.app_bytes_after_request", 0, c["app_bytes_after_request"])
        j.eq("peer.chunks_sent", 1, c["chunks_sent"])
    elif kind == "truncated":
        j.eq("peer.close_kind", "truncated_no_close_notify", c["close_kind"])
    return j.fails, summary(case, rec, obs, decoy)


def summary(case, rec, obs, decoy):
    conn = obs["connections"][0] if obs["connections"] else {}
    return {
        "client": {k: rec.get(k) for k in ("R.err", "R.phase", "PRE.fault", "PRE.stage", "PRE.writes", "R.committed", "R.resp_status")},
        "peer": {
            "accepted": obs["accepted"],
            "sni": conn.get("sni"),
            "handshake": conn.get("handshake_completed"),
            "app_bytes_in": conn.get("app_bytes_in"),
            "close": conn.get("close_kind"),
        },
        "decoy": list(decoy),
    }


# ---- one case ----------------------------------------------------------------


def run_case(table, case, mode, binary, run_dir, pkis):
    name = case["name"]
    authority = table["dests"][case["dest"]]["authority"]
    origin = expected_origin(table, case)
    tup = table["tuples"]
    body = (case["body"] * case["body_repeat"]).encode("ascii")
    case_dir = run_dir / "cases" / mode / name
    case_dir.mkdir(parents=True, mode=0o700)
    tmp = case_dir / "tmp"
    tmp.mkdir(mode=0o700)
    pki = pkis[case["dest"]]
    anchor = ssl.PEM_cert_to_DER_cert(read_text(pki.ca_pem))
    descriptor = os.open(str(case_dir / "anchor.der"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "wb") as handle:
        handle.write(anchor)

    expect = fixture.Expect.for_body(body, sni=authority, method="POST", path=origin, host=authority)
    timing = fixture.Timing(**case["fixture_timing"])
    fx = fixture.Fixture(
        pki, case["scenario"], expect=expect, timing=timing, lifetime_s=FIXTURE_LIFETIME_S,
        deny_sni=authority if case["deny_sni"] else None,
    )
    decoy = Decoy()
    decoy_result = None
    started = False
    try:
        fx.start()
        started = True
        script_a = hex_v4(tup["pin"] if case["script_a"] == "pin" else tup[case["script_a"]])
        logical_addr = hex_v4(tup["logical_other_addr"] if case["peer"] == "wrong_address" else tup["pin"])
        logical_port = tup["logical_other_port"] if case["peer"] == "wrong_port" else PUBLIC_PORT
        t = case["timing"]
        args = [
            f"dest={case['dest']}", f"model={case['model']}", f"origin={origin}",
            f"body={case['body']}", f"body_repeat={case['body_repeat']}",
            f"trigger={case['trigger']}", f"stream={case['stream']}", f"peer={case['peer']}",
            f"listen={fx.port}", f"decoy={decoy.port}",
            f"pin={hex_v4(tup['pin'])}", f"a={script_a}", f"aaaa={hex_v6(tup['aaaa'])}",
            f"logical={logical_addr}", f"logical_port={logical_port}",
            f"connect_ms={t['connect_ms']}", f"request_ms={t['request_ms']}",
            f"idle_ms={t['idle_ms']}", f"end_ms={t['end_ms']}",
            f"sndbuf_bytes={client_sndbuf_bytes(case)}",
        ]
        rec = run_host(binary, args, case_dir, tmp, fx, case, mode, run_dir / "logs" / f"{mode}-{name}.err")
        obs = fx.finish()
        started = False
        decoy_result = decoy.stop()
        fails, paired = judge_case(table, case, rec, obs, fx, decoy_result, fx.port, decoy.port, body)
    except fixture.FixtureError as exc:
        raise CheckError("fixture", show(str(exc)), mode, name) from None
    finally:
        if started:
            try:
                fx.stop()
            except fixture.FixtureError:
                pass
        if decoy_result is None:
            try:
                decoy.stop()
            except CheckError:
                pass
    return fails, paired


# ---- main flow -----------------------------------------------------------------


def make_pkis(run_dir, table):
    pkis = {}
    for index, (dest, info) in enumerate(sorted(table["dests"].items())):
        parent = run_dir / "pki" / f"a{index}"
        parent.mkdir(parents=True, mode=0o700)
        try:
            pkis[dest] = Pki.generate(parent, domain=info["authority"])
        except PkiError as exc:
            raise CheckError("pki", f"{dest}: {show(str(exc))}") from None
    return pkis


def preflight(binary, table, env_tmp):
    """No-launch: production answer_select must accept the synthetic tuples."""
    tup = table["tuples"]
    for label, first in (("script", tup["pin"]), ("wrong", tup["wrong_selection"])):
        args = [
            "mode=preflight", f"a={hex_v4(first)}", f"aaaa={hex_v6(tup['aaaa'])}",
            f"pin={hex_v4(tup['pin'])}", f"logical={hex_v4(tup['logical_other_addr'])}",
        ]
        code, text = run_bounded([str(binary)] + args, ROOT, {"TMPDIR": str(env_tmp)}, PREFLIGHT_TIMEOUT_S)
        records = dict(line.split("=", 1) for line in text.splitlines() if "=" in line)
        if code != 0 or records.get("PREFLIGHT.denial") != "None" or records.get("PREFLIGHT.pin") != hex_v4(first):
            raise CheckError("preflight", f"answer_select refused the {label} tuples: {show(text.strip())}")
        if records.get("PREFLIGHT.logical_public") != "true" or records.get("PREFLIGHT.pin_public") != "true":
            raise CheckError("preflight", "a synthetic tuple is not public")


def execute():
    require_prerequisites()
    manifest = read_json(HERE / "adapter-manifest.json")
    verify_sources(manifest)
    design_text = read_text(HERE / "adapter-design.md")
    table, cases = load_cases(design_text)

    raven = (ROOT / ".raven").resolve()
    if not raven.is_dir() or raven.stat().st_uid != os.getuid():
        raise CheckError("prerequisite", ".raven is not a directory owned by this user")
    run_dir = pathlib.Path(tempfile.mkdtemp(prefix=RUN_PREFIX, dir=str(raven))).resolve()
    try:
        os.chmod(run_dir, 0o700)
        for sub in ("tmp", "logs", "bin", "cases", "pki"):
            (run_dir / sub).mkdir(mode=0o700)
        say(f"run directory: .raven/{run_dir.name}")
        env = build_env(run_dir / "tmp")
        pinned = pinned_odin(env)
        say(f"compiler pin: odin {pinned}")
        stage_package(run_dir, manifest)
        say("stage: 16 files edited by S0-S6 only, 3 harness files, 1 host; verified against the originals")
        binaries = {mode: build_host(run_dir, mode, env) for mode in MODES}
        say("build: " + ", ".join(f"-o:{m}" for m in MODES))
        preflight(binaries[MODES[0]], table, run_dir / "tmp")
        say("preflight: answer_select accepts the synthetic tuples")
        pkis = make_pkis(run_dir, table)
        say(f"pki: {len(pkis)} disposable authorities, trusted only per case")

        matrix = {}
        failures = []
        for mode in MODES:
            for case in cases:
                key = (mode, case["name"])
                try:
                    fails, paired = run_case(table, case, mode, binaries[mode], run_dir, pkis)
                except CheckError as exc:
                    exc.mode, exc.case = (exc.mode if exc.mode != "-" else mode), (exc.case if exc.case != "-" else case["name"])
                    matrix[key] = "FAIL"
                    failures.append(f"{exc.mode} {exc.case} [{exc.phase}] {exc.text}")
                    say(f"FAIL {mode} {case['name']} [{exc.phase}] {exc.text}")
                    continue
                matrix[key] = "FAIL" if fails else "PASS"
                say(f"{matrix[key]} {mode} {case['name']} {json.dumps(paired, sort_keys=True)}")
                for text in fails:
                    failures.append(f"{mode} {case['name']} {text}")
                    say(f"  - {text}")
        missing = [(m, c["name"]) for m in MODES for c in cases if (m, c["name"]) not in matrix]
        say("matrix:")
        for mode in MODES:
            row = " ".join(f"{c['name']}={matrix.get((mode, c['name']), 'MISSING')}" for c in cases)
            say(f"  -o:{mode} {row}")
        if missing:
            failures.append(f"missing cells: {show(missing)}")
        if failures:
            raise CheckError("verdict", f"{len(failures)} failure(s)")
        say(f"PASS: {len(MODES) * len(cases)} cells ({len(cases)} cases x {len(MODES)} modes)")
    finally:
        cleanup(run_dir, raven)


def cleanup(run_dir, raven):
    """Remove only this run's own directory."""
    if run_dir.parent != raven or not run_dir.name.startswith(RUN_PREFIX) or run_dir.is_symlink():
        say("cleanup refused: unexpected run directory")
        return
    shutil.rmtree(run_dir, ignore_errors=False)


def main():
    try:
        execute()
    except CheckError as exc:
        say(f"CHECK FAILED [{exc.phase}] mode={exc.mode} case={exc.case}: {show(exc.text)}")
        return 1
    except OSError as exc:
        say(f"CHECK FAILED [io] {type(exc).__name__}: {show(str(exc))}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
