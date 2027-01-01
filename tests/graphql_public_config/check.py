#!/usr/bin/env python3
"""Gate for the configuration and provider grants of the public GraphQL mount.

Run by `verify:graphql-public-config` through `.raven/raven builds run`. Stages
are package boundaries, Lean, counted native tests in debug and speed, Quint
witnesses with production replay and a mutant without the exact grant
comparison, and process acceptance against a checked build and the coordinated
noko binary.
"""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HERE = "tests/graphql_public_config"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = f"{HERE}/public_config.qnt"
PROOFS = [f"{HERE}/PublicConfig.lean", "odin/modelcatalog/proofs/ModelCatalog.lean"]
REPLAY = f"{HERE}/replay"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
TESTS = {
    "odin/localweb": ("localweb", ["graphql_field_authority_names_one_field",
                                   "graphql_composite_spends_each_decision_once"]),
    "odin/cmd/noko": ("main", ["web_config_grants_take_one_read_and_one_mutation_with_exact_operands",
                               "web_config_domain_binds_each_field_to_its_own_authority",
                               "web_config_and_providers_mount_together",
                               "web_providers_grants_refuse_duplicates_missing_revisions_and_mixed_actors",
                               "web_providers_domain_selects_only_the_granted_roots",
                               "web_config_settlement_without_a_replacement_leaves_no_reply",
                               "web_config_owner_outcomes_keep_their_wire_codes",
                               "web_config_failed_request_setup_releases_its_arena",
                               "web_config_owner_root_stays_apart_from_every_service_root",
                               "web_providers_lost_reply_after_commit_is_indeterminate"]),
}
# Only the package with fail and lose commit tests needs the owner fault hooks.
FAULT_DEFINES = {"main": ["-define:LOCALCONFIG_FAULTS=true"]}
VET_PACKAGES = "-vet-packages:main,webcli,webhost,localweb,webgraphql,webdispatch"
RUNS = ["exactWrite", "crossedGrant", "lowScope", "noWriteGrant", "noResource", "unsized", "changedField",
        "repeatedWrite", "shutdown", "reset"]
MUTANT_SOURCE = "odin/localweb/graphql.odin"
MUTANT_OLD = "return g.field == field && graphql_allows("
MUTANT_NEW = "return graphql_allows("
MUTANT_WITNESS, MUTANT_ROW = "crossedGrant", 1


def main():
    faults = fault_controls.wanted("verify:graphql-public-config", [
        ("production replay", MUTANT_SOURCE, MUTANT_OLD),
    ])
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="publicconfig.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="graphql-public-config-logs.", dir=ROOT / ".raven"))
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

    run("deps-webdispatch", ["python", "-B", DEPS, "odin/webdispatch", "--require", "odin/localweb",
                             "--forbid", "odin/cmd", "--forbid", "odin/providers", "--forbid", "odin/localconfig"])
    run("deps-cmd", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/webdispatch",
                     "--require", "odin/providers", "--require", "odin/localconfig"])

    for number, proof in enumerate(PROOFS):
        run(f"lean-{number}", [".raven/raven", "lean", "prove", proof])
        source = re.sub(r"/-.*?-/|--[^\n]*", "", (ROOT / proof).read_text(), flags=re.S)
        for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
            if re.search(rf"\b{hole}\b", source):
                sys.exit(f"{proof} mentions {hole}")

    for path, (package, names) in TESTS.items():
        sources = "".join(p.read_text() for p in (ROOT / path).glob("*_test.odin"))
        declared = set(re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M))
        if set(names) - declared:
            sys.exit(f"test list of {package} differs from its sources: {set(names) - declared}")
        if package == "main":
            own = {n for n in declared if n.startswith(("web_config_", "web_providers_"))}
            if own != set(names):
                sys.exit(f"uncounted tests in {package}: {own - set(names)}")
        qualified = ",".join(f"{package}.{name}" for name in names)
        for mode, option in MODES.items():
            text = run(f"test-{package}-{mode}",
                       ["odin", "test", path, "-vet", VET_PACKAGES, option, "-define:ODIN_TEST_THREADS=1",
                        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES={qualified}",
                        *FAULT_DEFINES.get(package, []), f"-out:{work}/{package}-{mode}"])
            if not re.search(rf"Finished {len(names)} tests?\b", text):
                sys.exit(f"{package} {mode} did not finish {len(names)} tests")

    traces = work / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=public_config", "--match=_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", MODEL, "--main=public_config", "--invariant=safe",
                            "--max-samples=1000", "--max-steps=30", "--seed=12345", "--backend", "rust",
                            "--verbosity=1"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")

    replay = work / "replay"
    run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *witnesses])

    if faults:
        tree = work / "mutant"
        shutil.copytree(ROOT / "odin/localweb", tree / "odin/localweb", ignore=shutil.ignore_patterns("*_test.odin"))
        shutil.copytree(ROOT / REPLAY, tree / REPLAY)
        source = tree / MUTANT_SOURCE
        text = source.read_text()
        if text.count(MUTANT_OLD) != 1:
            sys.exit("the mutant no longer names one production decision")
        source.write_text(text.replace(MUTANT_OLD, MUTANT_NEW))
        exe = work / "replay-mutant"
        run("mutant-build", ["odin", "build", tree / REPLAY, *check_modes.plain(), f"-out:{exe}"])
        trace = traces / f"{MUTANT_WITNESS}_run.itf.json"
        output = run("mutant", [exe, trace], fails=True)
        if f"MISMATCH {trace} row {MUTANT_ROW}:" not in output:
            sys.exit("the grant comparison mutant did not diverge at its write row")

    (work / "checked").mkdir()
    checked = work / "checked/noko"
    run("noko-checked", ["odin", "build", "odin/cmd/noko", "-vet", VET_PACKAGES, "-debug", f"-out:{checked}"])
    fixtures = work / "cli"
    fixtures.mkdir()
    print(run("cli", ["python", "-B", f"{HERE}/cli.py", fixtures, checked, check_modes.noko()]), end="")
    print("graphql-public-config gate ok; logs", logs)


if __name__ == "__main__":
    main()
