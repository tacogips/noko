#!/usr/bin/env python3
"""Focused checks for odin/flowapi (`noko workflow serve`).

Run from anywhere inside the pinned mise environment:

    mise exec -- python odin/flowapi/check.py [--stage NAME ...] [--offline-only]

Every stage is a foreground command that is run to terminal exit; its command
line, exit status and complete log path are recorded in the summary, which is
also written to RUN/summary.log. Nothing passes from truncated output.

Network policy. The `loopback` and `slow` stages start the real production CLI
and talk to it over 127.0.0.1 with synthetic clients only (the coordinator's
synthetic loopback test). They run by default. A skipped stage (--offline-only
or --stage) is reported as SKIPPED and the gate exits 3, never 0.
There is no external service, no live credential and no npm or Node.

Scratch. Logs, traces, binaries and temporary files live in a private check
directory inside the current Raven run. Standard library only.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "flowapi"
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from quint_version import pinned_quint_version  # noqa: E402

APPROVED_DESIGN = "a7f670458b0725a13c562cfc508e0b9c5536d43bcdd64d131196a23d5b327fb7"
APPROVED_PROOF = "05ea50521a63faa84f8c199020c6bc0e9d16a6ea1739846cd1782485165dad03"

# ---------------------------------------------------------------------------
# Fixtures and expectations
# ---------------------------------------------------------------------------

A2 = ('{"id":"w","nodes":[{"id":"A"},{"id":"B"},{"id":"C"}],'
      '"steps":[{"id":"x","nodeId":"B"},{"id":"y","nodeId":"A"},{"id":"z","nodeId":"B"}],"entryStepId":"y",'
      '"transitions":['
      '{"fromStepId":"y","target":{"kind":"local","toStepId":"x"}},'
      '{"fromStepId":"y","target":{"kind":"local","toStepId":"x"}},'
      '{"fromStepId":"x","target":{"kind":"local","toStepId":"x"}},'
      '{"fromStepId":"z","target":{"kind":"local","toStepId":"z"}}]}')
A2_OTHER = ('{"id":"w","nodes":[{"id":"Q"}],"transitions":[]}')
EXAMPLE = ('{"query":"query Page($o:Int!,$l:Int!){m:metadata{dependencyCount} '
           'links:dependencies(offset:$o,limit:$l){src:fromStep toStep}}",'
           '"operationName":"Page","variables":{"o":0,"l":2}}')
EXAMPLE_REPLY = '{"data":{"m":{"dependencyCount":4},"links":[{"src":1,"toStep":0},{"src":1,"toStep":0}]}}'
ALL_ROOTS = ('{"query":"{ metadata { nodeCount stepCount dependencyCount diagnosticCount entryStep } '
             'nodes(offset:0,limit:32){index stepCount} steps(offset:1,limit:1){index nodeIndex} '
             'diagnostics(offset:0,limit:3){code stepIndex} }"}')
ALL_ROOTS_REPLY = (
    '{"data":{"metadata":{"nodeCount":3,"stepCount":3,"dependencyCount":4,"diagnosticCount":3,"entryStep":1},'
    '"nodes":[{"index":0,"stepCount":1},{"index":1,"stepCount":2},{"index":2,"stepCount":0}],'
    '"steps":[{"index":1,"nodeIndex":0}],'
    '"diagnostics":[{"code":"UNREACHABLE","stepIndex":2},{"code":"CYCLIC","stepIndex":0},{"code":"CYCLIC","stepIndex":2}]}}')
USAGE_ERR = "noko: workflow serve: usage\n"
CANARIES = ["CANARY-ID-ALPHA", "CANARY-PROMPT-BETA", "CANARY-COND-GAMMA", "CANARY-LABEL-DELTA",
            "/canary/private/path.json", "CANARY-VARIABLE-EPSILON"]
CANARY_WORKFLOW = (
    '{"id":"w","prompt":"CANARY-PROMPT-BETA","variables":{"secret":"CANARY-VARIABLE-EPSILON"},'
    '"path":"/canary/private/path.json",'
    '"nodes":[{"id":"CANARY-ID-ALPHAa","prompt":"CANARY-PROMPT-BETA"},{"id":"CANARY-ID-ALPHAb"}],'
    '"steps":[{"id":"s1","nodeId":"CANARY-ID-ALPHAa"},{"id":"s2","nodeId":"CANARY-ID-ALPHAb"}],'
    '"transitions":[{"fromStepId":"s1","target":{"kind":"local","toStepId":"s2",'
    '"condition":"CANARY-COND-GAMMA","label":"CANARY-LABEL-DELTA"}}]}')

# ---------------------------------------------------------------------------
# Run bookkeeping
# ---------------------------------------------------------------------------

if not os.environ.get("RAVEN_RUN_DIR"):
    os.chdir(ROOT)
    os.execv(str(ROOT / ".raven/raven"), [str(ROOT / ".raven/raven"), "builds", "run", "--", sys.executable, "-B", str(Path(__file__).resolve()), *sys.argv[1:]])
RUN = Path(tempfile.mkdtemp(prefix="check.", dir=run_dir(ROOT)))
PRIVATE = RUN / "tmp"
PRIVATE.mkdir()
ENV = dict(os.environ, TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))
CLI_ENV = {
    "PATH": "/usr/bin:/bin",
    "ANTHROPIC_API_KEY": "CANARY-API-KEY-VALUE",
    "HOME": str(PRIVATE / "no-such-home"),
    "TMPDIR": str(PRIVATE), "TMP": str(PRIVATE), "TEMP": str(PRIVATE),
}
SIM = {}  # simulated trace directory from the model stage
results = []  # (stage, ok)
lines = []
counter = [0]
skipped = []


def say(text):
    print(text, flush=True)
    lines.append(text)


def run(label, cmd, *, env=None, expect=(0,), timeout=1800, stdin=None, cwd=ROOT):
    """Run one foreground command to exit, log everything, return (ok, output)."""
    counter[0] += 1
    log = RUN / f"{counter[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=cwd, env=env or ENV, stdin=stdin if stdin is not None else subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    say(f"  {'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s  cmd: {' '.join(cmd)}  log: {log}")
    return ok, out.decode("utf-8", "replace")


def expect(cond, what, failures):
    if not cond:
        failures.append(what)
    return cond


def odin_flags(mode):
    return ["-debug"] if mode == "debug" else [check_modes.tool()]


# ---------------------------------------------------------------------------
# Stages
# ---------------------------------------------------------------------------

def stage_design():
    """Approved design inputs unchanged and the Lean proof still audited."""
    failures = []
    for path, want in ((PKG / "design.md", APPROVED_DESIGN), (PKG / "proofs" / "Flowapi.lean", APPROVED_PROOF)):
        got = hashlib.sha256(path.read_bytes()).hexdigest()
        expect(got == want, f"{path.name} differs from the approved digest ({got})", failures)
    first = (PKG / "design-review.md").read_text().split("\n", 1)[0]
    expect(first == "APPROVED", "design-review.md line one is not APPROVED", failures)
    ok, _ = run("verify-design", ["sh", "scripts/verify-design.sh", "flowapi"])
    return ok and not failures, failures


IMPORT_RE = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
ALLOWED_PREFIXES = ("core:", "base:", "system:c")
ALLOWED_PATHS = {"../flowgraph", "../planhost","../../vendor/odin-graphql/graphql", "../../vendor/odin-graphql/graphql/transport"}


def stage_deps():
    """Direct imports, compiler source lists and linked libraries (separately)."""
    failures = []
    for f in sorted(PKG.glob("*.odin")):
        if f.name.endswith("_test.odin"):
            continue
        for imp in IMPORT_RE.findall(f.read_text()):
            if not (imp.startswith(ALLOWED_PREFIXES) or imp in ALLOWED_PATHS):
                failures.append(f"{f.name}: unexpected import {imp}")
    deps = ".agents/skills/odin-package-design/scripts/deps.py"
    ok1, _ = run("deps-library", ["python", deps, "odin/flowapi", "--require", "odin/flowgraph",
                                  "--require", "vendor/odin-graphql/graphql",
                                  "--require", "vendor/odin-graphql/graphql/transport",
                                  "--forbid", "odin/pdfcli", "--forbid", "odin/aicli", "--forbid", "odin/adapter",
                                  "--forbid", "vendor/miko", "--forbid", "vendor/raven"])
    ok2, _ = run("deps-cli", ["python", deps, "odin/cmd/noko", "--require", "odin/flowapi",
                              "--require", "odin/flowgraph", "--require", "odin/pdfcli", "--require", "odin/aicli"])
    return ok1 and ok2 and not failures, failures


def stage_check():
    """Compiler and vet over the package, the consumer and the comparison programs."""
    ok1, _ = run("odin-check-lib", ["odin", "check", "odin/flowapi", "-no-entry-point", "-vet", "-vet-packages:flowapi"])
    ok2, _ = run("odin-check-consumer", ["odin", "check", "odin/flowapi/consumer", "-vet", "-vet-packages:main,flowapi"])
    ok3, _ = run("odin-check-replay", ["odin", "check", "odin/flowapi/replay", "-vet", "-vet-packages:main,flowapi"])
    return ok1 and ok2 and ok3, []


def stage_unit():
    """Package tests in debug and optimized builds; allocator misuse fails the run."""
    good = True
    for mode in check_modes.select(("debug", "speed")):
        ok, _ = run(f"odin-test-{mode}", ["odin", "test", "odin/flowapi", "-vet", "-vet-packages:flowapi",
                                          *odin_flags(mode), "-define:ODIN_TEST_THREADS=1",
                                          "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                          f"-out:{RUN}/unit-{mode}"])
        good = good and ok
    return good, []


def stage_consumer():
    """External library consumer: lifetimes, nested lists, allocation failure."""
    good = True
    for mode in check_modes.select(("debug", "speed")):
        out = RUN / f"consumer-{mode}"
        ok, _ = run(f"consumer-build-{mode}", ["odin", "build", "odin/flowapi/consumer", "-vet",
                                               "-vet-packages:main,flowapi", *odin_flags(mode), f"-out:{out}"])
        good = good and ok
        if ok:
            ok2, text = run(f"consumer-run-{mode}", [out])
            good = good and ok2 and "flowapi consumer ok" in text
    return good, []


def stage_model():
    """Pinned Quint (Rust backend): typecheck, named traces, invariant, simulation."""
    spec = "odin/flowapi/flowapi.qnt"
    traces = RUN / "traces"
    traces.mkdir()
    steps = [
        ("quint-version", ["quint", "--version"]),
        ("raven-quint-check", [".raven/raven", "quint", "check", spec]),
        ("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                              "--out-itf", f"{traces}/{{test}}.itf.json"]),
        ("quint-invariant-run", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=60",
                                 "--seed=12345", "--backend", "rust", "--verbosity=1"]),
        ("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "60", "12345"]),
    ]
    good = True
    for name, cmd in steps:
        ok, out = run(name, cmd)
        good = good and ok
        if name == "quint-version" and out.strip() != pinned_quint_version(ROOT):
            good = False
            say("  FAIL quint version does not match mise.toml")
        if name == "raven-simulate":
            if not ok:
                say(out)
            else:
                try:
                    SIM["dir"] = simulation_dir(ROOT, out)
                except (ValueError, OSError) as exc:
                    good = False
                    say(f"  FAIL simulation validation: {exc}\n{out}")
    return good, []


def build_replay():
    exe = RUN / "replay"
    ok, _ = run("replay-build", ["odin", "build", "odin/flowapi/replay", *check_modes.plain(), "-vet", "-vet-packages:main,flowapi",
                                 f"-out:{exe}"])
    return exe if ok else None


def stage_replay():
    """ITF replay through production code, plus the A9 negative controls."""
    traces = RUN / "traces"
    if not traces.is_dir():
        return False, ["run the model stage first"]
    exe = build_replay()
    if exe is None:
        return False, ["replay did not build"]
    failures = []
    named = sorted(traces.glob("*_run.itf.json"))
    expect(len(named) >= 9, f"expected the nine named traces, found {len(named)}", failures)
    ok, _ = run("replay-named", [exe, *named])
    others = sorted(SIM["dir"].glob("*.itf.json")) if "dir" in SIM else []
    expect(len(others) == 100, f"expected 100 simulated traces, found {len(others)}", failures)
    ok2, _ = run("replay-simulated", [exe, *others]) if others else (False, "")

    def mutate(src, name, edit):
        data = json.loads((traces / src).read_text())
        edit(data["states"])
        path = RUN / name
        path.write_text(json.dumps(data))
        return path

    def reject(path, *needles):
        counter[0] += 1
        p = subprocess.run([exe, path], capture_output=True, text=True, timeout=30)
        out = p.stdout + p.stderr
        (RUN / f"{counter[0]:02d}-reject-{Path(path).name}.log").write_text(out)
        good = p.returncode == 1 and all(n in out for n in needles) and "SYNTHETIC-FLOWAPI-MARKER" not in out
        say(f"  {'ok  ' if good else 'FAIL'} negative control {Path(path).name}: exit {p.returncode}, expects {needles}")
        if not good:
            failures.append(f"negative control {Path(path).name} was not rejected as expected")

    def last(states, **kv):
        for k, v in kv.items():
            states[-1][k] = v

    big = lambda n: {"#bigint": str(n)}
    # Altered post-states: one observed output per control, inputs left intact.
    reject(mutate("success_run.itf.json", "m-used.json", lambda s: last(s, used=big(0))), "STATE_MISMATCH", "field used")
    reject(mutate("success_run.itf.json", "m-events.json", lambda s: last(s, releaseEvents=big(1))), "STATE_MISMATCH", "field releaseEvents")
    reject(mutate("success_run.itf.json", "m-phase.json", lambda s: last(s, phase="Ready")), "STATE_MISMATCH", "field phase")
    reject(mutate("denied_run.itf.json", "m-accepted.json", lambda s: s[3].__setitem__("accepted", not s[3]["accepted"])),
           "STATE_MISMATCH", "field accepted")
    # A double release expectation: the model claims a second event after Closed.
    reject(mutate("double_close_run.itf.json", "m-double.json", lambda s: last(s, releaseEvents=big(2), accepted=True)),
           "STATE_MISMATCH")
    # Decode faults carry a marker that must never reach a diagnostic.
    reject(mutate("success_run.itf.json", "m-op.json", lambda s: s[1].__setitem__("op", "SYNTHETIC-FLOWAPI-MARKER")), "DECODE")
    reject(mutate("success_run.itf.json", "m-phase-marker.json", lambda s: s[1].__setitem__("phase", "SYNTHETIC-FLOWAPI-MARKER")), "DECODE")
    reject(mutate("success_run.itf.json", "m-cap.json", lambda s: s[0].__setitem__("cap", big(9))), "DECODE")
    # Restored inputs replay cleanly.
    ok3, _ = run("replay-restored", [exe, traces / "success_run.itf.json"])
    return ok and ok2 and ok3 and not failures, failures


def stage_lean():
    """Lean scalar exports against production: bindings freshness, comparison, controls."""
    controls = (("page_end", "MISMATCH page_accepted"), ("double_release", "MISMATCH double_release"),
                ("post_state", "MISMATCH page_start"))
    faults = fault_controls.wanted("test:flowapi", fault_controls.defines(
        "FLOWAPI_LEAN_MUTANT", (name for name, _ in controls), "odin/flowapi/lean_native"))
    gen = "odin/flowapi/lean_native/flowapi_raven.gen.odin"
    out = RUN / "lean"
    out.mkdir()
    base = dict(ENV, RAVEN_LEAN_OUT=str(out), RAVEN_LEAN_LIB="flowapi_raven", RAVEN_LEAN_PACKAGE="main",
                RAVEN_LEAN_BIN=str(out / "app"))
    failures = []
    scratch = out / "regen.odin"
    ok1, _ = run("lean-bindings-regenerate",
                 [".raven/raven", "lean", "bindings", "odin/flowapi/proofs/Flowapi.lean", "odin/flowapi/lean_native"],
                 env=dict(base, RAVEN_LEAN_BINDINGS=str(scratch)))
    if ok1:
        expect(scratch.read_bytes() == (ROOT / gen).read_bytes(), f"{gen} is stale: regenerate with raven lean bindings", failures)
    ok2, text = run("lean-native-run",
                    [".raven/raven", "lean", "run", "odin/flowapi/proofs/Flowapi.lean", "odin/flowapi/lean_native"],
                    env=dict(base, RAVEN_LEAN_BINDINGS=str(ROOT / gen)))
    expect("comparison ok" in text, "the native comparison did not report success", failures)
    good = ok1 and ok2
    if good and faults:
        linker = f'-extra-linker-flags:-L"{out}" -Wl,-rpath,"{out}"'
        for mutant, needle in controls:
            exe = out / f"mutant-{mutant}"
            okb, _ = run(f"lean-mutant-build-{mutant}", ["odin", "build", "odin/flowapi/lean_native", *check_modes.plain(),
                                                         f"-define:FLOWAPI_LEAN_MUTANT={mutant}", f"-out:{exe}", linker])
            if not okb:
                good = False
                continue
            okr, text = run(f"lean-mutant-run-{mutant}", [exe], expect=(1,))
            if not (okr and needle in text):
                good = False
                failures.append(f"mutant {mutant} was not rejected at its assertion")
    return good and not failures, failures


def build_cli(mode):
    exe = RUN / f"noko-{mode}"
    if exe.exists():
        return exe
    ok, _ = run(f"cli-build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,aicli,pdfcli,flowgraph,flowapi",
                                      *odin_flags(mode), f"-out:{exe}"])
    return exe if ok else None


def spawn_cli(exe, args, stdin_bytes=b"", env=None, cwd=None, stdout=subprocess.PIPE, stderr=subprocess.PIPE):
    p = subprocess.Popen([exe, *args], stdin=subprocess.PIPE, stdout=stdout, stderr=stderr,
                         env=env or CLI_ENV, cwd=cwd or RUN)
    try:
        if stdin_bytes:
            p.stdin.write(stdin_bytes)
    except BrokenPipeError:
        pass
    try:
        p.stdin.close()
    except BrokenPipeError:
        pass
    return p


def cli(exe, args, stdin_bytes=b"", timeout=20):
    p = spawn_cli(exe, args, stdin_bytes)
    try:
        out, err = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        p.kill()
        out, err = p.communicate()
        return -9, out.decode("latin-1"), err.decode("latin-1")
    return p.returncode, out.decode("latin-1"), err.decode("latin-1")


def write(name, text):
    path = RUN / "fx" / name
    path.parent.mkdir(exist_ok=True)
    path.write_bytes(text if isinstance(text, bytes) else text.encode())
    return str(path)


def stage_cli():
    """Offline CLI isolation (A1): no listener is ever created in this stage."""
    failures = []
    for mode in check_modes.select(("debug", "speed")):
        exe = build_cli(mode)
        if exe is None:
            return False, [f"{mode} CLI did not build"]
        token = secrets.token_hex(32)
        good_secret = (token + "\n").encode()
        valid = write("valid.json", A2)
        marker = "SYNTHETIC-FLOWAPI-MARKER"

        def case(name, args, stdin_bytes, code, out, err):
            got = cli(exe, args, stdin_bytes)
            expect(got == (code, out, err), f"{mode} {name}: expected {(code, out, err)!r}, got {got!r}", failures)
            for text in got[1:]:
                expect(token not in text and marker not in text, f"{mode} {name}: secret or marker echoed", failures)

        rc, out, err = cli(exe, ["workflow", "serve", "--help"], b"")
        expect(rc == 0 and err == "" and out.startswith("usage: noko workflow serve [--once] FILE\n")
               and "stdin" in out and "127.0.0.1" in out and "never runs the" in out,
               f"{mode} help: {(rc, out, err)!r}", failures)
        # A closed stdout or stderr is a clean fixed failure, never SIGPIPE.
        for what, args, kw, code, want_err in (
            ("help on closed stdout", ["workflow", "serve", "--help"], "stdout", 1, "noko: workflow serve: write_failed\n"),
            ("usage on closed stderr", ["workflow", "serve"], "stderr", 2, None),
        ):
            r, w = os.pipe()
            os.close(r)
            p = spawn_cli(exe, args, good_secret, **{kw: w})
            os.close(w)
            try:
                out, err = p.communicate(timeout=20)
            except subprocess.TimeoutExpired:
                p.kill()
                p.communicate()
                failures.append(f"{mode} {what}: did not exit")
                continue
            expect(p.returncode == code, f"{mode} {what}: exit {p.returncode}, wanted {code}", failures)
            if kw == "stdout":
                expect(out in (None, b"") and err.decode() == want_err, f"{mode} {what}: out {out!r} err {err!r}", failures)
        for i, tail in enumerate([[], ["--once"], ["a", "b"], ["--token", token, valid], [f"--token={token}", valid],
                                  ["-x"], ["--once", "--once", valid], ["--port=1", valid], [""], ["--once", ""],
                                  ["--help", valid], [marker, marker], ["--", valid]]):
            case(f"usage{i}", ["workflow", "serve", *tail], good_secret, 2, "", USAGE_ERR)

        bad_secrets = {
            "empty": b"", "newline": b"\n", "short": (token[:63] + "\n").encode(), "long": (token + "0\n").encode(),
            "no-lf": token.encode(), "crlf": (token + "\r\n").encode(), "upper": (token.upper() + "\n").encode(),
            "trailing": (token + "\nX").encode(), "double-lf": (token + "\n\n").encode(),
            "non-hex": (token[:63] + "g\n").encode(), "nul": (token[:63] + "\0\n").encode(),
            "space": (" " + token[1:] + "\n").encode(),
        }
        for name, data in bad_secrets.items():
            case(f"secret-{name}", ["workflow", "serve", valid], data, 1, "", "noko: workflow serve: secret\n")
        case("secret-with-bad-file", ["workflow", "serve", RUN.as_posix() + "/fx/absent.json"], b"", 1, "", "noko: workflow serve: secret\n")

        # File problems with a valid secret: every one fails before a listener exists.
        os.makedirs(RUN / "fx" / "dir", exist_ok=True)
        fifo = RUN / "fx" / "fifo"
        if not fifo.exists():
            os.mkfifo(fifo)
        link = RUN / "fx" / "link.json"
        if not link.exists():
            os.symlink(valid, link)
        file_cases = {
            "directory": (str(RUN / "fx" / "dir"), "io"), "fifo": (str(fifo), "io"), "symlink": (str(link), "io"),
            "absent": (str(RUN / "fx" / "absent.json"), "io"),
            "not-json": (write("bad.json", "{"), "invalid_json"),
            "extends": (write("ext.json", '{"id":"w","extends":"x","nodes":[{"id":"A"}]}'), "unsupported"),
            "duplicate": (write("dup.json", '{"id":"w","nodes":[{"id":"A"}],"nodes":[{"id":"A"}]}'), "duplicate_key"),
            "remote": (write("rem.json", '{"id":"w","nodes":[{"id":"A"}],"transitions":[{"fromStepId":"A","target":{"kind":"remote","toStepId":"A"}}]}'), "unsupported"),
            "invalid-id": (write("id.json", '{"id":"w","nodes":[{"id":"bad id"}]}'), "invalid_id"),
            "missing-node": (write("mn.json", '{"id":"w","nodes":[{"id":"A"}],"steps":[{"id":"s","nodeId":"Z"}]}'), "missing_node"),
            "too-deep": (write("deep.json", '{"id":"w","nodes":[{"id":"A"}],"x":' + "[" * 70 + "]" * 70 + "}"), "limit"),
            "too-large": (write("big.json", b'{"id":"w","pad":"' + b"x" * (1 << 20) + b'","nodes":[{"id":"A"}]}'), "limit"),
        }
        for name, (path, code) in file_cases.items():
            case(f"file-{name}", ["workflow", "serve", path], good_secret, 1, "", f"noko: workflow serve: {code}\n")
            case(f"once-file-{name}", ["workflow", "serve", "--once", path], good_secret, 1, "", f"noko: workflow serve: {code}\n")
        # A path longer than the limit and one with an embedded NUL never open a file.
        case("path-too-long", ["workflow", "serve", "/" + "a" * 5000], good_secret, 2, "", USAGE_ERR)

        # The inspection command is untouched.
        rc, out, err = cli(exe, ["workflow", "inspect", valid], b"")
        expect(rc == 0 and out.startswith('{"entry":"y","steps":3,"transitions":4,"unreachable":["z"],"cyclic":["x","z"]}')
               and err == "", f"{mode} inspect: {(rc, out, err)!r}", failures)
        rc, out, err = cli(exe, ["workflow", "inspect", str(RUN / "fx" / "absent.json")], b"")
        expect((rc, out, err) == (1, "", "noko: workflow: io\n"), f"{mode} inspect error: {(rc, out, err)!r}", failures)
        rc, out, err = cli(exe, ["workflow", "--help"], b"")
        workflow_help = (ROOT / "odin/flowgraph/tests/workflow_help.golden").read_bytes().decode("utf-8")
        expect((rc, out, err) == (0, workflow_help, ""),
               f"{mode} workflow help differs from odin/flowgraph/tests/workflow_help.golden", failures)
    good = not failures
    say(f"  {'ok  ' if good else 'FAIL'} offline CLI cases ({len(failures)} failures)")
    return good, failures


def stage_existing():
    """ai, pdf and workflow inspect keep their offline checks against the new binary."""
    good = True
    for mode in check_modes.select(("debug", "speed")):
        exe = build_cli(mode)
        if exe is None:
            return False, ["CLI did not build"]
        for name in ("flowgraph", "pdfcli", "aicli"):
            ok, _ = run(f"existing-{name}-{mode}", ["python", f"odin/{name}/tests/check.py", exe])
            good = good and ok
        ok, out = run(f"linked-libraries-{mode}", ["otool", "-L", exe])
        libs = [l.split()[0] for l in out.splitlines()[1:] if l.strip()]
        bad = [l for l in libs if not (l.startswith("/usr/lib/") or l.startswith("/System/"))]
        if bad:
            say(f"  FAIL unexpected linked libraries: {bad}")
            good = False
        good = good and ok
    return good, []


# ---------------------------------------------------------------------------
# Loopback: the coordinator's synthetic network checks
# ---------------------------------------------------------------------------

class Served:
    """One production CLI process serving a disposable fixture."""

    def __init__(self, exe, content=A2, once=False, secret=None, name="fx.json"):
        self.secret = secret or secrets.token_hex(32)
        self.path = write(f"{secrets.token_hex(4)}-{name}", content)
        args = ["workflow", "serve", *(["--once"] if once else []), self.path]
        self.proc = spawn_cli(exe, args, (self.secret + "\n").encode())
        self.started = time.monotonic()
        self.line = self._read_line(15)
        m = re.fullmatch(r"http://127\.0\.0\.1:(\d+)/graphql\n", self.line or "")
        self.port = int(m.group(1)) if m else None

    def _read_line(self, timeout):
        end = time.monotonic() + timeout
        buf = b""
        fd = self.proc.stdout.fileno()
        while time.monotonic() < end and not buf.endswith(b"\n"):
            r, _, _ = select.select([fd], [], [], 0.2)
            if r:
                chunk = os.read(fd, 1)
                if not chunk:
                    break
                buf += chunk
            elif self.proc.poll() is not None:
                break
        return buf.decode("latin-1")

    @property
    def authority(self):
        return f"127.0.0.1:{self.port}"

    def connect(self, timeout=10):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=timeout)
        s.settimeout(timeout)
        return s

    def request(self, body=EXAMPLE, *, auth="default", extra=(), method="POST", path="/graphql",
                ctype="application/json", host="default", length=None, raw=None, read=True, timeout=10):
        if raw is None:
            data = body.encode() if isinstance(body, str) else body
            hs = [f"{method} {path} HTTP/1.1"]
            hs.append(f"Host: {self.authority if host == 'default' else host}")
            if ctype is not None:
                hs.append(f"Content-Type: {ctype}")
            hs.append(f"Content-Length: {len(data) if length is None else length}")
            if auth == "default":
                hs.append(f"Authorization: Bearer {self.secret}")
            elif auth is not None:
                hs.append(f"Authorization: {auth}")
            hs.extend(extra)
            raw = ("\r\n".join(hs) + "\r\n\r\n").encode() + data
        s = self.connect(timeout)
        try:
            s.sendall(raw)
            return read_reply(s) if read else s
        finally:
            if read:
                s.close()

    def wait(self, timeout=20):
        try:
            return self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            return None

    def stop(self):
        if self.proc.poll() is None:
            self.proc.kill()
        self.proc.wait()
        out = self.proc.stdout.read().decode("latin-1")
        err = self.proc.stderr.read().decode("latin-1")
        self.proc.stdout.close()
        self.proc.stderr.close()
        return out, err

    def refused(self):
        try:
            socket.create_connection(("127.0.0.1", self.port), timeout=2).close()
            return False
        except OSError:
            return True


def read_reply(s):
    buf = b""
    try:
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
    except (ConnectionResetError, socket.timeout):
        pass
    head, _, body = buf.partition(b"\r\n\r\n")
    m = re.match(rb"HTTP/1\.1 (\d+) ", head)
    return (int(m.group(1)) if m else 0, head.decode("latin-1"), body.decode("utf-8", "replace"))


def envelope(body):
    """(extensions.code, extensions.limit or None) of a one-error JSON envelope, else None."""
    try:
        doc = json.loads(body)
        errs = doc["errors"]
        if not isinstance(errs, list) or len(errs) != 1 or doc.get("data") is not None:
            return None
        ext = errs[0]["extensions"]
        return ext["code"], ext.get("limit")
    except (ValueError, KeyError, TypeError, AttributeError):
        return None


def sees_close(sock, timeout=3):
    """True when the peer's close (EOF or reset) is observed within the timeout."""
    sock.settimeout(timeout)
    try:
        while True:
            if not sock.recv(65536):
                return True
    except (ConnectionResetError, BrokenPipeError):
        return True
    except socket.timeout:
        return False
    except OSError:
        return True


def big_workflow(count=40):
    nodes = ",".join(f'{{"id":"n{i}"}}' for i in range(count))
    return f'{{"id":"w","nodes":[{nodes}]}}'


BIG_QUERY = ('{"query":"{ ' + " ".join(f"r{i}:nodes(offset:0,limit:32){{index stepCount}}" for i in range(8)) + ' }"}')
META_QUERY = '{"query":"{ metadata{nodeCount} }"}'
META_REPLY = '{"data":{"metadata":{"nodeCount":40}}}'
REQUEST_CANARIES = ["CANARY-HEADER-ZETA", "CANARY_QUERY_ETA", "CANARY-QUERY-THETA", "CANARY-BODY-IOTA"]


def stage_loopback():
    """Real transport over 127.0.0.1 with synthetic clients (A3, A4, A7, A8)."""
    exe = build_cli(check_modes.last("debug"))
    if exe is None:
        return False, ["CLI did not build"]
    failures = []
    outputs = []

    def finish(srv, want_exit, why, timeout=20):
        code = srv.wait(timeout)
        out, err = srv.stop()
        outputs.extend([out, err])
        expect(code == want_exit, f"{why}: exit {code}, wanted {want_exit}", failures)
        return code

    # --- one server for the projection, authority and repeat checks (64 slots) ---
    s = Served(exe)
    if s.port is None:
        s.stop()
        return False, [f"no endpoint announced: {s.line!r}"]
    expect(s.line == f"http://127.0.0.1:{s.port}/graphql\n" and 0 < s.port < 65536, "announcement", failures)
    used = 0

    def req(*a, **k):
        nonlocal used
        used += 1
        return s.request(*a, **k)

    st, head, body = req()
    expect(st == 200 and body == EXAMPLE_REPLY, f"example: {st} {body!r}", failures)
    expect("Content-Type: application/json" in head and "Connection: close" in head, "response headers", failures)
    st, _, body = req(ALL_ROOTS)
    expect(st == 200 and body == ALL_ROOTS_REPLY, f"all roots: {body!r}", failures)
    for i in range(5):  # repeated requests are identical
        st, _, body = req()
        expect(st == 200 and body == EXAMPLE_REPLY, f"repeat {i}", failures)
    projections = {
        "aliases": ('{"query":"{ a: metadata{n:nodeCount} b: metadata{n:nodeCount} }"}', '{"data":{"a":{"n":3},"b":{"n":3}}}'),
        "fragment": ('{"query":"{ m: metadata{...F} } fragment F on Metadata{stepCount}"}', '{"data":{"m":{"stepCount":3}}}'),
        "skip": ('{"query":"{ metadata{nodeCount entryStep @skip(if:true)} }"}', '{"data":{"metadata":{"nodeCount":3}}}'),
        "end-page": ('{"query":"{ d: dependencies(offset:4,limit:3){fromStep} }"}', '{"data":{"d":[]}}'),
        "last-page": ('{"query":"{ d: dependencies(offset:3,limit:3){fromStep toStep} }"}', '{"data":{"d":[{"fromStep":2,"toStep":2}]}}'),
        "variables": ('{"query":"query($o:Int!){ n: nodes(offset:$o,limit:1){index} }","variables":{"o":2}}', '{"data":{"n":[{"index":2}]}}'),
    }
    for name, (q, want) in projections.items():
        st, _, body = req(q)
        expect(st == 200 and body == want, f"projection {name}: {st} {body!r}", failures)
    rejected = [
        '{"query":"mutation { run }"}', '{"query":"subscription { x }"}', '{"query":"{ metadata{nodeCount }"}',
        '{"query":"{ nope }"}', '{"query":"{ nodes(offset:-1,limit:1){index} }"}',
        '{"query":"{ nodes(offset:0,limit:33){index} }"}', '{"query":"{ nodes(offset:4,limit:1){index} }"}',
        '{"query":"query($o:Int!){ nodes(offset:$o,limit:1){index} }"}',
        '{"query":"query($o:Int!){ nodes(offset:$o,limit:1){index} }","variables":{"o":"x"}}',
        '{"query":"{ x: metadata{nodeCount} x: nodes(offset:0,limit:1){index} }"}',
        '{"query":"{ file(path:\\"/etc/passwd\\") }"}',
        '{"query":"{ ok: metadata{nodeCount} gone: nodes(offset:99,limit:1) @skip(if:true) {index} }"}',
        '{"query":"query A { metadata{nodeCount} } query B { metadata{nodeCount} }"}',
    ]
    for q in rejected:
        st, _, body = req(q)
        expect(st == 200 and '"errors"' in body and '"nodeCount":' not in body and '"data":{' not in body,
               f"invalid operation {q}: {st} {body!r}", failures)
    # Transport-level rejection codes.
    # Each status is checked separately from the parsed JSON error envelope.
    def expect_envelope(what, st_want, got, code, limit=None, allow=False):
        st, head, body = got
        expect(st == st_want, f"{what}: status {st}, wanted {st_want}", failures)
        env = envelope(body)
        expect(env is not None and env == (code, limit), f"{what}: envelope {body!r}, wanted {(code, limit)}", failures)
        expect(("Allow: POST" in head) == allow, f"{what}: Allow header", failures)
        expect("Content-Type: application/json" in head, f"{what}: content type", failures)

    expect_envelope("405", 405, req(method="GET"), "BAD_REQUEST", allow=True)
    expect_envelope("404", 404, req(path="/other"), "BAD_REQUEST")
    expect_envelope("415", 415, req(ctype="text/plain"), "BAD_REQUEST")
    expect_envelope("413", 413, req(length=100000, body="x"), "RESOURCE_LIMIT", "body_bytes")
    expect_envelope("400 garbage", 400, req(raw=b"GARBAGE\r\n\r\n"), "BAD_REQUEST")
    expect_envelope("400 transfer-encoding", 400, req(extra=["Transfer-Encoding: chunked"]), "BAD_REQUEST")
    # Authorization failures: 401 before the engine, then valid again.
    for name, kw in {
        "missing": dict(auth=None), "wrong": dict(auth="Bearer " + "0" * 64),
        "previous-run": dict(auth="Bearer " + secrets.token_hex(32)), "lowercase-scheme": dict(auth="bearer " + s.secret),
        "short": dict(auth="Bearer " + s.secret[:63]), "long": dict(auth="Bearer " + s.secret + "0"),
        "combined": dict(auth=f"Bearer {s.secret}, Bearer {s.secret}"),
        "duplicate": dict(auth=None, extra=[f"Authorization: Bearer {s.secret}", f"authorization: Bearer {s.secret}"]),
        "duplicate-mixed": dict(auth=None, extra=[f"AUTHORIZATION: Bearer {s.secret}", "Authorization: Bearer " + "1" * 64]),
        "wrong-host": dict(host="localhost"), "wrong-port": dict(host="127.0.0.1:1"),
    }.items():
        st, _, body = req(**kw)
        expect(st == 401 and "nodeCount" not in body and "dependencyCount" not in body, f"auth {name}: {st} {body!r}", failures)
        expect(envelope(body) == ("UNAUTHENTICATED", None), f"auth {name}: envelope {body!r}", failures)
    st, _, body = req(extra=[])
    expect(st == 200 and body == EXAMPLE_REPLY, "valid after invalid", failures)
    st, _, body = req(auth="Bearer " + "0" * 64)
    expect(st == 401, "invalid after valid", failures)
    st, _, body = req()
    expect(st == 200 and body == EXAMPLE_REPLY, "valid after invalid again", failures)
    # Mixed-case header name is accepted.
    st, _, body = req(auth=None, extra=[f"aUtHoRiZaTiOn: Bearer {s.secret}"])
    expect(st == 200 and body == EXAMPLE_REPLY, "mixed-case name", failures)
    # Pipelining: only the first request is answered; the connection closes.
    one = EXAMPLE.encode()
    first = (f"POST /graphql HTTP/1.1\r\nHost: {s.authority}\r\nContent-Type: application/json\r\n"
             f"Content-Length: {len(one)}\r\nAuthorization: Bearer {s.secret}\r\n\r\n").encode() + one
    sock = s.connect()
    used += 1
    sock.sendall(first + first)
    data = b""
    try:
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            data += chunk
    except OSError:
        pass
    sock.close()
    expect(data.count(b"HTTP/1.1 ") == 1 and EXAMPLE_REPLY.encode() in data, "pipelined second request answered", failures)
    # Disconnect during the body, and an immediate disconnect: slots are consumed, the server recovers.
    sock = s.connect()
    used += 1
    sock.sendall(first[: len(first) - 10])
    sock.close()
    sock = s.connect()
    used += 1
    sock.close()
    st, _, body = req()
    expect(st == 200 and body == EXAMPLE_REPLY, "recovery after aborts", failures)
    # Queued simultaneous clients are served serially in order of arrival.
    socks = [s.connect() for _ in range(5)]
    for sk in socks:
        sk.sendall(first)
    used += 5
    for i, sk in enumerate(socks):
        st, _, body = read_reply(sk)
        sk.close()
        expect(st == 200 and body == EXAMPLE_REPLY, f"queued client {i}: {st}", failures)
    # A slow client delays but does not corrupt: bytes arrive in small pieces.
    sock = s.connect(timeout=15)
    used += 1
    for i in range(0, len(first), 40):
        sock.sendall(first[i:i + 40])
        time.sleep(0.05)
    st, _, body = read_reply(sock)
    sock.close()
    expect(st == 200 and body == EXAMPLE_REPLY, "slow client", failures)
    # The file is never reopened: replace and delete it, then repeat.
    Path(s.path).write_text(A2_OTHER)
    st, _, body = req()
    expect(st == 200 and body == EXAMPLE_REPLY, "after replacing the file", failures)
    os.unlink(s.path)
    st, _, body = req()
    expect(st == 200 and body == EXAMPLE_REPLY, "after deleting the file", failures)
    # Exhaust the remaining slots with valid requests; then exit 0 and the port is released.
    remaining = 64 - used
    expect(remaining > 0, f"used {used} slots before exhaustion", failures)
    for i in range(max(remaining, 0)):
        try:
            st, _, body = s.request()
        except OSError as e:
            failures.append(f"request {i} of the exhausting run failed: {e}")
            break
        expect(st == 200, f"exhausting request {i}: {st}", failures)
    finish(s, 0, "exhausted run")
    expect(s.refused(), "listener still open after exhaustion", failures)

    # --- --once: first valid, denied, malformed or aborted attempt ends the run ---
    for name, action, want in (
        ("valid", lambda v: v.request(), 0), ("denied", lambda v: v.request(auth="Bearer " + "0" * 64), 0),
        ("malformed", lambda v: v.request(raw=b"GARBAGE\r\n\r\n"), 0),
        ("wrong-method", lambda v: v.request(method="GET"), 0),
        ("aborted", lambda v: v.connect().close(), 1),
    ):
        v = Served(exe, once=True)
        if v.port is None:
            failures.append(f"once {name}: no endpoint")
            v.stop()
            continue
        action(v)
        finish(v, want, f"once {name}")
        expect(v.refused(), f"once {name}: listener still open", failures)

    # --- budgets over HTTP, engine envelopes, abort during the response, incomplete body ---
    b = Served(exe, content=big_workflow())
    if b.port is None:
        failures.append("budget server did not start")
        b.stop()
    else:
        def block(total):
            """A request whose header block, through the blank line, is exactly `total` bytes."""
            base = (f"POST /graphql HTTP/1.1\r\nHost: {b.authority}\r\nContent-Type: application/json\r\n"
                    f"Content-Length: {len(META_QUERY)}\r\nAuthorization: Bearer {b.secret}\r\nX-Pad: ")
            raw = base + "a" * (total - len(base) - 4) + "\r\n\r\n"
            assert len(raw) == total
            return (raw + META_QUERY).encode()

        st, _, body = b.request(raw=block(16384))
        expect(st == 200 and body == META_REPLY, f"header block 16384: {st} {body!r}", failures)
        st, head, body = b.request(raw=block(16385))
        expect(st == 400 and envelope(body) == ("BAD_REQUEST", None), f"header block 16385: {st} {body!r}", failures)
        # Body bytes: exactly 32768 is read and answered; one more is 413 before the body is read.
        at_limit = META_QUERY[:-1] + " " * (32768 - len(META_QUERY)) + "}"
        st, _, body = b.request(at_limit)
        expect(st == 200 and body == META_REPLY, f"body 32768: {st} {body!r}", failures)
        st, _, body = b.request(at_limit + " ")
        expect(st == 413 and envelope(body) == ("RESOURCE_LIMIT", "body_bytes"), f"body 32769: {st} {body!r}", failures)
        # The engine's own envelopes: HTTP status and JSON code are separate facts.
        for name, q, want in (
            ("syntax", '{"query":"{ metadata{nodeCount }"}', ({"SYNTAX"}, None)),
            ("unknown field", '{"query":"{ CANARY_QUERY_ETA }"}', ({"UNKNOWN_FIELD", "VALIDATION"}, None)),
            ("bad request", '{"query":"CANARY-QUERY-THETA"', ({"BAD_REQUEST"}, None)),
            ("mutation", '{"query":"mutation { run }"}', ({"UNKNOWN_FIELD", "UNSUPPORTED", "VALIDATION", "FORBIDDEN", "OPERATION_SELECTION"}, None)),
            ("depth", '{"query":"{ metadata{nodeCount} }","variables":{"v":' + "[" * 13 + "]" * 13 + "}}", ({"RESOURCE_LIMIT"}, "depth")),
            ("9 roots", '{"query":"{ ' + " ".join(f"r{i}:metadata{{nodeCount}}" for i in range(9)) + ' }"}', ({"RESOURCE_LIMIT"}, "root_fields")),
        ):
            st, _, body = b.request(q)
            env = envelope(body)
            codes, limit = want
            expect(st in (200, 400) and env is not None and env[0] in codes and env[1] == limit,
                   f"{name}: {st} {body!r}", failures)
            expect(not any(c in body for c in REQUEST_CANARIES), f"{name}: request text echoed", failures)
        # A large valid reply: 8 roots of 32 rows.
        st, _, body = b.request(BIG_QUERY)
        expect(st == 200 and body.startswith('{"data":{"r0":[{"index":0,"stepCount":1}') and body.count('"index"') == 256,
               f"big reply: {st} {len(body)} bytes", failures)
        # Disconnect during the response: the client resets without reading it.
        for _ in range(2):
            sock = b.connect()
            raw = (f"POST /graphql HTTP/1.1\r\nHost: {b.authority}\r\nContent-Type: application/json\r\n"
                   f"Content-Length: {len(BIG_QUERY)}\r\nAuthorization: Bearer {b.secret}\r\n\r\n{BIG_QUERY}").encode()
            sock.sendall(raw)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, b"\x01\x00\x00\x00\x00\x00\x00\x00")
            sock.close()
        time.sleep(0.5)
        st, _, body = b.request(META_QUERY)
        expect(st == 200 and body == META_REPLY and b.proc.poll() is None, f"recovery after response abort: {st}", failures)
        # An incomplete body: the pin's 5-second socket timeout answers 400, the run goes on.
        sock = b.connect(timeout=12)
        sock.sendall((f"POST /graphql HTTP/1.1\r\nHost: {b.authority}\r\nContent-Type: application/json\r\n"
                      f"Content-Length: 200\r\nAuthorization: Bearer {b.secret}\r\n\r\n").encode() + META_QUERY[:10].encode())
        t0 = time.monotonic()
        st, _, body = read_reply(sock)
        waited = time.monotonic() - t0
        sock.close()
        expect(st == 400 and envelope(body) == ("BAD_REQUEST", None) and 3 <= waited <= 9,
               f"incomplete body: {st} after {waited:.1f}s {body!r}", failures)
        st, _, body = b.request(META_QUERY)
        expect(st == 200 and body == META_REPLY and b.proc.poll() is None, f"recovery after incomplete body: {st}", failures)
        b.proc.send_signal(signal.SIGTERM)
        finish(b, 143, "budget server SIGTERM")
        expect(b.refused(), "budget server: listener still open", failures)

    # --- secrecy: canaries in the private content never appear anywhere ---
    c = Served(exe, content=CANARY_WORKFLOW, once=False)
    if c.port is None:
        failures.append("canary server did not start")
        c.stop()
    else:
        replies = []
        for q in (ALL_ROOTS, '{"query":"{ nodes(offset:-1,limit:1){index} }"}', '{"query":"{ nope }"}', "garbage"):
            try:
                replies.append(c.request(q)[2])
            except OSError:
                pass
        replies.append(c.request(auth=None)[2])
        replies.append(c.request(raw=b"GARBAGE\r\n\r\n")[2])
        # Distinct canaries in a request header and in malformed or rejected queries.
        replies.append(c.request(extra=["X-Canary: CANARY-HEADER-ZETA"])[2])
        replies.append(c.request(auth=None, extra=["X-Canary: CANARY-HEADER-ZETA"])[2])
        replies.append(c.request('{"query":"{ CANARY_QUERY_ETA }"}')[2])
        replies.append(c.request('{"query":"CANARY-QUERY-THETA"')[2])
        replies.append(c.request('{"query":"{ metadata{nodeCount} }","variables":{"CANARY-BODY-IOTA":1}}')[2])
        c.proc.send_signal(signal.SIGTERM)
        code = c.wait(10)
        out, err = c.stop()
        outputs.extend([out, err])
        expect(code == 143, f"canary run SIGTERM exit {code}", failures)
        for text in replies + [out, err]:
            for canary in CANARIES + REQUEST_CANARIES + [c.secret, str(c.path)]:
                expect(canary not in text, f"canary {canary!r} leaked", failures)
    for text in outputs:
        expect("Authorization" not in text and "Bearer" not in text, "credential material in process output", failures)

    # --- signals, idle and busy: orderly bounded exit, listener gone ---
    for name, sig, want in (("SIGINT", signal.SIGINT, 130), ("SIGTERM", signal.SIGTERM, 143)):
        for busy in (False, True):
            v = Served(exe)
            if v.port is None:
                failures.append(f"{name} {'busy' if busy else 'idle'}: no endpoint")
                v.stop()
                continue
            held = None
            if busy:
                held = v.connect()
                held.sendall(b"POST /graphql HTTP/1.1\r\nHost: x\r\n")  # an incomplete header block
                time.sleep(0.3)
            t0 = time.monotonic()
            v.proc.send_signal(sig)
            code = v.wait(5)
            elapsed = time.monotonic() - t0
            if held:
                # The client must observe the server's death as EOF or a reset.
                expect(sees_close(held), f"{name} busy: client never saw EOF or reset", failures)
                held.close()
            finish(v, want, f"{name} {'busy' if busy else 'idle'}", timeout=1)
            expect(elapsed < 2.5 and code == want, f"{name} {'busy' if busy else 'idle'}: exit {code} after {elapsed:.1f}s", failures)
            expect(v.refused(), f"{name} {'busy' if busy else 'idle'}: listener still open", failures)

    # --- failed output: a closed stdout means the endpoint is never usable ---
    r, w = os.pipe()
    os.close(r)
    secret = secrets.token_hex(32)
    p = spawn_cli(exe, ["workflow", "serve", write("out.json", A2)], (secret + "\n").encode(), stdout=w)
    os.close(w)
    try:
        out, err = p.communicate(timeout=20)
        expect(p.returncode == 1 and err.decode() == "noko: workflow serve: announce\n",
               f"blocked or closed stdout: exit {p.returncode} {err!r}", failures)
    except subprocess.TimeoutExpired:
        p.kill()
        p.communicate()
        failures.append("closed stdout run did not exit")

    good = not failures
    say(f"  {'ok  ' if good else 'FAIL'} loopback cases ({len(failures)} failures)")
    return good, failures


def stage_slow():
    """Hard deadlines: drip traffic, incomplete header and body, idle expiry (124)."""
    exe = build_cli(check_modes.last("debug"))
    if exe is None:
        return False, ["CLI did not build"]
    failures = []
    # A steady drip faster than the 5-second socket timeout cannot extend the call past 8 seconds.
    for name in ("drip-header", "idle-header", "drip-body"):
        v = Served(exe, once=False)
        if v.port is None:
            failures.append(f"{name}: no endpoint")
            v.stop()
            continue
        sock = v.connect(timeout=3)
        t0 = time.monotonic()
        try:
            if name == "drip-header":
                head = b"POST /graphql HTTP/1.1\r\nHost: " + v.authority.encode() + b"\r\nX-Pad: "
                sock.sendall(head)
                while time.monotonic() - t0 < 14 and v.proc.poll() is None:
                    sock.sendall(b"a")
                    time.sleep(1)
            elif name == "idle-header":
                # No traffic at all: the pin's own 5-second socket timeout
                # answers 400 and the run continues (no hard exit needed).
                sock.sendall(b"POST /graphql HTTP/1.1\r\n")
                sock.settimeout(9)
                st, _, _ = read_reply(sock)
                elapsed = time.monotonic() - t0
                sock.close()
                alive = v.proc.poll() is None
                v.stop()
                expect(st == 400 and 3 <= elapsed <= 8 and alive, f"idle-header: {st} after {elapsed:.1f}s alive={alive}", failures)
                continue
            else:
                body = EXAMPLE.encode()
                sock.sendall((f"POST /graphql HTTP/1.1\r\nHost: {v.authority}\r\nContent-Type: application/json\r\n"
                              f"Content-Length: {len(body)}\r\nAuthorization: Bearer {v.secret}\r\n\r\n").encode())
                while time.monotonic() - t0 < 14 and v.proc.poll() is None:
                    sock.sendall(b" ")
                    time.sleep(1)
        except OSError:
            pass
        code = v.wait(3)
        elapsed = time.monotonic() - t0
        expect(sees_close(sock), f"{name}: client never saw EOF or reset", failures)
        sock.close()
        v.stop()
        expect(code == 124 and 7 <= elapsed <= 12, f"{name}: exit {code} after {elapsed:.1f}s (wanted 124 near 8s)", failures)
        expect(v.refused(), f"{name}: listener still open", failures)
    # Idle expiry: no client at all. The run deadline is 60 seconds.
    v = Served(exe)
    if v.port is None:
        failures.append("idle expiry: no endpoint")
        v.stop()
    else:
        t0 = time.monotonic()
        code = v.wait(75)
        elapsed = time.monotonic() - t0
        v.stop()
        expect(code == 124 and 55 <= elapsed + (t0 - v.started) <= 66, f"idle expiry: exit {code} after {elapsed:.1f}s", failures)
        expect(v.refused(), "idle expiry: listener still open", failures)

    # Startup deadline (10 s): a stdin that never delivers the record or EOF.
    record = (secrets.token_hex(32) + "\n").encode()
    for name, data in (("empty", b""), ("full record without EOF", record)):
        p = subprocess.Popen([exe, "workflow", "serve", write("stdin.json", A2)], stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=CLI_ENV, cwd=RUN)
        t0 = time.monotonic()
        # communicate() would close stdin and deliver EOF: wait instead, with the write end open.
        try:
            if data:
                p.stdin.write(data)
                p.stdin.flush()
            p.wait(timeout=20)
            timed_out = False
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()
            timed_out = True
        elapsed = time.monotonic() - t0
        out = p.stdout.read()
        p.stdout.close()
        p.stderr.close()
        p.stdin.close()
        expect(not timed_out, f"blocked stdin ({name}): did not exit on its own", failures)
        expect(p.returncode == 124 and 8 <= elapsed <= 13, f"blocked stdin ({name}): exit {p.returncode} after {elapsed:.1f}s", failures)
        expect(out == b"", f"blocked stdin ({name}): wrote {out!r} to stdout", failures)

    # Blocked reader: a stdout pipe that is full and never drained. Both the
    # help text and the endpoint announcement must give up at the startup deadline.
    for name, args, stdin_bytes in (("help", ["workflow", "serve", "--help"], b""),
                                    ("announce", ["workflow", "serve", write("blocked.json", A2)], record)):
        r, w = os.pipe()
        os.set_blocking(w, False)
        try:
            while True:
                os.write(w, b"x" * 4096)
        except BlockingIOError:
            pass
        os.set_blocking(w, True)
        p = spawn_cli(exe, args, stdin_bytes, stdout=w)
        os.close(w)
        t0 = time.monotonic()
        try:
            _, err = p.communicate(timeout=25)
        except subprocess.TimeoutExpired:
            p.kill()
            p.communicate()
            failures.append(f"blocked reader ({name}): did not exit")
            os.close(r)
            continue
        elapsed = time.monotonic() - t0
        os.close(r)
        expect(p.returncode == 124 and 8 <= elapsed <= 13, f"blocked reader ({name}): exit {p.returncode} after {elapsed:.1f}s", failures)
    good = not failures
    say(f"  {'ok  ' if good else 'FAIL'} slow termination cases ({len(failures)} failures)")
    return good, failures


STAGES = [
    ("design", stage_design, False),
    ("deps", stage_deps, False),
    ("check", stage_check, False),
    ("unit", stage_unit, False),
    ("consumer", stage_consumer, False),
    ("model", stage_model, False),
    ("replay", stage_replay, False),
    ("lean", stage_lean, False),
    ("cli", stage_cli, False),
    ("existing", stage_existing, False),
    ("loopback", stage_loopback, True),
    ("slow", stage_slow, True),
]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--stage", action="append", choices=[n for n, _, _ in STAGES],
                    help="run only these stages (the gate then exits 3: incomplete)")
    ap.add_argument("--offline-only", action="store_true",
                    help="skip the loopback and slow stages (the gate then exits 3: incomplete)")
    ap.add_argument("--loopback", action="store_true", help="accepted for compatibility; loopback always runs")
    ap.add_argument("--slow", action="store_true", help="accepted for compatibility; slow always runs")
    args = ap.parse_args()
    say(f"flowapi checks: run directory {RUN}")
    say(f"temporary directory {PRIVATE}")
    code = 0
    try:
        for name, fn, network in STAGES:
            if args.stage and name not in args.stage:
                skipped.append(name)
                continue
            if network and args.offline_only:
                skipped.append(name)
                say(f"[{name}] SKIPPED (--offline-only); the gate is incomplete, not a pass")
                continue
            say(f"[{name}] {fn.__doc__.splitlines()[0]}")
            try:
                ok, failures = fn()
            except Exception as e:  # a crashed stage is a failure, never a pass
                ok, failures = False, [f"stage crashed: {type(e).__name__}: {e}"]
            for f in failures:
                say(f"  FAIL {f}")
            results.append((name, ok))
            if not ok:
                code = 1
        say("summary:")
        for name, ok in results:
            say(f"  {name}: {'PASS' if ok else 'FAIL'}")
        for name in skipped:
            say(f"  {name}: SKIPPED")
        if not results:
            code = 1
        if code == 0 and skipped:
            code = 3  # required stages were omitted: never a passing gate
        say("result: " + ("all stages passed" if code == 0 else
                          "INCOMPLETE (required stages skipped)" if code == 3 else "FAILED"))
    finally:
        (RUN / "summary.log").write_text("\n".join(lines) + "\n")
    return code


if __name__ == "__main__":
    sys.exit(main())
