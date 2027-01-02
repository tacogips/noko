"""Additive lease proof, independent Quint model and production replay gate."""
import json
import re
import shutil

import check_modes
import fault_controls

WITNESSES = ("offerAndOriginTest", "expiryTakeoverRetryTest", "equalityTest", "cancellationTest")
SEEDS = (12345, 20260)
FILES = (
    "lease.odin", "lease_test.odin", "lease.qnt", "proofs/Lease.lean",
    "lease_replay/main.odin", "replay/lease.py",
)
# One exact replacement per isolated native kernel. Each must compile and
# diverge on the designated witness, operation and first observed field.
MUTANTS = (
    ("wrong-origin", "offerAndOriginTest", "ready", "Fenced", 0, "decision",
     "b.attempt == 0 || ev.evidence.peer != s.tuple.peer || ev.tuple != s.tuple",
     "b.attempt == 0 || ev.tuple != s.tuple"),
    ("ignored-digest", "offerAndOriginTest", "ready", "Fenced", 1, "decision",
     "ev.evidence.peer != s.tuple.peer || ev.tuple != s.tuple",
     "ev.evidence.peer != s.tuple.peer || ev.tuple.binding != s.tuple.binding"),
    ("wrong-policy", "offerAndOriginTest", "ready", "Fenced", 2, "decision",
     "e.epoch != s.batch.epoch || e.policy != s.config.policy ||",
     "e.epoch != s.batch.epoch ||"),
    ("stale-epoch", "expiryTakeoverRetryTest", "join", "Fenced", 0, "decision",
     "e.epoch != s.batch.epoch || e.policy != s.config.policy ||",
     "e.policy != s.config.policy ||"),
    ("deadline-equality", "equalityTest", "authorize", "Refused_Late", 0, "decision",
     "if ev.now >= b.deadline {return {decision = .Refused_Late}}",
     "if ev.now == b.deadline && ev.kind == .Authorize {return {decision = .Authorized, effect = .Go, tuple = s.tuple}}\n\tif ev.now >= b.deadline {return {decision = .Refused_Late}}"),
    ("duplicate-grant", "offerAndOriginTest", "authorize", "Duplicate", 0, "decision",
     "reply := lease_batch_step(s, {kind = .Authorize, b = b, now = ev.now})",
     "if j.phase == .Charged {j.phase = .Ready}\n\t\treply := lease_batch_step(s, {kind = .Authorize, b = b, now = ev.now})"),
    ("lost-veto", "cancellationTest", "authorize", "Refused_Cancelled", 0, "decision",
     "if s.batch.cancel {return {decision = .Refused_Cancelled}}\n\tif ev.now",
     "s.batch.cancel = false\n\tif ev.now"),
    ("early-ack", "offerAndOriginTest", "ready", "Accepted", 0, "effect",
     "return lease_batch_step(s, {kind = .Ready, b = b})",
     "reply := lease_batch_step(s, {kind = .Ready, b = b})\n\t\treply.effect = .Ack\n\t\treturn reply"),
    ("release-on-disconnect", "expiryTakeoverRetryTest", "disconnect", "Accepted", 0, "held",
     "if ev.kind == .Disconnect {\n\t\tpeer.session = {}",
     "if ev.kind == .Disconnect {\n\t\ts.batch.owner[0] = -1\n\t\tpeer.session = {}"),
    ("foreign-stop", "expiryTakeoverRetryTest", "stopped", "Fenced", 1, "decision",
     "s.challenge == {} || ev.challenge != s.challenge",
     "s.challenge == {}"),
    ("alternate-worker-fallback", "offerAndOriginTest", "reserve", "Reserved", 0, "tuple",
     "s.tuple = lease_tuple_for(s, index, ev.input)",
     "s.tuple = lease_tuple_for(s, 1 - index, ev.input)"),
)


NATIVE_MUTANTS = (
    ("auth", "lease_wire.odin", "lease_wire_authenticates_every_payload_and_session",
     "modified payload was accepted without its tag",
     "if crypto.compare_constant_time(tag[:], frame[body_end:]) != 1 {return .Invalid, nil, false}",
     "_ = tag"),
    ("consumption", "lease_peer_darwin.odin", "lease_go_consumes_exactly_once_before_spawn",
     "Go bypassed its durable consumed marker",
     "a.phase = .Consumed\n\treturn lease_peer_commit(p, now)",
     "return lease_peer_commit(p, now)"),
    ("lifetime-lock", "lease_peer_darwin.odin", "lease_stop_requires_exclusive_original_lifetime_lock",
     "stop ignored the held lifetime lock",
     "u64(st.st_ino) != u64(a.inode) || !try_lock(life)",
     "u64(st.st_ino) != u64(a.inode)"),
)


def native_mutants(gate, pkg):
    root = gate.work / "lease-native"
    odin = root / "odin"
    odin.mkdir(parents=True)
    (root / "vendor").symlink_to(pkg.parents[1] / "vendor", target_is_directory=True)
    source = pkg.parent / "workerhost"
    host = odin / "workerhost"
    for path in pkg.parent.iterdir():
        if path.is_dir() and path != source:
            (odin / path.name).symlink_to(path, target_is_directory=True)
    shutil.copytree(source, host)
    for mutant, file, test, primary, old, new in NATIVE_MUTANTS:
        path = host / file
        original = path.read_text()
        gate.need(original == (source / file).read_text(), f"native lease {mutant}: staged source differs")
        gate.need(original.count(old) == 1, f"native lease {mutant}: mutation site differs")
        command = ["odin", "test", host, "-vet", check_modes.tool(),
                   "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES=workerhost.{test}",
                   f"-out:{root / mutant}"]
        gate.cmd(f"lease-native-{mutant}-before", command)
        path.write_text(original.replace(old, new))
        try:
            output = gate.cmd(f"lease-native-{mutant}", command, expect=1)
        finally:
            path.write_text(original)
        gate.need(primary in output and "Starting test runner" in output,
                  f"native lease {mutant}: did not fail at its expected runtime assertion")


def run(gate, pkg, audit, imports, states):
    faults = fault_controls.wanted("verify:worker-placement", [
        *((f"lease {name}", pkg / "lease.odin", old) for name, *_, old, new in MUTANTS),
        *((f"native lease {name}", pkg.parent / "workerhost" / file, old)
          for name, file, _, _, old, _ in NATIVE_MUTANTS),
    ])
    gate.stage("worker lease")
    before = {path: (pkg / path).read_bytes() for path in FILES}
    gate.need(not imports.search(before["lease.odin"].decode()), "lease kernel imports another package")
    proof = pkg / "proofs" / "Lease.lean"
    code = "\n".join(re.sub(r"--.*$", "", line) for line in proof.read_text().splitlines())
    gate.need(not re.search(r"\b(sorry|admit|axiom|native_decide)\b", code), "unproved lease proof")
    compiled = gate.work / "lease-proof"
    compiled.mkdir()
    gate.cmd("lease-placement-olean", ["lean", f"--root={proof.parent}", "-o",
                                      compiled / "Placement.olean", proof.with_name("Placement.lean")])
    env = gate.env | {"LEAN_PATH": str(compiled)}
    raven = pkg.parents[1] / ".raven" / "raven"
    output = gate.cmd("lease-proof", [raven, "lean", "prove", proof], env=env)
    gate.need(re.search(audit, output), "missing worker lease axiom audit")
    model = pkg / "lease.qnt"
    gate.cmd("lease-model", [raven, "quint", "check", model])
    traces = gate.work / "lease-traces"
    traces.mkdir()
    gate.cmd("lease-witnesses", [gate.quint, "test", model, "--main=lease", "--match", "Test$",
                                "--backend", "rust", "--seed=12345", "--out-itf", traces / "{test}.itf.json"])
    directed = {p.name.removesuffix(".itf.json"): p for p in traces.glob("*.itf.json")}
    gate.need(set(directed) == set(WITNESSES), f"lease witnesses differ: {sorted(directed)}")
    random = []
    for seed in SEEDS:
        gate.cmd(f"lease-random-safe-{seed}", [gate.quint, "run", model, "--main=lease", "--invariant=safe",
                 "--backend", "rust", f"--seed={seed}", "--max-samples=1500", "--max-steps=40", "--verbosity=1"])
        output = gate.cmd(f"lease-simulate-{seed}", [raven, "quint", "simulate", model, "safe", "100", "40", seed])
        match = re.search(r"^ITF directory (\S+)", output, re.M)
        gate.need(match is not None, f"lease seed {seed}: missing ITF directory")
        random_dir = pkg.parents[1] / match[1]
        batch = sorted(random_dir.glob("*.itf.json"))
        gate.need(len(batch) == 100, f"lease seed {seed}: only {len(batch)} traces")
        random.extend(batch)
    for mode in check_modes.select(("debug", "speed")):
        exe = gate.build(f"lease-{mode}", pkg / "lease_replay", mode, gate.work)
        batch = list(directed.values()) + random
        output = gate.cmd(f"lease-replay-{mode}", [exe, *batch])
        gate.need(f"Replayed {len(batch)} traces (worker-lease) leaks=0 bad_frees=0" in output,
                  "lease replay has no clean completion")

    sample = directed["offerAndOriginTest"]
    tampered = json.loads(sample.read_text())
    tampered["states"][3]["effect"] = "Go"
    altered = traces / "tampered.itf.json"
    altered.write_text(json.dumps(tampered))
    output = gate.cmd("lease-tampered", [exe, altered], expect=1)
    gate.need("field effect: expected Go actual Assign" in output, "altered lease output was accepted")
    tampered["states"][3]["inp"]["extra"] = True
    altered.write_text(json.dumps(tampered))
    output = gate.cmd("lease-malformed", [exe, altered], expect=1)
    gate.need("kind DECODE" in output and "extra" in output, "malformed lease trace was accepted")

    staged = gate.work / "stage" / "odin" / "placement"
    kernel = staged / "lease.odin"
    original = kernel.read_text()
    gate.need(original.encode() == before["lease.odin"], "staged lease kernel differs")
    for name, witness, op, dec, occurrence, field, old, new in MUTANTS if faults else ():
        trace = directed[witness]
        expected = [i for i, row in enumerate(states(trace))
                    if row["inp"]["op"] == op and row["decision"] == dec]
        gate.need(len(expected) > occurrence, f"lease {name}: missing designated witness row")
        gate.need(original.count(old) == 1, f"lease {name}: mutation site differs")
        kernel.write_text(original.replace(old, new))
        try:
            mutant = gate.build(f"lease-mutant-{name}", staged / "lease_replay", "debug", gate.work)
            output = gate.cmd(f"lease-mutant-{name}", [mutant, trace], expect=1)
        finally:
            kernel.write_text(original)
        lines = output.splitlines()
        header = f"{trace} step {expected[occurrence]} action {op} kind STATE_MISMATCH"
        fields = [line.strip() for line in lines if line.strip().startswith("field ")]
        gate.need(lines[:1] == [header] and bool(fields) and fields[0].startswith(f"field {field}:"),
                  f"lease {name}: wrong mutation failure\n{output[:400]}")
    if faults:
        native_mutants(gate, pkg)
    gate.need(before == {path: (pkg / path).read_bytes() for path in FILES}, "lease gate changed protected sources")
