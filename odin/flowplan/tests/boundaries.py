"""Audit the compiler closure and the linkage of the production replay executable."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[3]
DEPS = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
CORE = "odin/flowplan"
REPLAY = CORE + "/replay"
RAVEN = "vendor/raven/quint-odin"
ACCESS = "odin/agentaccess"
VALUES = "odin/launchvalues"
DATASTEP = "odin/datastep"
STATESTEP, CACHEPOLICY = "odin/statestep", "odin/cachepolicy"
STDOUTPROJECTION = "odin/stdoutprojection"
FORBID = ("odin/flowrun", "odin/flowgraph", "odin/adapter", "vendor/miko")
SYSTEM = {"/usr/lib/libSystem.B.dylib",
          "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation"}
# The consumer compares against the independent workflow runner, whose import
# closure also links CoreFoundation (it does so on the base commit 685771e).
# Only that binary may; the compiler and replay closures may not.
CONSUMER_SYSTEM = {"/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation"}


def linked(output, extra=frozenset()):
    lines = output.splitlines()
    if not lines or not lines[0].endswith(":"):
        raise ValueError("missing otool header")
    names = set()
    for row in lines[1:]:
        path, sep, _ = row.strip().partition(" (compatibility version ")
        if not sep or (path not in SYSTEM and path not in extra):
            raise ValueError(f"unexpected linked dependency {row}")
        names.add(path)
    if "/usr/lib/libSystem.B.dylib" not in names:
        raise ValueError("missing system library")
    return names


def verify():
    sys.path.insert(0, str(ROOT / "scripts"))
    from odin_paths import build_dir
    evidence = Path(tempfile.mkdtemp(dir=ROOT / ".raven", prefix="flowplan-boundaries."))
    print("Evidence", evidence, flush=True)
    with tempfile.TemporaryDirectory(dir=build_dir(ROOT), prefix="run.") as scratch:
        # deps.py writes its own temporary object through tempfile.
        def command(name, *args):
            result = subprocess.run(args, cwd=ROOT, capture_output=True, text=True, timeout=240,
                                    env=dict(os.environ, TMPDIR=scratch, TMP=scratch, TEMP=scratch))
            (evidence / (name + ".log")).write_text(
                f"{args!r}\nexit={result.returncode}\n" + result.stdout + result.stderr)
            if result.returncode:
                raise ValueError(f"{name} failed, see {evidence}")
            return result.stdout
        command("revision", "git", "rev-parse", "HEAD")
        command("pins", "git", "submodule", "status", "--recursive")
        flags = [arg for path in FORBID for arg in ("--forbid", path)]
        compiler = {CORE, ACCESS, DATASTEP, STATESTEP, CACHEPOLICY, STDOUTPROJECTION, VALUES}
        for label, entry, expected in (("stdoutprojection", STDOUTPROJECTION, {STDOUTPROJECTION}),
                                       ("compiler", CORE, compiler),
                                       ("replay", REPLAY, compiler | {REPLAY, RAVEN})):
            observed = command(label, sys.executable, "-B", DEPS, entry, *flags)
            if set(observed.splitlines()) != expected:
                raise ValueError(f"{label} source boundary changed: {observed}")
        binary = evidence / "runner"
        command("build", "odin", "build", REPLAY, "-vet", *check_modes.plain(), "-out:" + str(binary))
        libs = linked(command("links", "otool", "-L", binary))
        print("Compiler and replay source closures verified. Linked libraries", sorted(libs))


if __name__ == "__main__":
    verify()
