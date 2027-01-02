"""Independent Flowplan integration checks. Run from the pinned mise environment.

scripts/migration/verify.py owns the proof audit, production package tests,
random Raven replay and source snapshot. These checks additionally exercise
the named witnesses, external consumer, local driver and isolated mutations.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from odin_paths import build_dir
sys.path.insert(0, str(Path(__file__).resolve().parent / "tests"))
from boundaries import CONSUMER_SYSTEM, linked
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

PKG = Path("odin/flowplan")
MODEL = PKG / "model.qnt"
SEED = 12345
REQUIRED = {"malformed_run", "untaken_run", "reversed_run", "wave_run"}


def verify(work):
    def run(name, *args):
        log = work / (name + ".log")
        result = subprocess.run(args, text=True, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, cwd=ROOT)
        log.write_text(f"{args!r}\nexit={result.returncode}\n" + result.stdout)
        print(name, "exit", result.returncode, log, flush=True)
        if result.returncode or "canary" in result.stdout:
            raise ValueError(f"{name} failed or disclosed fixture data")
        return result.stdout

    run("revision", "git", "rev-parse", "HEAD")
    run("boundaries", sys.executable, "-B", PKG / "tests/boundaries.py")
    closure = run("consumer-deps", sys.executable, "-B",
                  ".agents/skills/odin-package-design/scripts/deps.py", PKG / "consumer")
    if "odin/flowrun" not in closure.splitlines():
        raise ValueError("consumer no longer exercises the independent runner")

    directed = work / "directed"
    directed.mkdir()
    run("witnesses", "quint", "test", MODEL, "--match", "_run$", "--backend", "rust",
        f"--seed={SEED}", "--out-itf", directed / "{test}.itf.json")
    traces = sorted(directed.glob("*.itf.json"))
    names = {p.name.removesuffix(".itf.json") for p in traces}
    declared = set(re.findall(r"^\s*run\s+(\w+_run)\s*=", MODEL.read_text(), re.M))
    if not REQUIRED <= names or names != declared:
        raise ValueError(f"witness inventory mismatch {names} vs {declared}")
    for path in traces:
        trace = json.loads(path.read_text())
        meta = trace["#meta"]
        if (meta["source"] != str(MODEL) or meta["status"] != "ok"
                or len(trace["states"]) < 2 or trace["states"][0]["op"] != "init"):
            raise ValueError(f"invalid witness {path}")

    for mode in check_modes.select(("none", "speed")):
        flags = ["-vet", "-o:" + mode]
        output = run("package-" + mode, "odin", "test", PKG, *flags,
                     "-define:ODIN_TEST_TRACK_MEMORY=true", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                     "-out:" + str(work / ("package-" + mode)))
        if not re.search(r"Finished [1-9]\d* tests in .*All tests were successful\.", output):
            raise ValueError("missing package tests")
        output = run("local-" + mode, "odin", "test", PKG / "local", *flags,
                     "-define:ODIN_TEST_TRACK_MEMORY=true", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                     "-out:" + str(work / ("local-" + mode)))
        if not re.search(r"Finished [1-9]\d* tests in .*All tests were successful\.", output):
            raise ValueError("missing local execution tests")
        for target in ("replay", "consumer"):
            binary = work / (target + "-" + mode)
            run("build-" + binary.name, "odin", "build", PKG / target, *flags,
                "-out:" + str(binary))
            linked(run("links-" + binary.name, "otool", "-L", binary),
                   CONSUMER_SYSTEM if target == "consumer" else frozenset())
            if target == "replay":
                output = run(binary.name, binary, *traces)
                expected = f"Replayed {len(traces)} traces (flowplan) leaks=0 bad_frees=0"
            else:
                output = run(binary.name, binary)
                expected = ("runner comparisons including finite issue boundaries, expanded inspection, agent, wave, extension and rejection families passed\n"
                            "consumer memory: leaks=0 bad_frees=0")
            lines = output.strip().splitlines()
            if target == "consumer":
                counts_ok = len(lines) >= 3 and re.fullmatch(
                    r"runner comparisons passed: inspect=\d+ pure=\d+ agent=\d+ wave=\d+ "
                    r"reject=\d+ ext=\d+ preflight=\d+ conc=\d+", lines[-3])
                if lines[-2:] != expected.splitlines() or not counts_ok:
                    raise ValueError(f"unexpected {binary.name} evidence")
            elif output.strip() != expected:
                raise ValueError(f"unexpected {binary.name} evidence")
    run("mutations", sys.executable, "-B", PKG / "tests/replay_controls.py", directed)


if __name__ == "__main__":
    os.chdir(ROOT)
    with tempfile.TemporaryDirectory(dir=build_dir(ROOT), prefix="run.") as scratch:
        os.environ.update(TMPDIR=scratch, TMP=scratch, TEMP=scratch)
        verify(Path(tempfile.mkdtemp(dir=ROOT / ".raven", prefix="flowplan-check.")))
