#!/usr/bin/env python3
"""Gate for the direct workflow list, show, update, delete and restore commands.

Run by `mise run verify:legacy-workflowcli`. It reuses the run directory,
process, proof and fixture helpers of the definition edit gate. Every store is
built through the public CLI over private synthetic catalogs.
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
from contextlib import ExitStack
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1]))
import native_tests  # noqa: E402
from package_store.cli import Host, compact, literal, package, write  # noqa: E402

_spec = importlib.util.spec_from_file_location(
    "definition_edit_gate", Path(__file__).resolve().parents[1] / "definition_edits" / "check.py")
edits = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(edits)

ROOT, RUN, require, run = edits.ROOT, edits.RUN, edits.require, edits.run
REPLAY = "tests/workflow_cli/replay"
REMOVED = ("--workflow-definition-dir", "--session-store", "--mutable", "--exclude-mutable")
WITNESSES = ("listing", "scope_hiding", "ownership", "revision_fence", "tombstone", "removed_flag")


def boundaries():
    run("deps-pure", ["python", "-B", edits.DEPS, "odin/workflowcli", "--forbid", "odin/catalog", "--forbid",
                      "odin/cmd", "--forbid", "vendor"])
    source = "".join(p.read_text() for p in (ROOT / "odin/workflowcli").glob("*.odin"))
    for forbidden in ('"core:os', '"core:sys/posix"'):
        require(forbidden not in source, f"workflowcli imports {forbidden}")
    run("deps-host", ["python", "-B", edits.DEPS, "odin/cmd/noko", "--require", "odin/workflowcli"])
    run("deps-replay", ["python", "-B", edits.DEPS, REPLAY, "--require", "odin/workflowcli", "--forbid",
                        "odin/catalog", "--forbid", "odin/cmd"])


# Every test of the pure package: the binary runs unfiltered.
PURE_TESTS = tuple("workflowcli." + n for n in (
    "removed_flags_refuse_for_every_verb_and_spelling",
    "grammar_reads_every_admitted_option",
    "grammar_refuses_every_other_shape",
    "visibility_follows_the_historical_scope_rules",
    "list_filters_and_mutations_keep_their_guard_order",
    "output_is_sorted_and_keeps_number_text",
    "refused_allocations_never_shorten_a_rendering"))
CATALOG_TESTS = tuple("catalog." + n for n in (
    "registry_publication_is_fenced_atomic_and_durable",
    "registry_decision_orders_refusals",
    "registry_faults_refuse_with_zero_writes",
    "registry_reads_need_rights_and_refuse_damage",
    "registry_summaries_carry_verified_digests_and_guard_source"))
COMMAND_TESTS = tuple("main." + n for n in (
    "workflow_cli_claims_only_the_direct_verbs",
    "workflow_cli_grants_only_the_needed_rights",
    "workflow_cli_input_is_bounded",
    "workflow_cli_maps_errors_to_distinct_refusals",
    "definition_cli_dispatch_claims_only_its_words",
    "definition_cli_paths_collapse_and_refuse_parents",
    "workflow_export_refuses_before_placement",
    "entry_visitor_streams_a_large_directory_with_one_release",
    "sorted_entry_names_survive_on_top_of_the_visitor",
    "import_discovery_holds_only_its_selection",
    "import_discovery_refuses_the_first_failure_in_name_order",
    "import_discovery_takes_eight_sources_and_refuses_nine"))


def unit():
    # package, the tests it must report, whether they are selected by name
    suites = (("odin/workflowcli", PURE_TESTS, False, []),
              ("odin/catalog", CATALOG_TESTS, True, []),
              ("odin/cmd/noko", COMMAND_TESTS, True, ["-vet-packages:main,workflowcli"]))
    for _, names, _, _ in suites:
        native_tests.clean_controls(names)
    # run requires a zero exit, so a failed build stops before anything runs.
    binaries = native_tests.Binaries(RUN, run)
    for mode in check_modes.select(("none", "speed")):
        for package, names, selected, extra in suites:
            label = f"unit-{Path(package).name}-{mode}"
            flags = ["-vet", f"-o:{mode}", *extra, *edits.MEMORY]
            try:
                if selected:
                    out = binaries.select(label, package, flags, names)
                else:
                    out = binaries.suite(label, package, flags)
                native_tests.clean(names, 0, out)
            except native_tests.Rejected as error:
                require(False, f"{label}: {error}")


def model():
    spec = "odin/workflowcli/workflowcli.qnt"
    traces = RUN / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", spec])
    run("quint-witnesses", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                            "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=12",
                            "--seed=12345", "--backend", "rust", "--verbosity=1"])
    named = [traces / f"{w}_run.itf.json" for w in WITNESSES]
    require(all(p.is_file() for p in named) and len(list(traces.glob("*.itf.json"))) == len(named),
            "the witness traces are not exactly the named set")
    replay = RUN / "replay"
    run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *named])
    return named


def mutants(named):
    """Each mutant edits a private copy, so the checkout source never changes."""
    cases = (
        ("scope", "decide.odin", "\t\treturn scope == .Auto\n", "\t\treturn true\n", "scope_hiding", 1, "listed"),
        ("removed", "workflowcli.odin", "if removed_flag(name) {", "if false && removed_flag(name) {",
         "removed_flag", 1, "outcome"),
        ("ownership", "decide.odin",
         "return record.source_kind == .User && record.user_owned && !record.claimed", "return true",
         "ownership", 1, "outcome"),
        ("fence", "decide.odin", "request.expected_revision != record.revision", "false",
         "revision_fence", 4, "outcome"),
    )
    faults = fault_controls.wanted("verify:legacy-workflowcli", [
        (name, ROOT / "odin/workflowcli" / file, old) for name, file, old, *_ in cases
    ])
    for name, file, clean, broken, witness, step, field in cases if faults else ():
        copy = RUN / f"mutant-{name}"
        for part in ("odin/workflowcli", "odin/definitioncli", REPLAY):
            shutil.copytree(ROOT / part, copy / part, ignore=shutil.ignore_patterns("proofs", "*_test.odin"))
        target = copy / "odin/workflowcli" / file
        text = target.read_text()
        require(text.count(clean) == 1, f"mutant {name} does not select exactly one site")
        target.write_text(text.replace(clean, broken))
        exe = RUN / f"replay-{name}"
        run(f"build-{name}", ["odin", "build", copy / REPLAY, *check_modes.plain(), f"-out:{exe}"])
        out = run(f"mutant-{name}", [exe, named[WITNESSES.index(witness)]], expect=(1,))
        require(f"step={step} field={field}" in out, f"mutant {name} did not diverge at step {step} on {field}")


def direct(f, *args, expect=0, data=None, error=None):
    p = subprocess.run([f.binary, "workflow", *args], cwd=f.job / "cwd", env=f.env, pass_fds=f.fds,
                       input=data if data is not None else b"", capture_output=True, timeout=60)
    require(p.returncode == expect, f"{args[:3]} exit {p.returncode} want {expect}: {p.stderr[:600]!r}")
    if expect:
        require(p.stdout == b"", f"{args[:3]} printed output on refusal")
    if error:
        require(error.encode() in p.stderr, f"{args[:3]} stderr {p.stderr[:600]!r}")
    return p.stdout


def closed_stdout(f, *args):
    """A reader that went away is a reported write failure, not a signal death or success."""
    reader, writer = os.pipe()
    os.close(reader)
    try:
        p = subprocess.run([f.binary, "workflow", *args], cwd=f.job / "cwd", env=f.env, pass_fds=f.fds,
                           stdin=subprocess.DEVNULL, stdout=writer, stderr=subprocess.PIPE, timeout=60)
    finally:
        os.close(writer)
    require(p.returncode == 1, f"{args} closed stdout exit {p.returncode}: {p.stderr[:600]!r}")


def described(ident, text):
    return edits.document(ident, text)


def ids_of(output):
    return output.decode().split()


def scenario(binary, consumer, stack):
    f = edits.Fixture(binary, consumer, stack)
    f.call("catalog", "init")
    a = described("Demo", "one")
    b = described("Demo", "two")
    other = described("other", "x")
    f.import_workflow("Demo", a)
    f.import_workflow("other", other)

    before = f.state()
    require(ids_of(direct(f, "list")) == ["Demo", "other"], "list")
    require(ids_of(direct(f, "list", "DEM")) == ["Demo"], "case-insensitive query")
    require(direct(f, "list", "absent") == b"", "query without match")
    table = direct(f, "list", "--output", "table").decode()
    require(table == "NAME\tID\tSOURCE\tSCOPE\tACTIVE\nDemo\tDemo\tuser\tuser\ttrue\n"
                     "other\tother\tuser\tuser\ttrue\n", f"table {table!r}")
    listed = json.loads(direct(f, "list", "--output", "json"))["workflows"]
    lines = [json.loads(line) for line in direct(f, "list", "--output", "jsonl").splitlines()]
    require(listed == lines and list(listed[0]) == sorted(listed[0]), "json and jsonl")
    require(listed[0]["digest"] == hashlib.sha256(a).hexdigest() and listed[0]["revision"] == 1
            and listed[0]["updatedAt"] is None and listed[0]["sourceKind"] == "user", f"item {listed[0]}")
    require(ids_of(direct(f, "list", "--source", "user")) == ["Demo", "other"], "user source")
    for extra in (("--source", "package"), ("--package", "p"), ("--scope", "user"), ("--scope", "project"),
                  ("--description", "absent")):
        require(direct(f, "list", *extra) == b"", f"list {extra}")

    pretty = direct(f, "show", "Demo")
    compact = direct(f, "show", "Demo", "--compact")
    require(pretty.count(b"\n") > 1 and compact.count(b"\n") == 1, "show layout")
    require(json.loads(pretty) == json.loads(a) == json.loads(compact), "show content")
    shown = json.loads(direct(f, "show", "Demo", "--output", "json"))
    require(list(shown) == sorted(shown) and shown["definition"] == json.loads(a) and shown["payloads"] == {}
            and shown["digest"] == hashlib.sha256(a).hexdigest(), f"show json {shown}")
    for extra in (("--scope", "user"), ("--scope", "project")):
        direct(f, "show", "Demo", *extra, expect=1, error="unknown workflow 'Demo'")
    direct(f, "show", "absent", expect=1, error="unknown workflow 'absent'")
    for args in (("list",), ("show", "Demo")):
        closed_stdout(f, *args)
    require(f.state() == before, "a read wrote durable state")

    f.call("deactivate", "Demo")
    require(ids_of(direct(f, "list", "--activation", "active")) == ["other"], "active filter")
    require(ids_of(direct(f, "list", "--activation", "deactivated")) == ["Demo"], "deactivated filter")
    require(json.loads(direct(f, "show", "Demo", "--output", "json"))["active"] is False, "deactivated show")
    f.call("activate", "Demo")

    path = f.job / "cwd" / "b.json"
    path.write_bytes(b)
    path.chmod(0o600)
    revision = json.loads(direct(f, "show", "Demo", "--output", "json"))["revision"]
    before = f.state()
    direct(f, "update", "Demo", "b.json", "--expected-revision", str(revision + 1), expect=1,
           error="definition revision conflict")
    direct(f, "update", "other", "b.json", expect=1,
           error="replacement workflow id 'Demo' does not match target 'other'")
    direct(f, "update", "Demo", "absent.json", expect=1, error="cannot read input file")
    direct(f, "update", "Demo", "-", data=b"{", expect=1, error="invalid workflow definition")
    direct(f, "update", "Demo", "-", data=b" " * (1024 * 1024 + 1), expect=1, error="cannot read input file")
    require(f.state() == before, "a refused update wrote durable state")

    updated = json.loads(direct(f, "update", "Demo", "b.json", "--expected-revision", str(revision),
                                "--origin-id", "x", "--output", "json"))
    require(updated == {"active": True, "digest": hashlib.sha256(b).hexdigest(), "id": "Demo",
                        "revision": revision + 1, "workflow_id": "Demo"}, f"update {updated}")
    # A new process reads the published revision and its history.
    require(json.loads(direct(f, "show", "Demo")) == json.loads(b), "update persisted")
    versions = json.loads(f.call("versions", "Demo", "--output", "json"))["snapshots"]
    require(len(versions) == 2, f"versions {versions}")
    require(direct(f, "update", "Demo", "-", data=a) == b"Demo\n", "update from stdin")

    before = f.state()
    direct(f, "restore", "Demo", "1", expect=1, error="restore requires --yes")
    require(f.state() == before, "restore without consent wrote durable state")
    newest = json.loads(direct(f, "update", "Demo", "-", "--output", "json", data=b))["revision"]
    restored = json.loads(direct(f, "restore", "Demo", "1", "--yes", "--output", "json"))
    require(restored["revision"] == newest + 1 and restored["digest"] == hashlib.sha256(a).hexdigest(),
            f"restore {restored}")
    require(json.loads(direct(f, "show", "Demo")) == json.loads(a), "restore persisted")

    # A row another owner holds is refused by every mutation.
    with sqlite3.connect(f.job / "store" / "catalog.sqlite") as con:
        con.execute("UPDATE heads SET claim=1 WHERE id='Demo'")
        con.execute("UPDATE heads SET ownership=0 WHERE id='other'")
    con.close()
    before = f.state()
    conflict = "ownership conflict: workflow '%s' is not user-owned"
    direct(f, "update", "Demo", "b.json", expect=1, error=conflict % "Demo")
    direct(f, "delete", "Demo", expect=1, error=conflict % "Demo")
    direct(f, "restore", "Demo", "1", "--yes", expect=1, error=conflict % "Demo")
    direct(f, "update", "other", "-", data=other, expect=1, error=conflict % "other")
    direct(f, "delete", "other", expect=1, error=conflict % "other")
    require(f.state() == before, "an ownership refusal wrote durable state")
    require(ids_of(direct(f, "list")) == ["Demo"], "a row without user ownership is not listed")
    direct(f, "show", "other", expect=1, error="unknown workflow 'other'")

    g = edits.Fixture(binary, consumer, stack)
    g.call("catalog", "init")
    g.import_workflow("Demo", a)
    g.import_workflow("other", other)
    require(direct(g, "delete", "Demo") == b"Demo\n", "delete text")
    deleted = json.loads(direct(g, "delete", "other", "--output", "json"))
    require(deleted == {"deleted": True, "id": "other", "workflow_id": "other"}, f"delete json {deleted}")
    require(direct(g, "list") == b"", "tombstones are listed")
    direct(g, "show", "Demo", expect=1, error="unknown workflow 'Demo'")
    before = g.state()
    for name in ("Demo", "absent"):
        direct(g, "delete", name, expect=1, error=f"unknown workflow '{name}'")
    direct(g, "update", "Demo", "-", data=a, expect=1, error="unknown workflow 'Demo'")
    require(g.state() == before, "a missing target wrote durable state")

    # Existing modes keep their routes.
    g.import_workflow("third", described("third", "y"))
    g.call("catalog", "list")
    g.call("catalog", "inspect", "third")
    g.call("definition", "show", "third")
    g.call("deactivate", "third")
    g.call("activate", "third")
    g.call("no-such-verb", expect=2)


def removed_flags(binary, suffix=""):
    """No catalog is configured, so a refusal cannot have opened one."""
    job = edits.SCRATCH / f"bare-{Path(binary).name}{'-attached' if suffix else ''}"
    job.mkdir(mode=0o700)
    env = {"PATH": "/usr/bin:/bin", "HOME": str(job), "TMPDIR": str(edits.SCRATCH)}
    verbs = (("list",), ("show", "a"), ("update", "a", "-"), ("delete", "a"), ("restore", "a", "1"))
    for verb in verbs:
        for flag in REMOVED:
            p = subprocess.run([binary, "workflow", *verb, flag + suffix], cwd=job, env=env,
                               stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
            require(p.returncode == 2 and p.stdout == b"" and f"{flag} has been removed".encode() in p.stderr,
                    f"{verb} {flag}{suffix}: {p.returncode} {p.stderr[:600]!r}")
    require(not list(job.iterdir()), "a usage refusal created files")


def package_visibility(binary, base):
    host = Host(str(binary), ("package",), base)
    foreign = base / "foreign-project"
    foreign.mkdir()
    configured_db = base / "package-data.sqlite"

    def install(name, ident, cwd=None, scope="project"):
        source = host.sources / name
        package(source, name, dict(literal(ident), description="description " + ident))
        result = host.run("install", str(source), "--scope", scope, cwd=cwd, NOKO_DB_PATH=str(configured_db))
        require(result[0] == 0 and result[2] == "", result)

    def call(*args, cwd=None, error=None):
        result = host.run("workflow", *args, cwd=cwd, NOKO_DB_PATH=str(configured_db))
        if error:
            require(result[0] == 1 and result[1] == "" and error in result[2] and str(foreign) not in result[2], result)
        else:
            require(result[0] == 0 and result[2] == "", result)
        return result[1]

    install("project", "alpha")
    install("foreign", "other-project", cwd=foreign)
    install("shared", "omega", scope="user")
    host.route = ()
    write(host.project / "user.json", compact(literal("middle")))
    call("register", "user.json")
    require(call("list").splitlines() == ["alpha", "middle", "omega"], "mixed ID order")
    require(call("list", cwd=foreign).splitlines() == ["middle", "omega", "other-project"], "foreign scope")
    call("show", "alpha", cwd=foreign, error="unknown workflow")
    call("show", "other-project", error="unknown workflow")
    for flags, ids in (
        (("--scope", "user"), ["omega"]),
        (("--scope", "project"), ["alpha"]),
        (("--source", "package"), ["alpha", "omega"]),
        (("--source", "user"), ["middle"]),
        (("--package", "shared"), ["omega"]),
        (("--description", "description alpha"), ["alpha"]),
        (("ALP", "--activation", "active"), ["alpha"]),
        (("--activation", "deactivated"), []),
    ):
        require(call("list", *flags).splitlines() == ids, flags)

    catalog_db = host.home / ".noko/nokoapp/catalog/store/catalog.sqlite"
    original = catalog_db.read_bytes()
    write(host.project / "alpha.json", compact(literal("alpha", "edit")))
    call("update", "alpha", "alpha.json", error="ownership conflict")
    call("delete", "alpha", error="ownership conflict")
    require(catalog_db.read_bytes() == original, "package-only edit changed user heads/history")

    host.route = ("package",)
    install("across-scopes", "alpha", scope="user")
    host.route = ()
    call("show", "alpha", error="ambiguous")
    call("list", "--source", "user", error="ambiguous")
    require(json.loads(call("show", "alpha", "--scope", "project", "--output", "json"))["sourcePackage"] == "project",
            "project disambiguation")
    require(json.loads(call("show", "alpha", "--scope", "user", "--output", "json"))["sourcePackage"] == "across-scopes",
            "user disambiguation")

    host.route = ("package",)
    install("same-scope", "alpha")
    install("user-collision", "middle")
    host.route = ()
    with sqlite3.connect(configured_db) as db:
        db.execute("UPDATE package_workflows SET active=0 WHERE package_name IN ('same-scope','user-collision')")
    call("list", "--scope", "project", "--activation", "active", error="ambiguous")
    call("show", "middle", error="ambiguous")
    call("delete", "middle", error="ambiguous")
    require(catalog_db.read_bytes() == original, "collision changed user heads/history")


def processes():
    for mode, flags in check_modes.select((("debug", ["-o:none", "-debug"]), ("speed", ["-o:speed"]))):
        binary = RUN / f"noko-{mode}"
        consumer = RUN / f"consumer-{mode}"
        run(f"build-noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--",
                                   "odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,workflowcli",
                                   *flags, f"-out:{binary}"])
        run(f"build-consumer-{mode}", ["odin", "build", "tests/definition_edits/consumer", "-vet", *flags,
                                       f"-out:{consumer}"])
        with ExitStack() as stack:
            scenario(str(binary), str(consumer), stack)
        package_visibility(binary, RUN / f"packages-{mode}")
        removed_flags(str(binary))
        print(f"process scenario {mode}: ok", flush=True)
    # The design refuses the attached =value spelling with the same message.
    # Checked after both scenarios so it cannot hide their results.
    for mode in check_modes.select(("debug", "speed")):
        removed_flags(str(RUN / f"noko-{mode}"), "=x")


def main():
    os.chdir(ROOT)
    boundaries()
    edits.lean("odin/workflowcli/proofs/WorkflowCli.lean", "WorkflowCli", 6)
    unit()
    mutants(model())
    processes()
    print(f"legacy workflow CLI gate ok, logs in {RUN}")


if __name__ == "__main__":
    main()
