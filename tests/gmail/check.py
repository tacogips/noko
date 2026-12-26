"""Gate for the read-only Gmail connector (odin/connectors/gmail): package and
import boundaries, source rules, the Lean page theorem with a byte-restored
guard mutation, unit tests with fatal bad memory in checked and speed modes for
the shipping and the fixture configuration, seeded defects that must fail named
tests, private-access compile failures, an external consumer, the independent
Quint model with named witnesses and fixed-seed traces, replay through the
production page decisions and a real private store with five seeded defects
(clean baseline first, minimized replay, clean baseline last), and real
processes against debug and -o:speed builds of the shipping noko and the
fixture driver with a loopback provider. Run through `raven builds run` so
RAVEN_RUN_DIR is a private scratch directory. Evidence and complete logs stay
under .raven. All data is synthetic. Nothing outside the run directory is
deleted.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import types
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1] / "connector_base"))
from source import altered, calls, procedure_lines  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/connectors/gmail"
TESTS = ROOT / "tests/gmail"
SEEDS = 20
LIMIT = 1800  # seconds for one subprocess of this gate, on a loaded machine
STEPS = 30
WITNESSES = ["denial_run", "expiry_run", "duplicate_run", "cycle_run", "cancel_run", "stale_run", "restart_run",
             "completion_run", "empty_page_run"]
# mutant: unit tests that must fail and the replay comparison label that must differ
MUTANTS = {
    "bypass_grant": ("every_refusal_preserves_rows_and_head", "status"),
    "ignore_cancel": ("every_refusal_preserves_rows_and_head", "status"),
    "accept_cycle": ("every_refusal_preserves_rows_and_head", "status"),
    "dup_insert": ("pages_commit_the_union_and_advance_once", "cur.rows"),
    "early_cursor": ("every_refusal_preserves_rows_and_head", "cur.head"),
}
THEOREMS = ["stale_refused", "denied_refused", "cancelled_refused", "complete_refused", "refusal_preserves", "step_some",
            "commit_rows_exact", "commit_gen_once", "commit_not_cycle", "step_inv", "run_inv", "run_gen_mono", "run_rows_mono"]
# Exact native test counts. The fixture configuration adds the OAuth test.
# By file: gmail_test 17 (one is the fixture OAuth test), store_darwin_test 4,
# routes_test 9, attach_test 9, collect_test 6, ledger_darwin_test 8,
# real_mail_test 8, echo_test 1, echo_darwin_test 1, ledger_host_darwin_test 0
# (helpers that the ledger tests call), and no test in the other helper files.
UNIT_COUNT = {"shipping": 62, "fixture": 63}
TEST_FILES = {"gmail_test.odin": 17, "store_darwin_test.odin": 4, "routes_test.odin": 9, "attach_test.odin": 9,
              "collect_test.odin": 6, "ledger_darwin_test.odin": 8, "ledger_host_darwin_test.odin": 0, "real_mail_test.odin": 8, "echo_test.odin": 1,
              "echo_darwin_test.odin": 1, "scenario_darwin_test.odin": 0, "store_resume_darwin_test.odin": 0,
              "ledger_staging_darwin_test.odin": 0, "ledger_budget_darwin_test.odin": 0}
# Tests of pure code, which every target discovers, and tests of the Darwin
# routes, which only that target does. By package below odin/connectors.
PORTABLE_TESTS = {"gmail": ("an_echoed_token_is_found_as_written_or_escaped",),
                  "gmailwrite": ("one_loss_then_done", "requests_end", "a_cancel_keeps_an_unknown_verdict")}
DARWIN_TESTS = {"gmail": ("refused_attachment_bytes_are_wiped",),
                "gmailwrite": ("the_session_address_is_wiped_when_released",)}
FORBID = ["odin/cmd", "odin/operator", "odin/flowapi", "odin/flowrun", "odin/runhost", "odin/runstore", "odin/planhost",
          "odin/catalog", "odin/aicli", "odin/adapter", "vendor/miko", "vendor/raven", "odin/tui"]


def follows(lines, wanted):
    """True when the lines of wanted appear once, next to each other."""
    return sum(lines[i:i + len(wanted)] == wanted for i in range(len(lines))) == 1


PROJECTED = ["found, token, pst := project_refs(body, rs.req.first, kept)",
             'if pst != .Ok {return nil, "", pst}',
             "return found[:], token, .Ok"]
CHARGED = ["refs, next, lst := read_list(rs, target, read)",
           "if lst != .Ok {return lst}",
           "if rst := ledger_refs(rs.ledger, len(refs)); rst != .Ok {return rst}"]


def charged_at_once(run_text):
    """Nothing can fail between a projected list and the charge of its
    references: read_list returns the projection as it is and collect_page
    charges it right after the status guard."""
    projected = procedure_lines(run_text, "read_list")
    return (projected[-len(PROJECTED):] == PROJECTED and sum("project_refs(" in line for line in projected) == 1
            and follows(procedure_lines(run_text, "collect_page"), CHARGED))


def one_preflight(project_text):
    """parse_object walks the body once before it decodes it: by keys_unique,
    with no loop and no other helper of its own."""
    body = procedure_lines(project_text, "parse_object")
    called = calls(body)
    return (re.search(r"\bfor\b", "\n".join(body)) is None and called.count("keys_unique") == 1
            and set(called) <= {"len", "keys_unique", "json.parse", "json.destroy_value"})


def structure_controls(run_text, project_text):
    """The two source rules accept the production procedures and refuse each
    altered copy, which differs from them in one known place."""
    clone = "copy, cerr := slice.clone(found[:], context.temp_allocator)\n\tif cerr != nil {return nil, \"\", .Storage}\n\t"
    charge = "\tif rst := ledger_refs(rs.ledger, len(refs)); rst != .Ok {return rst}\n"
    staged = "\tstaged, serr := make([dynamic]Item, 0, len(refs), staging)\n"
    if not charged_at_once(run_text):
        raise ValueError("something can fail between a projected list and its charge")
    for what, changed in (
            ("a page copy before the return", altered(run_text, "return found[:], token, .Ok", clone + "return copy, token, .Ok")),
            ("a page copy before the charge", altered(run_text, charge, "\tkept_refs, kerr := slice.clone(refs, staging)\n" + charge)),
            ("a charge after an allocation", altered(altered(run_text, charge, ""), staged, staged + charge))):
        if changed == run_text or charged_at_once(changed):
            raise ValueError("charge order: accepted " + what)
    preflight = "\tif len(body) == 0 || len(body) > cap || !keys_unique(body) {return nil, nil, false}\n"
    if not one_preflight(project_text):
        raise ValueError("parse_object walks the body more than once before decoding")
    for what, added in (
            ("the depth helper", "\tif !depth_ok(body) {return nil, nil, false}\n"),
            ("an inline depth loop", "\tdepth := 0\n\tfor c in body {\n\t\tif c == '{' || c == '[' {depth += 1}\n\t\tif c == '}' || c == ']' {depth -= 1}\n\t\tif depth > MAX_JSON_DEPTH {return nil, nil, false}\n\t}\n")):
        changed = altered(project_text, preflight, added + preflight)
        if changed == project_text or one_preflight(changed):
            raise ValueError("one preflight: accepted " + what)


def replay_process(binary, trace, output, env, launch=subprocess.run):
    return launch([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT, env=env, timeout=LIMIT)


def revision(launch=subprocess.run):
    """The commit that the evidence is of. RuntimeError when git does not name one."""
    try:
        done = launch(["git", "rev-parse", "HEAD"], capture_output=True, text=True, cwd=ROOT, timeout=LIMIT)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f"git rev-parse did not answer in {LIMIT} s") from None
    found = done.stdout.strip()
    if done.returncode != 0 or not re.fullmatch(r"[0-9a-f]{40}(?:[0-9a-f]{24})?", found):
        raise RuntimeError(f"git rev-parse named no revision (exit {done.returncode})")
    return found


def revision_self_test():
    """Stubs the lookup: its arguments and limit, the revision it returns and its failures."""
    seen = []

    def answering(code, out):
        def launch(argv, **options):
            seen.append((argv, options))
            if code is None:
                raise subprocess.TimeoutExpired(argv, options["timeout"])
            return types.SimpleNamespace(returncode=code, stdout=out)
        return launch

    name = "0123456789abcdef" * 2 + "01234567"
    if revision(answering(0, name + "\n")) != name:
        raise RuntimeError("revision: another name than git gave")
    if seen != [(["git", "rev-parse", "HEAD"], {"capture_output": True, "text": True, "cwd": ROOT, "timeout": 1800})]:
        raise RuntimeError(f"revision launch: {seen}")
    for what, code, out in (("a timeout", None, ""), ("a failed git", 128, name + "\n"), ("no output", 0, ""),
                            ("another output", 0, "HEAD\n")):
        try:
            revision(answering(code, out))
        except RuntimeError:
            continue
        raise RuntimeError("revision: accepted " + what)


def discovered(sources, darwin):
    """The names of the tests that a target compiles. sources is {file name:
    text}; a build line or a file name suffix restricts a file."""
    found = set()
    for name, text in sources.items():
        tags = re.findall(r"^#\+build (.+)$", text, re.M)
        suffixed = re.search(r"_(darwin|linux|windows)(_test)?\.odin$", name)
        only_darwin = tags == ["darwin"] or (not tags and suffixed is not None and suffixed[1] == "darwin")
        anywhere = not tags and suffixed is None
        if anywhere or (darwin and only_darwin):
            found.update(re.findall(r"^@\(test\)\n(\w+) :: proc", text, re.M))
    return found


def require_discovery(package, sources):
    """RuntimeError unless each listed test of the package is compiled by
    exactly the targets that its list says."""
    everywhere, on_darwin = discovered(sources, False), discovered(sources, True)
    for name in PORTABLE_TESTS[package]:
        if name not in everywhere or name not in on_darwin:
            raise RuntimeError(f"{package}: {name} is not discovered on every target")
    for name in DARWIN_TESTS[package]:
        if name not in on_darwin or name in everywhere:
            raise RuntimeError(f"{package}: {name} is not a Darwin test")


def discovery_self_test():
    """Stub sources: a build line or a suffix that hides a portable test, or
    shows a Darwin one, is refused."""
    def source(name, tag=""):
        return f"#+test\n{tag}package gmail\n\n@(test)\n{name} :: proc(t: ^testing.T) {{}}\n"

    pure, wipe = PORTABLE_TESTS["gmail"][0], DARWIN_TESTS["gmail"][0]
    good = {"a_test.odin": source(pure), "a_darwin_test.odin": source(wipe, "#+build darwin\n")}
    require_discovery("gmail", good)
    for what, change in (("a tagged portable test", {"a_test.odin": source(pure, "#+build darwin\n")}),
                         ("an untagged Darwin test", {"a_darwin_test.odin": None, "b_test.odin": source(wipe)}),
                         ("a missing test", {"a_test.odin": None})):
        broken = {name: text for name, text in {**good, **change}.items() if text is not None}
        try:
            require_discovery("gmail", broken)
        except RuntimeError:
            continue
        raise RuntimeError("discovery: accepted " + what)


def private_probe(name, package):
    """A consumer that is correct but for its one reach for name."""
    return f'''package main

import gm "{package}"

main :: proc() {{
	_ = gm.{name}
}}
'''


def probe_self_test():
    text = private_probe("row_insert", "../../odin/connectors/gmail")
    if 'import gm "../../odin/connectors/gmail"\n' not in text or "\t_ = gm.row_insert\n}" not in text:
        raise RuntimeError("probe: another source")


def limits_self_test():
    """Stubs the launch of a replay: its arguments and limit, and one launch per call."""
    seen = []
    replay_process("binary", "trace", None, {"K": "v"}, launch=lambda argv, **options: seen.append((argv, options)))
    want = [(["binary", "trace"], {"stdout": None, "stderr": subprocess.STDOUT, "env": {"K": "v"}, "timeout": 1800})]
    if seen != want:
        raise RuntimeError(f"replay launch: {seen}")
    revision_self_test()
    discovery_self_test()
    probe_self_test()


def main():
    limits_self_test()
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    scratch_root = os.path.realpath(scratch_root)
    raven = ROOT / ".raven/raven"
    archive = ROOT / "vendor/hako/.raven/libhako_sqlite.a"
    for prerequisite in (raven, archive):
        if not prerequisite.exists():
            sys.exit(f"missing prerequisite {prerequisite.relative_to(ROOT)}, run its mise task first")
    found = revision()
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="gmail-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="gmail-bin.", dir=scratch_root))
    tmp = work / "tmp"
    tmp.mkdir(mode=0o700)
    base_env = dict(os.environ, TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"revision": found, "steps": []}

    def run(name, argv, env=None, expect_fail=False, cwd=None):
        log = evidence / (name + ".log")
        merged = dict(base_env, **(env or {}))
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=3600, env=merged, cwd=cwd or ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        summary["steps"].append({"name": name, "exit": result.returncode, "expected_failure": expect_fail,
                                 "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-3000:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    # Package boundaries, transitive. Gmail never imports a CLI, a writer or auth lifecycle code.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    forbids = [x for f in FORBID for x in ("--forbid", f)]
    run("deps-gmail", [sys.executable, "-B", deps, PKG, "--require", "vendor/odin-http-client", *forbids])
    run("deps-driver", [sys.executable, "-B", deps, TESTS / "driver", "--define", "GMAIL_FIXTURE=true", "--require", PKG])
    # The inspector builds only what the switches say: the driver closure needs
    # the fixture switch, and malformed or repeated switches stop before a build.
    def driver_deps(name, args, code, marker):
        text = run(name, [sys.executable, "-B", deps, TESTS / "driver", *args], expect_fail=True)
        require(summary["steps"][-1]["exit"] == code and marker in text, f"{name} did not exit {code} with {marker}")

    enabled = ["--define", "GMAIL_FIXTURE=true"]
    driver_deps("deps-driver-default", ["--require", PKG], 1, "GMAIL_FIXTURE")
    driver_deps("deps-driver-false", ["--define", "GMAIL_FIXTURE=false", "--require", PKG], 1, "GMAIL_FIXTURE")
    driver_deps("deps-driver-forbidden", [*enabled, "--define", "DEPS_UNUSED=false", "--forbid", PKG], 1,
                "forbidden odin/connectors/gmail")
    rejected = [["-debug"], ["no_value"], ["name="], ["=true"], ["9invalid=true"], ["X=unknown"], ["X=True"],
                ["X=true", "X=true"], ["X=true", "X=false"]]
    for index, values in enumerate(rejected):
        driver_deps(f"deps-define-rejected-{index}", [x for v in values for x in ("--define", v)], 2, "usage:")
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", PKG, *forbids])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "replay", "--require", PKG, "--require", "vendor/raven/quint-odin",
                        "--forbid", "odin/cmd", "--forbid", "odin/operator"])
    run("deps-noko", [sys.executable, "-B", deps, ROOT / "odin/cmd/noko", "--require", PKG])
    # The catalog and the operator order stay independent of the connector.
    for other in ("odin/connectors/catalog", "odin/operator"):
        run("deps-isolated-" + other.replace("/", "-"), [sys.executable, "-B", deps, other, "--forbid", PKG])

    # Source rules. Reads only. No write verb, send, draft, environment, user path or credential store.
    for source in sorted(PKG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        for word in ("getenv", "get_env", "/Users", "/Volumes", "keychain", "Keychain", "/messages/send", "/drafts", "/modify",
                     "/trash", ".POST", ".PUT", ".PATCH", ".DELETE", "net.dial", "core:net", "refresh_token", "client_secret"):
            require(word not in text, f"{source.name} mentions {word}")
    structure_controls((PKG / "run_darwin.odin").read_text(), (PKG / "project.odin").read_text())
    # Declared native tests, counted from the sources, must match the counts the
    # runs below require. A test file nobody lists, or a count that drifts, fails.
    declared = {source.name: len(re.findall(r"^\s*@\(test\)", source.read_text(), re.M))
                for source in sorted(PKG.glob("*_test.odin"))}
    require(declared == TEST_FILES, f"declared native tests {declared} differ from {TEST_FILES}")
    require(sum(declared.values()) == UNIT_COUNT["fixture"] == UNIT_COUNT["shipping"] + 1,
            "the fixture configuration must add exactly the OAuth test")
    for package in PORTABLE_TESTS:
        folder = ROOT / "odin/connectors" / package
        require_discovery(package, {source.name: source.read_text() for source in folder.glob("*_test.odin")})
    # The one shipping route in noko stays a single exact branch.
    main_source = (ROOT / "odin/cmd/noko/main.odin").read_text()
    require(len(re.findall(r'args\[1\] == "gmail"', main_source)) == 1, "exactly one exact gmail route")
    require(main_source.count("gmail_main(args[2:])") == 1, "the route calls the shipping entry")
    require(sum(1 for line in main_source.splitlines() if "gmail" in line and "//" not in line.split("gmail")[0]) == 1,
            "only the route names the connector")
    # Fixture code lives only behind the switch.
    fixture = (PKG / "fixture.odin").read_text()
    require(re.search(r"^when FIXTURE \{", fixture, re.M) is not None, "fixture.odin is not behind the switch")
    run_text = (PKG / "run_darwin.odin").read_text()
    require("synthetic-bearer-token" not in run_text, "run_darwin.odin holds fixture data")
    require("127.0.0.1" in run_text and "when FIXTURE {" in run_text and run_text.index("127.0.0.1") > run_text.index("when FIXTURE {"),
            "loopback host outside the fixture branch")

    # Lean theorem: no holes, named theorems, then a guard mutation on a copy.
    lean = PKG / "proofs/Gmail.lean"
    source_bytes = lean.read_bytes()
    code = "\n".join(line for line in source_bytes.decode().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "partial", "unsafe"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    for theorem in THEOREMS:
        require("theorem " + theorem in code, "missing theorem " + theorem)
    run("lean", [raven, "lean", "prove", lean])
    guard = "  else if p.gen ≠ s.gen ∨ p.cur ≠ s.head then none\n"
    require(source_bytes.decode().count(guard) == 1, "stale guard line not found exactly once")
    mutated = evidence / "GmailNoStaleGuard.lean"
    mutated.write_text(source_bytes.decode().replace(guard, ""))
    text = run("lean-mutant", [raven, "lean", "prove", mutated], expect_fail=True)
    lines = source_bytes.decode().splitlines()
    first = next(i for i, l in enumerate(lines, 1) if l.startswith("theorem stale_refused"))
    end = next(i for i, l in enumerate(lines, 1) if i > first and l.startswith("theorem "))
    # The mutated file has one line less after the guard, theorems before it keep their numbers.
    errors = [int(m.group(1)) for m in re.finditer(r"Gmail[A-Za-z]*\.lean:(\d+):\d+: error", text)]
    require(any(first - 1 <= n < end - 1 for n in errors) or "stale_refused" in text,
            "the stale guard mutation did not fail stale_refused")
    require("sorry" not in text, "mutant run reported a placeholder")
    require(lean.read_bytes() == source_bytes and hashlib.sha256(lean.read_bytes()).hexdigest() ==
            hashlib.sha256(source_bytes).hexdigest(), "the proof source changed")
    run("lean-restored", [raven, "lean", "prove", lean])

    # Unit tests, both configurations and modes, bad memory fatal, exact counts.
    flags = ["-vet", "-debug", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
    for config, extra in (("shipping", []), ("fixture", ["-define:GMAIL_FIXTURE=true"])):
        for mode in check_modes.select(("none", "speed")):
            text = run(f"unit-{config}-{mode}", ["odin", "test", PKG, *flags, f"-o:{mode}", *extra,
                                                 f"-out:{work}/unit-{config}-{mode}"])
            match = re.search(r"Finished (\d+) tests?", text)
            require(match is not None and int(match.group(1)) == UNIT_COUNT[config],
                    f"unit-{config}-{mode} ran {match.group(1) if match else 'no'} tests, wanted {UNIT_COUNT[config]}")
    for mutant, (test, _) in MUTANTS.items():
        text = run("unit-control-" + mutant, ["odin", "test", PKG, "-vet", "-o:none", f"-define:GMAIL_MUTANT={mutant}",
                                               "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{mutant}"], expect_fail=True)
        require(test in text, f"control {mutant} did not fail {test}")

    # Private helpers and fixture entry points are unreachable from outside.
    text = run("negative-private", ["odin", "check", TESTS / "negative/private_access.odin", "-file", "-vet"], expect_fail=True)
    require("valid_account" in text, "private access failed for the wrong reason")
    # One probe for each row mutator, the mutators that attachment_merge
    # replaced and the removed commit wrapper, so that every name fails on its own.
    for name in ("row_insert", "attachment_insert", "remove_message_attachments", "attachment_merge", "store_commit"):
        probe = evidence / f"probe_{name}.odin"
        probe.write_text(private_probe(name, os.path.relpath(PKG, evidence)))
        text = run("negative-" + name.replace("_", "-"), ["odin", "check", probe, "-file", "-vet"], expect_fail=True)
        require(re.search(rf"\b{name}\b", text) is not None, f"the probe of {name} failed for the wrong reason")
    run("negative-typed-ok", ["odin", "check", TESTS / "negative/typed_ok.odin", "-file", "-vet"])
    text = run("negative-fixture-off", ["odin", "check", TESTS / "driver", "-vet"], expect_fail=True)
    require("GMAIL_FIXTURE" in text, "the driver compiled without the fixture switch")
    for mode in check_modes.select(("none", "speed")):
        binary = work / f"consumer-{mode}"
        run("consumer-build-" + mode, ["odin", "build", TESTS / "consumer", "-vet", "-vet-packages:main", f"-o:{mode}", f"-out:{binary}"])
        require("gmail consumer ok" in run("consumer-run-" + mode, [binary]), "consumer did not finish")

    # Quint: model check, named witnesses and fixed seeds.
    model = PKG / "model.qnt"
    run("quint-check", [raven, "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json"))
    for name in WITNESSES:
        require(any(t.name.startswith(name) for t in traces), f"missing witness trace {name}")
    for trace in traces:
        data = json.loads(trace.read_text())
        require(len(data.get("states", [])) >= 2, f"empty trace {trace.name}")
    for seed in list(range(1, SEEDS + 1)) + [5162887]:
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)
    env = {"RAVEN_RUN_DIR": str(work)}

    # Replay through the production decisions: clean first, then each seeded defect, clean last.
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    # The runner accepts a trace with no step, so the gate requires the steps and their exact number.
    steps = sum(len(json.loads(t.read_text())["states"]) - 1 for t in traces)
    require(steps > 0, "the traces hold no step")
    replayed = f"gmail replay runs={len(traces)} steps={steps}"
    lines = run("replay-clean", [clean, *traces], env=env).splitlines()
    # Printed after the setup, page and commit checks and the ownership check.
    require("gmail replay ownership ok" in lines, "the replay did not check the ownership of its observations")
    require(replayed in lines, f"clean replay did not report {replayed}")
    for mutant, (_, field) in MUTANTS.items():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(),
                                         f"-define:GMAIL_MUTANT={mutant}", f"-out:{binary}"])
        failing = None
        for trace in traces:
            log = evidence / f"control-{mutant}-{trace.stem}.log"
            with log.open("x") as output:
                result = replay_process(binary, trace, output, dict(base_env, **env))
            if result.returncode != 0 and field in log.read_text(errors="replace"):
                failing = trace
                break
        require(failing is not None, f"control {mutant} never failed the {field} comparison")
        minimized = evidence / f"minimized-{mutant}.itf.json"
        run("shrink-" + mutant, [sys.executable, "-B", ROOT / "vendor/raven/quint-odin/shrink.py", failing, minimized],
            env={"RAVEN_RUNNER_BIN": str(binary), **env})
        run("minimized-" + mutant + "-fails", [binary, minimized], expect_fail=True, env=env)
        run("minimized-" + mutant + "-clean", [clean, minimized], env=env)
        summary.setdefault("controls", {})[mutant] = {"trace": failing.name, "minimized": str(minimized.relative_to(ROOT))}
    require(replayed in run("replay-clean-final", [clean, *traces], env=env).splitlines(),
            f"final clean replay did not report {replayed}")
    summary["coverage"] = {"witnesses": len(WITNESSES), "seeds": SEEDS + 1, "steps_per_seed": STEPS}

    # Real processes. The shipping noko and the fixture driver in checked and speed builds.
    packages = "main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,knowledgecli,memorycli,topiccli"
    marker = b"synthetic-bearer-token"
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        noko = work / f"noko-{mode}"
        run("noko-build-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", f"-vet-packages:{packages}",
                                    f"-o:{mode}", *extra, f"-out:{noko}"])
        driver = work / f"driver-{mode}"
        run("driver-build-" + mode, ["odin", "build", TESTS / "driver", "-vet", "-vet-packages:main", f"-o:{mode}", *extra,
                                      "-define:GMAIL_FIXTURE=true", f"-out:{driver}"])
        require(marker not in noko.read_bytes(), "the shipping noko holds the synthetic token")
        require(b"fixture-principal" not in noko.read_bytes(), "the shipping noko holds the fixture principal")
        require(marker in driver.read_bytes(), "the fixture driver lacks the synthetic token")
        scratch = work / ("cli-" + mode)
        scratch.mkdir(mode=0o700)
        out = run("cli-" + mode, [sys.executable, "-B", TESTS / "cli_check.py", noko, driver, scratch, mode])
        require("gmail CLI checks ok" in out, "CLI checks did not finish")

    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("gmail check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
