"""Gate for the R5 topic authority: package boundaries, Lean, Quint, unit tests in
checked and speed modes, the independent two-topic consumer on real files,
wrong-type compile failures, trace replay against the real store with seeded
negative controls, and concurrency/crash/corruption process tests. Run through
`raven builds run` so RAVEN_RUN_DIR is a private scratch directory. Complete
logs and exit statuses stay under .raven."""
import fcntl
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/topics"
TESTS = ROOT / "tests/topics"
SEEDS = 20
# Fixed extra seed kept as a pinned regression run beyond the 1..SEEDS sweep.
EXTRA_SEEDS = (5162887,)
STEPS = 30
CONTROLS = {
    # mutant: (unit test that must fail, replay comparison label that must differ)
    "stale_bypass": ("stale_revision_wins_and_changes_nothing", "status"),
    "reverse_order": ("reorder_pin_unpin_are_explicit_and_stable", "cur.order"),
    "history_leak": ("history_is_isolated_ordered_and_bounded", "cur.ev1"),
}


def main():
    faults = fault_controls.wanted("verify:topics", fault_controls.defines(
        "TOPICS_MUTANT", CONTROLS, "odin/topics"))
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="topics-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="topics-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"revision": git("rev-parse", "HEAD"), "steps": []}

    def run(name, argv, env=None, expect_fail=False, cwd=None):
        log = evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=merged, cwd=cwd or ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        summary["steps"].append({"name": name, "exit": result.returncode,
                                 "expected_failure": expect_fail, "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-2000:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    # Package boundaries, including everything reachable transitively.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    shared = ["--forbid", "odin/adapter", "--forbid", "vendor/miko", "--forbid", "odin/cmd",
              "--forbid", "odin/aicli", "--forbid", "odin/flowapi", "--forbid", "odin/runhost",
              "--forbid", "odin/runstore", "--forbid", "odin/runstate", "--forbid", "odin/tui",
              "--forbid", "odin/planhost", "--forbid", "odin/operator", "--forbid", "odin/localconfig",
              "--forbid", "vendor/raven"]
    run("deps-pure", [sys.executable, "-B", deps, PKG, "--require", "odin/workboard",
                      "--forbid", "odin/workboard/store", "--forbid", PKG / "store", *shared])
    run("deps-store", [sys.executable, "-B", deps, PKG / "store", "--require", PKG,
                       "--forbid", "odin/workboard/store", *shared])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", PKG / "store",
                          "--require", PKG, "--forbid", "odin/workboard/store", *shared])
    run("deps-worker", [sys.executable, "-B", deps, TESTS / "worker", "--require", PKG / "store",
                        "--forbid", "odin/workboard/store", *shared])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "replay", "--require", PKG / "store",
                        "--require", "vendor/raven/quint-odin", "--forbid", "odin/workboard/store"])
    for source in sorted(PKG.glob("*.odin")):
        text = source.read_text()
        require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None,
                f"{source.name} imports foreign code")
        require(re.search(r'^\s*import\s+(\w+\s+)?"(core:(os|sys|time)|vendor:|base:intrinsics)', text, re.M) is None,
                f"{source.name} imports host facilities")
        require("#+test" not in text or source.name.endswith("_test.odin"), f"{source.name} has a stray #+test")

    # Lean proofs: no holes and no new axioms.
    lean = PKG / "proofs/Topics.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])

    # Unit tests of the pure package, checked and speed modes, bad memory fatal.
    for mode in check_modes.select(("none", "speed")):
        run("pure-" + mode, ["odin", "test", PKG, "-vet", f"-o:{mode}", "-debug",
                             "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                             "-define:ODIN_TEST_THREADS=1", f"-out:{work}/pure-{mode}"])
    # Codec unit tests: byte round-trip, corruption, allocator failure, leaks.
    for mode in check_modes.select(("none", "speed")):
        run("codec-" + mode, ["odin", "test", PKG / "store", "-vet", f"-o:{mode}", "-debug",
                              "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                              "-define:ODIN_TEST_THREADS=1", f"-out:{work}/codec-{mode}"])
    # Seeded defects make exactly the intended unit test fail.
    if faults:
        for mutant, (test, _) in CONTROLS.items():
            text = run("pure-control-" + mutant,
                       ["odin", "test", PKG, "-vet", "-o:none", f"-define:TOPICS_MUTANT={mutant}",
                        "-define:ODIN_TEST_THREADS=1", f"-out:{work}/pure-{mutant}"], expect_fail=True)
            require(test in text, f"control {mutant} did not fail {test}")

    # Independent consumer on real private directories, debug and speed.
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / ("consumer-" + mode)
        run("consumer-build-" + mode, ["odin", "build", TESTS / "consumer", "-vet",
                                       "-vet-packages:main,topics,topicstore", f"-o:{mode}", *extra,
                                       f"-out:{binary}"])
        private = work / ("consumer-scratch-" + mode)
        private.mkdir(mode=0o700)
        os.chmod(private, 0o700)
        out = run("consumer-run-" + mode, [binary, private])
        require("topics consumer ok" in out, "consumer did not finish")

    # Wrong identifiers do not compile; the typed companion does.
    cases = {"request_as_bot": ("Request_ID", "MainBot_ID"), "revision_as_order": ("Revision", "Order_Version"),
             "string_as_topic": ("string", "Topic_ID")}
    for name, (have, want) in cases.items():
        text = run("negative-" + name, ["odin", "check", TESTS / "negative" / (name + ".odin"), "-file", "-vet"],
                   expect_fail=True)
        require(have in text and want in text, f"{name} failed for the wrong reason")
    run("negative-typed-ok", ["odin", "check", TESTS / "negative/typed_ok.odin", "-file", "-vet"])

    # Quint: model check and named witnesses.
    model = PKG / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json")) or sorted(evidence.glob("*.itf.json"))
    require(len(traces) >= 12, "expected a trace per named witness")
    for seed in (*range(1, SEEDS + 1), *EXTRA_SEEDS):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)

    # Replay against the real implementation; clean first, then each control.
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
    if faults:
        for mutant, (_, field) in CONTROLS.items():
            binary = work / ("replay-" + mutant)
            run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(),
                                             f"-define:TOPICS_MUTANT={mutant}", f"-out:{binary}"])
            failing = None
            for trace in traces:
                log = evidence / f"control-{mutant}-{trace.stem}.log"
                with log.open("x") as output:
                    result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                            env=dict(os.environ, RAVEN_RUN_DIR=str(work)), timeout=900)
                if result.returncode != 0 and field in log.read_text(errors="replace"):
                    failing = trace
                    break
            require(failing is not None, f"control {mutant} never failed the {field} comparison")
            minimized = evidence / f"minimized-{mutant}.itf.json"
            run("shrink-" + mutant, [ROOT / ".raven" / "raven", "quint", "shrink", failing, minimized, "--runner", binary],
                env={"RAVEN_RUNNER_BIN": str(binary), "RAVEN_RUN_DIR": str(work)})
            run("minimized-" + mutant + "-fails", [binary, minimized], expect_fail=True, env={"RAVEN_RUN_DIR": str(work)})
            run("minimized-" + mutant + "-clean", [clean, minimized], env={"RAVEN_RUN_DIR": str(work)})
            summary.setdefault("controls", {})[mutant] = {"trace": failing.name, "minimized": str(minimized.relative_to(ROOT))}
    run("replay-clean-final", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})

    # Process tests against a worker binary built in both modes.
    for mode in check_modes.select(("none", "speed")):
        worker = work / ("worker-" + mode)
        run("worker-build-" + mode, ["odin", "build", TESTS / "worker", "-vet", "-vet-packages:main,topics,topicstore",
                                     f"-o:{mode}", f"-out:{worker}"])
    process_tests(work / f"worker-{check_modes.last()}", work, evidence, require, summary)

    seed_count = SEEDS + len(EXTRA_SEEDS)
    summary["coverage"] = {"witnesses": len(traces) - seed_count, "seeds": seed_count, "steps_per_seed": STEPS}
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("topics check passed", (evidence / "summary.json").relative_to(ROOT))


def process_tests(worker, work, evidence, require, summary):
    log = (evidence / "process.log").open("x")
    counter = [0]

    def call(directory, *args, expect_exit=0):
        result = subprocess.run([str(worker), str(directory), *map(str, args)], capture_output=True, text=True, timeout=120)
        log.write(f"$ worker {' '.join(map(str, args))} -> exit {result.returncode}\n{result.stdout}{result.stderr}")
        log.flush()
        require(result.returncode == expect_exit, f"worker {args} exited {result.returncode}: {result.stderr}")
        return result.stdout

    def spawn(directory, *args):
        return subprocess.Popen([str(worker), str(directory), *map(str, args)], stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True)

    def fresh(name):
        counter[0] += 1
        path = work / f"proc-{counter[0]}-{name}"
        path.mkdir(mode=0o700)
        os.chmod(path, 0o700)
        call(path, "init", "topic:alpha", "Alpha", 0)
        return path

    def field(text, name):
        match = re.search(name + r"=(\S+)", text)
        require(match is not None, f"no {name} in {text!r}")
        return match.group(1)

    def image(path):
        target = path / "topics.img"
        return target.read_bytes() if target.exists() else None

    def entries(path):
        return sorted(p.name for p in path.iterdir())

    def history_kinds(path, topic="topic:alpha"):
        out = call(path, "history", topic, 0)
        return [line.split()[1] for line in out.splitlines()[1:]]

    # Pause first: zero receipts. Admit first: one receipt, revoked by the pause.
    d = fresh("pause-first")
    call(d, "pause", "topic:alpha", 1)
    out = call(d, "admit", "topic:alpha", 1, 100)
    require(field(out, "reason") == "Stale", out)
    require(history_kinds(d) == ["Created", "Paused"], "pause-first history")
    d = fresh("admit-first")
    require(field(call(d, "admit", "topic:alpha", 1, 100), "fresh") == "true", "admit first")
    call(d, "pause", "topic:alpha", 1)
    require(field(call(d, "receipt", "topic:alpha", 1, 100), "state") == "Revoked", "revoked by pause")

    # Real concurrent races: only the two serializations are ever observed.
    for round_ in range(12):
        d = fresh(f"race-{round_}")
        procs = [spawn(d, "pause", "topic:alpha", 1), spawn(d, "admit-retry", "topic:alpha", 1, 100)]
        outs = [p.communicate(timeout=120)[0] for p in procs]
        log.write(f"race {round_}: {outs}\n")
        pause_out, admit_out = outs
        require(field(pause_out, "reason") == "None", pause_out)
        state = field(call(d, "receipt", "topic:alpha", 1, 100), "state")
        if field(admit_out, "reason") == "None":
            require(field(admit_out, "fresh") == "true" and state == "Revoked", f"admit then pause: {outs} {state}")
        else:
            require(field(admit_out, "reason") == "Stale" and state == "Absent", f"pause then admit: {outs} {state}")
        require(field(call(d, "get", "topic:alpha"), "life") == "Paused", "pause lost")

    # Duplicate race: two concurrent retries of one request id record one admission.
    for round_ in range(8):
        d = fresh(f"dup-{round_}")
        procs = [spawn(d, "admit-retry", "topic:alpha", 1, 100) for _ in range(2)]
        outs = [p.communicate(timeout=120)[0] for p in procs]
        require(all(field(o, "reason") == "None" for o in outs), outs)
        require(sorted(field(o, "fresh") for o in outs) == ["false", "true"], f"one fresh admission: {outs}")
        require(history_kinds(d) == ["Created", "Admitted"], "one admitted event")

    # Busy lock: reads and writes return immediately without touching anything.
    d = fresh("busy")
    before = (image(d), entries(d))
    handle = os.open(d, os.O_RDONLY)
    fcntl.flock(handle, fcntl.LOCK_EX)
    try:
        require(field(call(d, "admit", "topic:alpha", 1, 7), "reason") == "Busy", "writer busy")
        require(field(call(d, "get", "topic:alpha"), "reason") == "Busy", "reader busy")
    finally:
        fcntl.flock(handle, fcntl.LOCK_UN)
    fcntl.flock(handle, fcntl.LOCK_SH)
    try:
        require(field(call(d, "get", "topic:alpha"), "reason") == "None", "shared readers coexist")
        require(field(call(d, "admit", "topic:alpha", 1, 7), "reason") == "Busy", "writer blocked by reader")
    finally:
        fcntl.flock(handle, fcntl.LOCK_UN)
        os.close(handle)
    require((image(d), entries(d)) == before, "busy changed the directory")
    require(field(call(d, "admit", "topic:alpha", 1, 7), "fresh") == "true", "released lock is usable")

    # Kill before and after the rename: whole old or whole new image, then recovery.
    for cut in range(1, 8):
        d = fresh(f"kill-{cut}")
        old = image(d)
        out = call(d, "admit", "topic:alpha", 1, 100, cut, "die", expect_exit=87)
        new = image(d)
        require(new is not None, "image vanished")
        if cut <= 4:
            require(new == old, f"cut {cut}: old image must survive intact")
            require(history_kinds(d) == ["Created"], "no grant before rename")
        else:
            require(new != old and history_kinds(d) == ["Created", "Admitted"], f"cut {cut}: new image whole")
        # Readers ignore staging and repair nothing.
        snapshot = (image(d), entries(d))
        call(d, "get", "topic:alpha")
        require((image(d), entries(d)) == snapshot, "read changed the directory")
        # The retry reconciles by receipt: exactly one admission, locks released.
        out = call(d, "admit", "topic:alpha", 1, 100)
        require(field(out, "reason") == "None" and field(out, "fresh") == ("true" if cut <= 4 else "false"), out)
        require(history_kinds(d) == ["Created", "Admitted"], "exactly one admission")
        require("topics.stage" not in entries(d) or cut >= 5, "orphan stage cleaned by the next writer")

    # Lost reply: Indeterminate but durable; no duplicate on retry.
    for cut in (5, 6, 7):
        d = fresh(f"lost-{cut}")
        out = call(d, "admit", "topic:alpha", 1, 100, cut)
        require(field(out, "reason") == "Indeterminate" and field(out, "fresh") == "false", out)
        out = call(d, "admit", "topic:alpha", 1, 100)
        require(field(out, "reason") == "None" and field(out, "fresh") == "false", out)
    d = fresh("prepublish")
    old = image(d)
    out = call(d, "admit", "topic:alpha", 1, 100, 2)
    require(field(out, "reason") == "IO" and image(d) == old and entries(d) == ["topics.img"], out)

    # Unsafe files and directories fail closed on reads and writes.
    d = fresh("unsafe-mode")
    os.chmod(d / "topics.img", 0o644)
    require(field(call(d, "get", "topic:alpha"), "reason") == "Unsafe", "wide image mode")
    require(field(call(d, "admit", "topic:alpha", 1, 100), "reason") == "Unsafe", "wide image mode write")
    d = fresh("unsafe-link")
    os.link(d / "topics.img", work / f"extra-link-{counter[0]}")
    require(field(call(d, "get", "topic:alpha"), "reason") == "Unsafe", "hard link")
    d = fresh("unsafe-symlink")
    os.rename(d / "topics.img", d / "real.img")
    os.symlink("real.img", d / "topics.img")
    require(field(call(d, "get", "topic:alpha"), "reason") == "Unsafe", "symlink image")
    d = fresh("unsafe-stage")
    os.symlink("elsewhere", d / "topics.stage")
    before = image(d)
    require(field(call(d, "admit", "topic:alpha", 1, 100), "reason") == "Unsafe", "symlink stage")
    require(image(d) == before, "unsafe stage changed the image")
    d = fresh("unsafe-dir")
    os.chmod(d, 0o755)
    require(field(call(d, "get", "topic:alpha"), "reason") == "Unsafe", "open directory mode")
    os.chmod(d, 0o700)

    # Corruption, partial writes and unsupported schemas fail closed, no repair.
    def fnv(data):
        h = 0xcbf29ce484222325
        for b in data:
            h = ((h ^ b) * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
        return h

    def reseal(raw):
        raw = bytearray(raw)
        raw[16:24] = struct.pack("<Q", fnv(raw[24:]))
        return bytes(raw)

    base = fresh("template")
    good = image(base)

    def corrupt(name, data, reason):
        d = fresh(name)
        (d / "topics.img").write_bytes(data)
        os.chmod(d / "topics.img", 0o600)
        before = (image(d), entries(d))
        for args in (("get", "topic:alpha"), ("list",), ("history", "topic:alpha", 0)):
            out = call(d, *args)
            require(field(out, "reason") == reason, f"{name} {args}: {out}")
        out = call(d, "admit", "topic:alpha", 1, 100)
        require(field(out, "reason") == reason and field(out, "fresh") == "false", f"{name} write: {out}")
        require((image(d), entries(d)) == before, f"{name} was repaired or changed")

    flipped = bytearray(good)
    flipped[-1] ^= 0xFF
    corrupt("flip", bytes(flipped), "Corrupt")
    corrupt("truncated", good[:len(good) // 2], "Corrupt")
    corrupt("empty", b"", "Corrupt")
    corrupt("trailing", good + b"\0", "Corrupt")
    corrupt("oversized", good + b"\0" * (1 << 20), "Corrupt")
    # The image is version 2. The next version is unknown.
    version = bytearray(good)
    version[8:12] = struct.pack("<I", 3)
    corrupt("version3", bytes(version), "Unsupported")
    # A version 1 header cannot carry the settings bytes of version 2.
    version[8:12] = struct.pack("<I", 1)
    corrupt("version1-header", bytes(version), "Corrupt")
    # The template ends with four empty settings bytes: tags, node presence, nodes, workflows.
    require(good[-4:] == bytes(4), "settings are not the last bytes of the template")

    def settings_tail(tail):
        raw = bytearray(good[:-4] + tail)
        raw[12:16] = struct.pack("<I", len(raw) - 24)
        return reseal(raw)

    for name, tail in (("tag-count", b"\x09\x00\x00\x00"), ("presence", b"\x00\x02\x00\x00"),
                       ("nodes-without-allowlist", b"\x00\x00\x01\x01n\x00"),
                       ("duplicate-tag", b"\x02\x01t\x01t\x00\x00\x00"), ("truncated-workflow", b"\x00\x00\x00\x01")):
        corrupt("settings-" + name, settings_tail(tail), "Corrupt")
    forged = bytearray(good)
    forged[24 + 22] = ord("T")  # first byte of the topic id prefix
    corrupt("forged-id", reseal(forged), "Corrupt")
    long_id = bytearray(good)
    long_id[24 + 21] = 255  # forged length past the 70 byte buffer
    corrupt("forged-length", reseal(long_id), "Corrupt")
    # A partial stage from a crashed writer is ignored by readers.
    d = fresh("partial-stage")
    (d / "topics.stage").write_bytes(good[:10])
    os.chmod(d / "topics.stage", 0o600)
    before = (image(d), entries(d))
    require(field(call(d, "get", "topic:alpha"), "reason") == "None", "partial stage ignored")
    require((image(d), entries(d)) == before, "reader touched a partial stage")
    require(field(call(d, "admit", "topic:alpha", 1, 100), "fresh") == "true", "writer discards validated orphan")
    require(entries(d) == ["topics.img"], "orphan stage left")
    summary["process_tests"] = "passed"
    log.close()


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, cwd=ROOT).stdout.strip()


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
