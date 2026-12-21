"""Consumer seam checks for the durable review packages.

    python -B odin/planhost/tests/review_persist_deps.py

Run from the repository root with odin on PATH. Positive checks name the
imports each package must keep and must not gain. Negative checks run the same
helper with a rule that the source closure breaks and require the exact
failure. Two external probes compile against the public surface and are
refused on private names. Scratch lives under .raven and is removed on exit.
"""
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
DEPS = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"

PRODUCTION_FORBID = ["--forbid", "odin/cmd", "--forbid", "vendor/raven"]
POSITIVE = [
    # State uses flowrun and the pure kernel and nothing above it.
    ["odin/runstate", "--require", "odin/flowrun", "--require", "odin/reviewpersist",
     "--forbid", "odin/runstore", "--forbid", "odin/runhost", "--forbid", "odin/planhost",
     "--forbid", "odin/planhost/cli", *PRODUCTION_FORBID],
    # The store reaches state and the kernel and never the host or the CLI.
    ["odin/runstore", "--require", "odin/runstate", "--require", "odin/reviewpersist",
     "--forbid", "odin/runhost", "--forbid", "odin/planhost", *PRODUCTION_FORBID],
    # The host reaches the store and never the CLI that borrows it.
    ["odin/runhost", "--require", "odin/runstore", "--require", "odin/runstate",
     "--require", "odin/reviewpersist", "--forbid", "odin/planhost", "--forbid", "odin/planhost/cli",
     *PRODUCTION_FORBID],
    # The CLI is the only package that joins the host and the planhost adapter.
    ["odin/planhost/cli", "--require", "odin/runhost", "--require", "odin/reviewpersist",
     "--require", "odin/planhost", "--require", "odin/flowrun", "--forbid", "odin/cmd"],
    # The process harness is test only and reaches the CLI route.
    ["odin/planhost/tests/persist", "--require", "odin/planhost/cli", "--require", "odin/runhost",
     "--require", "odin/reviewpersist"],
    # The shipped binary reaches the host and never the harness.
    ["odin/cmd/noko", "--require", "odin/planhost/cli", "--require", "odin/runhost",
     "--forbid", "odin/planhost/tests/persist"],
]

# Each rule is broken on purpose. The helper must fail and name the rule.
NEGATIVE = [
    (["odin/planhost/cli", "--forbid", "odin/reviewpersist"], "forbidden odin/reviewpersist"),
    (["odin/planhost/cli", "--forbid", "odin/runhost"], "forbidden odin/runhost"),
    (["odin/runhost", "--require", "odin/planhost/cli"], "missing odin/planhost/cli"),
    (["odin/runstate", "--require", "odin/runhost"], "missing odin/runhost"),
    (["odin/reviewpersist", "--require", "odin/runstate"], "missing odin/runstate"),
    (["odin/cmd/noko", "--require", "odin/planhost/tests/persist"], "missing odin/planhost/tests/persist"),
]

PUBLIC_RUNHOST = ["Review_Request", "Review_Hooks", "Review_Driver", "Review_Job", "Review_Completion",
                  "Review_Result", "Report", "review_execute", "review_native_platform",
                  "review_write_error", "root_spelling_ok", "canonical_run_id"]
PRIVATE_RUNHOST = ["Review_Host", "review_dispatch", "review_drive", "review_settle_job", "review_success",
                   "review_guard_tree", "review_commit", "review_advance", "review_request_valid",
                   "review_plan_ok", "review_input", "review_stage", "review_terminal"]
PUBLIC_KERNEL = ["parse_contract", "contract_destroy", "contract_cause", "canonical_set", "Finding",
                 "Severity", "MAX_FINDINGS", "Contract"]
PRIVATE_KERNEL = ["free_commands", "free_pins", "hex_val", "get32", "hash_u32", "text_ok"]


def helper(args):
    return subprocess.run([sys.executable, "-B", str(DEPS), *args], cwd=ROOT, capture_output=True, text=True)


IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
PURE_PLANHOST = "odin/planhost"
# Leaf names that mark a harness, CLI or production binary package.
LEAKS = {"cli", "cmd", "tests", "replay", "proofs"}


def closure(done):
    """Repository directories the helper printed for the source closure."""
    return [line for line in done.stdout.splitlines() if line.startswith(("odin/", "vendor/"))]


def planhost_leaks(dirs, allow_pure):
    """Directories in the closure that reach planhost beyond the allowed pure package."""
    found = []
    for d in dirs:
        if d == PURE_PLANHOST:
            if not allow_pure:
                found.append(d)
        elif d.startswith(PURE_PLANHOST + "/"):
            found.append(d)
    return found


# Vendored packages that the legacy flowrun plan view already reaches through
# pure planhost. The list is exact. Any other vendored directory is refused.
LEGACY_VENDOR = {"vendor/miko/acp", "vendor/miko/agent", "vendor/miko/claude", "vendor/miko/codex",
                 "vendor/miko/cursor", "vendor/miko/pi_rpc", "vendor/miko/process", "vendor/miko/wire"}


def unrecognized(dirs):
    """Closure directories that are harness, CLI, binary or unlisted vendored code."""
    return [d for d in dirs
            if (d.startswith("vendor/") and d not in LEGACY_VENDOR) or d.startswith("odin/cmd")
            or (d.startswith("odin/") and LEAKS & set(Path(d).parts[1:]))]


def direct_imports(package):
    """Direct import paths of every source file in one package directory."""
    found = []
    for path in sorted((ROOT / package).glob("*.odin")):
        found += [(str(path.relative_to(ROOT)), m) for m in IMPORT.findall(path.read_text())]
    return found


def direct_planhost(package):
    return [item for item in direct_imports(package) if "planhost" in item[1] or "/cmd" in item[1]]


# The one reviewed direct dependency: runhost admission uses pure planhost.
ADMISSION = ("odin/runhost/admit.odin", "../planhost")


def unreviewed_planhost(package, items):
    """Planhost or cmd imports of a package beyond the reviewed admission import."""
    return [item for item in items
            if not (package == "odin/runhost" and item == ADMISSION)]


# The three lower packages reach pure planhost transitively through the legacy
# flowrun plan view. Only that pure package is allowed. Direct imports of any
# planhost path are refused for each package on its own.
LOWER = ["odin/runstate", "odin/runstore", "odin/runhost"]


def lower_closure(package, done):
    assert done.returncode == 0, (package, done.stdout, done.stderr)
    dirs = closure(done)
    assert package in dirs, (package, dirs)
    assert planhost_leaks(dirs, True) == [], (package, planhost_leaks(dirs, True))
    assert unrecognized(dirs) == [], (package, unrecognized(dirs))
    return dirs


def positive():
    for args in POSITIVE:
        if args[0] in LOWER:
            # The helper cannot forbid planhost without also forbidding the pure
            # package, so the planhost rules are replaced by the closure checks.
            kept, skip = [], False
            for i, a in enumerate(args):
                if skip:
                    skip = False
                elif a == "--forbid" and args[i + 1].startswith("odin/planhost"):
                    skip = True
                else:
                    kept.append(a)
            lower_closure(args[0], helper(kept))
        else:
            done = helper(args)
            assert done.returncode == 0, (args, done.stdout, done.stderr)
    for package in LOWER:
        found = direct_planhost(package)
        assert unreviewed_planhost(package, found) == [], (package, found)
    # Runhost must carry exactly the reviewed pure admission import.
    assert ADMISSION in direct_planhost("odin/runhost"), "admission import missing"


def controls():
    """Deleting a guard must fail. Each control feeds the guard a broken input."""
    pure = ["odin/flowrun", PURE_PLANHOST, "odin/runhost"]
    assert planhost_leaks(pure, True) == []
    assert planhost_leaks(pure, False) == [PURE_PLANHOST]
    assert planhost_leaks(pure + ["odin/planhost/cli"], True) == ["odin/planhost/cli"]
    assert planhost_leaks(pure + ["odin/planhost/tests/persist"], True) == ["odin/planhost/tests/persist"]
    assert planhost_leaks(pure + ["odin/planhost/replay"], True) == ["odin/planhost/replay"]
    assert unrecognized(pure) == []
    assert unrecognized(pure + sorted(LEGACY_VENDOR)) == []
    for bad in ("odin/cmd/noko", "vendor/raven/cli", "vendor/miko/other", "vendor/other/x", "odin/runstate/tests", "odin/planhost/cli", "odin/runstate/replay"):
        assert unrecognized(pure + [bad]) == [bad], bad
    # A direct import scan sees a planhost import in a planted source.
    with tempfile.TemporaryDirectory(dir=ROOT / ".raven", prefix="review-persist-ctl.") as td:
        plant = Path(td)
        (plant / "a.odin").write_text('package x\nimport ph "../planhost"\nimport "../planhost/cli"\n')
        found = [m for m in IMPORT.findall((plant / "a.odin").read_text()) if "planhost" in m]
        assert found == ["../planhost", "../planhost/cli"], found
    # The admission import is accepted only in runhost and only exactly.
    assert unreviewed_planhost("odin/runhost", [ADMISSION]) == []
    for extra in (("odin/runhost/admit.odin", "../planhost/cli"), ("odin/runhost/other.odin", "../planhost"),
                  ("odin/runhost/admit.odin", "../planhost/tests/persist"), ("odin/runhost/admit.odin", "../cmd/noko")):
        assert unreviewed_planhost("odin/runhost", [ADMISSION, extra]) == [extra], extra
    for package in ("odin/runstate", "odin/runstore"):
        assert unreviewed_planhost(package, [ADMISSION]) == [ADMISSION], package
    # The closure parser refuses a failed helper run.
    broken = subprocess.CompletedProcess([], 1, "odin/runhost\n", "")
    try:
        lower_closure("odin/runhost", broken)
    except AssertionError:
        pass
    else:
        raise AssertionError("failed helper run accepted")
    leaky = subprocess.CompletedProcess([], 0, "odin/runhost\nodin/planhost\nodin/planhost/cli\n", "")
    try:
        lower_closure("odin/runhost", leaky)
    except AssertionError:
        pass
    else:
        raise AssertionError("transitive cli accepted")


def negative():
    for args, line in NEGATIVE:
        done = helper(args)
        assert done.returncode == 1 and line in done.stdout.splitlines(), (args, done.returncode, done.stdout, done.stderr)


def probe(scratch, package, names, name):
    directory = scratch / name
    directory.mkdir()
    body = "".join(f"\t_ = {package}.{n}\n" for n in names)
    (directory / "main.odin").write_text(f'package main\nimport {package} "noko:{package}"\nmain :: proc() {{\n{body}}}\n')
    return subprocess.run(["odin", "check", str(directory), f"-collection:noko={ROOT / 'odin'}", "-vet",
                           f"-max-error-count:{len(names) + 1}"], cwd=ROOT, capture_output=True, text=True)


def refused(done, package, names):
    """Every hidden name is refused and no other error masks a public one."""
    text = done.stdout + done.stderr
    errors = [line for line in text.splitlines() if "Error:" in line]
    rejected = re.findall(rf" Error: '([a-zA-Z_0-9]+)' is not exported by '{package}' *$", text, re.M)
    return done.returncode != 0 and len(errors) == len(names) and sorted(rejected) == sorted(names)


def surface(scratch):
    for package, public, private in (("runhost", PUBLIC_RUNHOST, PRIVATE_RUNHOST),
                                     ("reviewpersist", PUBLIC_KERNEL, PRIVATE_KERNEL)):
        # Values and constants are taken as values. Types are declared as variables.
        values = [n for n in public if n[0].islower() or n.isupper()]
        types = [n for n in public if n not in values]
        good = probe(scratch, package, values, package + "-public")
        assert good.returncode == 0, (package, good.stdout, good.stderr)
        directory = scratch / (package + "-types")
        directory.mkdir()
        decls = "".join(f"\tv{i}: {package}.{n}\n\t_ = v{i}\n" for i, n in enumerate(types))
        (directory / "main.odin").write_text(
            f'package main\nimport {package} "noko:{package}"\nmain :: proc() {{\n{decls}}}\n')
        typed = subprocess.run(["odin", "check", str(directory), f"-collection:noko={ROOT / 'odin'}", "-vet"],
                               cwd=ROOT, capture_output=True, text=True)
        assert typed.returncode == 0, (package, typed.stdout, typed.stderr)
        bad = probe(scratch, package, private, package + "-private")
        assert refused(bad, package, private), (package, bad.stdout, bad.stderr)


def hook_names():
    """The caller supplied hooks entry is named only by the harness and its definition."""
    users = []
    for path in sorted((ROOT / "odin").rglob("*.odin")):
        if "review_persist_native" in path.read_text():
            users.append(str(path.relative_to(ROOT)))
    assert users == ["odin/planhost/cli/review_persist_darwin.odin", "odin/planhost/tests/persist/main.odin"], users
    for path in sorted((ROOT / "odin/cmd").rglob("*.odin")):
        assert "review_persist_native" not in path.read_text() and "Review_Hooks" not in path.read_text(), path


if __name__ == "__main__":
    (ROOT / ".raven").mkdir(exist_ok=True)
    positive()
    negative()
    controls()
    hook_names()
    with tempfile.TemporaryDirectory(dir=ROOT / ".raven", prefix="review-persist-deps.") as td:
        surface(Path(td))
    print(f"review-persist deps: {len(POSITIVE)} positive, {len(NEGATIVE)} negative, 2 surface probes, hook names")
