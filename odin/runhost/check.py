#!/usr/bin/env python3
"""Focused checks for odin/runhost (durable workflow commands).

Run from anywhere inside the pinned mise environment, foreground, to exit:

    mise exec -- python odin/runhost/check.py

Every stage runs to terminal exit with its complete log under
.raven/runhost/check.XXXX; a failed stage exits 1 and no stage is skipped
silently. Offline: the scripted Claude fixture only, no provider, network
or credential. Scratch lives under .raven; ODIN_BUILD_ROOT is pointed at a
private subdirectory of the check work dir so the flowrun CLI suite's
scratch stays inside it. Approved inputs (design.md, design-review.md,
proofs/Runhost.lean) are only hashed/audited, never written.

tests/runhost_native.py owns the whole native suite and runs first in
test:runhost. This check only repeats the allocation failure test.
"""
import copy
import hashlib
import json
import os
import re
import struct
import shutil
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "runhost"
sys.path.insert(0, str(PKG))
from scratch import active_run, fixture_cwd
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests/parallel"))
sys.path.append(str(ROOT / "tests"))
import check_modes  # noqa: E402
import native_tests  # noqa: E402
import pool  # noqa: E402
from quint_version import pinned_quint_version  # noqa: E402

results = []
# The rows of the stage group that runs in this thread, joined in plan order later.
group = threading.local()


def rows():
    return getattr(group, "rows", results)

SEED = 12345
SPEC = PKG / "model.qnt"
state = {}


def stage(name, argv, log_name=None, env=None):
    log = WORK / f"{log_name or name}.log"
    pool.say(f"== {name}: {' '.join(str(a) for a in argv)}")
    cwd = fixture_cwd() if name in {"alloc-failure", "runstore-native",
                                    "repair-native-build"} or name.startswith("repair-native-run") else None
    with log.open("w") as fh:
        code = pool.call([str(a) for a in argv], stdout=fh,
                         stderr=subprocess.STDOUT, env={**ENV, **(env or {})}, cwd=cwd or ROOT)
    ok = code == 0
    rows().append((name, ok, code, str(log)))
    pool.say(f"   exit={code} log={log} {'ok' if ok else 'FAILED'}")
    return ok


def note(stage_name, ok, what):
    number = len(results) if rows() is results else len(results) + len(rows())
    log = WORK / f"{stage_name}.note-{number:03d}.log"
    log.write_text(what + "\n")
    rows().append((stage_name, ok, 0 if ok else 1, str(log)))
    pool.say(f"   {'ok' if ok else 'FAILED'}: {what}")
    return ok


def find_quint():
    """A standalone Mach-O quint matching mise.toml ahead of any Node shim."""
    version = pinned_quint_version(ROOT)
    magics = {b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}
    for entry in ENV.get("PATH", "").split(os.pathsep):
        path = Path(entry) / "quint"
        if not (path.is_file() and os.access(path, os.X_OK)):
            continue
        real = path.resolve()
        try:
            with open(real, "rb") as handle:
                head = handle.read(4)
        except OSError:
            continue
        if head not in magics:
            continue
        try:
            result = subprocess.run([str(real), "--version"], capture_output=True,
                                    text=True, timeout=60)
        except (OSError, subprocess.TimeoutExpired):
            continue
        if result.returncode == 0 and result.stdout.strip() == version:
            return real
    return None


def stage_tools():
    quint = find_quint()
    if quint is None:
        return note("tools", False, "no standalone Mach-O quint on PATH matching mise.toml")
    ENV["PATH"] = str(quint.parent) + os.pathsep + ENV.get("PATH", "")
    state["quint"] = quint
    ok = note("tools", True, f"quint {quint}")
    raven = ROOT / ".raven" / "raven"
    ok = note("tools-raven", raven.is_file() and os.access(raven, os.X_OK),
              f"pinned raven {raven}") and ok
    return ok


def stage_quint_test():
    out = WORK / "directed"
    out.mkdir(exist_ok=True)
    quint = state.get("quint")
    if quint is None:
        return note("quint-test", False, "quint binary missing (tools stage failed)")
    ok = stage("quint-test", [quint, "test", SPEC, "--match", "_run$", "--backend", "rust",
                              f"--seed={SEED}", "--out-itf", f"{out}/{{test}}.itf.json"])
    found = sorted(out.glob("*_run.itf.json"))
    want = {"happy_run", "noack_run", "crash_after_start_run", "crash_reserved_run",
            "stale_reply_run", "refuse_start_run", "double_consume_run", "cancel_run",
            "lost_reply_run", "fanout_run", "fanout_overlap_run", "expiry_run",
            "takeover_run"}
    names = {p.name[: -len(".itf.json")] for p in found}
    state["directed"] = found
    return note("quint-test-traces", names == want,
                f"directed traces {sorted(names)}") and ok


def stage_random_traces():
    ok = stage("random-traces", [ROOT / ".raven" / "raven", "quint", "simulate", SPEC,
                                 "safe", "120", "40", str(SEED)])
    log = WORK / "random-traces.log"
    m = re.search(r"^ITF directory (\S+)", log.read_text(), re.M)
    if not ok or not m:
        return note("random-traces-count", False, "no ITF directory reported")
    directory = ROOT / m.group(1)
    traces = sorted(directory.glob("*.itf.json"))
    nonempty = []
    for path in traces:
        try:
            states = json.loads(path.read_text())["states"]
        except (ValueError, KeyError):
            continue
        if len(states) >= 2:
            nonempty.append(path)
    state["random"] = nonempty
    return note("random-traces-count", len(traces) == 120 and len(nonempty) == 120,
                f"{len(nonempty)} nonempty of {len(traces)} traces, seed {SEED}")


def itf_value(v):
    if isinstance(v, dict) and "#bigint" in v:
        return int(v["#bigint"])
    if isinstance(v, dict):
        return {k: itf_value(x) for k, x in v.items()}
    if isinstance(v, list):
        return [itf_value(x) for x in v]
    return v


def stage_replay():
    binary = state.get("replay")
    directed, random = state.get("directed", []), state.get("random", [])
    if not binary or not directed or not random:
        return note("replay", False, "replay binary, directed and random traces required")
    speed = None
    if check_modes.release():
        speed = DISPOSABLE / "replay-speed"
        if not stage("replay-speed-build", ["odin", "build", PKG / "replay", "-vet",
                                            "-vet-packages:main,runhost", "-o:speed",
                                            f"-out:{speed}"]):
            return False
    ok = True
    for mode, exe in check_modes.select((("debug", binary), ("speed", speed))):
        for kind, traces in (("directed", directed), ("random", random)):
            good = stage(f"replay-{kind}-{mode}", [exe, *traces])
            log = WORK / f"replay-{kind}-{mode}.log"
            want = f"Replayed {len(traces)} traces (runhost) leaks=0 bad_frees=0"
            good = good and want in log.read_text()
            ok = note(f"replay-{kind}-{mode}-oracle", good, want) and ok
    counts = {}

    def hit(name):
        counts[name] = counts.get(name, 0) + 1

    for path in [*directed, *random]:
        for s in [itf_value(x) for x in json.loads(path.read_text())["states"]]:
            hit(f"op:{s['inp']['op']}:{'accepted' if s['acc'] else 'refused'}")
            if s["st"]["term"]:
                hit(f"terminal:{s['st']['cause']}")
            if s["st"]["uncertain"]:
                hit("uncertain")
            if s["st"]["launches"] >= 1:
                hit("launched")
            if s["st"].get("joined"):
                hit("joined")
    (WORK / "coverage.json").write_text(json.dumps(counts, indent=1, sort_keys=True))
    required = ["op:init:accepted", "op:dispatch:accepted", "op:dispatch:refused",
                "op:start:accepted", "op:start:refused", "op:reply:accepted",
                "op:reply:refused", "op:crash:accepted", "op:recover:accepted",
                "op:stop:accepted", "op:finish:accepted", "op:join:accepted",
                "op:takeover:accepted", "terminal:succeeded",
                "terminal:cancelled", "terminal:ambiguous", "terminal:timeout",
                "uncertain", "launched", "joined"]
    missing = [n for n in required if counts.get(n, 0) < 1]
    return note("replay-coverage", not missing,
                f"coverage missing {missing}" if missing else "all coverage cases hit") and ok


def replay_once(name, doc=None, raw=None):
    binary = state["replay"]
    path = WORK / "mutants" / name
    path.parent.mkdir(exist_ok=True)
    path.write_bytes(raw if raw is not None else json.dumps(doc).encode())
    proc = subprocess.run([str(binary), str(path)], capture_output=True, text=True,
                          timeout=120, env=ENV)
    output = proc.stdout + proc.stderr
    logs = WORK / "replay-logs"
    logs.mkdir(exist_ok=True)
    log = logs / f"{name}.log"
    log.write_text(f"$ {binary} {path}\n{output}\nexit {proc.returncode}\n")
    return proc.returncode, output


def stage_replay_negative():
    directed = {p.name[: -len(".itf.json")]: p for p in state.get("directed", [])}
    if "replay" not in state or len(directed) < 9:
        return note("replay-negative", False, "replay binary and directed traces required")

    def load(name):
        return json.loads(directed[name].read_text())

    def first_state(trace, pred):
        for i, s in enumerate(trace["states"]):
            if pred(itf_value(s)):
                return i
        raise KeyError(pred)

    cases = []
    t = load("happy_run")
    i = first_state(t, lambda s: s["inp"]["op"] == "start" and s["acc"])
    real = itf_value(t["states"][i]["st"]["launches"])
    m = copy.deepcopy(t)
    m["states"][i]["st"]["launches"] = {"#bigint": str(real + 1)}
    cases.append(("launches", "happy_run", m, i, "launches", str(real + 1), str(real)))

    i = first_state(t, lambda s: s["inp"]["op"] == "finish" and s["st"]["cause"] == "succeeded")
    m = copy.deepcopy(t)
    m["states"][i]["st"]["cause"] = "failed"
    cases.append(("cause", "happy_run", m, i, "cause", "failed", "succeeded"))

    t = load("stale_reply_run")
    i = first_state(t, lambda s: s["inp"]["op"] == "reply" and not s["acc"])
    m = copy.deepcopy(t)
    m["states"][i]["acc"] = True
    cases.append(("acc", "stale_reply_run", m, i, "acc", "true", "false"))

    t = load("cancel_run")
    i = first_state(t, lambda s: s["inp"]["op"] == "stop" and s["acc"])
    m = copy.deepcopy(t)
    m["states"][i]["st"]["uncertain"] = False
    cases.append(("uncertain", "cancel_run", m, i, "uncertain", "false", "true"))

    t = load("crash_after_start_run")
    i = first_state(t, lambda s: s["inp"]["op"] == "recover" and s["acc"])
    m = copy.deepcopy(t)
    m["states"][i]["st"]["launches"] = {"#bigint": "0"}
    cases.append(("recover-launches", "crash_after_start_run", m, i, "launches", "0", "1"))

    ok = True
    for field, name, mutated, step, key, want, got in cases:
        status, out = replay_once(f"{name}.{field}.clean.itf.json", doc=load(name))
        pristine_ok = status == 0 and "Replayed 1 traces (runhost) leaks=0 bad_frees=0" in out
        ok = note("replay-negative-pristine", pristine_ok,
                  f"pristine {name} before {field} control replayed clean") and ok
        if not pristine_ok:
            continue
        status, out = replay_once(f"{name}.{field}.mutant.itf.json", doc=mutated)
        first = out.splitlines()[0] if out.splitlines() else ""
        wanted = f"field {key}: expected {want} actual {got}"
        good = (status == 1 and re.search(rf" step {step} action \w+ kind STATE_MISMATCH", first)
                and any(line.strip() == wanted for line in out.splitlines()))
        ok = note("replay-negative", good,
                  f"{name} mutating {field} at step {step} rejected: {wanted}") and ok

    base = load("happy_run")
    missing = copy.deepcopy(base)
    del missing["states"][2]["acc"]
    extra = copy.deepcopy(base)
    extra["states"][2]["surplus"] = True
    unknown = copy.deepcopy(base)
    unknown["states"][2]["inp"]["op"] = "frobnicate"
    empty = copy.deepcopy(base)
    empty["states"] = []
    outside = copy.deepcopy(base)
    outside["states"][2]["inp"]["envAttempt"] = {"#bigint": "999"}
    junk = json.dumps(base).encode() + b" x"
    for name, kwargs, kind in (
            ("missing-observation", {"doc": missing}, "DECODE"),
            ("surplus-variable", {"doc": extra}, "DECODE"),
            ("unknown-operation", {"doc": unknown}, "DECODE"),
            ("out-of-alphabet", {"doc": outside}, "DECODE"),
            ("empty-run", {"doc": empty}, "BAD_TRACE"),
            ("trailing-junk", {"raw": junk}, "PARSE")):
        status, out = replay_once(f"happy.{name}.clean.itf.json", doc=base)
        clean_ok = status == 0 and "Replayed 1 traces (runhost) leaks=0 bad_frees=0" in out
        ok = note("replay-negative-pristine", clean_ok,
                  f"clean happy_run before '{name}' control replayed") and ok
        if not clean_ok:
            continue
        status, out = replay_once(f"happy.{name}.mutant.itf.json", **kwargs)
        good = status == 1 and kind in out
        ok = note("replay-negative-malformed", good,
                  f"malformed '{name}' rejected exit 1 kind {kind}") and ok
    return ok


def stage_differential():
    """Python recomputation of the Lean-spec hash preimages, compared
    against the goldens asserted by the Odin differential test."""
    def sha(b):
        return hashlib.sha256(b).hexdigest()

    def arr32(first):
        b = bytearray(32)
        b[0] = first
        return bytes(b)

    absent = sha(b"\x00")
    grant = ["/bin/claude", "/tmp", "/tmp", "m-1"]
    pre = b"\x01" + b"".join(struct.pack("<I", len(f.encode())) + f.encode() for f in grant)
    fp = hashlib.sha256(pre).digest()
    tag = b"noko-local-v1/runhost-1/claude-code/deny-all/no-tools"
    assert len(tag) == 53
    policy = hashlib.sha256(tag + fp + bytes(16) + struct.pack("<I", 10)
                            + struct.pack("<Q", 100) + struct.pack("<Q", 1000)
                            + struct.pack("<Q", 0)).hexdigest()
    inp = (struct.pack("<Q", 7) + arr32(1) + arr32(2) + struct.pack("<Q", 7)
           + struct.pack("<I", 3) + struct.pack("<I", 1) + struct.pack("<I", 0)
           + struct.pack("<I", 0) + struct.pack("<Q", 1) + struct.pack("<I", 5) + arr32(9))
    assert len(inp) == 140
    result_name = "r-" + hashlib.sha256(inp).hexdigest()
    goldens = {
        "absent": (absent, "6e340b9cffb37a989ca544e6bb780a2c78901d3fb33738768511a30617afa01d"),
        "fingerprint": (fp.hex(), "ea379fb853d7fa3058891618e27cf5e8ab5ef6d4c5d2044cce83d6200c6d7f3c"),
        "policy": (policy, "236c8ac4442eeb3086ae75932c909526856f0870433ae4ef08f8d0cea9034bed"),
        "result_name": (result_name, "r-338fa33ec0ae097e7da3db366be79890671eb8ab29133fd0a3c04d32c62577db"),
    }
    src = (PKG / "runhost_test.odin").read_text()
    ok = True
    for name, (got, want) in goldens.items():
        ok = note("differential", got == want and want in src,
                  f"{name} python={got} odin-golden={'present' if want in src else 'MISSING'}") and ok
    return ok


def stage_alloc_failure():
    name = "runhost.allocation_failure_is_clean"
    binary = f"{DISPOSABLE}/native-alloc"
    ok = stage("alloc-failure-build", ["odin", "build", PKG, "-build-mode:test", "-vet", "-o:none",
                                       "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                       "-define:ODIN_TEST_THREADS=1", native_tests.STATE_LOG,
                                       f"-out:{binary}"])
    ok = ok and stage("alloc-failure", [binary, f"-tests:{name}"])
    why = f"{name} ran alone and passed"
    if ok:
        try:
            native_tests.exact([name], 0, (WORK / "alloc-failure.log").read_text())
        except native_tests.Rejected as error:
            ok, why = False, str(error).splitlines()[0]
    else:
        why = f"{name} did not build or run"
    return note("alloc-failure-count", ok, why)


def stage_external_visibility():
    """External packages see only the public surface (process_main and
    the two pure decisions): a probe naming process_main compiles,
    while probes naming internal helpers (advance, Session, walk_root)
    must fail compilation."""
    # Generated packages may live outside the checkout through Raven home.
    collection = f"-collection:noko={ROOT / 'odin'}"
    probe_import = 'package main\nimport runhost "noko:runhost"\n'
    ok_dir = DISPOSABLE / "probe-ok"
    ok_dir.mkdir(parents=True, exist_ok=True)
    (ok_dir / "main.odin").write_text(
        probe_import
        + 'main :: proc() { _ = runhost.process_main; _ = runhost.consume_start; _ = runhost.matches_reply }\n')
    good = stage("visibility-public-probe",
                 ["odin", "check", ok_dir, collection, "-vet"])
    leak_dir = DISPOSABLE / "probe-leak"
    leak_dir.mkdir(parents=True, exist_ok=True)
    leak_names = ["advance", "deliver", "do_append", "dispatch_one", "drive",
                  "Session", "stage_result", "place_cancel_marker", "walk_root",
                  "open_named_dir", "make_host_dir", "write_immutable",
                  "read_private_file", "EINTR", "ENOENT", "EEXIST", "EBADF",
                  "ENOTDIR", "ELOOP", "Fullsync_Cmd", "native_write",
                  "native_snapshot", "native_arm", "native_disarm",
                  "native_signalled", "native_wait", "native_now", "native_boot",
                  "native_platform", "driver_barrier_value", "RUNHOST_DRIVER",
                  "Input_Set", "Inputs", "Input_Error", "MAX_INPUT_BINDINGS",
                  "MAX_INPUT_DEPENDENCIES", "input_add_binding",
                  "input_add_dependency", "input_view", "check_inputs",
                  "source_open", "source_run_caps"]
    refs = "\n".join(f"\t_ = runhost.{n}" for n in leak_names)
    (leak_dir / "main.odin").write_text(
        probe_import
        + 'main :: proc() {\n' + refs + '\n}\n')
    leak_log = WORK / "visibility-leak-probe.log"
    print(f"== visibility-leak-probe: odin check {leak_dir}", flush=True)
    with leak_log.open("w") as fh:
        r = subprocess.run(["odin", "check", str(leak_dir), collection, "-vet",
                            f"-max-error-count:{len(leak_names) + 1}"],
                           stdout=fh, stderr=subprocess.STDOUT, env=ENV, cwd=ROOT)
    refused = private_refusals(r.returncode, leak_log.read_text(), leak_names)
    results.append(("visibility-leak-probe", refused, r.returncode, str(leak_log)))
    print(f"   exit={r.returncode} log={leak_log} {'ok' if refused else 'FAILED'}", flush=True)
    return note("visibility-probe", good and refused,
                f"public probe compiles; all {len(leak_names)} internal names refused")


def private_refusals(code, text, names):
    """A missing import or one hidden symbol cannot mask a public helper."""
    if code != 1 or not names:
        return False
    errors = [line for line in text.splitlines() if "Error:" in line]
    rejected = re.findall(r" Error: '([a-zA-Z_0-9]+)' is not exported by 'runhost' *$", text, re.M)
    return len(errors) == len(names) and sorted(rejected) == sorted(names)


# The fields through which an importing package could once choose how a store
# owner, a platform or a prompt host closed a descriptor.
REMOVED_RELEASE_FIELDS = (("owner", "Owner", "release"), ("owner", "Owner", "release_ctx"),
                          ("platform", "Platform", "release"), ("host", "^Prompt_Host", "release"),
                          ("host", "^Prompt_Host", "release_ctx"))


def stage_release_visibility():
    """An importing package holds all three types and can neither read nor
    assign any of the removed release fields."""
    collection = f"-collection:noko={ROOT / 'odin'}"
    head = ('package main\nimport runhost "noko:runhost"\nimport st "noko:runstore"\n'
            'main :: proc() {\n\towner: st.Owner\n\tplatform: runhost.Platform\n'
            '\thost: ^runhost.Prompt_Host\n')
    ok_dir = DISPOSABLE / "fields-ok"
    ok_dir.mkdir(parents=True, exist_ok=True)
    (ok_dir / "main.odin").write_text(head + '\t_, _, _ = owner.live, platform.write, host != nil\n}\n')
    good = stage("fields-public-probe", ["odin", "check", ok_dir, collection, "-vet"])
    bad_dir = DISPOSABLE / "fields-removed"
    bad_dir.mkdir(parents=True, exist_ok=True)
    uses = "".join(f"\t_ = {name}.{field}\n\t{name}.{field} = nil\n" for name, _, field in REMOVED_RELEASE_FIELDS)
    (bad_dir / "main.odin").write_text(head + uses + '}\n')
    log = WORK / "fields-removed-probe.log"
    with log.open("w") as fh:
        r = subprocess.run(["odin", "check", str(bad_dir), collection, "-vet",
                            f"-max-error-count:{2 * len(REMOVED_RELEASE_FIELDS) + 1}"],
                           stdout=fh, stderr=subprocess.STDOUT, env=ENV, cwd=ROOT, timeout=1800)
    refused = field_refusals(r.returncode, log.read_text())
    results.append(("fields-removed-probe", refused, r.returncode, str(log)))
    print(f"   exit={r.returncode} log={log} {'ok' if refused else 'FAILED'}", flush=True)
    return note("release-visibility", good and refused,
                "the three types import; every read and assignment of a removed release field is refused")


def field_refusals(code, text):
    """One missing-field error per read and per assignment of each removed
    field, and no other error: a broken import or one refusal cannot cover another."""
    if code != 1:
        return False
    errors = [line for line in text.splitlines() if "Error:" in line]
    found = re.findall(r" Error: '(\w+)' of type '(\^?\w+)' has no field '(\w+)' *$", text, re.M)
    return len(errors) == len(found) and sorted(found) == sorted(REMOVED_RELEASE_FIELDS * 2)


def stage_semantic_controls():
    """Pristine -> single-mutant -> restored controls for the five
    required semantic mutations (design.md review obligations):
    missing acknowledgement, stale attempt, double consume, reordered
    join, and expiry equality. Each mutant must be rejected by replay
    with a STATE_MISMATCH naming the mutated field; the restored
    trace must replay clean again."""
    directed = {p.name[: -len(".itf.json")]: p for p in state.get("directed", [])}
    if "replay" not in state or len(directed) < 9:
        return note("semantic-controls", False, "replay binary and directed traces required")

    def load(name):
        return json.loads(directed[name].read_text())

    def first_state(trace, pred):
        for i, s in enumerate(trace["states"]):
            if pred(itf_value(s)):
                return i
        raise KeyError(pred)

    def mutate_ack_missing(t):
        # noack_run step 2: the start after an unacknowledged dispatch
        # must be refused by consume_start (no right was minted).
        i = first_state(t, lambda s: s["inp"]["op"] == "start" and not s["acc"])
        t["states"][i]["acc"] = True
        t["states"][i]["st"]["launches"] = {"#bigint": "1"}
        return i, "acc", "true", "false"

    def mutate_stale(t):
        # crash_reserved_run: the reply carrying the pre-recovery
        # attempt (envAttempt 1 vs live attempt 2) must be fenced by
        # matches_reply.
        i = first_state(t, lambda s: s["inp"]["op"] == "reply" and not s["acc"]
                        and itf_value(s["inp"]["envAttempt"]) == 1)
        t["states"][i]["acc"] = True
        return i, "acc", "true", "false"

    def mutate_double_consume(t):
        # double_consume_run step 3: the second start of the same
        # spent right must be refused by consume_start.
        starts = [j for j, s in enumerate(t["states"])
                  if itf_value(s)["inp"]["op"] == "start"]
        i = starts[1]
        real = itf_value(t["states"][i]["st"]["launches"])
        t["states"][i]["acc"] = True
        t["states"][i]["st"]["launches"] = {"#bigint": str(real + 1)}
        return i, "acc", "true", "false"

    def mutate_join(t):
        # fanout_overlap_run: at the accepted join, claim the swapped
        # output; production rs join assembly emits authored order.
        i = first_state(t, lambda s: s["inp"]["op"] == "join" and s["acc"])
        t["states"][i]["st"]["joinOut"] = "right,left"
        return i, "joinOut", "right,left", "left,right"

    def mutate_expiry(t):
        # expiry_run step 2: now == deadline must refuse via the
        # production fr.remaining_ms equality boundary.
        i = first_state(t, lambda s: s["inp"]["op"] == "start" and s["inp"]["now"] >= s["st"]["deadline"] and not s["acc"])
        t["states"][i]["acc"] = True
        return i, "acc", "true", "false"

    cases = [
        ("missing-ack", "noack_run", mutate_ack_missing),
        ("stale-attempt", "crash_reserved_run", mutate_stale),
        ("double-consume", "double_consume_run", mutate_double_consume),
        ("reordered-join", "fanout_overlap_run", mutate_join),
        ("expiry-equality", "expiry_run", mutate_expiry),
    ]
    ok = True
    for label, name, mutate in cases:
        if name not in directed:
            ok = note("semantic-controls", False, f"{label}: trace {name} missing") and ok
            continue
        base = load(name)
        status, out = replay_once(f"{name}.semantic.clean.itf.json", doc=base)
        clean_ok = status == 0 and "Replayed 1 traces (runhost) leaks=0 bad_frees=0" in out
        ok = note("semantic-pristine", clean_ok, f"{label}: pristine {name} replayed clean") and ok
        if not clean_ok:
            continue
        m = copy.deepcopy(base)
        step, key, want, got = mutate(m)
        status, out = replay_once(f"{name}.semantic.{label}.itf.json", doc=m)
        first = out.splitlines()[0] if out.splitlines() else ""
        wanted = f"field {key}: expected {want} actual {got}"
        good = (status == 1 and re.search(rf" step {step} action \w+ kind STATE_MISMATCH", first)
                and any(line.strip() == wanted for line in out.splitlines()))
        ok = note("semantic-mutant", good,
                  f"{label}: mutant {name} at step {step} rejected: {wanted}") and ok
        if not good:
            continue
        status, out = replay_once(f"{name}.semantic.restored.itf.json", doc=base)
        restored_ok = status == 0 and "Replayed 1 traces (runhost) leaks=0 bad_frees=0" in out
        ok = note("semantic-restored", restored_ok,
                  f"{label}: restored {name} replayed clean") and ok
    return ok


REPAIR_SPEC = PKG / "repair.qnt"
REPAIR_PROOF = PKG / "proofs" / "RunhostRepair.lean"
REPAIR_RUNS = {"absent_run", "stale_run", "failure_retry_run", "reject_run",
               "wrong_prefix_run", "install_failure_run", "terminal_cut_run"}


def stage_repair_proof():
    """Separate Raven Lean proof of the repair rule with its own axiom audit."""
    capture = WORK / "repair-capture"
    capture.mkdir(exist_ok=True)
    copy_path = capture / REPAIR_PROOF.name
    copy_path.write_bytes(REPAIR_PROOF.read_bytes())
    log = WORK / "repair-lean.log"
    print(f"== repair-lean: raven lean prove {REPAIR_PROOF}", flush=True)
    with log.open("w") as fh:
        r = subprocess.run([str(ROOT / ".raven" / "raven"), "lean", "prove", str(copy_path)],
                           stdout=fh, stderr=subprocess.STDOUT,
                           env={**ENV, "RAVEN_LEAN_SRC": os.environ.get("RAVEN_LEAN_SRC", str(ROOT))},
                           cwd=ROOT)
    text = log.read_text()
    audit = re.search(r"^axiom audit ok: .*\((\d+) declarations, ([1-9]\d*) theorems?, "
                      r"only propext/Classical\.choice/Quot\.sound\)$", text, re.M)
    source = REPAIR_PROOF.read_text()
    clean = "sorry" not in source and "axiom " not in source
    good = r.returncode == 0 and audit is not None and int(audit.group(2)) >= 10 and clean
    results.append(("repair-lean", good, r.returncode, str(log)))
    print(f"   exit={r.returncode} log={log} {'ok' if good else 'FAILED'}", flush=True)
    return good


def flatten_repair(path):
    """One line per state: the recorded inputs and every observable."""
    rows = []
    for s in [itf_value(x) for x in json.loads(path.read_text())["states"]]:
        i = s["inp"]
        flag = lambda v: "1" if v else "0"
        rows.append(" ".join(str(x) for x in (
            i["op"], i["dest0"], i["head0"], i["launches0"], flag(i["failPub"]),
            flag(i["missing"]), flag(i["exact"]), flag(i["shape"]), flag(i["ancestry"]),
            s["dec"], flag(s["wrote"]), s["dest"], s["journalRev"], s["launches"], s["commits"],
            flag(s["err"]), flag(s["visible"]))))
    return rows


FIELDS = ["op", "dest0", "head0", "launches0", "fail", "missing", "exact", "shape", "ancestry",
          "dec", "wrote", "dest", "head", "launches", "commits", "err", "visible"]


def stage_repair_quint():
    quint = state.get("quint")
    if quint is None:
        return note("repair-quint", False, "quint binary missing (tools stage failed)")
    ok = stage("repair-quint-typecheck", [quint, "typecheck", REPAIR_SPEC])
    ok = stage("repair-quint-run", [quint, "run", REPAIR_SPEC, "--init=initAny", "--step=step",
                                    "--invariant=safe", "--max-samples=2000", "--max-steps=12",
                                    f"--seed={SEED}", "--backend", "rust", "--verbosity=1"]) and ok
    out = WORK / "repair-directed"
    out.mkdir(exist_ok=True)
    ok = stage("repair-quint-test", [quint, "test", REPAIR_SPEC, "--match", "_run$", "--backend", "rust",
                                     f"--seed={SEED}", "--out-itf", f"{out}/{{test}}.itf.json"]) and ok
    found = {p.name[: -len(".itf.json")]: p for p in sorted(out.glob("*_run.itf.json"))}
    ok = note("repair-quint-traces", set(found) == REPAIR_RUNS, f"repair traces {sorted(found)}") and ok
    if set(found) != REPAIR_RUNS:
        return False
    # Required coverage of the recorded inputs and observables.
    seen = set()
    tables = {}
    for name, path in found.items():
        rows = flatten_repair(path)
        tables[name] = rows
        for r in rows:
            f = dict(zip(FIELDS, r.split()))
            seen.add(f"{f['op']}:{f['dec']}:fail{f['fail']}")
            if f["op"] == "status":
                seen.add("status:visible" if f["visible"] == "1" else "status:unavailable")
    required = {"init:none:fail0", "commit_crash:none:fail0", "repair:install:fail0",
                "repair:install:fail1", "repair:replace:fail0", "repair:replace:fail1",
                "repair:unchanged:fail0", "repair:reject:fail0", "repair:reject:fail1",
                "status:visible", "status:unavailable"}
    ok = note("repair-quint-coverage", required <= seen,
              f"repair coverage missing {sorted(required - seen)}") and ok
    state["repair_tables"] = tables
    return ok


def write_repair_table(name, rows):
    path = WORK / "repair-tables" / name
    path.parent.mkdir(exist_ok=True)
    path.write_text("\n".join(rows) + "\n")
    return path


def stage_repair_replay():
    """Replay the recorded Quint inputs against the production decision."""
    tables = state.get("repair_tables")
    if not tables:
        return note("repair-replay", False, "repair traces required")
    names = "runhost.receipt_repair_trace_replay,runhost.receipt_decision_table_is_exhaustive"
    binary = DISPOSABLE / "repair-native"
    built = stage("repair-native-build", ["odin", "test", PKG, "-vet", "-o:none",
                                          "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                          "-define:ODIN_TEST_THREADS=1", "-keep-executable",
                                          f"-define:ODIN_TEST_NAMES={names}",
                                          f"-out:{binary}"])
    if not built:
        return False
    all_rows = [r for name in sorted(tables) for r in tables[name]]

    def run_table(label, rows, record=True):
        path = write_repair_table(f"{label}.table", rows)
        log_name = f"repair-native-run-{label}"
        if record:
            good = stage(log_name, [binary], env={"RUNHOST_REPAIR_TABLE": str(path)})
        else:
            # A mutant must fail. Its log is kept but is not a stage result.
            log = WORK / f"{log_name}.log"
            with log.open("w") as fh:
                r = subprocess.run([str(binary)], stdout=fh, stderr=subprocess.STDOUT, cwd=fixture_cwd(),
                                   env={**ENV, "RUNHOST_REPAIR_TABLE": str(path)})
            good = r.returncode == 0
        return good, (WORK / f"{log_name}.log").read_text()

    good, text = run_table("pristine", all_rows)
    ok = note("repair-replay", good and f"repair replay rows {len(all_rows)}" in text and "Finished 2 tests" in text,
              f"production decision replayed {len(all_rows)} recorded rows") and good
    if not ok:
        return False

    def row_index(table, pred):
        for i, r in enumerate(table):
            if pred(dict(zip(FIELDS, r.split()))):
                return i
        raise KeyError(table)

    def edit(table, i, **kw):
        out = list(table)
        f = dict(zip(FIELDS, out[i].split()))
        f.update({k: str(v) for k, v in kw.items()})
        out[i] = " ".join(f[k] for k in FIELDS)
        return out

    rows_of = lambda n: tables[n]
    cases = []
    # Read repair: status that claims to publish the entry.
    t = rows_of("stale_run")
    i = row_index(t, lambda f: f["op"] == "status" and f["visible"] == "0")
    cases.append(("read-repair", t, edit(t, i, wrote=1, dest="current", visible=1, err=0), "wrote", "1", "0"))
    # Unchecked ancestry: a wrong prefix whose ancestry check is skipped.
    t = rows_of("wrong_prefix_run")
    i = row_index(t, lambda f: f["op"] == "repair")
    cases.append(("unchecked-ancestry", t, edit(t, i, ancestry=1), "dec", "reject", "replace"))
    # Current rewrite: an exact current entry that is rewritten anyway.
    t = rows_of("absent_run")
    i = row_index(t, lambda f: f["op"] == "repair" and f["dec"] == "unchanged")
    cases.append(("current-rewrite", t, edit(t, i, wrote=1), "wrote", "1", "0"))
    # Repeated effects: a repair that launches again or commits again.
    t = rows_of("stale_run")
    i = row_index(t, lambda f: f["op"] == "repair" and f["dec"] == "replace")
    cases.append(("repeated-launch", t, edit(t, i, launches=2), "launches", "2", "1"))
    t = rows_of("terminal_cut_run")
    i = row_index(t, lambda f: f["op"] == "repair" and f["dec"] == "unchanged")
    cases.append(("repeated-commit", t, edit(t, i, commits=3), "commits", "3", "2"))
    # Foreign entry normalized.
    t = rows_of("reject_run")
    i = row_index(t, lambda f: f["op"] == "repair")
    cases.append(("foreign-normalized", t, edit(t, i, dec="replace", wrote=1, dest="current"), "dec", "replace", "reject"))
    for label, base, mutated, key, want, got in cases:
        good, text = run_table(f"{label}.clean", base)
        ok = note("repair-control-pristine", good, f"{label}: pristine replayed clean") and ok
        if not good:
            continue
        bad, text = run_table(f"{label}.mutant", mutated, record=False)
        wanted = f"field {key}: expected {want} actual {got}"
        caught = (not bad) and wanted in text
        ok = note("repair-control-mutant", caught, f"{label}: mutant rejected: {wanted}") and ok
        good, text = run_table(f"{label}.restored", base)
        ok = note("repair-control-restored", good, f"{label}: restored replayed clean") and ok
    return ok


def odin_test(name, package, mode, *extra):
    stage(name, ["odin", "test", package, "-vet", f"-o:{mode}",
                 "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                 "-define:ODIN_TEST_THREADS=1", *extra,
                 f"-out:{DISPOSABLE}/{name}"])


def build_and_test_stages():
    """The stages whose parts are independent, at most NOKO_CHECK_WORKERS at a time."""
    built = {}

    def build(key, name, argv):
        built[key] = stage(name, argv)

    def stores():
        odin_test("runstore-native", ROOT / "odin/runstore", "none")
        odin_test("flowcore-native", ROOT / "odin/flowcore", "none")
        odin_test("flowrun-native", ROOT / "odin/flowrun", "none",
                  "-custom-attribute:raven_checked,raven_wrap")

    def debug():
        build("debug", "build-debug", ["odin", "build", ROOT / "odin/cmd/noko", "-vet",
                                       "-o:none", f"-out:{DISPOSABLE}/noko-debug"])
        build("driver-debug", "driver-debug-build",
              ["odin", "build", PKG / "tests/driver", "-vet", "-o:none",
               "-define:RUNHOST_DRIVER=true", f"-out:{DISPOSABLE}/driver-debug"])
        if built["debug"] and built["driver-debug"]:
            stage("cli-debug", [sys.executable, "-B", PKG / "tests/check.py",
                                str(DISPOSABLE / "noko-debug"), str(DISPOSABLE / "driver-debug")])
            stage("flowrun-cli-debug", [sys.executable, "-B",
                                        ROOT / "odin/flowrun/tests/check.py",
                                        str(DISPOSABLE / "noko-debug")])

    plan = [
        ("alloc", stage_alloc_failure, (), False),
        ("stores", stores, (), False),
        ("debug", debug, (), False),
    ]
    if check_modes.release():
        def speed_build():
            build("speed", "build-speed", ["odin", "build", ROOT / "odin/cmd/noko", "-vet",
                                           "-o:speed", f"-out:{DISPOSABLE}/noko-speed"])

        def speed_driver():
            build("driver-speed", "driver-speed-build",
                  ["odin", "build", PKG / "tests/driver", "-vet", "-o:speed",
                   "-define:RUNHOST_DRIVER=true", f"-out:{DISPOSABLE}/driver-speed"])

        def cli_speed():
            if built.get("speed") and built.get("driver-speed"):
                stage("cli-speed", [sys.executable, "-B", PKG / "tests/check.py",
                                    str(DISPOSABLE / "noko-speed"), str(DISPOSABLE / "driver-speed")])

        # With one worker the groups run in this order.
        plan += [
            ("speed-build", speed_build, (), True),
            ("speed-driver", speed_driver, (), False),
            ("cli-speed", cli_speed, ("speed-build", "speed-driver"), False),
        ]
    run_groups(plan)


def run_groups(plan):
    """Run every group and keep going after a failure. The summary keeps plan order."""
    collected = {name: [] for name, *_ in plan}
    jobs = []
    for name, body, needs, first in plan:
        temp = tempfile.mkdtemp(prefix=f"runhost-{name}.")

        def action(name=name, body=body, temp=temp):
            group.rows = collected[name]
            try:
                body()
            finally:
                del group.rows
            passed = all(row[1] for row in collected[name])
            if passed:
                shutil.rmtree(temp, ignore_errors=True)
            return 0 if passed else 1

        jobs.append(pool.Job(name, action, needs=needs, first=first, temp=temp))
    logs = Path(tempfile.mkdtemp(prefix="groups-", dir=WORK))
    with pool.Control() as control:
        result = pool.run_jobs(jobs, pool.worker_count(), control, logs=logs, emit=pool.line,
                               keep_going=True)
        for name, *_ in plan:
            results.extend(collected[name])
        if control.received:
            raise SystemExit(128 + control.received[0])
    broken = [name for name, outcome in result.outcomes.items()
              if outcome != pool.PASSED and all(row[1] for row in collected[name])]
    if broken:
        raise RuntimeError(f"stage groups did not complete: {broken}")


def main():
    global WORK, ENV, DISPOSABLE
    (ROOT / ".raven" / "runhost").mkdir(parents=True, exist_ok=True)
    WORK = Path(tempfile.mkdtemp(prefix="check-", dir=(ROOT / ".raven" / "runhost").resolve(strict=True)))
    scratch = active_run()
    DISPOSABLE = Path(tempfile.mkdtemp(prefix="runhost-output-", dir=scratch)) if scratch else WORK
    builds = Path(tempfile.mkdtemp(prefix="builds-", dir=scratch)) if scratch else WORK / "builds"
    builds.mkdir(parents=True, exist_ok=True)
    ENV = {**os.environ, "ODIN_BUILD_ROOT": str(builds)}
    stage("design-proof", ["sh", "scripts/verify-design.sh", "runhost", "check"])
    stage("deps-runhost", [sys.executable, "-B",
                           ".agents/skills/odin-package-design/scripts/deps.py",
                           "odin/runhost", "--require", "odin/flowrun",
                           "--require", "odin/runstate", "--require", "odin/runstore",
                           "--forbid", "odin/flowapi", "--forbid", "odin/cmd"])
    # flowrun reaches planhost through flowgraph, so the closure cannot forbid
    # it. Runhost may import only the pure planhost package, as
    # `import ph "../planhost"`, and only from admit.odin, the admission
    # boundary. The rest of the package uses its package-private aliases.
    # Nothing else, no CLI or cmd.
    direct = []
    for p in sorted((ROOT / "odin" / "runhost").rglob("*.odin")):
        for m in re.finditer(r'^\s*(?:import|foreign\s+import)\s+(?:\w+\s+)?"([^"]*)"', p.read_text(), re.M):
            path = m.group(1)
            if not re.search(r'(?:^|/)(?:planhost|cmd|flowapi)(?:/|$)', path):
                continue
            if p == ROOT / "odin" / "runhost" / "admit.odin" and path == "../planhost":
                continue
            direct.append(p.name + ":" + path)
    admit = ROOT / "odin" / "runhost" / "admit.odin"
    has_admit = admit.is_file() and re.search(r'^import\s+ph\s+"\.\./planhost"\s*$', admit.read_text(), re.M)
    note("deps-runhost-direct", not direct and bool(has_admit),
         "runhost imports only pure planhost from admit.odin" if not direct and has_admit
         else "forbidden or missing direct import: " + ", ".join(direct or ["admit.odin ../planhost"]))
    stage("deps-noko", [sys.executable, "-B",
                        ".agents/skills/odin-package-design/scripts/deps.py",
                        "odin/cmd/noko", "--require", "odin/runhost",
                        "--require", "odin/flowrun", "--require", "odin/flowgraph",
                        "--require", "odin/pdfcli", "--require", "odin/aicli",
                        "--require", "odin/flowapi"])
    stage_external_visibility()
    stage_release_visibility()
    stage_tools()
    stage("quint-check", [ROOT / ".raven" / "raven", "quint", "check", SPEC])
    stage_quint_test()
    stage("quint-run", [state.get("quint", "quint"), "run", SPEC, "--invariant=safe",
                        "--max-samples=1000", "--max-steps=40", f"--seed={SEED}",
                        "--backend", "rust", "--verbosity=1"])
    stage_random_traces()
    stage_repair_proof()
    if stage_repair_quint():
        stage_repair_replay()
    else:
        note("repair-replay", False, "repair Quint stage failed; production replay cannot run")
    ok_replay_build = stage("replay-build", ["odin", "build", PKG / "replay", *check_modes.plain(), "-vet",
                                             "-vet-packages:main,runhost",
                                             f"-out:{DISPOSABLE}/replay"])
    if ok_replay_build:
        state["replay"] = DISPOSABLE / "replay"
        stage_replay()
        stage_replay_negative()
        stage_semantic_controls()
    else:
        note("replay", False, "replay build failed; replay stages cannot run")
        note("replay-negative", False, "replay build failed; negative controls cannot run")
    stage_differential()
    build_and_test_stages()
    failed = [r for r in results if not r[1]]
    summary = WORK / "summary.log"
    with summary.open("w") as fh:
        for name, ok, code, log in results:
            fh.write(f"{name}: exit={code} log={log} {'ok' if ok else 'FAILED'}\n")
        fh.write(f"work={WORK}\n")
    print(f"summary: {summary}")
    for name, ok, code, log in results:
        print(f"{name}: exit={code} {'ok' if ok else 'FAILED'} ({log})")
    if failed:
        print(f"FAILED stages: {[r[0] for r in failed]}")
        return 1
    print(f"all stages passed in {check_modes.describe()}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
