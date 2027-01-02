"""Gate for `noko ai quota`: package boundaries, Lean, unit tests with seeded defects,
an external consumer, Quint with production replay and mutants, and the real CLI in
debug (-o:none) and -o:speed against exact byte goldens.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch. Complete
logs and a summary stay under .raven. Everything is synthetic and offline: no live
provider, no account, no network, no listener, no user file."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/quotacli"
CONSUMER = ROOT / "tests/quota_consumer"
DEPS = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
SEEDS = 12
STEPS = 8
VET = "-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,workplan,workview,quotacli"
FORBID = ["odin/aicli", "odin/adapter", "odin/runhost", "odin/runstore", "odin/flowrun", "odin/flowapi",
          "odin/pdfcli", "odin/planhost", "odin/tui", "odin/agentusage", "odin/agentpolicy", "odin/operator",
          "vendor/miko/agent", "vendor/miko/acp", "vendor/miko/pi_rpc"]

UNIT_CONTROLS = {
    "publish_on_denial": "publication_requires_every_guard",
    "stale_bit": "every_provider_succeeds_with_its_own_identity",
    "equality_expiry": "reset_state_classifies_exactly",
    "route": "parse_accepts_either_order_and_rejects_the_rest",
}
REPLAY_CONTROLS = {
    # mutant: trace field that must differ
    "route": "phase",
    "publish_on_denial": "phase",
    "stale_bit": "phase",
    "equality_expiry": "reset",
}

CLAUDE_IN = b'{"five_hour":{"utilization":0},"seven_day":{"utilization":125}}'
CLAUDE_OUT = ('{"route":"claude","source":"oauth","observed_ms":@R,"received_ms":@R,"freshness":"fresh",'
              '"any_limit_hit":true,"earliest_reset_ms":null,"windows":[{"name":"five_hour","duration_seconds":18000,'
              '"used_percent":0,"remaining_percent":100000000,"hit":false,"reset_ms":null,"expired":null},'
              '{"name":"seven_day","duration_seconds":604800,"used_percent":125000000,"remaining_percent":0,'
              '"hit":true,"reset_ms":null,"expired":null}],"credits":null}\n')
GEMINI_IN = b'{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25}}}'
CANARY = "SECRETCANARY"

# route, source, body, substring every success must contain
PROVIDERS = [
    ("claude", "oauth", CLAUDE_IN, '"seven_day"'),
    ("codex", "wham", b'  {"rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":18000,"reset_after_seconds":60}},"credits":{"unlimited":true,"balance":"12.5"}}', '"used_percent":25000000'),
    ("codex", "session", b'{"observed_ms":1000,"primary":{"used_percent":100,"window_minutes":300,"resets_in_seconds":60}}', '"reset_ms":61000,"expired":true'),
    ("gemini", "status", GEMINI_IN, '"used_percent":75000000'),
    ("antigravity", "status", GEMINI_IN, '"used_percent":75000000'),
    ("kiro", "text", b"Trial credits: 25/100", '"used_percent":25000000'),
    ("muse", "allowance", b'{"allowance":{"observedAtMs":1000,"five_hour":{"used_percent":0}}}', '"freshness":"stale"'),
]
UNSUPPORTED = [("claude", "wham"), ("claude", "text"), ("codex", "oauth"), ("gemini", "session"), ("kiro", "oauth"),
               ("muse", "status"), ("antigravity", "allowance"), ("gemini", "text"), ("muse", "text")]
BAD_BODIES = [
    ("claude", "oauth", b'{"five_hour":{"utilization":0},"seven_day":{"utilization":' + CANARY.encode() + b'}}', "malformed"),
    ("claude", "oauth", b'{"five_hour":{"utilization":0}} trailing', "malformed"),
    ("claude", "oauth", b'\xff\xfe', "malformed"),
    ("claude", "oauth", b'{"five_hour":{"utilization":0},"five_hour":{"utilization":1}}', "malformed"),
    ("kiro", "text", b"Trial credits: " + CANARY.encode(), "malformed"),
    ("gemini", "status", b'{"product":"other","quota":{"a":{"remaining_fraction":0.5}}}', "malformed"),
    ("codex", "session", b'{"primary":{"used_percent":1,"window_minutes":300,"resets_in_seconds":60}}', "malformed"),
    ("muse", "allowance", b'{"allowance":{"observedAtMs":99999999999999,"five_hour":{"used_percent":0}}}', "malformed"),
]


def main():
    faults = fault_controls.wanted("verify:quota-operator", [
        ("Lean false theorem", PKG / "proofs/Verified.lean", "end Verified"),
        *fault_controls.defines("QUOTACLI_MUTANT", dict.fromkeys([*UNIT_CONTROLS, *REPLAY_CONTROLS]), PKG),
    ])
    os.chdir(ROOT)
    scratch = os.environ.get("RAVEN_RUN_DIR")
    if not scratch:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="quotacli-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="quotacli-bin.", dir=scratch))
    summary = {"steps": []}
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, env=None, expect_fail=False, timeout=1800, cwd=ROOT):
        log = evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        with log.open("x") as output:
            try:
                code = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                      timeout=timeout, env=merged, cwd=cwd).returncode
            except subprocess.TimeoutExpired:
                code = None
        text = log.read_text(errors="replace")
        if code is None:
            raise RuntimeError(name + " timed out\n" + text[-1500:])
        summary["steps"].append({"name": name, "exit": code, "expected_failure": expect_fail, "log": str(log.relative_to(ROOT))})
        print(name, "exit", code, "(expected failure)" if expect_fail else "", flush=True)
        if (code != 0) != expect_fail:
            raise RuntimeError(name + " failed:\n" + text[-2500:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    # ---- package boundaries ----------------------------------------------------------------------------------
    forbid = [x for f in FORBID for x in ("--forbid", f)]
    run("deps-quotacli", [sys.executable, "-B", DEPS, PKG, "--require", "odin/agentquota", *forbid])
    run("deps-consumer", [sys.executable, "-B", DEPS, CONSUMER, "--require", "odin/quotacli", *forbid])
    run("deps-replay", [sys.executable, "-B", DEPS, PKG / "replay", "--require", "odin/quotacli", "--require", "vendor/raven/quint-odin"])
    run("deps-noko", [sys.executable, "-B", DEPS, ROOT / "odin/cmd/noko", "--require", "odin/quotacli", "--require", "odin/operator"])
    banned = ("getenv", "core:os", "core:c/libc", "posix.system", "posix.exec", "fork", "posix_spawn", "execv", "open(",
              "socket", "connect(", "process.", "unlink", "mkdir", "adapter")
    for source in sorted(PKG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        code = "\n".join(line.split("//")[0] for line in source.read_text().splitlines())
        for word in banned:
            require(word not in code, f"{source.name} uses {word}")
        for imported in re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', code, re.M):
            require(imported in {"base:intrinsics", "core:c", "core:time", "../agentquota"}, f"{source.name} imports {imported}")

    # ---- Lean: runnable theorem, no holes, audited axioms ------------------------------------------------------
    lean = PKG / "proofs/Verified.lean"
    body = "\n".join(l for l in lean.read_text().splitlines() if not l.lstrip().startswith("--"))
    for word in ("sorry", "admit", "axiom", "native_decide", "partial", "unsafe"):
        require(re.search(r"\b" + word + r"\b", body) is None, "proof uses " + word)
    text = run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    require("sorryAx" not in text, "proof depends on sorryAx")
    if faults:
        broken = work / "VerifiedFalse.lean"
        broken.write_text(lean.read_text().replace("end Verified", "example : expired true 101 100 = some true := by decide\n\nend Verified"))
        text = run("lean-false-theorem", [ROOT / ".raven/raven", "lean", "prove", broken], expect_fail=True)
        require("error" in text.lower(), "a false statement was accepted by the prover")

    # ---- unit tests (checked memory, both modes) and seeded defects -------------------------------------------------
    for mode in check_modes.select(("none", "speed")):
        run(f"unit-{mode}", ["odin", "test", PKG, "-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                             "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{mode}"])
    for mutant, test in UNIT_CONTROLS.items() if faults else ():
        text = run("unit-control-" + mutant, ["odin", "test", PKG, "-vet", "-o:none", f"-define:QUOTACLI_MUTANT={mutant}",
                                                "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-control-{mutant}"], expect_fail=True)
        require(test in text, f"control {mutant} did not fail {test}")
    run("operator-unit", ["odin", "test", ROOT / "odin/operator", "-vet", "-o:none", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                          "-define:ODIN_TEST_THREADS=1", f"-out:{work}/operator-unit"])

    # ---- external consumer, both modes ------------------------------------------------------------------------------
    for mode in check_modes.select(("none", "speed")):
        binary = work / ("consumer-" + mode)
        run("consumer-build-" + mode, ["odin", "build", CONSUMER, "-vet", "-vet-packages:main", f"-o:{mode}", f"-out:{binary}"])
        require("quota consumer ok" in run("consumer-run-" + mode, [binary]), "consumer did not finish")

    # ---- Quint: check, witnesses, seeded traces, nonempty coverage, replay through production, mutants ----------------
    model = PKG / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    out = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                   "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in out and "failing" not in out, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json"))
    require(len(traces) >= 12, f"expected a trace per witness, found {len(traces)}")
    witnesses = len(traces)
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe", "--max-steps", str(STEPS),
                                    "--max-samples", "1", "--seed", str(seed), "--out-itf", str(target)])
        traces.append(target)
    seen = set()
    for trace in traces:
        for state in json.loads(trace.read_text())["states"]:
            s = state["s"]
            seen.add((s["phase"], s["freshness"], s["reset"]))
    for need in (("Published", "Fresh", "absent"), ("Published", "Stale", "absent"), ("Published", "Fresh", "expired"),
                 ("Published", "Fresh", "pending"), ("Failed", "none", "none"), ("Refused", "none", "none")):
        require(need in seen, f"no trace covers {need}")
    # Directed, assured witnesses. The same drive must keep `safe` true and break the matching false probe.
    for drive, bad in (("drivePublished", "neverPublished"), ("driveFailed", "neverFailed"), ("driveRefused", "neverRefused")):
        def directed(label, invariant, expect_fail=False):
            return run(label, ["quint", "run", model, "--backend", "rust", f"--step={drive}", f"--invariant={invariant}",
                               "--max-samples=1", "--max-steps=2", "--seed=7"], expect_fail=expect_fail, timeout=300)
        directed(f"quint-pristine-{bad}", "safe")
        text = directed("quint-false-" + bad, bad, expect_fail=True)
        low = text.lower()
        require("violat" in low and re.search(r"QNT\d+", text) is None, f"{bad}: expected a real counterexample")
        directed(f"quint-restored-{bad}", "safe")
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces])
    for mutant, field in REPLAY_CONTROLS.items() if faults else ():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-define:QUOTACLI_MUTANT={mutant}", f"-out:{binary}"])
        failing = None
        for trace in traces[:witnesses]:
            log = evidence / f"control-{mutant}-{trace.stem}.log"
            with log.open("x") as output:
                code = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT, timeout=900).returncode
            if code != 0 and field in log.read_text(errors="replace"):
                failing = trace
                break
        require(failing is not None, f"replay control {mutant} never failed the {field} comparison")
        run(f"replay-control-{mutant}-restored", [clean, failing])
    if faults:
        run("replay-clean-final", [clean, *traces])

    # ---- real CLI binaries, debug and optimized ---------------------------------------------------------------------------
    for mode in check_modes.select(("none", "speed")):
        binary = work / ("noko-" + mode)
        run("cli-build-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", VET, f"-o:{mode}", f"-out:{binary}"])
        cli_cases(binary, mode, work, require, summary)
    summary["traces"] = len(traces)
    (evidence / "summary.json").write_text(json.dumps(summary, indent=1))
    print("quota operator gate passed; evidence", evidence.relative_to(ROOT))


def cli_cases(binary, mode, work, require, summary):
    home = work / ("home-" + mode)
    home.mkdir(mode=0o700)
    env = {"HOME": str(home), "TMPDIR": str(home), "TMP": str(home), "TEMP": str(home), "PATH": "/usr/bin:/bin",
           "SECRET_ENV_CANARY": CANARY}

    def tree():
        return sorted(str(p.relative_to(home)) for p in home.rglob("*"))

    before = tree()

    def invoke(args, data=b"", stdin=None, stdout=subprocess.PIPE, timeout=30, chunks=None):
        t0 = int(time.time() * 1000)
        if chunks is not None:
            p = subprocess.Popen([str(binary), "ai", "quota", *args], stdin=subprocess.PIPE, stdout=stdout,
                                 stderr=subprocess.PIPE, env=env, cwd=home)
            for piece in chunks:
                p.stdin.write(piece)
                p.stdin.flush()
                time.sleep(0.002)
            p.stdin.close()
            out, err = p.communicate(timeout=timeout)
            code = p.returncode
        else:
            r = subprocess.run([str(binary), "ai", "quota", *args], input=None if stdin is not None else data,
                               stdin=stdin, stdout=stdout, stderr=subprocess.PIPE, env=env, cwd=home, timeout=timeout)
            out, err, code = r.stdout, r.stderr, r.returncode
        return code, out, err, t0, int(time.time() * 1000) + 1

    def expect(label, got, want):
        require(got == want, f"[{mode}] {label}: got {got!r} want {want!r}")

    # Help, both aliases, and its examples.
    help_text = None
    for flag in ("--help", "-h"):
        code, out, err, *_ = invoke([flag], stdin=subprocess.DEVNULL)
        expect("help exit " + flag, (code, err), (0, b""))
        help_text = help_text or out
        expect("help same " + flag, out, help_text)
    text = help_text.decode()
    for needle in ("--route ROUTE --source SOURCE", "claude oauth", "codex wham", "codex session", "gemini status",
                   "antigravity status", "kiro text", "muse allowance", "65536", "10000 ms", "300000 ms", "exit codes",
                   "never starts a model", "printf '%s\\n' 'Trial credits: 25/100'"):
        require(needle in text, f"help lacks {needle}")
    code, out, err, lo, hi = invoke(["--route", "claude", "--source", "oauth"], b'{"five_hour":{"utilization":0}}\n')
    expect("claude example exit", (code, err), (0, b""))
    code, out, err, lo, hi = invoke(["--route", "kiro", "--source", "text"], b"Trial credits: 25/100\n")
    expect("kiro example exit", (code, err), (0, b""))

    # Usage and unsupported never read stdin: a directory descriptor cannot be read.
    unreadable = os.open(str(home), os.O_RDONLY)
    try:
        for args in ([], ["--route", "claude"], ["--bogus"], ["--route", CANARY, "--source", "oauth"],
                     ["--route", "claude", "--source", "oauth", "extra"], ["--route=claude", "--source=oauth"],
                     ["--route", "claude", "--route", "claude"], ["--help", "x"], ["-h", "-h"]):
            code, out, err, *_ = invoke(args, stdin=unreadable)
            expect(f"usage {args}", (code, out, err), (2, b"", b"noko ai quota: usage\n"))
        for route, source in UNSUPPORTED:
            code, out, err, *_ = invoke(["--route", route, "--source", source], stdin=unreadable)
            expect(f"unsupported {route} {source}", (code, out, err), (2, b"", b"noko ai quota: unsupported\n"))
        code, out, err, *_ = invoke(["--route", "claude", "--source", "oauth"], stdin=unreadable)
        expect("unreadable stdin", (code, out, err), (1, b"", b"noko ai quota: io\n"))
    finally:
        os.close(unreadable)

    # Exact golden with the live receipt bracketed by host UTC samples.
    code, out, err, lo, hi = invoke(["--route", "claude", "--source", "oauth"], CLAUDE_IN)
    expect("claude exit", (code, err), (0, b""))
    received = json.loads(out)["received_ms"]
    require(lo <= received <= hi, f"receipt {received} outside {lo}..{hi}")
    expect("claude golden", out, CLAUDE_OUT.replace("@R", str(received)).encode())
    # Fragmentation and short reads give the same bytes.
    code, out2, err, lo, hi = invoke(["--route", "claude", "--source", "oauth"], chunks=[CLAUDE_IN[i:i + 3] for i in range(0, len(CLAUDE_IN), 3)])
    expect("fragmented exit", (code, err), (0, b""))
    again = json.loads(out2)["received_ms"]
    require(lo <= again <= hi, "fragmented receipt outside bracket")
    expect("fragmented golden", out2, CLAUDE_OUT.replace("@R", str(again)).encode())

    # All providers.
    outputs = {}
    for route, source, body, needle in PROVIDERS:
        code, out, err, lo, hi = invoke(["--route", route, "--source", source], body)
        expect(f"{route} {source} exit", (code, err), (0, b""))
        doc = json.loads(out)
        require(out.endswith(b"}\n") and out.count(b"\n") == 1, f"{route} output shape")
        expect(f"{route} identity", (doc["route"], doc["source"]), (route, source))
        require(lo <= doc["received_ms"] <= hi, f"{route} receipt outside bracket")
        require(needle in out.decode(), f"{route} {source} lacks {needle}: {out!r}")
        require(list(doc) == ["route", "source", "observed_ms", "received_ms", "freshness", "any_limit_hit", "earliest_reset_ms", "windows", "credits"],
                f"{route} key order {list(doc)}")
        outputs[route, source] = out
        if (route, source) == ("codex", "session"):
            expect("session stale", doc["freshness"], "stale")
    gem = json.loads(outputs["gemini", "status"])
    agy = json.loads(outputs["antigravity", "status"])
    gem.update(route="antigravity", observed_ms=0, received_ms=0)
    agy.update(observed_ms=0, received_ms=0)
    expect("identical bytes, distinct route", gem, agy)

    # Rejections print only the code and never echo input or arguments.
    for route, source, body, code_name in BAD_BODIES:
        code, out, err, *_ = invoke(["--route", route, "--source", source], body)
        expect(f"reject {route} {body[:20]!r}", (code, out, err), (1, b"", f"noko ai quota: {code_name}\n".encode()))
    code, out, err, *_ = invoke(["--route", "claude", "--source", "oauth"], b"")
    expect("empty input", (code, out), (1, b""))
    require(CANARY.encode() not in err, "stderr echoed input")
    big = b" " * 65536
    code, out, err, *_ = invoke(["--route", "claude", "--source", "oauth"], big)
    expect("65536 bytes", (code, out, err), (1, b"", b"noko ai quota: malformed\n"))
    code, out, err, *_ = invoke(["--route", "claude", "--source", "oauth"], big + b" ")
    expect("65537 bytes", (code, out, err), (1, b"", b"noko ai quota: oversize\n"))
    code, out, err, *_ = invoke(["--route", CANARY, "--source", "oauth"], b"")
    require(CANARY.encode() not in out + err, "argument canary echoed")

    # Stalled input fails by the 10 s budget, a closed sink fails without SIGPIPE.
    p = subprocess.Popen([str(binary), "ai", "quota", "--route", "claude", "--source", "oauth"], stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, cwd=home)
    p.stdin.write(b'{"five_hour":')
    p.stdin.flush()
    # Keep stdin open so the reader stalls. communicate() would close it and give EOF.
    try:
        p.wait(timeout=40)
    finally:
        out, err = p.stdout.read(), p.stderr.read()
        p.stdin.close()
        p.stdout.close()
        p.stderr.close()
    expect("stalled", (p.returncode, out, err), (1, b"", b"noko ai quota: timeout\n"))
    r, w = os.pipe()
    os.close(r)
    code, out, err, *_ = invoke(["--route", "claude", "--source", "oauth"], CLAUDE_IN, stdout=w)
    os.close(w)
    expect("closed stdout", code, 1)
    r, w = os.pipe()
    os.close(r)
    code, out, err, *_ = invoke(["--help"], stdin=subprocess.DEVNULL, stdout=w)
    os.close(w)
    expect("closed stdout help", code, 1)

    # Nothing was created or read into the private tree, and no root alias leaked.
    expect("no side effects", tree(), before)
    root = subprocess.run([str(binary), "--help"], capture_output=True, env=env, cwd=home, timeout=30)
    require(root.returncode == 0 and b"noko.ai.quota" in root.stdout and b"noko ai quota --help" in root.stdout, "root help lacks quota")
    ai = subprocess.run([str(binary), "ai", "--help"], capture_output=True, env=env, cwd=home, timeout=30)
    require(ai.returncode == 0 and b"noko ai quota --help" in ai.stdout, "ai help lacks the quota pointer")
    summary["cli_" + mode] = "passed"


if __name__ == "__main__":
    main()
