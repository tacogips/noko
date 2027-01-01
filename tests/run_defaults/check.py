"""Gate for `noko run <workflow-id>` with only HOME set
(docs/migration/noko-run-defaults.md).

Source rules, a portable type check, counted unit tests in checked and speed
modes with fatal bad memory, the negative control of the Quint model, real
debug, -o:speed and driver noko processes and five mutants that must each be
rejected in a named case. The Lean proof, the Quint check and the model run are
in the mise task.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch.
Complete logs stay under .raven. At most two jobs run at once. No network,
provider or user data.
"""
import atexit
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests/launch_profiles"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from sources import scratch_tree  # noqa: E402
PKG = ROOT / "odin/runhome"
TESTS = ROOT / "tests/run_defaults"
PROOF = PKG / "proofs/RunNumber.lean"
THEOREMS = ["fold_ge", "next_fresh", "next_bounded", "next_full"]
UNIT_COUNTS = {"odin/runhome": 7, "odin/approot": 8, "odin/directrun": 10}
NEW_COMMAND_FILES = ["odin/cmd/noko/" + n for n in
                     ("default_catalog_darwin.odin", "default_run_darwin.odin", "default_session_darwin.odin")]
# mutant: (define, the process case that must reject it)
MUTANTS = {"share_number": ("RUNHOME_MUTANT", "G"), "hide_unrecorded": ("RUNHOME_MUTANT", "K"),
           "reuse_gap": ("RUNHOME_MUTANT", "K"), "trust_entry": ("RUNHOME_MUTANT", "K"),
           "accept_mode": ("APPROOT_MUTANT", "F")}
SUMMARY_SOURCE = "odin/runhost/status_summary_darwin.odin"
REOPEN_SOURCE = "odin/runhost/execute.odin"
ADMISSION = (
    "\t\tad, acode = admit_catalog_source(source_buf[:sn], input_view(&s.req.inputs), true, s.is_native, s.a)"
)
DIGEST_READ = "if sha256(source_buf[:sn]) != s.identity.definition {"
PLACEMENT = """	if summary_allowed(s) && inputs_differ(s) {
		fill_summary(s, out)
		return
	}
	if pr := check_admitted_pin(info, pin, &s.admitted); pr != .None {
		structural(s, out, store_reason_name(pr))
		return
	}
"""
BEFORE_PIN, PIN_CHECK = PLACEMENT.split("\tif pr :=")
SUMMARY_MUTANTS = {
    "summary-disabled": (SUMMARY_SOURCE,
                         "return s.req.summary && s.req.op == .Status && s.is_catalog && s.has_pin &&",
                         "return false && s.req.summary && s.req.op == .Status && s.is_catalog && s.has_pin &&",
                         "session show expected completed"),
    "summary-trusts-source": (REOPEN_SOURCE, DIGEST_READ,
                              DIGEST_READ.replace("if ", "if !summary_allowed(s) && ", 1),
                              "damaged source must stay unreadable"),
    "summary-after-pin": (
        REOPEN_SOURCE, PLACEMENT, "\tif pr :=" + PIN_CHECK + BEFORE_PIN,
        "overridden-default summary expected completed",
    ),
}
LIMIT = 3600
PRINT = threading.Lock()


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def ancestors_private(path):
    """The rule the CLI applies to an explicit private directory."""
    for directory in path.parents:
        info = os.stat(directory)
        if info.st_uid not in (0, os.geteuid()) or stat.S_IMODE(info.st_mode) & 0o022:
            return False
    return True


def private_scratch(base):
    """Scratch below the Raven run directory when the CLI accepts private roots
    there, else below the per-user temporary directory. Removed at exit."""
    if not ancestors_private(base / "x"):
        user = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, capture_output=True,
                              timeout=30).stdout.decode().strip()
        base = Path(os.path.realpath(user))
    path = Path(tempfile.mkdtemp(prefix="run-defaults.", dir=base)).resolve()
    path.chmod(0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


def source_rules():
    for source in sorted(PKG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        for word in ("getenv", "core:os", "core:net"):
            require(word not in source.read_text(), f"{source.name} mentions {word}")
    require("core:sys" not in (PKG / "runhome.odin").read_text(), "runhome.odin is not pure")
    for name in NEW_COMMAND_FILES:
        for literal in re.findall(r'"(?:[^"\\]|\\.)*"', (ROOT / name).read_text()):
            require(".noko/nokoapp" not in literal or literal.startswith('"~/'), f"{name} builds {literal}")
    code = "\n".join(line.split("--")[0] for line in re.sub(r"/-.*?-/", "", PROOF.read_text(), flags=re.S).splitlines())
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "opaque"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    for theorem in THEOREMS:
        require(re.search(r"\btheorem " + theorem + r"\b", code), "missing theorem " + theorem)


PARK_GUARD = "case .Park: o^ = {true, record.event.key, revision}"


def main():
    faults = fault_controls.wanted("verify:run-defaults", [
        *fault_controls.defines("RUNHOME_MUTANT", (name for name, (switch, _) in MUTANTS.items()
                                                  if switch == "RUNHOME_MUTANT"), "odin/runhome"),
        *fault_controls.defines("APPROOT_MUTANT", (name for name, (switch, _) in MUTANTS.items()
                                                  if switch == "APPROOT_MUTANT"), "odin/approot"),
        *((name, source, old) for name, (source, old, *_) in SUMMARY_MUTANTS.items()),
        ("summary ignores park", SUMMARY_SOURCE, PARK_GUARD),
    ])
    os.chdir(ROOT)
    scratch = os.environ.get("RAVEN_RUN_DIR")
    if not scratch:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    evidence = Path(tempfile.mkdtemp(prefix="run-defaults-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="run-defaults.", dir=os.path.realpath(scratch)))
    (work / "tmp").mkdir(mode=0o700)
    env = dict(os.environ, TMPDIR=str(work / "tmp"), TMP=str(work / "tmp"), TEMP=str(work / "tmp"))
    cases = private_scratch(work)
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, expect_fail=False, extra_env=None):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    env={**env, **(extra_env or {})},
                                    cwd=ROOT, stdin=subprocess.DEVNULL, timeout=LIMIT)
        with PRINT:
            print(name, "exit", result.returncode, "log", log.relative_to(ROOT),
                  "(expected failure)" if expect_fail else "", flush=True)
        text = log.read_text(errors="replace")
        require((result.returncode != 0) == expect_fail, f"{name}: exit {result.returncode}\n{text[-3000:]}")
        return text

    def both(jobs):
        with ThreadPoolExecutor(max_workers=2) as pool:
            for future in [pool.submit(job) for job in jobs]:
                future.result()

    source_rules()
    run("check-linux", ["odin", "check", PKG, "-no-entry-point", "-vet", "-target:linux_amd64"])

    def unit(package, count, mode):
        label = f"unit-{Path(package).name}-{mode}"
        out = run(label, ["odin", "test", package, "-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                          "-define:ODIN_TEST_THREADS=1", f"-out:{work}/{label}"])
        require(re.search(rf"Finished {count} tests", out), f"{label} did not run exactly {count} tests")

    both([lambda p=p, c=c, m=m: unit(p, c, m) for p, c in UNIT_COUNTS.items() for m in check_modes.select(("none", "speed"))])

    out = run("quint-negative", ["quint", "run", PKG / "reserve.qnt", "--main=reserve_shared", "--invariant=inv",
                                 "--max-samples=2000", "--max-steps=12", "--seed=12345", "--backend", "rust",
                                 "--verbosity=1"], expect_fail=True)
    require("violation" in out, "the shared-number model did not violate the invariant")

    vet = ["-vet", "-vet-packages:main,approot,runhome,directrun"]
    binaries = {mode: work / f"noko-{mode}" for mode in check_modes.select(("debug", "speed"))}
    driver = work / "noko-driver"
    builds = [
        lambda: run("build-debug", ["odin", "build", "odin/cmd/noko", *vet, "-debug", f"-out:{binaries['debug']}"]),
        lambda: run("build-driver", ["odin", "build", "odin/cmd/noko", "-debug", "-define:RUNHOST_DRIVER=true",
                                     f"-out:{driver}"]),
    ]
    if check_modes.release():
        builds.append(lambda: run("build-speed", [sys.executable, "-IB", ROOT / "scripts/noko_artifact.py", "build",
                                                  "--", "odin", "build", "odin/cmd/noko", *vet, "-o:speed",
                                                  f"-out:{binaries['speed']}"]))
    both(builds)

    def cli(name, binary, only=None, expect_fail=False, native=None):
        area = cases / name
        area.mkdir(mode=0o700)
        argv = [sys.executable, "-IB", TESTS / "cli_check.py", binary, driver, area]
        if only:
            argv += ["--only", only]
        test_env = {"RUN_DEFAULTS_SUMMARY_TESTS": str(native)} if native else {}
        return run("cli-" + name, argv, expect_fail=expect_fail, extra_env=test_env)

    def summary_test_binary(name, edits=()):
        counter = (REOPEN_SOURCE, ADMISSION, "\t\tif s.req.summary {summary_admissions += 1}\n" + ADMISSION)
        staged = scratch_tree(work / ("tree-" + name), [counter, *edits])
        shutil.copyfile(TESTS / "status_summary_test.odin", staged / "odin/runhost/status_summary_test.odin")
        binary = work / name
        run("build-" + name, ["odin", "build", staged / "odin/runhost", "-build-mode:test", "-vet",
                              *check_modes.plain(), "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                              "-define:ODIN_TEST_NAMES=summary_preserves_frozen_evidence", f"-out:{binary}"])
        return binary

    native = summary_test_binary("summary")

    for name, binary in binaries.items():
        require("run defaults CLI checks ok (16 cases)" in cli(name, binary, native=native), "CLI checks did not finish")

    def mutant(name, define, case):
        binary = work / ("noko-" + name)
        # A build failure raises here and never counts as a rejection.
        run("build-" + name, ["odin", "build", "odin/cmd/noko", "-debug", f"-define:{define}={name}",
                              f"-out:{binary}"])
        out = cli(name, binary, only=case, expect_fail=True)
        require(f"FAIL case {case}:" in out, f"mutant {name} was not rejected by case {case}\n{out[-2000:]}")

    if faults:
        both([lambda n=n, d=d, c=c: mutant(n, d, c) for n, (d, c) in MUTANTS.items()])

        for name, (source, old, new, assertion) in SUMMARY_MUTANTS.items():
            staged = scratch_tree(work / ("tree-" + name), [(source, old, new)])
            binary = work / ("noko-" + name)
            run("build-" + name, ["odin", "build", staged / "odin/cmd/noko", "-debug",
                                  *check_modes.plain(), f"-out:{binary}"])
            out = cli(name, binary, only="M", expect_fail=True)
            require("FAIL case M:" in out and assertion in out, f"{name} missed its summary assertion")

        ignored = summary_test_binary("summary-ignores-park", [
            (SUMMARY_SOURCE, PARK_GUARD, "case .Park:"),
        ])
        out = cli("summary-ignores-park", binaries["debug"], only="M", expect_fail=True, native=ignored)
        require("FAIL case M:" in out and "journal projection must match the committed Park key and revision" in out,
                "the observer mutant missed the real Park assertion")
        require("ok case M" in cli("summary-restored", binaries["debug"], only="M", native=native),
                "the unmodified summary checks did not pass again")

    print("run defaults check passed", evidence.relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, subprocess.TimeoutExpired) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
