"""Exercise invocation-owned observation points with a real guarded child."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
from check import (ACTION, DENIED, EXECUTABLE, PLUGIN, PROGRAM, TIER, Fixture, json_bytes,
                   plugin_steps)  # noqa: E402
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ID = 4242


def call(driver, f, phase, edits=(), extra=()):
    paths = [str(path) for pair in edits for path in pair]
    env = f.env
    return subprocess.run([driver, phase, *paths, *([""] * (4 - len(paths))), *f.tail(extra)[1:]],
                          capture_output=True, env=env, cwd=f.cwd, stdin=subprocess.DEVNULL, timeout=30)


def staged_record(f, change):
    record, = plugin_steps.records_of(f.registry)
    change(record)
    staged = f.root / "new-registry"
    plugin_steps.write(staged, json_bytes({"records": [record], "version": 1}) + b"\n", 0o600)
    return staged, f.index


def trust(f):
    return [staged_record(f, lambda record: record.update(trust_tier="Write"))]


def replace_pin(f):
    source = f.root / "new-program"
    program = PROGRAM.encode() + b"# newly installed bytes\n"
    plugin_steps.write(source, program, 0o700)
    return [(source, f.installed / EXECUTABLE),
            staged_record(f, lambda r: r["binary_digests"].update({EXECUTABLE: hashlib.sha256(program).hexdigest()}))]


def duplicate_version(f):
    definition = f.source / "noko-plugin.toml"
    definition.write_bytes(definition.read_bytes().replace(b'1.0.0', b'1.0.1'))
    f.install("project")
    destination = plugin_steps.store_of(f.project) / "registry.json"
    staged = f.root / "staged-project-registry"
    destination.rename(staged)
    return [(staged, destination)]


def refused(observed, f, err=b"node storage unavailable\n"):
    assert (observed.returncode, observed.stdout, observed.stderr) == (1, b"", err), observed
    assert not f.runs() and not f.pids() and f.no_scratch()


def successful(observed, f):
    assert (observed.returncode, observed.stderr) == (0, b""), observed
    assert observed.stdout == json_bytes({"output": [{}, 42, None], "sessionId": str(ID),
                                          "status": "completed"}) + b"\n", observed
    assert f.runs() == {ID} and len(f.pids()) == 1 and f.no_scratch()


def fixture(binary, scratch, name):
    return Fixture(binary, scratch / name, ["rrun"])


def barriers(binary, driver, scratch):
    f = fixture(binary, scratch, "passing")
    successful(call(driver, f, "none"), f)
    before = f.snapshot()
    collision = call(driver, f, "none")
    assert (collision.returncode, collision.stdout, collision.stderr) == (1, b"", b"node storage unavailable\n")
    assert f.snapshot() == before and f.runs() == {ID} and len(f.pids()) == 1 and f.no_scratch()

    for phase in ("prepared", "admitted", "claimed"):
        for edit in (trust, replace_pin, duplicate_version):
            f = fixture(binary, scratch, f"{phase}-{edit.__name__}")
            done = call(driver, f, phase, edit(f))
            if phase != "claimed":
                refused(done, f)
                continue
            assert done.returncode == 1 and f.runs() == {ID} and not f.pids() and f.no_scratch(), done
            status, saved = f.saved(ID)
            assert status["stepFailures"][0]["result"]["reason"] == "changed" and not saved.stdout, status

    f = fixture(binary, scratch, "cancelled")
    refused(call(driver, f, "cancel"), f, b"node execution cancelled\n")
    f = fixture(binary, scratch, "collision-at-claim")
    refused(call(driver, f, "collision"), f)
    assert (f.store / "0000000000001092").is_dir()

    for phase in ("lose", "substitute"):
        f = fixture(binary, scratch, f"receipt-{phase}")
        edits = []
        before = set()
        if phase == "substitute":
            f.succeeds()
            before = f.runs()
            original, = before
            old = f.store / f"h-{original:016x}" / "receipt"
            replacement = f.root / "previous-receipt"
            shutil.copyfile(old, replacement)
            replacement.chmod(0o600)
            edits.append((replacement, f.store / f"h-{ID:016x}" / "receipt"))
        done = call(driver, f, phase, edits)
        assert (done.returncode, done.stdout, done.stderr) == (1, b"", b"node execution failed\n"), done
        assert f.runs() == {ID, *before} and len(f.pids()) == 1 + len(before) and f.no_scratch()


def build_driver(source, binary, log):
    # The parent gate supplies its owned private HOME and scratch directories.
    flags = [check_modes.tool(), "-vet", "-vet-packages:main,noderun,host"]
    cmd = ["odin", "build", "tests/node_policy/driver", *flags, f"-out:{binary}"]
    with log.open("wb") as out:
        status = subprocess.run(cmd, stdout=out, stderr=subprocess.STDOUT, cwd=source,
                                stdin=subprocess.DEVNULL, timeout=180).returncode
        out.write(f"\nexit {status}\n".encode())
    assert status == 0, f"driver did not compile ({status}); {log}"


def build_and_check(binary, scratch):
    scratch.mkdir(mode=0o700)
    driver = scratch / "driver"
    model = ROOT / "tests/node_policy/standalone_plugin.qnt"
    for label, args in (("typecheck", ["typecheck", str(model)]),
                        ("invariant", ["run", str(model), "--backend", "typescript", "--invariant", "invariant",
                                       "--seed", "5162887", "--max-samples", "200", "--max-steps", "12"]),
                        ("witnesses", ["test", str(model), "--backend", "typescript", "--match", "_run$"])):
        result = subprocess.run(["quint", *args], capture_output=True, timeout=120)
        log = scratch / f"quint-{label}.log"
        log.write_bytes(result.stdout + result.stderr + f"\nexit {result.returncode}\n".encode())
        assert result.returncode == 0, (log, result.stderr)
    build_driver(ROOT, driver, scratch / "driver-build.log")
    barriers(binary, driver, scratch / "barriers")
    verify_controls(binary, scratch / "controls")


def run_control(binary, driver, scratch, name, mutant):
    f = fixture(binary, scratch, name)
    if name == "trust":
        if mutant:
            successful(call(driver, f, "admitted", trust(f)), f)
        else:
            refused(call(driver, f, "admitted", trust(f)), f)
    elif name == "milliseconds":
        plan = f.root / "captured.json"
        done = call(driver, f, "capture", [("", plan)], ["--sandbox-options", '{"timeoutMs":99}'])
        refused(done, f, b"node execution cancelled\n")
        limit = json.loads(plan.read_bytes())["nodes"][1]["plugin"]["timeoutMs"]
        assert limit == (1000 if mutant else 99), limit
    else:
        flags, failure = {
            "deny": (["--sandbox-deny-plugin-bin", EXECUTABLE, "--sandbox-allow-plugin-bin", EXECUTABLE], DENIED),
            "allow": (["--sandbox-allow-plugin-bin", ACTION], DENIED),
            "tier": (["--sandbox-plugin-max-tier", "read"], TIER),
        }[name]
        done = call(driver, f, "none", extra=flags)
        if mutant:
            successful(done, f)
        else:
            assert (done.returncode, done.stdout, done.stderr) == (2, b"", failure), done
            assert not f.runs() and not f.pids() and f.no_scratch()


DRIVER_MUTANTS = (
    ("deny", "odin/noderun/plugin.odin", "if bin == executable {return .Plugin_Denied}",
     "if false && bin == executable {return .Plugin_Denied}"),
    ("allow", "odin/noderun/plugin.odin", "if !allowed {return .Plugin_Denied}",
     "if false && !allowed {return .Plugin_Denied}"),
    ("tier", "odin/noderun/plugin.odin", "if .Max_Tier in req.present &&",
     "if false && .Max_Tier in req.present &&"),
    ("milliseconds", "odin/noderun/plugin.odin", "limit = min(base, in_.timeout_ms)",
     "limit = min(base, ((in_.timeout_ms - 1) / 1000 + 1) * 1000)"),
    ("trust", "odin/runhost/standalone_plugin_darwin.odin", " && fresh.trust == target.target.trust", ""),
)

BINDING_MUTANTS = (
    ("worker-grant", "ok && seal == binding && seal == expected", "ok && seal == expected",
     b"different standalone worker binding accepted"),
    ("receipt-seal", "decoded && seen == expected && !ambiguous", "decoded && !ambiguous",
     b"stale standalone plugin seal accepted"),
)


CLEAN_CASES = ("deny", "allow", "tier", "milliseconds", "trust")
BINDING_SOURCE = "odin/runhost/standalone_plugin_darwin.odin"


def verify_controls(binary, scratch):
    """Run the driver and binding tests against the staged checkout."""
    faults = fault_controls.wanted("verify:single-node-execution", [
        *((name, file, old) for name, file, old, _ in DRIVER_MUTANTS),
        *((name, BINDING_SOURCE, old) for name, old, _, _ in BINDING_MUTANTS),
    ])
    from importlib.util import module_from_spec, spec_from_file_location

    spec = spec_from_file_location("command_mutations", ROOT / "tests/command_steps/mutations.py")
    commands = module_from_spec(spec)
    spec.loader.exec_module(commands)
    tree = commands.stage(scratch, "source")
    shutil.copytree(HERE / "driver", tree / "tests/node_policy/driver")
    clean = scratch / "control"
    build_driver(tree, clean, scratch / "control.log")
    for name in CLEAN_CASES:
        run_control(binary, clean, scratch / "clean", name, False)
    for name, path, original, changed in DRIVER_MUTANTS if faults else ():
        source = tree / path
        text = source.read_text()
        assert text.count(original) == 1, (name, path)
        source.write_text(text.replace(original, changed))
        try:
            driver = scratch / f"mutant-{name}"
            build_driver(tree, driver, scratch / f"mutant-{name}.log")
            run_control(binary, driver, scratch / "mutants", name, True)
        finally:
            source.write_text(text)
        print(f"node policy control detected {name}", flush=True)

    binding_path = tree / "odin/runhost/standalone_plugin_darwin.odin"
    run_policy_unit(tree, scratch, "clean-binding")
    if faults:
        binding_controls(binding_path, tree, scratch)


def binding_controls(path, tree, scratch):
    source = path.read_text()
    for name, needle, replacement, diagnostic in BINDING_MUTANTS:
        assert source.count(needle) == 1, (name, path)
        path.write_text(source.replace(needle, replacement))
        try:
            run_policy_unit(tree, scratch, f"mutant-{name}", diagnostic)
        finally:
            path.write_text(source)
        print(f"node policy control detected {name}", flush=True)


def run_policy_unit(source, scratch, name, diagnostic=None):
    log = scratch / f"{name}.log"
    binary = scratch / name
    result = subprocess.run(
        ["odin", "test", "odin/runhost", check_modes.tool(),
         "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
         "-define:ODIN_TEST_NAMES=runhost.standalone_plugin_owner_and_receipt", f"-out:{binary}"],
        capture_output=True, cwd=source, stdin=subprocess.DEVNULL, timeout=180,
    )
    output = result.stdout + result.stderr
    log.write_bytes(output + f"\nexit {result.returncode}\n".encode())
    assert result.returncode == (1 if diagnostic else 0), (log, output)
    assert b"Finished 1 test" in output, (log, output)
    if diagnostic:
        assert diagnostic in output, (log, output)
