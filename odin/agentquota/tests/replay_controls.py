"""Replay isolated production mutations against small Quint trace prefixes."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import sys
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

TESTS = Path(__file__).resolve().parent
PACKAGE = TESTS.parent
ROOT = PACKAGE.parents[1]
CLEAN = ("route", "expiry", "stale")
CASES = {
    "route": ("decode_gemini.odin", "s := Snapshot{key = key",
              "wrong := key; wrong.route = .Gemini; s := Snapshot{key = wrong",
              3, "field visible:", "invalid snapshot"),
    "expiry": ("settlement.odin", "now >= slot.grant.expiry_ms", "now > slot.grant.expiry_ms",
               3, "field decision: expected Expired_Grant actual Missing", ""),
    "stale": ("settlement.odin", "if code == .Superseded { return Outcome",
              "if code == .Superseded { r.phase = .Terminal; return Outcome",
              4, "field phase: expected Pending actual Terminal", ""),
}


def main():
    faults = fault_controls.wanted("test:agentquota", [
        (name, PACKAGE / file, old) for name, (file, old, *_) in CASES.items()
    ])
    dest = Path(tempfile.mkdtemp(dir=ROOT / ".raven", prefix="quota-controls."))
    print(dest, flush=True)
    work = dest / "odin/agentquota"
    shutil.copytree(PACKAGE, work)
    (dest / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    binary = dest / "runner"

    def run(name, *args, status=0):
        result = subprocess.run(args, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                text=True, timeout=300)
        (dest / (name + ".log")).write_text(result.stdout)
        if result.returncode != status:
            raise ValueError(f"{name} exit {result.returncode}: {result.stdout[-800:]}")
        return result.stdout

    def build(name):
        run(name + "-build", "odin", "build", work / "replay", "-vet", *check_modes.plain(), f"-out:{binary}")

    traces = [TESTS / f"{case}.itf.json" for case in CLEAN]
    build("clean")
    run("clean", binary, *traces)
    for name, (file, old, new, step, marker, detail) in CASES.items() if faults else ():
        target = work / file
        original = target.read_text()
        if original.count(old) != 1:
            raise ValueError(f"{name} mutation anchor changed")
        try:
            target.write_text(original.replace(old, new))
            build(name + "-mutated")
            output = run(name + "-mutated", binary, TESTS / f"{name}.itf.json", status=1)
            if (f"step {step} action finish kind STATE_MISMATCH" not in output
                    or marker not in output or detail not in output):
                raise ValueError(f"unexpected {name} mismatch: {output[-800:]}")
        finally:
            target.write_text(original)
        build(name + "-restored")
        run(name + "-restored", binary, *traces)
        print(f"{name} control passed", flush=True)


if __name__ == "__main__":
    main()
