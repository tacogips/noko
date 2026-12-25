#!/usr/bin/env python3
"""Gate for the loopback web host (`noko serve`), run by `verify:web-bootstrap`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch.
Stages: package boundaries, private import probe, public consumer, Lean proof,
counted native tests in debug and speed, Quint witnesses and invariant,
production replay with targeted mutants, and real CLI acceptance. Every stage
is a foreground command with a complete log.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = "odin/localweb/web.qnt"
PROOF = "odin/localweb/proofs/Admission.lean"
BOOTSTRAP_MODEL = "odin/localweb/bootstrap.qnt"
BOOTSTRAP_PROOF = "odin/localweb/proofs/Bootstrap.lean"
BOOTSTRAP_REPLAY = "tests/local_web/bootstrap_replay"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
TESTS = {
    "localweb": ["size_decisions_cover_the_boundaries", "authority_must_name_the_bound_port",
                 "paths_are_decoded_once_and_classified", "browser_mutation_needs_origin_token_and_json",
                 "announced_limits_follow_the_route", "overview_never_invents_an_empty_inventory",
                 "discovery_record_is_strict", "cleanup_preserves_missing_unsafe_and_replaced_state",
                 "bootstrap_decision_separates_desired_and_bound_ports",
                 "bootstrap_document_is_exact_and_bounded", "capabilities_follow_the_mounts",
                 "graphql_needs_json_the_served_profile_and_the_exact_bearer",
                 "graphql_attempt_reads_once_and_stays_refused", "probe_record_needs_one_literal_token",
                 "graphql_composite_spends_each_decision_once",
                 "graphql_field_authority_names_one_field"],
    "webconfig": ["granted_reads_follow_each_commit_of_the_shared_owner",
                  "granted_reads_refuse_a_replaced_or_unsafe_root"],
    "webhost": ["head_parsing_rejects_ambiguous_framing", "chunked_bodies_are_capped_before_addition",
                "responses_carry_exact_hardening_headers", "probe_reports_allocation_failure_without_io",
                "probe_releases_its_buffer_without_state",
                "control_requests_need_an_exact_frame", "control_replies_round_trip_names_only",
                "editor_publication_failures_keep_source_and_recover",
                "editor_jobs_interleave_and_cancel_only_their_target",
                "combined_routes_select_one_operation", "combined_admission_refusals_reach_no_operation",
                "combined_framing_is_bounded_and_recovers",
                "reported_capabilities_follow_the_live_mounts",
                "workers_client_requests", "workers_client_bootstrap", "workers_client_snapshot",
                "workers_client_faults", "workers_client_bound_send"],
    "webcli": ["host_options_take_separate_or_attached_values", "bad_arguments_are_usage_errors",
               "probes_and_help_are_exact",
               "store_selectors_are_paired", "session_allocation_failures_release_everything",
               "editor_options_need_an_explicit_root_and_profile",
               "configuration_grant_needs_one_absolute_root"],
}
BOOTSTRAP_RUNS = ["launchRead", "changeRead", "disableRestore", "refusal", "rebind", "mounts"]
BOOTSTRAP_OPS = {"init", "launch", "read", "commit", "damage", "repair", "stop"}
# name -> (production text, mutated text, witness, first divergent row, field)
BOOTSTRAP_MUTANTS = {
    "duplicated_bound_port": ("view.configured_port = desired.port", "view.configured_port = facts.bound_port",
                              "changeRead", 5, "configuredPort"),
    "frozen_revision": ("view.revision = desired.revision", "view.revision = 3", "changeRead", 5, "revision"),
    "advertised_disabled_write": ("if mounts.editor_writable {set += {.Workflow_Editor_Write}}",
                                  "if mounts.editor {set += {.Workflow_Editor_Write}}", "mounts", 2,
                                  "capabilities"),
}
RUNS = ["bindFailure", "publicationRollback", "repeatedReads", "inventoryChange", "badAuthority",
        "oversizedInput", "expiry", "staleCsrf", "refusedProbe", "successorPreservation"]
# name -> (source file, production text, mutated text, witness that must diverge)
MUTANTS = {
    "cap_equality": ("admission.odin", "return announced <= cap && accumulated <= cap",
                     "return announced < cap && accumulated <= cap", "oversizedInput"),
    "wrong_port": ("admission.odin", "return number == int(port)", "return number > 0 && port > 0", "badAuthority"),
    "stale_token": ("admission.odin", "return difference == 0", "return len(supplied) > 0", "staleCsrf"),
    "fabricated_zero": ("projection.odin", 'return {503, `{"error":"unavailable","serviceName":"noko"}`, true}',
                        'return {200, `{"error":"unavailable","serviceName":"noko"}`, true}', "inventoryChange"),
    "unconditional_unlink": ("discovery.odin",
                             "if !present || !safe || string(current) != string(published) {return .Preserve}",
                             "if !present || !safe || len(published) < 0 {return .Preserve}",
                             "successorPreservation"),
}


def main():
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="web.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="web-bootstrap-logs.", dir=ROOT / ".raven"))
    print("logs", logs, flush=True)
    counter = [0]

    def run(label, command, fails=False, timeout=1800):
        counter[0] += 1
        log = logs / f"{counter[0]:02d}-{label}.log"
        with log.open("x") as output:
            result = subprocess.run([str(c) for c in command], stdout=output, stderr=subprocess.STDOUT,
                                    stdin=subprocess.DEVNULL, timeout=timeout, cwd=ROOT)
        text = log.read_text(errors="replace")
        good = (result.returncode != 0) if fails else (result.returncode == 0)
        print(f"{'ok  ' if good else 'FAIL'} {label}: exit {result.returncode} log {log}", flush=True)
        if not good:
            print(text[-6000:])
            sys.exit(1)
        return text

    def deps(label, entry, require=(), forbid=()):
        command = ["python", "-B", DEPS, entry]
        for path in require:
            command += ["--require", path]
        for path in forbid:
            command += ["--forbid", path]
        run("deps-" + label, command)

    deps("localweb", "odin/localweb", forbid=["odin/webhost", "odin/webcli", "odin/webconfig", "odin/localconfig",
                                              "odin/cmd", "vendor"])
    deps("webconfig", "odin/webconfig", require=["odin/localconfig", "odin/localweb"],
         forbid=["odin/webhost", "odin/webcli", "odin/cmd", "vendor"])
    deps("webhost", "odin/webhost", require=["odin/localweb", "odin/webconfig"],
         forbid=["odin/webcli", "odin/cmd", "odin/flowapi", "odin/runhost"])
    deps("webcli", "odin/webcli", require=["odin/webhost", "odin/localweb"], forbid=["odin/cmd", "odin/flowapi"])
    deps("cmd", "odin/cmd/noko", require=["odin/webcli", "odin/webhost", "odin/localweb", "odin/webconfig"])
    deps("bootstrap-replay", BOOTSTRAP_REPLAY, require=["odin/localweb"],
         forbid=["odin/webhost", "odin/webconfig", "vendor"])
    deps("consumer", "tests/local_web/consumer", require=["odin/localweb"], forbid=["odin/webhost", "vendor"])
    deps("replay", "odin/localweb/replay", require=["odin/localweb"], forbid=["odin/webhost", "vendor"])

    refused = run("private-probe", ["odin", "build", "tests/local_web/probe_private", *check_modes.plain(), "-vet", "-max-error-count:20",
                                    f"-out:{work}/probe-private"], fails=True)
    for name in ("read_port", "publish", "unpublish", "mint_token", "parse_head"):
        if f"'{name}' is not exported by 'webhost'" not in refused:
            sys.exit(f"private probe failed for another reason: {name}")

    for label, path in (("lean", PROOF), ("lean-bootstrap", BOOTSTRAP_PROOF)):
        run(label, [".raven/raven", "lean", "prove", path])
        proof = re.sub(r"--[^\n]*", "", (ROOT / path).read_text())
        for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
            if re.search(rf"\b{hole}\b", proof):
                sys.exit(f"proof {path} mentions {hole}")

    for package, names in TESTS.items():
        sources = "".join(p.read_text() for p in (ROOT / "odin" / package).glob("*_test.odin"))
        declared = re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M)
        if sorted(declared) != sorted(names):
            sys.exit(f"test list of {package} differs from its sources")
        qualified = ",".join(f"{package}.{name}" for name in names)
        for mode, option in MODES.items():
            text = run(f"test-{package}-{mode}",
                       ["odin", "test", f"odin/{package}", "-vet", option, "-define:ODIN_TEST_THREADS=1",
                        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES={qualified}",
                        f"-out:{work}/{package}-{mode}"])
            if not re.search(rf"Finished {len(names)} tests\b", text):
                sys.exit(f"{package} {mode} did not finish {len(names)} tests")

    for mode, option in MODES.items():
        run(f"consumer-build-{mode}", ["odin", "build", "tests/local_web/consumer", "-vet", option,
                                       f"-out:{work}/consumer-{mode}"])
        run(f"consumer-{mode}", [f"{work}/consumer-{mode}"])

    traces = work / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=web", "--match=_run$", "--backend", "rust", "--seed=12345",
                       "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", MODEL, "--main=web", "--invariant=safe", "--max-samples=1000",
                            "--max-steps=30", "--seed=12345", "--backend", "rust", "--verbosity=1"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")

    replay = work / "replay"
    run("replay-build", ["odin", "build", "odin/localweb/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *witnesses])
    vectors = [",".join(row) for row in re.findall(r"^#guard (\w+) (\d+) (\d+) (\d+) == (true|false)$",
                                                  (ROOT / PROOF).read_text(), re.M)]
    if len(vectors) != 11:
        sys.exit("Lean decision vectors are missing")
    run("replay-vectors", [replay, "vectors", *vectors])

    for name, (source, old, new, witness) in MUTANTS.items():
        package = work / f"mutant-{name}" / "localweb"
        (package / "replay").mkdir(parents=True)
        for path in (ROOT / "odin/localweb").glob("*.odin"):
            if not path.name.endswith("_test.odin"):
                shutil.copyfile(path, package / path.name)
        shutil.copyfile(ROOT / "odin/localweb/replay/main.odin", package / "replay/main.odin")
        text = (package / source).read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        (package / source).write_text(text.replace(old, new))
        exe = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", package / "replay", *check_modes.plain(), f"-out:{exe}"])
        output = run(f"mutant-{name}", [exe, traces / f"{witness}_run.itf.json"], fails=True)
        if "MISMATCH" not in output:
            sys.exit(f"mutant {name} failed without a divergence")

    live = work / "bootstrap-traces"
    live.mkdir()
    run("bootstrap-quint-check", [".raven/raven", "quint", "check", BOOTSTRAP_MODEL])
    run("bootstrap-quint-runs", ["quint", "test", BOOTSTRAP_MODEL, "--main=bootstrap", "--match=_run$",
                                 "--backend", "rust", "--seed=12345", "--out-itf", f"{live}/{{test}}.itf.json"])
    run("bootstrap-quint-invariant", ["quint", "run", BOOTSTRAP_MODEL, "--main=bootstrap", "--invariant=safe",
                                      "--max-samples=1000", "--max-steps=30", "--seed=12345", "--backend", "rust",
                                      "--verbosity=1"])
    documents = [live / f"{name}_run.itf.json" for name in BOOTSTRAP_RUNS]
    if sorted(live.glob("*.itf.json")) != sorted(documents):
        sys.exit("bootstrap witness traces differ from the required set")
    covered = {state["inp"]["op"] for path in documents for state in json.loads(path.read_text())["states"]}
    if covered != BOOTSTRAP_OPS:
        sys.exit(f"bootstrap witnesses cover {sorted(covered)}")
    bootstrap_replay = work / "bootstrap-replay"
    run("bootstrap-replay-build", ["odin", "build", BOOTSTRAP_REPLAY, *check_modes.plain(), "-vet", f"-out:{bootstrap_replay}"])
    run("bootstrap-replay", [bootstrap_replay, *documents])
    rows = [f"{','.join(inputs.split())}={expected.replace(' ', '')}" for inputs, expected in
            re.findall(r"^#guard row ([\d ]+) == \[([\d, ]+)\]$", (ROOT / BOOTSTRAP_PROOF).read_text(), re.M)]
    if len(rows) != 12:
        sys.exit("Lean bootstrap vectors are missing")
    run("bootstrap-vectors", [bootstrap_replay, "vectors", *rows])

    for name, (old, new, witness, row, field) in BOOTSTRAP_MUTANTS.items():
        tree = work / f"mutant-{name}"
        (tree / BOOTSTRAP_REPLAY).mkdir(parents=True)
        for package_name in ("localweb", "configadmin"):
            (tree / "odin" / package_name).mkdir(parents=True)
            for path in (ROOT / "odin" / package_name).glob("*.odin"):
                if not path.name.endswith("_test.odin"):
                    shutil.copyfile(path, tree / "odin" / package_name / path.name)
        shutil.copyfile(ROOT / BOOTSTRAP_REPLAY / "main.odin", tree / BOOTSTRAP_REPLAY / "main.odin")
        source = tree / "odin/localweb/bootstrap.odin"
        text = source.read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        source.write_text(text.replace(old, new))
        exe = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", tree / BOOTSTRAP_REPLAY, *check_modes.plain(), f"-out:{exe}"])
        trace = live / f"{witness}_run.itf.json"
        output = run(f"mutant-{name}", [exe, trace], fails=True)
        if f"MISMATCH {trace} row {row} field {field}\n" not in output:
            sys.exit(f"mutant {name} did not diverge at row {row} field {field}")

    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                             "-vet-packages:main,operator,webcli,webhost,webconfig,localweb", option,
                             f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    fixtures = work / "cli"
    fixtures.mkdir()
    print(run("cli", ["python", "-B", "tests/local_web/cli.py", fixtures, *binaries]), end="")
    print("web-bootstrap gate ok; logs", logs)


if __name__ == "__main__":
    main()
