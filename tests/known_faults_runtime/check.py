#!/usr/bin/env python3
"""The repaired focused cases of the runtime known failures (docs/migration/noko-faults-runtime.md).

Run through `.raven/raven builds run -- python -B tests/known_faults_runtime/check.py`
so RAVEN_RUN_DIR names private scratch. It repeats none of the eight big tasks
and never builds `noko`: it runs the noko command of build:noko-check.

Independent chains run with at most three workers. A failed step is recorded and
the others still run. Every step prints its exit status and log path. A step that
reaches its time limit failed, and so never counts as a rejected mutant.
"""
import atexit
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "tests" / "graphql_work_control"))
from noko_simulation import run_dir  # noqa: E402
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import refusal  # noqa: E402
sys.path.insert(0, str(ROOT / "tests"))
import transcripts  # noqa: E402

WORKERS = 3
LIMIT = 1800
ATTR = "-custom-attribute:raven_checked,raven_wrap"
GATES = ["-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
FAILURES = []
LOCK = threading.Lock()

N1 = "independent_sources_do_not_block_or_move_each_other"
ALIAS_RETRY = "duplicate_and_alias_retries_resolve_across_reopen_and_after_ack"
N2 = "cancellation_closes_without_a_reply"
N3_TEXT = "the server left the client waiting"
N4 = ["repository_grammar_selects_local_defaults_from_one_slug",
      "local_commands_succeed_on_a_private_store_without_leaks"]
N5 = ["cuts_before_the_rename_keep_the_old_head", "cuts_after_the_rename_are_unknown_and_never_replayed",
      "unresolved_ambiguity_blocks_the_handle"]
N6 = "work_control_refused_documents_perform_no_dispatch"
HOOKINTAKE_TESTS = 23

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)


def private_run_dir():
    """Create a private 0700 run directory under the AGENTS build path.

    Same derivation as tests/hook_intake/check.py: stores need private ancestors.
    Only the returned directory is removed at exit.
    """
    user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                              stdin=subprocess.DEVNULL, timeout=LIMIT).stdout.decode().strip()
    env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
    root = subprocess.run(["python3", "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env, cwd=ROOT,
                          stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=LIMIT).stdout.decode().strip()
    path = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
    os.chmod(path, 0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


RUN = run_dir(ROOT) / "known-faults-runtime"
RUN.mkdir()
PRIVATE = private_run_dir()
CHILD_ENV = dict(os.environ, TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))


def require(cond, what):
    if not cond:
        with LOCK:
            FAILURES.append(what)
            print(f"FAIL {what}", flush=True)
    return cond


def run(label, cmd, control=False):
    """One command to its end. Returns (exit status or None after the limit, output)."""
    log = RUN / f"{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    with open(log, "wb") as out:
        out.write(b"$ " + " ".join(cmd).encode() + b"\n")
        out.flush()
        try:
            code = subprocess.run(cmd, cwd=ROOT, stdout=out, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                  timeout=LIMIT, env=CHILD_ENV).returncode
        except subprocess.TimeoutExpired:
            code = None
    with open(log, "ab") as out:
        out.write(f"\n[exit {code}]\n".encode())
    with LOCK:
        print(f"{'ran ' if code is not None else 'TIME'} {label}: exit {code} in "
              f"{time.monotonic() - started:.1f}s log: {log}", flush=True)
    require(code is not None, f"{label}: reached the limit of {LIMIT}s, log {log}")
    if not control:
        require(code == 0, f"{label}: exit {code}, log {log}")
    return code, log.read_text("utf-8", "replace")


def odin_test(label, package, names, *flags, control=False):
    selection = [f"-define:ODIN_TEST_NAMES={','.join(names)}"] if names else []
    return run(label, ["odin", "test", package, "-vet", ATTR, *flags, *GATES, *selection, f"-out:{RUN / label}.bin"],
               control=control)


def passes(label, want, package, names, *flags):
    """Exactly `want` finished tests, all successful, and no memory complaint."""
    code, text = odin_test(label, package, names, *flags)
    require(transcripts.unit_verdict(code, text, want), f"{label}: expected exactly {want} successful tests")
    for word in ("leaked", "bad free", "Memory Leak"):
        require(word not in text, f"{label}: output reports {word!r}")


def rejects(label, package, names, failed, needles, *flags):
    """A mutant build compiles, runs and fails in the named tests."""
    code, text = odin_test(label, package, names, check_modes.tool(), *flags, control=True)
    require(transcripts.unit_verdict(code, text, len(names), failed),
            f"{label}: expected exactly these test failures: {failed}")
    for word in ("leaked", "bad free", "Memory Leak"):
        require(word not in text, f"{label}: output reports {word!r}")
    for needle in needles:
        require(needle in text, f"{label}: the output does not name {needle!r}")


# ---------------------------------------------------------------- the steps

def oracle():
    """The refusal oracle of the work control check, with expectations written here."""
    logged = ('{"data":null,"errors":[{"message":"Resolver failed","path":["workHandover"],'
              '"extensions":{"code":"RESOLVER"}}]}')
    slots = {"storeVersion": "1", "revision": "1", "generation": "1", "attempt": "1", "phase": "active", "entry": "0"}
    error = {"message": "Resolver failed", "extensions": {"code": "RESOLVER"}}
    bad_request = {"message": "Malformed request", "extensions": {"code": "BAD_REQUEST"}}

    def body(**members):
        return json.dumps(members)

    accepted = [logged, logged.replace('"path":["workHandover"],', ""), body(errors=[bad_request])]
    refused = [
        body(data={"workHandover": slots}),
        body(data={"workHandover": slots}, errors=[error]),
        body(data={"workHandover": None}, errors=[error]),
        body(data={"x": slots}, errors=[error]),
        body(data=None, errors=[error, error]),
        body(data=None, errors=[{"message": "Resolver failed", "extensions": {"code": "NOT_A_CODE"}}]),
        body(data=None, errors=[{"message": "Malformed request", "extensions": {"code": "RESOLVER"}}]),
        body(data=None, errors=[{"message": "Resolver failed storeVersion", "extensions": {"code": "RESOLVER"}}]),
        body(data=None, errors=[dict(error, path=["workHandover", "entry"])]),
        body(data=None, errors=[dict(bad_request, path=["workHandover"])]),
        body(data=None),
    ]
    for text in accepted:
        require(refusal.problem(text) is None, f"oracle: refused an acceptable body {text}: {refusal.problem(text)}")
    for text in refused:
        require(refusal.problem(text) is not None, f"oracle: accepted {text}")
    with LOCK:
        print(f"ran  oracle: {len(accepted)} accepted and {len(refused)} refused cases", flush=True)


def eventstore(faults):
    names = [f"eventstore.{N1}", f"eventstore.{ALIAS_RETRY}"]
    for mode in check_modes.select(("none", "speed")):
        store = PRIVATE / f"store-{mode}"
        store.mkdir(mode=0o700)
        os.chmod(store, 0o700)
        passes(f"eventstore-{mode}", 2, "odin/eventstore", names, f"-o:{mode}", f"-define:EVENTSTORE_TEST_ROOT={store}")
    if faults:
        store = PRIVATE / "store-control"
        store.mkdir(mode=0o700)
        os.chmod(store, 0o700)
        rejects("eventstore-control", "odin/eventstore", [f"eventstore.{N1}"], [N1], [N1],
                f"-define:EVENTSTORE_TEST_ROOT={store}", "-define:EVENTSTORE_HOOK_MUTANT=relay_any_source")


def hookintake(faults):
    for mode in check_modes.select(("none", "speed")):
        passes(f"hookintake-{mode}", HOOKINTAKE_TESTS, "odin/hookintake", None, f"-o:{mode}")
    if faults:
        rejects("hookintake-control", "odin/hookintake", [f"hookintake.{N2}"], [N2], [N2, N3_TEXT],
                "-define:HOOKINTAKE_MUTANT=keep_listener")


def topiccli(faults):
    names = [f"topiccli.{n}" for n in N4]
    for mode in check_modes.select(("none", "speed")):
        passes(f"topiccli-{mode}", len(names), "odin/topiccli", names, f"-o:{mode}")
    if faults:
        rejects("topiccli-control", "odin/topiccli", names, N4, N4, "-define:TOPICCLI_MUTANT=local_list_unbound")


def connector_faults():
    for mode in check_modes.select(("none", "speed")):
        passes(f"connector-faults-{mode}", len(N5), "odin/connectors/host", [f"connector_host.{n}" for n in N5],
               f"-o:{mode}", "-define:HOST_FAULTS=true")


def work_control_native():
    for mode in check_modes.select(("none", "speed")):
        passes(f"work-control-native-{mode}", 1, "odin/cmd/noko", [f"main.{N6}"], f"-o:{mode}",
               "-vet-packages:main,workcontrol")


def work_control():
    signer = RUN / "signer"
    code, _ = run("signer", ["odin", "build", "tests/workhandover/processes/signer", "-vet", check_modes.tool(),
                             f"-out:{signer}"])
    if code != 0:
        return
    code, text = run("work-control", ["python", "-B", "tests/graphql_work_control/check.py", "--refusals", signer,
                                      check_modes.noko()])
    m = re.search(r"checked (\d+) assertions", text)
    require(code == 0 and "graphql work control acceptance ok" in text and m is not None and int(m.group(1)) >= 150,
            "work-control: the refusal acceptance did not finish with at least 150 assertions")


def loop_views():
    pair = RUN / "loop"
    pair.mkdir()
    built = True
    for label, source, packages in (("producer", "tests/graphql_loop_views/producer", "main,loopfixture"),
                                    ("reader-probe", "tests/graphql_loop_views/reader_probe", "main")):
        name = label.replace("-", "_")
        code, _ = run(label, ["odin", "build", source, "-vet", f"-vet-packages:{packages}", check_modes.tool(),
                              f"-out:{pair / name}"])
        built = built and code == 0
    if built:
        run("loop-views", ["python", "-B", "tests/graphql_loop_views/check.py", "--findings", pair / "producer",
                           check_modes.noko()])


def hook_process():
    code, text = run("hook-process", ["python", "-B", "tests/hook_intake/process/check.py", "--debug",
                                      check_modes.noko(), "--only", "queued-peer", "--only", "cancellation"])
    require(code == 0 and re.search(r"^2 case runs,", text, flags=re.M) is not None and "SKIP" not in text,
            "hook-process: expected exactly two case runs and no skip")


def topic_list():
    """The general and empty home journeys of the topic CLI check against the real noko."""
    spec = importlib.util.spec_from_file_location("topic_cli_check", ROOT / "tests" / "topic_policy" / "cli_check.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    scratch = PRIVATE / "topic-list"
    scratch.mkdir(mode=0o700)
    os.chmod(scratch, 0o700)
    module.NOKO, module.SCRATCH = check_modes.noko(), Path(os.path.realpath(scratch))
    try:
        module.general_and_empty_homes()
    except (AssertionError, OSError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
        require(False, f"topic-list: {error!r}")
        return
    with LOCK:
        print("ran  topic-list: general and empty homes", flush=True)


def guarded(step):
    try:
        step()
    except Exception as error:  # a broken step fails the gate and the others still run
        require(False, f"{step.__name__}: {error!r}")


def main():
    faults = fault_controls.wanted("verify:known-faults-runtime", [
        *fault_controls.defines("EVENTSTORE_HOOK_MUTANT", ("relay_any_source",), "odin/eventstore"),
        *fault_controls.defines("HOOKINTAKE_MUTANT", ("keep_listener",), "odin/hookintake"),
        *fault_controls.defines("TOPICCLI_MUTANT", ("local_list_unbound",), "odin/topiccli"),
    ])
    transcripts.unit_controls(require)
    check_modes.release()  # refuses a bad ODIN_CHECK_RELEASE before anything runs
    require(check_modes.noko().is_file(), f"missing {check_modes.noko()}")
    steps = [oracle, lambda: eventstore(faults), lambda: hookintake(faults), lambda: topiccli(faults), connector_faults, work_control_native, work_control,
             loop_views, hook_process, topic_list]
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        list(pool.map(guarded, steps))
    if FAILURES:
        print("\nFAILED:", *FAILURES, sep="\n  ")
        sys.exit(1)
    print("known faults runtime checks ok")


if __name__ == "__main__":
    main()
