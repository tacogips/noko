"""Run the focused package checks with isolated HOME and terminal evidence."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
from test_completion import problem

VET = ["-vet-shadowing", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access"]


def main():
    output, odin_root = map(Path, sys.argv[1:])
    packages = (
        ("flowplan", "flowplan.native_compiler_closed_and_opt_in,flowplan.native_compile_allocation_failures_are_atomic"),
        ("runhost", "runhost.native_selectors_and_resume_are_exact,runhost.native_binding_uses_only_the_catalog_reader,runhost.native_stop_reaches_the_owned_worker_before_join,runhost.native_catalog_requires_an_adapter_and_stays_local"),
        ("connectors/publicworkflow", "publicworkflow.fixed_wire_and_candidate_destinations,publicworkflow.provider_decoders_and_output_bounds"),
    )
    for package, names in packages:
        stem = package.split("/")[-1]
        vet = f"-vet-packages:{stem},flowplan,flowrun,runhost,connector_web,connector_transport" if stem == "runhost" else f"-vet-packages:{stem}"
        result = run(["odin", "check", str(ROOT / "odin" / package), "-no-entry-point", vet, *VET],
                     output / f"{stem}-vet.log", odin_root)
        if result:
            return result
        argv = ["odin", "test", str(ROOT / "odin" / package), check_modes.tool(), "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_NAMES=" + names]
        for sanitizer in (("", "address", "thread") if stem in {"publicworkflow", "runhost"} else ("",)):
            label = stem + ("-" + sanitizer if sanitizer else "")
            mode = ["-sanitize:" + sanitizer] if sanitizer else []
            log = output / (label + ".log")
            result = run([*argv, *mode, "-out:" + str(output / label)], log, odin_root,
                         ASAN_OPTIONS="detect_stack_use_after_return=1")
            if result:
                return result
            verdict = problem(log.read_text(errors="replace"), len(names.split(",")), result)
            if verdict:
                print(f"{log}: {verdict}", flush=True)
                return 1
    return 0


def run(argv, log, odin_root, **extra):
    with tempfile.TemporaryDirectory(prefix="run.", dir=odin_root) as scratch:
        (Path(scratch) / ".raven").mkdir(mode=0o700)
        with log.open("w") as evidence:
            evidence.write("command: " + repr(argv) + "\n")
            evidence.flush()
            try:
                result = subprocess.run(argv, cwd=scratch, timeout=180, stdout=evidence, stderr=subprocess.STDOUT,
                                        env={**os.environ, **dict.fromkeys(("HOME", "TMPDIR", "TMP", "TEMP"), scratch), **extra})
                status = result.returncode
            except subprocess.TimeoutExpired:
                evidence.write("timed out before a terminal test report\n")
                status = 124
            evidence.write(f"exit={status}\n")
        print(f"{log} exit={status}", flush=True)
        if status:
            print(log.read_text(), flush=True)
        return status


if __name__ == "__main__":
    raise SystemExit(main())
