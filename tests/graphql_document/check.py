#!/usr/bin/env python3
"""Gate for `noko graphql`, odin/graphdoc and its consumers.

Run through `.raven/raven builds run -- python -B tests/graphql_document/check.py`
so RAVEN_RUN_DIR names private scratch for builds and traces. Fixtures, stores
and temporary files live in a private run directory under the Odin build root,
which is removed on exit. Every stage is a foreground command. Its exit status
and complete log path are printed. A missing tool or an unexpected test count
fails. Nothing is skipped.

Expected values here are written from the design, not from production.
All inputs are synthetic. The only network use is 127.0.0.1.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(ROOT / "tests"))
import one_shot  # noqa: E402

DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
CANARY = "CANARY-9b1c"
FAILURES = []
CHECKED = [0]
COUNTER = [0]


def prepare():
    """The scratch, tool setup and environments of one gate run. Nothing of it
    happens at import, so that the controls set their own."""
    global LOGS, BUILD, TRACES, SCRATCH, HOME, TOOL_ENV, PRODUCT_ENV
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)

    out = run_dir(ROOT) / "graphql-document"
    out.mkdir()
    LOGS, BUILD, TRACES = out / "logs", out / "build", out / "traces"
    for directory in (LOGS, BUILD, TRACES):
        directory.mkdir()

    build_root = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], check=True, capture_output=True,
                                text=True, timeout=60).stdout.strip()
    SCRATCH = Path(tempfile.mkdtemp(prefix="run.", dir=build_root)).resolve()
    tmp = SCRATCH / "tmp"
    HOME = SCRATCH / "home"
    tmp.mkdir(mode=0o700)
    HOME.mkdir(mode=0o700)
    # Toolchain commands keep their HOME. Product binaries get the isolated one.
    TOOL_ENV = dict(os.environ, TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))
    PRODUCT_ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(tmp), "TMP": str(tmp),
                   "TEMP": str(tmp)}


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def run(label, command, expect=(0,), timeout=900, env=None, cwd=None):
    COUNTER[0] += 1
    log = LOGS / f"{COUNTER[0]:03d}-{label}.log"
    command = [str(part) for part in command]
    started = time.monotonic()
    try:
        p = subprocess.run(command, cwd=cwd or ROOT, env=env or TOOL_ENV, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
        code, output = p.returncode, p.stdout
    except subprocess.TimeoutExpired as error:
        code, output = -9, (error.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(command).encode() + b"\n" + output + f"\n[exit {code}]\n".encode())
    print(f"{label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    text = output.decode("utf-8", "replace")
    check(code in expect, f"{label}: exit {code}, log {log}")
    return code in expect, text


def require_stage():
    if FAILURES:
        raise SystemExit("stopping at the first failed stage:\n  " + "\n  ".join(FAILURES))


# ---------------------------------------------------------------------------
# Static gates, proof and native tests
# ---------------------------------------------------------------------------

GQL = "vendor/odin-graphql/graphql"
RUNTIME_CLOSURE = ["odin/runhost", "odin/runstore", "odin/flowrun", "odin/adapter", "odin/aicli", "odin/cmd",
                   "vendor/miko", "vendor/raven"]
BOUNDARIES = [
    ("odin/sessionstatus", [], ["odin/runhost", "odin/flowrun", "odin/adapter", "odin/cmd", "vendor"]),
    ("odin/graphdoc/runtimestatus", ["odin/sessionstatus", "odin/runtimesession", "odin/flowapi", GQL],
     RUNTIME_CLOSURE),
    ("odin/graphdoc", ["odin/graphdoc/runtimestatus", "odin/sessionstatus", "odin/runtimesession", "odin/flowapi", GQL],
     ["odin/graphdoc/local", *RUNTIME_CLOSURE]),
    ("odin/graphdoc/local", ["odin/graphdoc", "odin/sessionstatus", "odin/runhost"], ["odin/cmd"]),
    ("tests/graphdoc_consumer", ["odin/graphdoc", "odin/graphdoc/local"], ["odin/cmd"]),
    ("odin/cmd/noko", ["odin/graphdoc", "odin/graphdoc/local", "odin/graphdoc/runtimestatus"], []),
    ("odin/graphdoc/replay", ["odin/graphdoc"], ["odin/graphdoc/local", "odin/runhost", "odin/cmd"]),
]


def boundaries():
    for index, (entry, required, forbidden) in enumerate(BOUNDARIES):
        command = [sys.executable, "-B", DEPS, entry]
        for name in required:
            command += ["--require", name]
        for name in forbidden:
            command += ["--forbid", name]
        run(f"deps-{index}", command)
    ok, text = run("private-probe", ["odin", "check", "tests/graphdoc_probe_private", "-vet",
                                     "-max-error-count:20"], expect=(1,))
    for name, package in (("encode_envelope", "graphdoc"), ("request_check", "graphdoc"), ("schema_sdl", "graphdoc"),
                          ("create_service", "flowapi"), ("read_bounded", "flowapi"), ("authorize_root", "flowapi")):
        check(f"'{name}' is not exported by '{package}'" in text, f"private name {package}.{name} was not refused")


THEOREMS = ["grant_file", "grant_runtime", "select_named", "select_unnamed", "dispatch_sound",
            "refusal_adds_no_read", "read_bound"]


def proof():
    source = ROOT / "odin/graphdoc/proofs/Graphdoc.lean"
    # `admit` is a definition of this model, so sorryAx is caught by the axiom audit.
    def forbidden(text):
        code = re.sub(r"^[ \t]*--[^\n]*", "", text, flags=re.M)
        return re.search(r"\b(sorry|native_decide)\b", code)

    check(not forbidden("  -- sorry and native_decide"), "standalone Lean comments must be ignored")
    check(forbidden("theorem t : True := by sorry"), "the audit missed a Lean proof hole")
    check(forbidden('example : "--" = "--" := by native_decide'), "the audit missed code after a string")
    code = source.read_text()
    check(not forbidden(code), "the proof uses an unsound construct")
    run("lean-prove", [".raven/raven", "lean", "prove", source.relative_to(ROOT)])
    where = subprocess.run(["mise", "where", "github:leanprover/lean4"], capture_output=True, text=True, check=True)
    root = Path(where.stdout.strip())
    lean = next((p for p in (root / ".mise-bins/lean", root / "bin/lean") if os.access(p, os.X_OK)), None)
    if not check(lean is not None, "the pinned lean is not installed"):
        return
    ok, text = run("lean-axioms", [lean, source])
    for name in THEOREMS:
        match = re.search(rf"'Graphdoc\.{name}' (does not depend on any axioms|depends on axioms: \[([^\]]*)\])", text)
        if check(match is not None, f"no axiom report for {name}"):
            used = {a.strip() for a in (match.group(2) or "").split(",") if a.strip()}
            check(used <= {"propext", "Classical.choice", "Quot.sound"}, f"{name} uses {sorted(used)}")


MODES = check_modes.select({"debug": ["-debug"], "speed": ["-o:speed"]})
TEST_DEFINES = ["-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
CMD_TESTS = [
    "graphql_parse_accepts_actions_sources_and_grants", "graphql_parse_refuses_ambiguous_forms",
    "graphql_variables_must_be_one_object",
    # Existing runtime host regressions over the moved schema and resolver.
    "runtime_help_matches_the_independent_oracle", "runtime_serve_parse_accepts_only_the_exact_form",
    "runtime_serve_identify_needs_the_launch_bearer_and_wrapper_acceptance", "runtime_group_is_registered_and_pinned",
    "confirmed_nonterminal_receipt_has_null_terminal", "confirmed_terminal_receipt_exposes_only_the_cause",
    "unavailable_receipt_is_a_resolver_error_with_null_data", "rejected_requests_perform_no_read",
    "malformed_oversized_and_variable_bodies_perform_no_read", "foreign_principal_and_missing_identity_perform_no_read",
    "at_most_one_read_per_session", "allocation_failure_never_reports_a_receipt", "limits_allow_exactly_one_root_field",
]


def native():
    attribute = "-custom-attribute:raven_checked,raven_wrap"
    for mode, flags in MODES.items():
        ok, text = run(f"test-graphdoc-{mode}", ["odin", "test", "odin/graphdoc", "-vet", *flags, *TEST_DEFINES,
                                                 f"-out:{BUILD}/graphdoc-test-{mode}"])
        check(re.search(r"Finished 8 tests\b", text) is not None, f"graphdoc {mode}: expected exactly 8 tests")
        names = ",".join("main." + name for name in CMD_TESTS)
        ok, text = run(f"test-cmd-{mode}", ["odin", "test", "odin/cmd/noko", "-vet", "-vet-packages:main", *flags,
                                            *TEST_DEFINES, f"-define:ODIN_TEST_NAMES={names}",
                                            f"-out:{BUILD}/cmd-test-{mode}"])
        check(re.search(rf"Finished {len(CMD_TESTS)} tests\b", text) is not None,
              f"cmd {mode}: expected exactly {len(CMD_TESTS)} tests")
        fixture = Path(tempfile.mkdtemp(prefix="runhost.", dir=SCRATCH))
        (fixture / ".raven").mkdir()
        ok, text = run(f"test-status-{mode}", ["odin", "test", ROOT / "odin/runhost", "-vet", *flags, *TEST_DEFINES,
                                               "-define:ODIN_TEST_NAMES=runhost.session_status_projects_only_id_revision_and_cause",
                                               f"-out:{BUILD}/status-test-{mode}"], cwd=fixture)
        check(re.search(r"Finished 1 tests?\b", text) is not None, f"status {mode}: expected exactly 1 test")
        run(f"test-flowapi-{mode}", ["odin", "test", "odin/flowapi", "-vet", "-vet-packages:flowapi", *flags,
                                     *TEST_DEFINES, attribute, f"-out:{BUILD}/flowapi-test-{mode}"])
        consumer = BUILD / f"flowapi-consumer-{mode}"
        ok, _ = run(f"build-flowapi-consumer-{mode}", ["odin", "build", "odin/flowapi/consumer", "-vet",
                                                       "-vet-packages:main,flowapi", *flags, f"-out:{consumer}"])
        if ok:
            _, text = run(f"run-flowapi-consumer-{mode}", [consumer])
            check("flowapi consumer ok" in text, f"flowapi consumer {mode}")


def build_products():
    products = {}
    for mode, flags in MODES.items():
        directory = BUILD / mode
        directory.mkdir()
        run(f"build-cli-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet", *flags, f"-out:{directory}/noko"])
        run(f"build-consumer-{mode}", ["odin", "build", "tests/graphdoc_consumer", "-vet", *flags,
                                       f"-out:{directory}/consumer"])
        products[mode] = (directory / "noko", directory / "consumer")
    return products


# ---------------------------------------------------------------------------
# Model, production replay and mutants
# ---------------------------------------------------------------------------

SPEC = "odin/graphdoc/graphdoc.qnt"
NAMED = ["fileSuccess", "runtimeSuccess", "runtimeRootBudget", "mixedGrant", "partialGrant", "missingName", "wrongName", "mutation",
         "repeatDenied", "repeatMerged", "failedRead", "retry", "afterFinish"]
# mutant -> (trace that must diverge, field that must differ)
MUTANTS = {"wrong_name": ("wrongName", "outcome"), "mixed_grant": ("mixedGrant", "grant"),
           "bypass_admission": ("repeatDenied", "reads"), "double_read": ("retry", "reads")}

WORKFLOW = {
    "format": "noko-local-v1", "id": "demo", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": CANARY}, {"id": "copy", "kind": "pass"},
              {"id": "tail", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "copy"}, {"id": "end", "nodeId": "tail"}],
    "transitions": [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                                       "fanoutDecl": {"items": ["left", "right"], "concurrency": 2}}}],
}


def model():
    faults = fault_controls.wanted("verify:graphql-document", fault_controls.defines(
        "GRAPHDOC_MUTANT", MUTANTS, "odin/graphdoc/replay"))
    run("quint-check", [".raven/raven", "quint", "check", SPEC])
    run("quint-witnesses", ["quint", "test", SPEC, "--match", "_run$", "--backend", "rust", "--seed=12345",
                            "--out-itf", f"{TRACES}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", SPEC, "--invariant=safe", "--max-samples=1000", "--max-steps=12",
                            "--seed=12345", "--backend", "rust", "--verbosity=1"])
    ok, text = run("quint-simulate", [".raven/raven", "quint", "simulate", SPEC, "safe", "100", "12", "12345"])
    require_stage()
    simulated = sorted(simulation_dir(ROOT, text).glob("*.itf.json"))

    fixture = SCRATCH / "replay-workflow.json"
    fixture.write_text(json.dumps(WORKFLOW))
    env = dict(TOOL_ENV, GRAPHDOC_FIXTURE=str(fixture))
    replay = BUILD / "replay"
    build = ["odin", "build", "odin/graphdoc/replay", *check_modes.plain(), "-vet", "-vet-packages:main,graphdoc"]
    run("replay-build", [*build, f"-out:{replay}"])
    require_stage()
    named = [TRACES / f"{name}_run.itf.json" for name in NAMED]
    check(all(p.is_file() for p in named), "a named trace is missing")
    run("replay-named", [replay, *named], env=env)
    run("replay-simulated", [replay, *simulated], env=env)

    for mutant, (name, field) in MUTANTS.items() if faults else ():
        exe = BUILD / f"replay-{mutant}"
        built, _ = run(f"mutant-build-{mutant}", [*build, f"-define:GRAPHDOC_MUTANT={mutant}", f"-out:{exe}"])
        if built:
            _, out = run(f"mutant-kill-{mutant}", [exe, TRACES / f"{name}_run.itf.json"], expect=(1,), env=env)
            check("STATE_MISMATCH" in out and f"field {field}" in out, f"mutant {mutant} did not diverge on {field}")

    def altered(name, edit):
        data = json.loads((TRACES / "runtimeSuccess_run.itf.json").read_text())
        edit(data["states"])
        path = TRACES / name
        path.write_text(json.dumps(data))
        return path

    for label, edit, needle in (
            ("alter-reads", lambda s: s[-1].__setitem__("reads", {"#bigint": "0"}), "STATE_MISMATCH"),
            ("alter-op", lambda s: s[1].__setitem__("op", "SYNTHETIC-MARKER"), "DECODE")):
        _, out = run(label, [replay, altered(label + ".itf.json", edit)], expect=(1,), env=env)
        check(needle in out and "SYNTHETIC-MARKER" not in out, f"{label}: not refused as expected")


# ---------------------------------------------------------------------------
# End to end: CLI, external consumer and matching one-shot loopback routes
# ---------------------------------------------------------------------------

FILE_SDL = "\n".join([
    "type Query {",
    "  metadata: Metadata!",
    "  nodes(offset: Int!, limit: Int!): [Node!]!",
    "  steps(offset: Int!, limit: Int!): [Step!]!",
    "  dependencies(offset: Int!, limit: Int!): [Dependency!]!",
    "  diagnostics(offset: Int!, limit: Int!): [Diagnostic!]!",
    "}", "",
    "type Metadata {",
    "  nodeCount: Int!", "  stepCount: Int!", "  dependencyCount: Int!", "  diagnosticCount: Int!",
    "  entryStep: Int!", "  revision: String!", "  instance: String!", "  maxIssues: Int!",
    "}", "",
    "type Node {", "  index: Int!", "  stepCount: Int!", "}", "",
    "type Step {", "  index: Int!", "  nodeIndex: Int!", "}", "",
    "type Dependency {", "  fromStep: Int!", "  toStep: Int!", "}", "",
    "type Diagnostic {", "  code: String!", "  stepIndex: Int!", "}",
]) + "\n"
RUNTIME_SDL = "\n".join([
    "type Query {", "  sessionStatus: SessionStatus!", "}", "",
    "type SessionStatus {", "  sessionId: String!", "  revision: String!", "  terminal: SessionTerminal", "}", "",
    "type SessionTerminal {", "  cause: String!", "}",
]) + "\n"
USAGE = "usage: noko graphql <execute|document|schema>\n"
STATUS = "{ sessionStatus { sessionId revision terminal { cause } } }"
PAGE = "query Page($o:Int!){ n: nodes(offset:$o,limit:1){index} }"
TWO = "query A { metadata { nodeCount } } query B { metadata { stepCount } }"
ERROR = None  # any error envelope without data

# (document, operation name, variables, expected data, expected error code)
FILE_CASES = [
    (PAGE, "", '{"o":2}', {"n": [{"index": 2}]}, None),
    (PAGE, "Page", '{"o":1}', {"n": [{"index": 1}]}, None),
    ("query L($l:Int!){ nodes(offset:0,limit:$l){index} }", "", '{"l":1}', {"nodes": [{"index": 0}]}, None),
    ("{ nodes(offset:0,limit:2){index} }", "", "", {"nodes": [{"index": 0}, {"index": 1}]}, None),
    (TWO, "B", "", {"metadata": {"stepCount": 3}}, None),
    ("{ a: metadata { nodeCount } b: metadata { stepCount } }", "", "",
     {"a": {"nodeCount": 3}, "b": {"stepCount": 3}}, None),
    ("{ metadata { nodeCount } ...M metadata { nodeCount } } fragment M on Query { metadata { nodeCount } }", "", "",
     {"metadata": {"nodeCount": 3}}, None),
    ("{ metadata { nodeCount @skip(if: true) stepCount } }", "", "", {"metadata": {"stepCount": 3}}, None),
    ("{ metadata { nodeCount dependencyCount diagnosticCount entryStep maxIssues } }", "", "",
     {"metadata": {"nodeCount": 3, "dependencyCount": 2, "diagnosticCount": 0, "entryStep": 0, "maxIssues": 256}},
     None),
    ("{ steps(offset:2,limit:1){index nodeIndex} dependencies(offset:0,limit:8){fromStep toStep} "
     "diagnostics(offset:0,limit:8){code stepIndex} nodes(offset:1,limit:1){stepCount} }", "", "",
     {"steps": [{"index": 2, "nodeIndex": 2}], "dependencies": [{"fromStep": 0, "toStep": 1}, {"fromStep": 1, "toStep": 2}],
      "diagnostics": [], "nodes": [{"stepCount": 1}]}, None),
    (PAGE, "", '{"o":"2"}', ERROR, None),
    (PAGE, "page", '{"o":2}', ERROR, "OPERATION_SELECTION"),
    (TWO, "", "", ERROR, "OPERATION_SELECTION"),
    (TWO, "C", "", ERROR, "OPERATION_SELECTION"),
    (f"mutation {{ metadata {{ {CANARY[:6]} }} }}", "", "", ERROR, None),
    ("subscription { metadata { nodeCount } }", "", "", ERROR, None),
    ("query A { metadata { nodeCount } } mutation B { metadata { nodeCount } }", "A", "", ERROR, None),
    (STATUS, "", "", ERROR, None),
    ("{ x: metadata { nodeCount } x: nodes(offset:0,limit:1){index} }", "", "", ERROR, None),
    ("{ nodes(offset:0,offset:1,limit:1){index} }", "", "", ERROR, None),
    ("{ metadata { nodeCount } }", "", '{"a":1,"\\u0061":2}', ERROR, "BAD_REQUEST"),
    ("{ metadata { nodeCount } }", "", '{"a":{"b":1,"b":2}}', ERROR, "BAD_REQUEST"),
    ("{ metadata { nodeCount }" + CANARY, "", "", ERROR, None),
    ("{ metadata { nodeCount } }" + " " * 8300, "", "", ERROR, "RESOURCE_LIMIT"),
    ("{" + " ".join(f"a{i}: metadata {{ nodeCount }}" for i in range(9)) + "}", "", "", ERROR, "RESOURCE_LIMIT"),
    ("{" + " ".join(f"a{i}: metadata {{ nodeCount }}" for i in range(8)) + "}", "", "",
     {f"a{i}": {"nodeCount": 3} for i in range(8)}, None),
    ("{ metadata " + "{ nodeCount " * 13 + "}" * 14, "", "", ERROR, "RESOURCE_LIMIT"),
]


def snapshot(root):
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            rel = os.path.relpath(path, root)
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isfile(path):
                seen[rel] = ("file", st.st_mode, st.st_mtime_ns, hashlib.sha256(Path(path).read_bytes()).hexdigest())
            else:
                seen[rel] = ("other", st.st_mode)
    return seen


def product(command, env=None, cwd=None):
    p = subprocess.run([str(c) for c in command], capture_output=True, stdin=subprocess.DEVNULL,
                       env=env or PRODUCT_ENV, cwd=cwd or HOME, timeout=30)
    check(len(p.stdout) <= 70000 and len(p.stderr) <= 70000, "unbounded product output")
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def loopback(binary, serve_tail, document, name, variables):
    """One authenticated request to a fresh one-shot host. Returns the parsed
    body of a complete exchange whose host then exited 0, else None."""
    body = '{"query":' + json.dumps(document)
    if name:
        body += ',"operationName":' + json.dumps(name)
    if variables:
        body += ',"variables":' + variables  # verbatim, so duplicate keys reach the server
    body += "}"
    with one_shot.Host([str(binary), *map(str, serve_tail)], PRODUCT_ENV, HOME) as host:
        trip = host.round_trip(body, seconds=15.0)
    try:
        envelope = json.loads(trip.body)
    except ValueError:
        envelope = None
    # A rejected request answers 400, every other envelope 200.
    served = isinstance(envelope, dict) and (
        trip.status == 200 or (trip.status == 400 and codes(envelope) == ["BAD_REQUEST"]))
    if not check(trip.failure is None and trip.code == 0 and served and not host.echoed,
                 f"loopback: {trip.failure}, status {trip.status}, exit {trip.code}, body {trip.body[:200]!r}"):
        return None
    return envelope


def codes(envelope):
    return [e.get("extensions", {}).get("code") for e in envelope.get("errors", [])]


def surfaces(label, binary, consumer, cli_grant, consumer_grant, serve_tail, document, name, variables):
    """CLI, consumer and loopback over one request. Returns the CLI envelope."""
    command = [binary, "graphql", "execute", "--query", document, *cli_grant]
    if name:
        command += ["--operation-name", name]
    if variables:
        command += ["--variables", variables]
    code, out, err = product(command)
    check(out.endswith("\n") and out.count("\n") == 1 and err == "", f"{label}: framing {out[:200]!r} {err!r}")
    try:
        envelope = json.loads(out)
    except ValueError:
        check(False, f"{label}: not one JSON envelope: {out[:200]!r}")
        return {}
    check(code == (0 if "errors" not in envelope else 1), f"{label}: exit {code} for {out[:200]!r}")
    ccode, cout, cerr = product([consumer, *consumer_grant, document, name, variables])
    check((ccode, cout, cerr) == (code, out, ""), f"{label}: consumer differs: {ccode} {cout[:200]!r} {cerr!r}")
    served = loopback(binary, serve_tail, document, name, variables)
    check(served == envelope, f"{label}: loopback differs: {served} and {envelope}")
    check(CANARY not in out, f"{label}: a canary reached the output")
    return envelope


def expect_envelope(label, envelope, data, code):
    if data is ERROR:
        check("errors" in envelope and envelope.get("data") is None, f"{label}: expected a refusal: {envelope}")
        if code:
            check(codes(envelope) == [code], f"{label}: expected {code}: {envelope}")
    else:
        check(envelope == {"data": data}, f"{label}: {envelope} is not {data}")


def usage_and_help(binary, workflow):
    grant = ["--file", workflow]
    missing = ["--file", "/nonexistent/" + CANARY]
    q = ["--query", "{ metadata { nodeCount } }"]
    refused = [["execute", *q],["execute", *grant], ["execute", *q, "--document", "{a}", *missing],
               ["execute", *q, *missing, *missing], ["execute", *q, *missing, "--runtime", "7", "--store", "/x"],
               ["execute", *q, "--runtime", "7"], ["execute", *q, "--store", "/x"],
               ["execute", *q, "--runtime", "7", "--runtime", "8", "--store", "/x"],
               ["execute", *q, "--runtime", "7", "--store", "/x", "--store", "/y"],
               ["execute", *q, "--runtime", "07", "--store", "/x"], ["execute", *q, "--runtime", "7", "--store", "x"],
               ["execute", *q, *missing, "--operation-name", ""], ["execute", *q, *missing, "--variables", "[]"],
               ["execute", *q, *missing, "--variables", "{} {}"], ["execute", *q, *missing, CANARY],
               ["execute", *q, *missing, "--session-store", "/x"], ["schema", "--file", workflow],
               ["schema", "--runtime", "7"]]
    for tail in refused:
        for family in ("graphql", "gql"):
            result = product([binary, family, *tail])
            check(result == (2, "", USAGE), f"usage {family} {tail[:3]}: {result}")
    # The assembled CLI restores these aliases with their own grammars.
    # None may infer a run store when --store is absent.
    snapshot_usage = ("usage: noko graphql|gql session|inspect-session|workflow-session N "
                      "--store ROOT [--output json|jsonl|text]\n")
    health_usage = "INVALID_SESSION_ID\nusage: noko graphql|gql session-health N --store ROOT [--output json|text]\n"
    progress_usage = "INVALID_SESSION_ID\nusage: noko graphql|gql session-progress N --store ROOT [--output json|text]\n"
    session_cases = [
        *[([alias, "7"], snapshot_usage) for alias in ("session", "inspect-session", "workflow-session")],
        (["session-health", "7"], health_usage),
        (["session-progress", "7", "--include-children"], progress_usage),
    ]
    for tail, usage in session_cases:
        for family in ("graphql", "gql"):
            result = product([binary, family, *tail])
            check(result == (2, "", usage), f"usage {family} {tail}: {result}")
    # The manager commands have their own grammar and fail closed without a default store.
    manager_usage = ("usage: noko graphql <manager-session|send-manager-message|replay-communication|"
                     "retry-communication|retry-communication-delivery> [options]\n")
    for family in ("graphql", "gql"):
        result = product([binary, family, "manager-session"])
        check(result == (2, "", manager_usage), f"manager usage {family}: {result}")
        result = product([binary, family, "manager-session", "m"])
        check(result == (1, "", "local session store is unavailable\n"), f"manager default store {family}: {result}")
    baseline = product([binary, "graphql"])
    check(baseline[0] == 0 and baseline[1].startswith(USAGE) and baseline[2] == "", f"help: {baseline}")
    for tail in (["--help"], ["-h"], ["execute", "--help"], ["document", "-h"], ["schema", "--help"]):
        for family in ("graphql", "gql"):
            check(product([binary, family, *tail]) == baseline, f"help differs for {family} {tail}")


def local_failures(binary, directory, workflow):
    def fail(code):
        return (1, "", f"noko: graphql: {code}\n")

    q = ["--query", "{ metadata { nodeCount } }"]
    files = directory / f"bad-{CANARY}"
    files.mkdir()
    link, query = files / "link.json", files / "query.graphql"
    os.symlink(workflow, link)
    query.write_text("{ metadata { nodeCount } }")
    query_link = files / "query-link"
    os.symlink(query, query_link)
    fifo = files / "fifo"
    os.mkfifo(fifo)
    huge = files / "huge.json"
    huge.write_bytes(b" " * ((1 << 20) + 1))  # one over the workflow input bound
    long_query = files / "long.graphql"
    long_query.write_bytes(b" " * 32769)
    medium_query = files / "medium.graphql"
    medium_query.write_bytes(b" " * 9000)
    binary_query = files / "binary.graphql"
    binary_query.write_bytes(b"{ \xff }")
    unversioned = files / "unversioned.json"
    unversioned.write_text(json.dumps({"id": "w", "nodes": [], "steps": [], "note": CANARY}))
    exact_query, full_query = files / "exact.graphql", files / "full.graphql"
    exact_query.write_bytes(b"{ metadata { nodeCount } }".ljust(8192))  # the document bound
    full_query.write_bytes(b" " * 32768)  # the source bound, so the engine answers
    before = snapshot(files)
    for path, code in ((link, "input_unavailable"), (fifo, "input_unavailable"), (files, "input_unavailable"),
                       (files / "absent", "input_unavailable"), (huge, "input_limit"), (unversioned, "input_rejected")):
        result = product([binary, "graphql", "execute", *q, "--file", path])
        check(result == fail(code), f"file grant {path.name}: {result}")
    for path, code in ((query_link, "input_unavailable"), (fifo, "input_unavailable"), (files, "input_unavailable"),
                       (files / "absent", "input_unavailable"), (long_query, "input_limit"),
                       (binary_query, "invalid_request")):
        result = product([binary, "graphql", "execute", "--query-file", path, "--file", workflow])
        check(result == fail(code), f"query file {path.name}: {result}")
    code, out, err = product([binary, "graphql", "execute", "--query-file", medium_query, "--file", workflow])
    check(code == 1 and err == "" and codes(json.loads(out)) == ["RESOURCE_LIMIT"], f"document budget: {out!r} {err!r}")
    result = product([binary, "graphql", "execute", "--query-file", exact_query, "--file", workflow])
    check(result == (0, '{"data":{"metadata":{"nodeCount":3}}}\n', ""), f"query file at the document bound: {result}")
    code, out, err = product([binary, "graphql", "execute", "--query-file", full_query, "--file", workflow])
    check(code == 1 and err == "" and codes(json.loads(out)) == ["RESOURCE_LIMIT"], f"source bound: {out!r} {err!r}")
    check(snapshot(files) == before, "a failing case changed its fixtures")


def closed_output(binary, workflow):
    """A reader that went away is an output failure, never success or a signal death."""
    for tail in (["graphql", "execute", "--query", "{ metadata { nodeCount } }", "--file", workflow],
                 ["gql", "schema"], ["graphql"]):
        read_end, write_end = os.pipe()
        os.close(read_end)
        try:
            p = subprocess.run([str(c) for c in (binary, *tail)], stdin=subprocess.DEVNULL, stdout=write_end,
                               stderr=subprocess.PIPE, env=PRODUCT_ENV, cwd=HOME, timeout=30)
        finally:
            os.close(write_end)
        check((p.returncode, p.stderr) == (1, b"noko: graphql: write_failed\n"),
              f"closed stdout {tail[:2]}: {p.returncode} {p.stderr[:200]!r}")


def suite(mode, binary, consumer):
    print(f"== {mode}", flush=True)
    directory = SCRATCH / f"e2e-{mode}"
    directory.mkdir(mode=0o700)
    workflow = directory / "workflow.json"
    workflow.write_text(json.dumps(WORKFLOW))

    # One terminal and one parked (nonterminal) run over synthetic fixtures.
    store = directory / "store"
    store.mkdir(mode=0o700)
    code, out, err = product([binary, "workflow", "run", "--store", store, "--run-id", "7", workflow])
    check(code == 0, f"durable run: {code} {err!r}")
    agent_home, workdir = directory / "agent-home", directory / "workdir"
    agent_home.mkdir()
    workdir.mkdir()
    claude = directory / "claude"
    claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
    claude.chmod(0o755)
    (agent_home / "script.json").write_text(json.dumps({"rules": [{"prompt": "left", "action": "reply", "text": "ok"}]}))
    parked_file = directory / "parked.json"
    parked_file.write_text(json.dumps({
        "format": "noko-local-v1", "id": "t", "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"},
                  {"id": "cp", "kind": "pass"}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
        "transitions": [{"fromStepId": "start", "target": {
            "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
            "fanoutDecl": {"items": ["left", "right"], "concurrency": 1,
                           "question": {"item": 1, "prompt": "Publish result?", "response": "boolean"}}}}]}))
    code, out, err = product([binary, "workflow", "run", "--store", store, "--run-id", "8", "--authorize-launch",
                              "--claude", claude, "--workdir", workdir, "--home", agent_home, parked_file])
    check(code == 0 and "pending_question" in out, f"parked run: {code} {out[:200]!r} {err!r}")
    launches = (agent_home / "launches.log").read_bytes()
    require_stage()

    # A listener that must never be contacted.
    trap = socket.socket()
    trap.bind(("127.0.0.1", 0))
    trap.listen(8)
    trap.setblocking(False)
    address = "http://127.0.0.1:%d/graphql" % trap.getsockname()[1]
    ambient = dict(PRODUCT_ENV, HTTP_PROXY=address, http_proxy=address, ALL_PROXY=address,
                   NOKO_ENDPOINT=address, NOKO_GRAPHQL_ENDPOINT=address, NOKO_GRAPHQL_URL=address)

    before_store, before_work = snapshot(store), snapshot(workdir)
    file_grants = (["--file", workflow], ["file", workflow], ["workflow", "serve", "--once", "--file", workflow])
    for index, (document, name, variables, data, code_name) in enumerate(FILE_CASES):
        label = f"{mode} file case {index}"
        expect_envelope(label, surfaces(label, binary, consumer, *file_grants, document, name, variables), data, code_name)

    # Confirmed CLI status is the oracle for both runtime results.
    for run_id in ("7", "8"):
        code, out, err = product([binary, "session", "status", run_id, "--store", store, "--output", "json"])
        if not check(code == 0, f"{mode} session status {run_id}: {err!r}"):
            continue
        session = json.loads(out)["session"]
        terminal = session.get("terminal")
        check((terminal is None) == (run_id == "8"), f"{mode} run {run_id}: terminal state {terminal}")
        want = {"sessionId": session["sessionId"], "revision": session["revision"],
                "terminal": None if terminal is None else {"cause": terminal["cause"]}}
        grants = (["--runtime", run_id, "--store", store], ["runtime", run_id, store],
                  ["workflow", "serve", "--runtime", run_id, "--store", store, "--once"])
        label = f"{mode} runtime {run_id}"
        expect_envelope(label, surfaces(label, binary, consumer, *grants, STATUS, "", ""), {"sessionStatus": want}, None)
        nested = "query Q { sessionStatus { sessionId sessionId revision revision } }"
        expect_envelope(label + " nested", surfaces(label + " nested", binary, consumer, *grants, nested, "Q", ""),
                        {"sessionStatus": {"sessionId": want["sessionId"], "revision": want["revision"]}}, None)
        two_runtime = "query A { sessionStatus { revision } } query B { sessionStatus { sessionId } }"
        over_budget = surfaces(label + " root budget", binary, consumer, *grants, two_runtime, "B", "")
        expect_envelope(label + " root budget", over_budget, ERROR, "RESOURCE_LIMIT")
        for document in ("{ a: sessionStatus { sessionId } b: sessionStatus { revision } }",
                         "{ a: sessionStatus { sessionId } }",
                         "{ sessionStatus { sessionId } sessionStatus { sessionId } }",
                         "{ sessionStatus(id: 8) { sessionId } }",
                         "{ metadata { nodeCount } }",
                         "mutation { sessionStatus { sessionId } }"):
            refused = surfaces(f"{label} {document}", binary, consumer, *grants, document, "", "")
            expect_envelope(f"{label} {document}", refused, ERROR, None)

    # Missing and inconsistent receipts, twice each: the same refusal, no repair.
    receipt = "h-%016x/receipt" % 7
    for name, damage, run_id in (("missing", lambda p: (p / receipt).unlink(), "7"),
                                 ("corrupt", lambda p: (p / receipt).write_bytes((p / receipt).read_bytes()[:-1]), "7"),
                                 ("foreign", lambda p: shutil.copyfile(p / ("h-%016x/receipt" % 8), p / receipt), "7"),
                                 ("absent", lambda p: None, "99")):
        damaged = directory / f"store-{name}-{CANARY}"
        shutil.copytree(store, damaged, symlinks=True)
        damage(damaged)
        before = snapshot(damaged)
        grants = (["--runtime", run_id, "--store", damaged], ["runtime", run_id, damaged],
                  ["workflow", "serve", "--runtime", run_id, "--store", damaged, "--once"])
        for attempt in (1, 2):
            label = f"{mode} {name} receipt attempt {attempt}"
            envelope = surfaces(label, binary, consumer, *grants, STATUS, "", "")
            expect_envelope(label, envelope, ERROR, "RESOLVER")
        check(snapshot(damaged) == before, f"{mode} {name}: a refused read changed the store")

    # Both prefixes, both actions and all four sources, under a hostile environment.
    source = directory / "query.graphql"
    source.write_text(TWO)
    for family in ("graphql", "gql"):
        for action in ("execute", "document"):
            for flag, value in (("--query", TWO), ("--document", TWO), ("--query-file", source),
                                ("--document-file", source)):
                result = product([binary, family, action, flag, value, "--operation-name", "B", "--file", workflow],
                                 env=ambient)
                check(result == (0, '{"data":{"metadata":{"stepCount":3}}}\n', ""),
                      f"{mode} {family} {action} {flag}: {result}")

    for tail, sdl, kind in (([], FILE_SDL, "file"), (["--runtime"], RUNTIME_SDL, "runtime")):
        for family in ("graphql", "gql"):
            check(product([binary, family, "schema", *tail], env=ambient) == (0, sdl, ""), f"{mode} {family} {kind} SDL")
        check(product([consumer, "sdl", kind]) == (0, sdl, ""), f"{mode} consumer {kind} SDL")

    usage_and_help(binary, workflow)
    local_failures(binary, directory, workflow)
    alias_refusals(binary, directory, workflow, source, store, ambient)
    closed_output(binary, workflow)

    try:
        trap.accept()
        check(False, f"{mode}: a local command dialed the ambient endpoint")
    except BlockingIOError:
        check(True, "no dial")
    trap.close()
    check(snapshot(store) == before_store, f"{mode}: the store changed")
    check(snapshot(workdir) == before_work, f"{mode}: the work directory changed")
    check((agent_home / "launches.log").read_bytes() == launches, f"{mode}: an agent was launched")
    check(not any(HOME.iterdir()), f"{mode}: the isolated HOME was written")


def alias_refusals(binary, directory, workflow, source, store, ambient):
    files = directory / f"bad-{CANARY}"
    before = snapshot(directory)
    q = ["--query", "{ metadata { nodeCount } }"]
    file_grant = ["--file", workflow]
    runtime_grant = ["--runtime", "7", "--store", store]
    usage_cases = [
        q, file_grant, [*q, *q, *file_grant],
        [*q, "--document", q[1], *file_grant],
        [*q, "--query-file", source, *file_grant],
        [*q, *file_grant, *runtime_grant],
        *[[*q, *file_grant, "--variables", value] for value in ("[]", "null", "invalid")],
    ]
    input_cases = [
        (["--query-file", files / "absent", *file_grant], "input_unavailable"),
        (["--query-file", files / "long.graphql", *file_grant], "input_limit"),
        ([*q, "--file", files / "absent"], "input_unavailable"),
        ([*q, "--file", files / "huge.json"], "input_limit"),
    ]
    unknown_field = '{"errors":[{"message":"Unknown field","extensions":{"code":"UNKNOWN_FIELD"}}]}\n'
    denied_queries = [
        (file_grant, "{ noSuchField }"),
        (file_grant, 'mutation { executeWorkflow(input: {workflowName: "fixture"}) { status } }'),
        (runtime_grant, "mutation { sessionStatus { sessionId } }"),
    ]
    resolver = ('{"data":null,"errors":[{"message":"Resolver failed","path":["sessionStatus"],'
                '"extensions":{"code":"RESOLVER"}}]}\n')

    def expect(family, action, tail, want):
        got = product([binary, family, action, *tail], env=ambient)
        check(got == want, f"{family} {action} {tail}: {got!r}, expected {want!r}")

    for family in ("graphql", "gql"):
        code, out, err = product([binary, family, "--help"], env=ambient)
        check(code == 0 and "noko gql" in out and err == "", f"{family} common help: {code} {out!r} {err!r}")
        for tail in (["extra"], ["--runtime", "--runtime"], q):
            expect(family, "schema", tail, (2, "", USAGE))
        for action in ("execute", "document"):
            for tail in usage_cases:
                expect(family, action, tail, (2, "", USAGE))
            for tail, error in input_cases:
                expect(family, action, tail, (1, "", f"noko: graphql: {error}\n"))
            for grant, document in denied_queries:
                expect(family, action, ["--query", document, *grant], (1, unknown_field, ""))
            for name, run_id in (("absent", "99"), ("corrupt", "7")):
                damaged = directory / f"store-{name}-{CANARY}"
                before_store = snapshot(damaged)
                expect(family, action, ["--query", STATUS, "--runtime", run_id, "--store", damaged],
                       (1, resolver, ""))
                check(snapshot(damaged) == before_store,
                      f"{family} {action} {name}: a refused read changed the store")
    check(snapshot(directory) == before, "an alias refusal changed its fixtures")


def main():
    prepare()
    try:
        boundaries()
        proof()
        require_stage()
        native()
        require_stage()
        products = build_products()
        require_stage()
        model()
        require_stage()
        for mode, (binary, consumer) in products.items():
            suite(mode, binary, consumer)
        require_stage()
        # The unchanged runtime route acceptance over the moved schema.
        run("graphql-runtime-regression", [sys.executable, "-B", "tests/graphql_runtime/check.py",
                                           *check_modes.given([product[0] for product in products.values()])])
    finally:
        shutil.rmtree(SCRATCH, ignore_errors=True)
        print(f"checked={CHECKED[0]} failures={len(FAILURES)} logs={LOGS}", flush=True)
    if FAILURES:
        print("FAILED:", *FAILURES, sep="\n  ")
        return 1
    print("graphql document gate ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
