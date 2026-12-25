#!/usr/bin/env python3
"""Gate A integrated evidence driver for the workflow HTTP grant increment.

Run: python -B tests/httpgrant/host_check.py [stage ...]
Stages (default all): imports, vendors, lean, model, consumers, negative, native, cli.

Contract: tests/httpgrant/acceptance.md. The driver re-executes itself through
`.raven/raven builds run` when RAVEN_RUN_DIR is not set, so every binary and
scratch file lives in the owned Raven run directory. Complete logs with exit
status, a per command record and summary.json stay under
.raven/workflow-http-check/run.*. Every command is judged by its exit status AND
by required output. A missing log line, test count, binary or stage is a failure
with a name. Nothing here reads the network, a credential or a user workspace.

Gate B (positive workflow CLI runs with a fixture broker) is not part of this
driver and no check here claims it.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
EVIDENCE_ROOT = ROOT / ".raven" / "workflow-http-check"
DEPS = ROOT / ".agents" / "skills" / "odin-package-design" / "scripts" / "deps.py"
VENDORS = ("vendor/miko", "vendor/odin-http-client")
NATIVE_PACKAGES = ("agentpolicy", "turnprofile", "adapter", "httpturns", "httpgrant", "flowrun", "flowusage", "runhost")
MODES = check_modes.select({"debug": ["-debug"], "speed": ["-o:speed"]})
# Named tests that must run alone in each build, by package. The first is the
# standalone host path, the second the durable host path (ODIN_TEST seams).
NAMED = {
    "flowrun": "flowrun.turns_run_through_the_real_darwin_host_settles_once",
    "runhost": "runhost.http_activated_synthetic_grant_runs_once_and_collects_once",
}
ALL_STAGES = ("imports", "vendors", "lean", "model", "consumers", "negative", "native", "cli")
SENTINEL = "SENTINEL-prompt-0xC0FFEE"

FORBID_TRANSPORT_HOST = ["vendor/miko", "vendor/odin-http-client", "odin/adapter", "odin/httpturns", "odin/agentpolicy",
                         "odin/flowrun", "odin/runhost"]
IMPORT_CHECKS = {
    "turnprofile": [a for d in FORBID_TRANSPORT_HOST for a in ("--forbid", d)],
    "httpgrant": ["--require", "odin/agentpolicy", "--require", "odin/httpturns", "--require", "odin/turnprofile",
                  "--require", "odin/adapter", "--forbid", "odin/flowrun", "--forbid", "odin/runhost",
                  "--forbid", "odin/cmd", "--forbid", "odin/aicli", "--forbid", "odin/cliargs"],
    # flowusage imports flowrun, which transitively reaches httpgrant, httpturns
    # and the HTTP client, so only the host and CLI layers can be forbidden.
    "flowusage": ["--require", "odin/flowrun", "--forbid", "odin/runhost", "--forbid", "odin/cmd"],
    "agentpolicy": ["--forbid", "vendor/odin-http-client", "--forbid", "odin/httpturns", "--forbid", "odin/httpgrant"],
    "adapter": ["--forbid", "vendor/odin-http-client", "--forbid", "odin/httpturns", "--forbid", "odin/httpgrant"],
    "httpturns": ["--require", "vendor/odin-http-client", "--require", "odin/adapter", "--forbid", "odin/aicli",
                  "--forbid", "odin/cmd", "--forbid", "odin/cliargs", "--forbid", "odin/httpgrant"],
    "flowrun": ["--require", "odin/flowgraph", "--require", "odin/adapter", "--require", "odin/httpgrant",
                "--forbid", "odin/cmd", "--forbid", "odin/flowapi", "--forbid", "odin/aicli", "--forbid", "odin/pdfcli",
                "--forbid", "odin/cliargs"],
    "runhost": ["--require", "odin/runstore", "--require", "odin/runstate", "--forbid", "odin/tui",
                "--forbid", "odin/flowapi", "--forbid", "odin/operator", "--forbid", "odin/runtimesession",
                "--forbid", "odin/catalog"],
}
# Private httpgrant names that an outside package must not be able to name.
# Each is paired with a public control that differs only in the symbol.
PRIVATE_PROBES = ("dispatch_with", "Hooks", "check_authority", "http_request_shape")
PUBLIC_CONTROL = "issue"


class Gate:
    def __init__(self, scratch, evidence):
        self.scratch = scratch
        self.evidence = evidence
        self.records = []
        self.failures = []
        self.counter = 0

    def note(self, ok, message):
        print(("ok   " if ok else "FAIL ") + message, flush=True)
        if not ok:
            self.failures.append(message)
        return ok

    def run(self, label, argv, cwd=None, env=None, stdin=None, pass_fds=(), timeout=1800, expect=0):
        """Run one command, keep its complete log, record exit status."""
        self.counter += 1
        argv = [str(a) for a in argv]
        full = os.environ.copy()
        full.update({"TMPDIR": str(self.scratch), "TMP": str(self.scratch), "TEMP": str(self.scratch)})
        if env is not None:
            full = env
        log = self.evidence / f"{self.counter:03d}-{label}.log"
        started = time.time()
        try:
            done = subprocess.run(argv, cwd=str(cwd or ROOT), env=full, stdin=stdin, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, pass_fds=pass_fds, timeout=timeout, text=True,
                                  errors="replace")
            code, out = done.returncode, done.stdout
        except subprocess.TimeoutExpired as error:
            code, out = -9, (error.stdout or "") + "\ntimeout\n"
            if isinstance(out, bytes):
                out = out.decode(errors="replace")
        log.write_text("$ " + " ".join(argv) + "\n" + out + f"\nexit {code}\n")
        rel = str(log.relative_to(ROOT))
        self.records.append({"label": label, "exit": code, "expected": expect, "log": rel,
                             "seconds": round(time.time() - started, 2)})
        self.note(code == expect, f"{label}: exit {code} (want {expect}), log {rel}")
        return code, out


def count_tests(package):
    """@(test) procedures declared in the package directory, line anchored."""
    total = 0
    for path in sorted((ROOT / "odin" / package).glob("*_test.odin")):
        total += len(re.findall(r"^@\(test\)", path.read_text(), re.M))
    return total


def finished(out):
    # Odin prints "All tests were successful" for many tests and "The test was
    # successful" for exactly one.
    match = re.search(r"Finished (\d+) tests? in .*?(?:All tests were|The test was) successful", out, re.S)
    return int(match.group(1)) if match else None


def stage_imports(gate):
    for package, args in IMPORT_CHECKS.items():
        gate.run(f"deps-{package}", [sys.executable, "-B", DEPS, f"odin/{package}", *args])


LEAN = ROOT / "odin" / "httpgrant" / "proofs" / "TurnLedger.lean"
ALLOWED_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}


def stage_lean(gate):
    """The runnable Lean theorem and its axiom audit. Every `#print axioms`
    in the file must report, none may name sorryAx or a project axiom."""
    source = LEAN.read_text()
    gate.note(not re.search(r"\b(sorry|admit)\b", re.sub(r"--[^\n]*", "", source)) and not re.search(r"^\s*axiom\b", source, re.M),
              "TurnLedger.lean has no sorry, admit or axiom declaration")
    wanted = re.findall(r"^#print axioms (\S+)", source, re.M)
    code, out = gate.run("lean-prove", [ROOT / ".raven" / "raven", "lean", "prove", LEAN])
    reports = re.findall(r"'([^']+)' (does not depend on any axioms|depends on axioms: \[([^\]]*)\])", out)
    seen = {name.split(".")[-1] for name, _, _ in reports}
    gate.note(len(wanted) >= 17 and all(w in seen for w in wanted),
              f"axiom audit reported all {len(wanted)} theorems (missing {sorted(set(wanted) - seen)})")
    bad = [(n, a) for n, _, a in reports if a and not {x.strip() for x in a.split(",")} <= ALLOWED_AXIOMS]
    gate.note(code == 0 and not bad and "sorryAx" not in out, f"axioms are within {sorted(ALLOWED_AXIOMS)} {bad}")


def stage_model(gate):
    """Quint model check, 82 directed and seeded traces with independent replay,
    ten restored mutations, in both builds. Owned by model_check.py."""
    code, out = gate.run("model-check", [sys.executable, "-B", ROOT / "tests" / "httpgrant" / "model_check.py"])
    gate.note("httpgrant model check passed" in out, "model_check.py printed its pass line")
    summary = re.search(r"summary (\S+summary\.json)", out)
    if summary:
        data = json.loads((ROOT / summary.group(1)).read_text())
        gate.note(not data.get("failures") and data.get("seeds") == [12345, 20260101, 7], "model summary has no failures and the three seeds")


def stage_vendors(gate):
    """Both pinned vendors: checked out at the recorded gitlink, clean, no diff."""
    for vendor in VENDORS:
        code, out = gate.run(f"gitlink-{vendor.split('/')[-1]}", ["git", "ls-tree", "HEAD", vendor])
        match = re.match(r"160000 commit ([0-9a-f]{40})\t", out)
        want = match.group(1) if match else None
        gate.note(want is not None, f"{vendor} is a gitlink at HEAD")
        code, head = gate.run(f"vendor-head-{vendor.split('/')[-1]}", ["git", "-C", vendor, "rev-parse", "HEAD"])
        gate.note(want is not None and head.strip().splitlines()[0] == want, f"{vendor} checkout equals the pin {want}")
        code, status = gate.run(f"vendor-status-{vendor.split('/')[-1]}", ["git", "status", "--porcelain", "--", vendor])
        body = status.split("\nexit ")[0].split("\n", 1)[1] if "\n" in status else ""
        gate.note(code == 0 and not body.strip(), f"{vendor} has no local modification")


def stage_consumers(gate, work):
    """Compiled positive public consumers in both builds."""
    for name, source, banner in (("httpgrant", "tests/httpgrant/consumer", None),
                                 ("turnprofile", "tests/turnprofile_consumer", "turnprofile consumer matched ")):
        for mode, flags in MODES.items():
            binary = work / f"{name}-consumer-{mode}"
            code, _ = gate.run(f"build-{name}-consumer-{mode}", ["odin", "build", source, "-vet", *flags, f"-out:{binary}"])
            if code or not binary.exists():
                gate.note(False, f"{name} consumer {mode} binary exists")
                continue
            code, out = gate.run(f"run-{name}-consumer-{mode}", [binary], env={})
            gate.note(code == 0 and out.strip() != "exit 0" and "FAIL" not in out and (banner is None or banner in out),
                      f"{name} consumer {mode} printed its success line")


def stage_negative(gate, work):
    """Private httpgrant names cannot be imported from outside. Each probe has a
    control that differs only in the named symbol and must compile."""
    probes = work / "negative"
    probes.mkdir()
    collection = f"-collection:noko={ROOT / 'odin'}"

    def probe(name, symbol):
        directory = probes / name
        directory.mkdir()
        (directory / "main.odin").write_text(
            'package main\nimport hg "noko:httpgrant"\n\nmain :: proc() {\n\t_ = hg.' + symbol + "\n}\n")
        return directory

    control = probe("control", PUBLIC_CONTROL)
    code, out = gate.run("negative-control", ["odin", "check", control, collection, "-vet"])
    gate.note(code == 0, f"control compiles with public hg.{PUBLIC_CONTROL}")
    for symbol in PRIVATE_PROBES:
        directory = probe(f"private-{symbol}", symbol)
        code, out = gate.run(f"negative-{symbol}", ["odin", "check", directory, collection, "-vet"], expect=1)
        gate.note(symbol in out and "main.odin" in out, f"hg.{symbol} is refused by the compiler and named in the error")


def native_command(gate, work, package, mode, extra, tag, names=None):
    flags = MODES[mode]
    out_path = work / f"{package}-{tag}-{mode}"
    argv = ["odin", "test", ROOT / "odin" / package, "-vet", *flags, "-define:ODIN_TEST_THREADS=1",
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-custom-attribute:raven_checked,raven_wrap", *extra,
            f"-out:{out_path}"]
    if names:
        argv.insert(-1, f"-define:ODIN_TEST_NAMES={names}")
    cwd = None
    if package == "runhost":
        # The durable host tests want a private working tree with a .raven directory.
        cwd = Path(tempfile.mkdtemp(prefix="runhost-fixture.", dir=work))
        (cwd / ".raven").mkdir()
    return gate.run(f"native-{package}-{tag}-{mode}", argv, cwd=cwd)


def adapter_fixture(gate, work):
    """The offline fixtures that the adapter native tests use (scripts/check-noko.sh)."""
    fixture = work / "adapter-fixture"
    acp = work / "adapter-acp"
    (acp / "miko").mkdir(parents=True)
    (acp / "local").mkdir()
    (acp / "cases").mkdir()
    (acp / "scratch").mkdir()
    (work / "ok").mkdir(exist_ok=True)
    gate.run("adapter-fixture-claude", ["odin", "build", "vendor/miko/claude/tests/fixture", *check_modes.plain(), "-vet", f"-out:{fixture}"])
    gate.run("adapter-fixture-acp", ["odin", "build", "vendor/miko/acp/tests/fixture", *check_modes.plain(), f"-out:{acp / 'miko' / 'agy'}"])
    gate.run("adapter-fixture-agy", ["odin", "build", "odin/adapter/tests/agy", *check_modes.plain(), f"-out:{acp / 'local' / 'agy'}"])
    pi, cursor, traces = work / "adapter-pi", work / "adapter-cursor", work / "adapter-entry-traces"
    for directory in (pi / "cases", pi / "scratch", cursor / "bin", cursor / "work", cursor / "home", cursor / "tmp",
                      traces):
        directory.mkdir(parents=True)
    gate.run("adapter-fixture-pi", ["odin", "build", "vendor/miko/pi_rpc/tests/fixture", *check_modes.plain(), f"-out:{pi / 'fixture'}"])
    gate.run("adapter-fixture-cursor", ["odin", "build", "tests/local_cursor/child", *check_modes.plain(), "-vet", "-vet-packages:main",
                                        f"-out:{cursor / 'bin' / 'launcher'}"])
    gate.run("adapter-entry-traces", ["quint", "test", "odin/adapter/entry.qnt", "--match", "_run$", "--backend",
                                      "rust", "--seed=12345", "--out-itf", str(traces / "{test}.itf.json")])
    return [f"-define:NOKO_ADAPTER_FIXTURE={fixture}", f"-define:NOKO_ACP_ROOT={acp}", f"-define:NOKO_PI_ROOT={pi}",
            f"-define:NOKO_CURSOR_ROOT={cursor}", f"-define:NOKO_ENTRY_TRACES={traces}"]


def stage_native(gate, work, summary):
    counts = {}
    extra_adapter = adapter_fixture(gate, work)
    for package in NATIVE_PACKAGES:
        declared = count_tests(package)
        extra = extra_adapter if package == "adapter" else []
        for mode in MODES:
            code, out = native_command(gate, work, package, mode, extra, "all")
            ran = finished(out)
            counts[f"{package}-{mode}"] = {"declared": declared, "finished": ran}
            gate.note(code == 0 and ran is not None and ran >= declared > 0,
                      f"{package} {mode}: finished {ran} tests, declared {declared}")
        if package in NAMED:
            for mode in MODES:
                code, out = native_command(gate, work, package, mode, extra, "named", NAMED[package])
                gate.note(code == 0 and finished(out) == 1 and NAMED[package].split(".")[1] in
                          (ROOT / "odin" / package / ("turns_darwin_test.odin" if package == "flowrun" else "http_host_test.odin")).read_text(),
                          f"{NAMED[package]} ran alone in {mode}")
    summary["native"] = counts


def noko_build(gate, work, mode):
    binary = work / f"noko-{mode}"
    code, _ = gate.run(f"build-noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,flowrun,flowgraph,aicli,pdfcli,flowapi",
                                              *MODES[mode], f"-out:{binary}"])
    return binary if code == 0 and binary.exists() else None


DENIED_FORMS = {
    "standalone": ["workflow", "run", "--http-node", "n1", "--http", "openai", "--model", "m-" + SENTINEL,
                   "--endpoint", "https://api.openai.com/v1", "--grant-node", "n1", "--grant-provider", "openai",
                   "--grant-model", "m-" + SENTINEL, "--grant-endpoint", "https://api.openai.com/v1",
                   "--broker-fd", "{b}", "--revoke-fd", "{r}", "{file}"],
    "durable": ["workflow", "run", "--store", "{store}", "--run-id", "r1", "--http-node", "n1", "--http", "openai",
                "--model", "m-" + SENTINEL, "--endpoint", "https://api.openai.com/v1", "--grant-node", "n1",
                "--grant-provider", "openai", "--grant-model", "m-" + SENTINEL,
                "--grant-endpoint", "https://api.openai.com/v1", "--broker-fd", "{b}", "--revoke-fd", "{r}", "{file}"],
    "loopback": ["workflow", "run", "--http-node", "n1", "--http", "openai", "--model", "m",
                 "--endpoint", "http://127.0.0.1:1/v1", "--grant-node", "n1", "--grant-provider", "openai",
                 "--grant-model", "m", "--grant-endpoint", "http://127.0.0.1:1/v1", "--broker-fd", "{b}",
                 "--revoke-fd", "{r}", "{file}"],
    "broker-only": ["workflow", "run", "--broker-fd", "{b}", "--revoke-fd", "{r}", "{file}"],
}


def stage_cli(gate, work, summary):
    """Shipping builds must deny the Gate B forms without reading any descriptor
    and without echoing their input. Legacy commands must keep working."""
    flow = work / "cli-flow.json"
    flow.write_text("{}")
    for mode in MODES:
        binary = noko_build(gate, work, mode)
        if binary is None:
            gate.note(False, f"noko {mode} binary exists")
            continue
        code, out = gate.run(f"legacy-version-{mode}", [binary, "version"], env={})
        gate.note(code == 0 and out.strip() not in ("", "exit 0"), f"legacy `noko version` still passes in {mode}")
        for name, template in DENIED_FORMS.items():
            broker_r, broker_w = os.pipe()
            revoke_r, revoke_w = os.pipe()
            payload = b"UNREAD-BROKER-" + SENTINEL.encode()
            os.write(broker_w, payload)
            os.write(revoke_w, b"\x01")
            os.set_inheritable(broker_r, True)
            os.set_inheritable(revoke_r, True)
            store = work / f"store-{mode}-{name}"
            argv = [binary] + [a.replace("{b}", str(broker_r)).replace("{r}", str(revoke_r)).replace("{store}", str(store))
                               .replace("{file}", str(flow)) for a in template]
            gate.counter += 1
            started = time.time()
            done = subprocess.run([str(a) for a in argv], env={}, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  pass_fds=(broker_r, revoke_r), timeout=60, text=True, errors="replace")
            # What is left in the pipes proves the binary did not read them.
            left_b = _drain_unread(broker_r)
            left_r = _drain_unread(revoke_r)
            os.close(broker_r)
            os.close(revoke_r)
            log = gate.evidence / f"{gate.counter:03d}-deny-{name}-{mode}.log"
            log.write_text(f"$ {' '.join(str(a) for a in argv)}\nexit {done.returncode}\nstdout:\n{done.stdout}\nstderr:\n{done.stderr}\n"
                           f"broker bytes still unread: {left_b!r}\nrevoke bytes still unread: {left_r!r}\n")
            gate.records.append({"label": f"deny-{name}-{mode}", "exit": done.returncode, "expected": "nonzero",
                                 "log": str(log.relative_to(ROOT)), "seconds": round(time.time() - started, 2)})
            os.close(broker_w)
            os.close(revoke_w)
            text = done.stdout + done.stderr
            gate.note(done.returncode != 0, f"{name} {mode}: denied with exit {done.returncode}, log {log.relative_to(ROOT)}")
            gate.note(SENTINEL not in text, f"{name} {mode}: the input is not echoed")
            gate.note(not done.stdout.strip().startswith("{"), f"{name} {mode}: no result or run record on stdout")
            gate.note(left_b is not None and left_b == payload and left_r == b"\x01",
                      f"{name} {mode}: the broker and revoke descriptors were never read")
            gate.note(not store.exists() or not any(store.iterdir()), f"{name} {mode}: no durable store was created")
        # Legacy regression: a bare `workflow run` still fails with usage, never a grant.
        done = subprocess.run([str(binary), "workflow", "run"], env={}, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              timeout=60, text=True, errors="replace")
        gate.note(done.returncode != 0 and "broker" not in (done.stdout + done.stderr).lower(),
                  f"legacy bare `workflow run` still fails as before in {mode} (exit {done.returncode})")
        gate.counter += 1
        log = gate.evidence / f"{gate.counter:03d}-legacy-workflow-run-{mode}.log"
        log.write_text(f"exit {done.returncode}\nstdout:\n{done.stdout}\nstderr:\n{done.stderr}\n")
        gate.records.append({"label": f"legacy-workflow-run-{mode}", "exit": done.returncode, "expected": "nonzero",
                             "log": str(log.relative_to(ROOT)), "seconds": 0})
    summary["cli_forms"] = sorted(DENIED_FORMS)


def _drain_unread(read_fd):
    """Bytes still queued in the pipe after the child exited. The write end is
    still open, so an empty pipe is EAGAIN, never EOF."""
    os.set_blocking(read_fd, False)
    data = b""
    while True:
        try:
            chunk = os.read(read_fd, 4096)
        except BlockingIOError:
            return data
        if not chunk:
            return data
        data += chunk


def main(argv):
    os.chdir(ROOT)
    stages = [a for a in argv if a in ALL_STAGES] or list(ALL_STAGES)
    unknown = [a for a in argv if a not in ALL_STAGES]
    if unknown:
        print("unknown stage", unknown, file=sys.stderr)
        return 2
    if not os.environ.get("RAVEN_RUN_DIR"):
        os.execv(".raven/raven", [".raven/raven", "builds", "run", "--", sys.executable, "-B",
                                  str(Path(__file__).resolve()), *argv])
    EVIDENCE_ROOT.mkdir(parents=True, exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="run.", dir=EVIDENCE_ROOT))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"stages": stages}
    with tempfile.TemporaryDirectory(prefix="gatea.", dir=os.environ["RAVEN_RUN_DIR"]) as scratch:
        gate = Gate(Path(scratch), evidence)
        work = Path(scratch) / "work"
        work.mkdir()
        done_stages = []
        try:
            for stage in stages:
                if stage == "imports":
                    stage_imports(gate)
                elif stage == "vendors":
                    stage_vendors(gate)
                elif stage == "lean":
                    stage_lean(gate)
                elif stage == "model":
                    stage_model(gate)
                elif stage == "consumers":
                    stage_consumers(gate, work)
                elif stage == "negative":
                    stage_negative(gate, work)
                elif stage == "native":
                    stage_native(gate, work, summary)
                elif stage == "cli":
                    stage_cli(gate, work, summary)
                done_stages.append(stage)
        finally:
            summary["completed_stages"] = done_stages
            summary["commands"] = gate.records
            summary["failures"] = gate.failures
            (evidence / "summary.json").write_text(json.dumps(summary, indent=1, sort_keys=True))
    gate.note(done_stages == stages, "every requested stage completed")
    print("summary", (evidence / "summary.json").relative_to(ROOT))
    if gate.failures:
        print(f"{len(gate.failures)} failures")
        return 1
    print("workflow http gate A host check passed")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
