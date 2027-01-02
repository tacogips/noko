#!/usr/bin/env python3
"""Content-addressed evidence for individual Noko model and proof commands."""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import run_checks as checks  # noqa: E402


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def label(path):
    return str(path.relative_to(ROOT) if path.is_relative_to(ROOT) else path)


def sources(path, seen):
    path = path.resolve(strict=True)
    key = label(path)
    if key in seen:
        return
    seen[key] = digest(path)
    data = path.read_text()
    if path.suffix == ".qnt":
        for name in re.findall(r'\bfrom\s+"([^"]+)"', data):
            sibling = path.parent / name
            sources(sibling if name.endswith(".qnt") else Path(str(sibling) + ".qnt"), seen)
    else:
        # Resolve every possible local source when multiple proofs share a module
        # name. External modules are covered by the toolchain and LEAN_PATH.
        for module in re.findall(r'(?m)^\s*(?:public\s+)?import\s+(?:all\s+)?([\w.]+)', data):
            name = module.replace(".", "/") + ".lean"
            candidates = {path.parent / name, ROOT / name, Path(os.getenv("RAVEN_LEAN_SRC", ROOT)) / name}
            for parent in (path.parent, *path.parents):
                candidates.add(parent / "proofs" / name)
                candidates.add(parent / name)
                if parent == ROOT:
                    break
            for directory in os.environ.get("LEAN_PATH", "").split(os.pathsep):
                if directory:
                    candidates.add(Path(directory) / name)
                    obj = Path(directory) / Path(name).with_suffix(".olean")
                    if obj.is_file():
                        seen[label(obj.resolve())] = digest(obj)
            for source in candidates:
                if source.is_file():
                    sources(source, seen)
            if not any(s.is_file() for s in candidates) and module.split(".")[0] not in {"Std", "Init", "Lean", "Lake"}:
                raise ValueError(f"unresolved Lean import {module} in {path}")


def git(directory, *args):
    return subprocess.check_output(["git", "-C", directory, *args], text=True).strip()


PLACE_SENSITIVE = re.compile(
    r"\b(?:IO|EIO|BaseIO|System|FS|include_str|initialize|builtin_initialize|"
    r"load_dynlib|extern|run_cmd|run_elab|run_meta|run_tac|by_elab|elab|elab_rules|"
    r"macro|macro_rules|syntax|declare_syntax_cat|simproc|dsimproc|native_decide|"
    r"implemented_by|unsafe|unsafeIO|unsafeEIO|unsafeBaseIO)\b"
    r"|#(?!(?:print|check)\b)\w+|\bimport\s+(?:all\s+)?(?:Lean|Lake)\b"
)


def sees_place(text):
    return bool(PLACE_SENSITIVE.search(text))


def raven_identity(binary):
    """Use a matching build receipt to ignore the embedded checkout path."""
    found = digest(binary)
    try:
        receipt = json.loads((ROOT / "bin/.raven-bootstrap.json").read_text())
        if receipt["executable"] != found:
            return found
        built = {name: receipt[name] for name in ("pin", "sources", "mode", "recipe")}
        odin = receipt["odin"]
        if (not isinstance(odin, list) or len(odin) != 3
                or not all(isinstance(entry, str) and entry for entry in odin)
                or not all(isinstance(built[name], str) and built[name] for name in ("pin", "mode", "recipe"))
                or not isinstance(built["sources"], dict) or not built["sources"]
                or not all(isinstance(value, str) and value for value in built["sources"].values())):
            return found
        built["odin"] = odin[1:]
    except (OSError, ValueError, KeyError, TypeError):
        return found
    return "sources:" + hashlib.sha256(json.dumps(built, sort_keys=True).encode()).hexdigest()


def fingerprint(argv, spec, timeout, raven, revision, extra=()):
    files = {}
    sources(spec, files)
    for item in extra:
        files[label(item.resolve())] = digest(item)
    tools = {"raven": raven_identity(raven)}
    for name in ("lean", "quint"):
        tool = shutil.which(name)
        if tool:
            tools[name] = digest(Path(tool).resolve())
    options = {name: os.environ.get(name) for name in
               ("LEAN_PATH", "LEAN_SYSROOT", "RAVEN_LEAN_SRC", "RAVEN_VEIL_HOME", "RAVEN_RUNNER")}
    for name in ("lean-toolchain", "lake-manifest.json", "raven.json"):
        if (ROOT / name).is_file():
            files[name] = digest(ROOT / name)
    record = dict(version=1, files=files, argv=argv, seconds=timeout, raven=revision, tools=tools, env=options)
    if any(Path(name).suffix == ".lean" and sees_place((ROOT / name).read_text()) for name in files):
        record["place"] = str(ROOT)
    # The approval gate verifies an immutable copy of the current proof.
    # Do not key the same capture on a new random run directory each time.
    run_dir = os.environ.get("RAVEN_RUN_DIR")
    if run_dir and spec.suffix == ".lean":
        capture = (Path(run_dir) / "capture").resolve()
        if spec.resolve().is_relative_to(capture):
            logical = spec.resolve().relative_to(capture)
            if digest(ROOT / logical) != files[label(spec.resolve())]:
                raise ValueError("captured proof no longer matches checkout")
            files[str(logical)] = files.pop(label(spec.resolve()))
            record["argv"] = [str(logical) if arg == str(spec) else arg for arg in argv]
    key = hashlib.sha256(json.dumps(record, sort_keys=True).encode()).hexdigest()
    return key, record


@contextlib.contextmanager
def locked(path, exclusive=True):
    with path.open("a") as f:
        fcntl.flock(f, fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH)
        yield


@contextlib.contextmanager
def budget(alone):
    if os.environ.get("NOKO_CHECK_IN_SLOT") == "1":
        with checks.heavy_lock(alone):
            yield
    else:
        with checks.pool.Control() as control:
            slot = checks.take_slot(control)
        with slot, checks.heavy_lock(alone):
            yield


def run(argv, limit, log):
    with log.open("wb") as out:
        process = subprocess.Popen(argv, cwd=ROOT, stdout=out, stderr=subprocess.STDOUT,
                                   stdin=subprocess.DEVNULL, start_new_session=True)
        try:
            return process.wait(timeout=limit)
        except subprocess.TimeoutExpired:
            return 124
        finally:
            # No solver or JVM may survive a search, including a timed-out one.
            with contextlib.suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                pass
            with contextlib.suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGKILL)
            process.wait()


def report(row, reused=False):
    log = Path(row["log"])
    if log.is_file() and digest(log) == row["logHash"]:
        with log.open("rb") as f:
            shutil.copyfileobj(f, sys.stdout.buffer)
    print(f"formal {'reuse' if reused else 'run'} {row['result']} {row['key']} {log}", file=sys.stderr)
    return row["exit"]


def trace_files(target):
    pattern = re.escape(target.name).replace(re.escape("{test}"), ".+").replace(re.escape("{seq}"), "[0-9]+")
    return [item for item in target.parent.glob("*.itf.json") if re.fullmatch(pattern, item.name)]


def execute(folder, fingerprint_fn, argv, limit, reason="", prerequisite=None, traces=None):
    key, inputs = fingerprint_fn()
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    index = folder / (key + ".json")
    with locked(folder / (key + ".lock")):
        previous = json.loads(index.read_text()) if index.exists() else None
        if previous and previous["key"] == key and previous["inputs"] == inputs:
            if previous["result"] == "no verdict" or (previous["result"] == "killed" and previous["retry"]):
                return report(previous, True)
            log = Path(previous["log"])
            if previous["result"] == "passed" and previous["exit"] == 0 and log.is_file() and digest(log) == previous["logHash"]:
                artifacts = previous["artifacts"]
                if all(Path(p).is_file() and digest(Path(p)) == h for p, h in artifacts.items()):
                    for p in artifacts:
                        if p.endswith(".zip"):
                            with zipfile.ZipFile(p) as archive:
                                for name in archive.namelist():
                                    if Path(name).name != name or not name.endswith(".itf.json"):
                                        raise ValueError("invalid cached ITF path")
                                    with (traces.parent / name).open("xb") as out:
                                        out.write(archive.read(name))
                        else:
                            shutil.copyfile(p, traces.parent / Path(p).name)
                    return report(previous, True)
        if prerequisite:
            prerequisite()
        retry = bool(previous and previous["result"] == "killed")
        while True:
            attempt = Path(tempfile.mkdtemp(prefix=key[:12] + ".", dir=folder))
            log = attempt / "output.log"
            started = time.time()
            with budget(retry):
                if fingerprint_fn()[0] != key:
                    raise ValueError("formal inputs changed while waiting")
                command = list(argv)
                if traces is not None:
                    # Isolate new traces, including when a killed search is retried.
                    command[command.index("--out-itf") + 1] = str(attempt / traces.name)
                status = run(command, limit, log)
            result = "failed"
            if status == 0:
                result = "passed"
            elif status in (124, 3):
                result = "no verdict"
            elif status in (-signal.SIGKILL, 137):
                result = "killed"
            if fingerprint_fn()[0] != key:
                result, status = "changed inputs", 1
            artifacts = {}
            if result == "passed" and traces is not None:
                items = trace_files(attempt / traces.name)
                if items:
                    bundle = attempt / "traces.zip"
                    with zipfile.ZipFile(bundle, "x", zipfile.ZIP_DEFLATED, compresslevel=1) as archive:
                        for item in items:
                            archive.write(item, item.name)
                            shutil.move(item, traces.parent / item.name)
                    artifacts[str(bundle)] = digest(bundle)
                else:
                    result, status = "missing traces", 1
            row = dict(key=key, inputs=inputs, result=result, exit=status, log=str(log), logHash=digest(log),
                       retry=retry, reason=reason, started=started, finished=time.time(), artifacts=artifacts)
            manifest = attempt / "result.json"
            manifest.write_text(json.dumps(row, sort_keys=True, indent=2) + "\n")
            temp = index.with_suffix(".next")
            shutil.copyfile(manifest, temp)
            temp.replace(index)
            if result != "killed" or retry:
                return report(row)
            print(f"system kill: retry once alone, first log {log}", file=sys.stderr)
            retry = True


def ensure_ready(raven):
    done = subprocess.run([str(raven), "veil", "install", "--check"], capture_output=True, text=True)
    if done.returncode or not re.search(r"^ready\b", done.stdout + done.stderr, re.M):
        raise ValueError("Raven Veil not ready. Leave verification open, do not install or clean")


def selected_raven():
    """A local preview expires when the reviewed Noko gitlink is updated."""
    vendor = ROOT / "vendor/raven"
    external = os.environ.get("NOKO_FORMAL_RAVEN")
    if external:
        binary = Path(external).resolve(strict=True)
        return binary, binary.parents[1]
    setting = Path(git(ROOT, "rev-parse", "--absolute-git-dir")) / "noko-formal.json"
    if setting.exists():
        pin = json.loads(setting.read_text())
        if git(ROOT, "rev-parse", "HEAD:vendor/raven") == pin["replaces"]:
            owner = Path(pin["checkout"])
            binary = owner / "bin/raven"
            if git(owner, "rev-parse", "HEAD") != pin["revision"] or digest(binary) != pin["sha256"]:
                raise ValueError("local preview changed, check the Raven revision and executable")
            return binary, owner
    output = os.environ.get("RAVEN_OUTPUT_DIR")
    if output and (Path(output) / "raven").is_file():
        return Path(output).resolve() / "raven", vendor
    installed = ROOT / "bin/raven"
    if not installed.is_file():
        raise ValueError("bin/raven is missing, run: mise run noko:raven-bootstrap")
    output = subprocess.check_output([installed, "home", "--project", ROOT], cwd=ROOT, text=True)
    return Path(output.removesuffix("\n")) / "raven", vendor


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seconds", type=int, default=180)
    parser.add_argument("--reason", default="")
    parser.add_argument("--input", action="append", type=Path, default=[])
    parser.add_argument("command", nargs=argparse.REMAINDER)
    opts = parser.parse_args()
    cmd = opts.command
    if opts.seconds < 1 or (opts.seconds > 180 and not opts.reason.strip()):
        parser.error("use 1..180 seconds or document a longer search with --reason")
    if len(cmd) < 3 or cmd[0] not in ("raven", ".raven/raven", "bin/raven", "quint"):
        parser.error("expected raven lean prove, raven quint check/verify/refute or quint run/test")
    raven, owner = selected_raven()
    raw = cmd[0] == "quint"
    action = cmd[1:2] if raw else cmd[1:3]
    if action in (["quint", "test"], ["quint", "simulate"]):
        # Raven retains ownership of trace count checks, cleanup, runner build
        # and replay. Intercept only the Rust simulation, never the Odin result.
        original = os.environ["PATH"]
        shim = Path(__file__).resolve().parent / "simulation"
        env = dict(os.environ, NOKO_SIMULATION_PATH=original, NOKO_SIMULATION_PYTHON=sys.executable,
                   PATH=str(shim) + os.pathsep + original)
        if os.environ.get("NOKO_CHECK_IN_SLOT") == "1":
            return subprocess.call([str(raven), *cmd[1:]], cwd=ROOT, env=env)
        with checks.pool.Control() as control, checks.take_slot(control):
            env["NOKO_CHECK_IN_SLOT"] = "1"
            return subprocess.call([str(raven), *cmd[1:]], cwd=ROOT, env=env)
    if raw:
        if action[0] not in ("run", "test") or not ("--backend=rust" in cmd or
                any(cmd[i:i+2] == ["--backend", "rust"] for i in range(len(cmd)))):
            parser.error("standalone Quint is for Rust simulation and named tests only")
    elif action not in (["lean", "prove"], ["quint", "check"], ["quint", "verify"], ["quint", "refute"]):
        parser.error("only individual, replay-independent proof and model commands are cacheable")
    specs = [Path(x) for x in cmd if x.endswith((".lean", ".qnt"))]
    if len(specs) != 1:
        parser.error("provide one source file")
    spec = specs[0]
    search = action in (["quint", "verify"], ["quint", "refute"])
    if search and any(a.split("=")[0] in {"--backend", "--max-steps", "--out", "--temporal", "--tlc-config"} for a in cmd):
        parser.error("use automatic Veil/Refute. Keep bounded fallback checks separate")
    argv = list(cmd) if raw else [str(raven), *cmd[1:]]
    options = list(cmd)
    traces = None
    if "--out-itf" in cmd:
        idx = cmd.index("--out-itf") + 1
        target = Path(cmd[idx])
        if not target.name.endswith(".itf.json") or not target.parent.is_dir() or trace_files(target):
            parser.error("ITF output must not overwrite previous traces")
        traces = target
        options[idx] = "{traces}/" + target.name
    if any(x.startswith(("--out=", "--out-itf=")) or x == "--out" for x in cmd):
        parser.error("unmanaged output cannot be reused")
    def inputs():
        return fingerprint(options, spec, opts.seconds, raven, git(owner, "rev-parse", "HEAD"), opts.input)
    store = Path(os.environ.get("NOKO_FORMAL_CACHE") or checks.slot_directory() / "evidence").resolve()
    return execute(store, inputs, argv, opts.seconds, opts.reason, (lambda: ensure_ready(raven)) if search else None, traces)


if __name__ == "__main__":
    def stop(number, _frame):
        raise SystemExit(128 + number)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGHUP, stop)
    try:
        sys.exit(main())
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"formal: {error}")
