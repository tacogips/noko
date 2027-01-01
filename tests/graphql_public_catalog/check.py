#!/usr/bin/env python3
"""Gate for the public GraphQL workflow catalog.

Run by `mise run verify:graphql-public-catalog`. usage: check.py DEBUG_NOKO SPEED_NOKO

Boundaries, the Lean proof, Quint witnesses with production replay and mutants,
then the loopback acceptance of `noko serve --graphql-public`. All children are
foreground or owned and reaped. Loopback only, synthetic data.
"""
import importlib.util
from pathlib import Path
import re
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HERE = Path("tests/graphql_public_catalog")


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


edits = load("definition_edits_gate", "tests/definition_edits/check.py")
web = load("graphql_web_cli", "tests/graphql_web_host/cli.py")
suite = load("public_catalog_acceptance", HERE / "acceptance.py").Suite(edits, web)

require, run, RUN = edits.require, edits.run, edits.RUN
SEED = "12345"
WITNESSES = ("scope_run", "revision_run", "grant_run")
# Mutant name, the witness it must break and the first diverging step.
MUTANTS = (("skip_immutable", "scope_run", 3), ("skip_revision", "revision_run", 3),
           ("skip_delete_grant", "grant_run", 2))
THEOREMS = ("project_precedes_user", "user_resolves_without_project", "publish_iff", "immutable_never_publishes",
            "refusal_writes_nothing", "refused_consolidation_retires_nothing", "committed_retirement_is_total",
            "delete_removes_every_source", "deactivate_keeps_liveness")


def boundaries():
    run("deps-rules", ["python", "-B", edits.DEPS, "odin/publiccatalog", "--forbid", "odin/catalog",
                       "--forbid", "odin/cataloggraphql", "--forbid", "odin/cmd", "--forbid", "vendor"])
    run("deps-graphql", ["python", "-B", edits.DEPS, "odin/cataloggraphql", "--require", "odin/publiccatalog",
                         "--forbid", "odin/catalog", "--forbid", "odin/cmd", "--forbid", "vendor/hako"])
    run("deps-replay", ["python", "-B", edits.DEPS, str(HERE / "replay"), "--require", "odin/publiccatalog",
                        "--forbid", "odin/catalog", "--forbid", "odin/cataloggraphql", "--forbid", "odin/cmd"])
    run("deps-store", ["python", "-B", edits.DEPS, "odin/publiccatalog/store", "--require", "odin/publiccatalog",
                       "--require", "odin/catalog", "--forbid", "odin/cataloggraphql", "--forbid", "odin/cmd",
                       "--forbid", "vendor/odin-graphql", "--forbid", "vendor/miko"])
    run("deps-consumer", ["python", "-B", edits.DEPS, str(HERE / "consumer"), "--require", "odin/publiccatalog",
                          "--forbid", "odin/catalog", "--forbid", "odin/cmd", "--forbid", "vendor"])
    run("deps-dispatch", ["python", "-B", edits.DEPS, "odin/webdispatch", "--forbid", "odin/catalog",
                          "--forbid", "odin/cmd"])
    run("deps-cmd", ["python", "-B", edits.DEPS, "odin/cmd/noko", "--require", "odin/publiccatalog",
                     "--require", "odin/publiccatalog/store", "--require", "odin/cataloggraphql"])


def proof():
    # lean() also audits the axioms of every theorem and requires this count.
    source = str(HERE / "PublicCatalog.lean")
    text = (ROOT / source).read_text()
    missing = [t for t in THEOREMS if not re.search(rf"^theorem {t}\b", text, re.M)]
    require(not missing, f"lean theorems are missing {missing}")
    edits.lean(source, "PublicCatalog", len(THEOREMS))


def model():
    faults = fault_controls.wanted("verify:graphql-public-catalog", fault_controls.defines(
        "PUBLIC_CATALOG_MUTANT", (row[0] for row in MUTANTS), "tests/graphql_public_catalog/replay"))
    spec = str(HERE / "public_catalog.qnt")
    traces = RUN / "public-catalog-traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", spec])
    run("quint-witnesses", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                            "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=12",
                            f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])
    named = [traces / f"{w}.itf.json" for w in WITNESSES]
    require(all(p.is_file() for p in named) and len(list(traces.glob("*.itf.json"))) == len(named),
            "the witness traces are not exactly the named set")
    # Seeded random traces replayed through the same production decisions.
    seeded = traces / "seeded"
    seeded.mkdir()
    run("quint-seeded", ["quint", "run", spec, "--invariant=safe", "--max-samples=200", "--max-steps=20",
                         f"--seed={SEED}", "--backend", "rust", "--verbosity=1", "--n-traces=40",
                         "--out-itf", f"{seeded}/seeded-{{seq}}.itf.json"])
    random = sorted(seeded.glob("*.itf.json"))
    require(len(random) == 40, f"wanted 40 seeded traces, found {len(random)}")

    def build(name, *flags):
        binary = RUN / name
        run(f"build-{name}", ["odin", "build", HERE / "replay", "-vet", "-vet-packages:main", *flags,
                              f"-out:{binary}"])
        return binary

    for mode in check_modes.select(("none", "speed")):
        binary = build(f"replay-{mode}", f"-o:{mode}")
        out = run(f"replay-run-{mode}", [binary, *named, *random])
        require("leaks=0 bad_frees=0" in out, f"replay {mode} did not report clean memory")
    for mutant, witness, step in MUTANTS if faults else ():
        binary = build(f"mutant-{mutant}", *check_modes.plain(), f"-define:PUBLIC_CATALOG_MUTANT={mutant}")
        out = run(f"mutant-run-{mutant}", [binary, traces / f"{witness}.itf.json"], expect=(1,))
        require(re.search(rf"step {step} action \w+ kind STATE_MISMATCH", out),
                f"mutant {mutant} did not diverge at step {step} of {witness}")


def main():
    require(len(sys.argv) in (2, 3), "usage: check.py DEBUG_NOKO [SPEED_NOKO]")
    boundaries()
    proof()
    model()
    for binary in sys.argv[1:]:
        suite.run(str(Path(binary).resolve(strict=True)))


if __name__ == "__main__":
    main()
