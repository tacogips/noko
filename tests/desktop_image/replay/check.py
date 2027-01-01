"""Run the ordinary desktop image retained-corpus diagnostic under custody."""
import argparse
from contextlib import contextmanager
from dataclasses import asdict
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tomllib

from inventory import (HELD, HERE, MODEL, ROOT, VECTOR, VECTOR_SHA, Command, Input, Rejected,
                       _require, canonical_operand, check_modes, commands, environment, inventory)
import proof_dispatch as dispatch

from derive_inventory import HEX, PINS, canonical, decode, digest, model_runs, origin
from held import Archive, custody, identity, read, recheck, sync_directory
import probes


LOG_LIMIT = 16 * 1024 * 1024
GIT_ENV = {"PATH": os.defpath, "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1",
           "GIT_CONFIG_GLOBAL": os.devnull, "GIT_OPTIONAL_LOCKS": "0"}
REFUSALS = {"malformed-json", "duplicate-key", "trace.states row count", "trace.vars",
            "row.#meta.index", "requested", "row"}
SOURCE_SPELLINGS = {
    "directed": {MODEL, f"{MODEL}::{{test}}", f"{MODEL} {{test}}"},
    "random": {MODEL},
}
BOUND_FILES = (
    MODEL, "mise.toml", "scripts/check_modes.py", "tests/proof_dispatch.py", "tests/native_tests.py",
    "tests/desktop_delivery/image/alias_evidence.py",
    *(str(path.relative_to(ROOT)) for path in (
        HERE / "check.py", HERE / "held.py", HERE / "inventory.py", HERE / "derive_inventory.py",
        HERE / "probes.py", VECTOR, HERE / "main.odin", HERE / "wire.odin",
        HERE / "compare.odin", HERE / "replay_test.odin",
    )),
)


def git(checkout, *args):
    return subprocess.run(("git", *args), cwd=checkout, stdin=subprocess.DEVNULL, capture_output=True,
                          env=GIT_ENV, timeout=30, check=True).stdout


def check_revision(checkout, revision):
    _require(checkout == ROOT and isinstance(revision, str) and re.fullmatch(r"[0-9a-f]{40}", revision),
             "expected this checkout and its full independently reviewed revision")
    _require(git(checkout, "rev-parse", "--show-toplevel").decode().rstrip("\n") == str(checkout)
             and git(checkout, "rev-parse", "HEAD").decode().rstrip("\n") == revision,
             "checked revision differs from reviewed revision")
    _require(not git(checkout, "status", "--porcelain", "--untracked-files=all"),
             "reviewed checkout must be clean")


def read_checkout(checkout, revision):
    marks = []
    fixture = None
    for path in BOUND_FILES:
        mark, raw = read(checkout / path, cap=LOG_LIMIT)
        _require(raw == git(checkout, "show", f"{revision}:{path}"), f"checked source drift: {path}")
        if path.endswith("/replay_test.odin"):
            fixture = probes.fixture(raw.decode("utf-8"))
        marks.append(mark)
    return tuple(marks), fixture


def historical(custody_directory, model_raw):
    marks = []
    files = {}
    for name, expected in PINS.items():
        mark, files[name] = read(custody_directory / name, expected=expected)
        marks.append(mark)
    source = decode(files["image3.json"])
    batch = decode(files["imrun2-inventory.json"])
    original = origin(source, batch, model_runs(model_raw))
    for stream, record in source["steps"].items():
        mark, _ = read(custody_directory / f"image3-{stream}.log", expected=record["sha256"],
                       empty=stream == "check", cap=LOG_LIMIT)
        marks.append(mark)
    for record in batch["executions"]:
        for extension, stream in (("out", "stdout"), ("err", "stderr")):
            mark, _ = read(custody_directory / f"{record['suite']}.{extension}",
                           expected=record[f"{stream}Sha256"], empty=stream == "stderr", cap=LOG_LIMIT)
            marks.append(mark)
    return marks, {
        "archiveOriginal": str(original),
        "historicalSource": source,
        "historicalBatch": batch,
        "provenanceGaps": [
            "Quint version and Rust evaluator identity were not recorded.",
            "The historical source commit is outside the reviewed ancestry. The pinned model bytes agree.",
            "The historical executable digest comes from the batch record. Its reproducible build is unavailable.",
        ],
    }


def path_value(value):
    _require(type(value) is str and "\0" not in value and "\n" not in value and str(Path(value)) == value,
             "expected a canonical recorded path")
    path = Path(value)
    canonical_operand(path)
    return path


def pins(values):
    _require(type(values) is dict, "expected a path-to-digest map")
    result = {}
    for value, sha in values.items():
        _require(type(sha) is str and HEX.fullmatch(sha), f"invalid independent digest: {value}")
        result[path_value(value)] = sha
    return result


def load_review(path, expected, checkout, revision, archive, mode):
    _require(type(expected) is str and HEX.fullmatch(expected), "missing independent diagnostic review digest")
    mark, raw = read(path, expected=expected, cap=LOG_LIMIT)
    body = decode(raw)
    _require(type(body) is dict and body.keys() ==
             {"version", "revision", "vectorSha256", "archive", "custody", "source", "refusal",
              "compiler", "toolFiles", "dependencies"}, "invalid review record fields")
    _require(type(body["version"]) is int and body["version"] == 1 and body["revision"] == revision
             and body["vectorSha256"] == VECTOR_SHA and path_value(body["archive"]) == archive,
             "review does not bind this revision, vector and archive")
    sources = body["source"]
    _require(type(sources) is dict and sources.keys() == SOURCE_SPELLINGS.keys()
             and all(type(value) is str and value in SOURCE_SPELLINGS[key] for key, value in sources.items()),
             "unreviewed historical ITF source spelling")
    refusals = body["refusal"]
    _require(type(refusals) is dict and refusals.keys() == REFUSALS
             and all(type(value) is str and value and not any(c in value for c in "\r\n\0")
                     for value in refusals.values()), "missing reviewed exact native refusal diagnostics")

    compiler = path_value(body["compiler"])
    tools = pins(body["toolFiles"])
    _require(compiler in tools and os.access(compiler, os.X_OK), "missing pinned executable compiler")
    dependencies = body["dependencies"]
    _require(type(dependencies) is dict and set(dependencies) == set(check_modes.select(("none", "speed"))),
             "review must cover each selected mode")
    reviewed = dependencies[mode]
    _require(type(reviewed) is dict and reviewed.keys() == {"source_files", "load_files"},
             "missing compiler dependency categories")
    closure = {key: pins(value) for key, value in reviewed.items()}
    sources_needed = {HERE / name for name in ("main.odin", "wire.odin", "compare.odin")}
    sources_needed.add(checkout / "odin/desktopimage/transition.odin")
    _require(sources_needed <= closure["source_files"].keys()
             and any(path.is_relative_to(checkout / "vendor/raven/quint-odin")
                     for path in closure["source_files"]), "incomplete reviewed Odin closure")

    configured = tomllib.loads((checkout / "mise.toml").read_text())["tools"]["odin"]
    _require(type(configured) is str and re.fullmatch(r"dev-[0-9]{4}-[0-9]{2}", configured),
             "unrecognized checkout compiler pin")
    return mark, body, compiler, configured, tools, closure


def file_marks(paths):
    result = {}
    for path, expected in paths.items():
        before = identity(path.lstat())
        evidence = dispatch._describe(path, linked=True)
        _require(before == identity(path.lstat()) and evidence["sha256"] == expected,
                 f"build input differs from reviewed pin: {path}")
        result[path] = dict(evidence, identity=before)
    return result


def log_record(path):
    return dispatch._describe(path, private=True, empty=True)


def foreground(command, folder, records):
    """Log separate complete streams and reap the group leader before returning."""
    dispatch._mkdir(folder)
    record = {"command": asdict(command), "state": "interrupted", "exit": None, "complete": False}
    records.append(record)
    stdout, stderr = folder / "stdout", folder / "stderr"
    try:
        with dispatch._open_new(stdout) as out, dispatch._open_new(stderr) as err:
            try:
                child = subprocess.Popen(command.argv, cwd=command.cwd, env=dict(command.env),
                                         stdin=subprocess.DEVNULL, stdout=out, stderr=err, process_group=0)
                try:
                    record["exit"] = child.wait(timeout=command.timeout)
                    record["state"] = "exited"
                except subprocess.TimeoutExpired:
                    record["state"] = "timeout"
                finally:
                    # Signal only while the child PID is still owned. After
                    # wait it can be recycled as an unrelated process group.
                    if child.returncode is None:
                        try:
                            os.killpg(child.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        finally:
                            record["exit"] = child.wait()
            finally:
                dispatch._sync(out)
                dispatch._sync(err)
        record.update(stdout=log_record(stdout), stderr=log_record(stderr), complete=True)
    except BaseException as error:
        record["failure"] = str(error) or type(error).__name__
        for path in (stdout, stderr):
            if path.exists():
                record[path.name] = log_record(path)
        raise
    finally:
        dispatch._write(folder / "outcome.json", dispatch._json(evidence_value(record)))
    _require(record["state"] == "exited" and type(record["exit"]) is int and record["exit"] == command.exit,
             f"unexpected child result ({record['state']}, {record['exit']}): {folder}")
    return record


def evidence_value(obj):
    if isinstance(obj, Path):
        return str(obj)
    if isinstance(obj, dict):
        return {key: evidence_value(value) for key, value in obj.items()}
    if isinstance(obj, (list, tuple)):
        return [evidence_value(value) for value in obj]
    return obj


def stream(record, name):
    entry = record[name]
    _require(entry["length"] <= LOG_LIMIT, f"unexpected oversized child output: {entry['path']}")
    return dispatch._intact(entry, private=True, data=True)


def build(checkout, directory, mode, compiler, compiler_version, tools, closure, report):
    executable = directory / "desktop-image-replay"
    dependencies = directory / "dependencies.json"
    env = environment(directory)
    records = report["build"]
    report["toolProvenanceGap"] = (
        "The driver checks the supplied toolFiles pins. Completeness of the toolchain roster, "
        "including the system linker and SDK inputs selected by the build environment, "
        "requires independent review."
    )
    bindings = {**tools, **closure["source_files"], **closure["load_files"]}
    _require(all(bindings[path] == sha for group in (tools, *closure.values()) for path, sha in group.items()),
             "conflicting tool/source pins")
    before = file_marks(bindings)
    report["buildInputs"] = list(before.values())
    version = Command(f"{mode}-version", (str(compiler), "version"), checkout, env, (), 30, mode=mode)
    output = foreground(version, directory / "version", records)
    invoked = os.fsencode(version.argv[0])
    expected = (re.escape(invoked) + rb" version " + compiler_version.encode()
                + rb"(?:[: ][^\r\n\0]*|-nightly(?::[0-9a-f]{7,40})?)?\n")
    _require(invoked.startswith(b"/") and invoked.endswith(b"/odin")
             and re.fullmatch(expected, stream(output, "stdout")) and not stream(output, "stderr"),
             "compiler version differs from checkout pin")

    command = Command(
        f"{mode}-build", (str(compiler), "build", str(HERE), f"-o:{mode}", "-vet", "-vet-nil-deref",
                          "-vet-uninitialized", "-vet-atomic-access", f"-out:{executable}",
                          "-export-dependencies:json", f"-export-dependencies-file:{dependencies}"),
        checkout, env, (), 180, outputs=(executable, dependencies), mode=mode,
    )
    foreground(command, directory / "build", records)
    graph, raw = read(dependencies, cap=LOG_LIMIT)
    actual = decode(raw)
    _require(type(actual) is dict and actual.keys() == closure.keys(), "unexpected Odin dependency categories")
    for key, names in actual.items():
        _require(type(names) is list, f"invalid compiled dependency list: {key}")
        paths = [path_value(value) for value in names]
        _require(len(paths) == len(set(paths)) and set(paths) == closure[key].keys(),
                 f"compiled dependency closure differs from review: {key}")
    _require(file_marks(bindings) == before, "build inputs drifted")
    binary, _ = read(executable, cap=256 * 1024 * 1024)
    _require(os.access(executable, os.X_OK), "missing executable replay binary")
    report.update(binary=binary.evidence(), compilerReport=graph.evidence())
    return binary, graph, bindings, before


def run_held(plan, archive, directory, binary, copies, mode, records):
    dest = directory / "snapshots"
    roster = tuple(command for label in HELD
                   for command in commands(binary.path, dest / label.removeprefix("held-"), label,
                                           tuple(entry.case for entry in getattr(plan, label.removeprefix("held-"))), mode))
    _require(len(roster) == len({command.label for command in roster}) == len(copies),
             "invalid combined dispatch roster")
    for command in roster:
        pinned, = command.inputs
        key = pinned.path.parent.name, pinned.path.name
        saved = copies[key]
        original = archive.files[key]
        _require((pinned.path, pinned.sha256) == (saved.path, saved.sha256), "unpinned snapshot command")
        recheck(original)
        recheck(saved, private=True)
        recheck(binary)
        outcome = foreground(command, directory / "logs" / command.label, records)
        outcome["input"] = saved.evidence()
        verify_positive(command, outcome, stream(outcome, "stdout"), stream(outcome, "stderr"))
        recheck(binary)
        recheck(saved, private=True)
        recheck(original)
    match_dispatch(roster, records)


def match_dispatch(roster, records):
    _require(tuple(record["command"] for record in records) == tuple(map(asdict, roster)),
             "actual positive dispatch differs from plan")


def verify_positive(command, outcome, stdout, stderr):
    _require(outcome["state"] == "exited" and outcome["complete"] is True
             and type(outcome["exit"]) is int and outcome["exit"] == 0
             and stdout == (command.lines[0] + "\n").encode() and stderr == b"",
             f"wrong exact positive result: {command.label}")


def run_probes(fixture, checkout, binary, mode, directory, diagnostics, records):
    target = directory / "probes"
    dispatch._mkdir(target)
    for probe in probes.probes(fixture):
        fixture_file = target / f"{probe.name}.itf.json"
        entry = dispatch._write(fixture_file, probe.raw)
        command = Command(f"{mode}-probe-{probe.name}", (str(binary.path), probe.count, str(fixture_file)),
                          checkout, environment(directory), (Input(fixture_file, digest(probe.raw)),),
                          180, mode=mode, exit=probe.exit)
        recheck(binary)
        outcome = foreground(command, directory / "logs" / command.label, records)
        probes.verify(probe, fixture_file, stream(outcome, "stdout"), stream(outcome, "stderr"), diagnostics)
        dispatch._intact(entry, private=True)
        recheck(binary)


def replay_only(checkout: Path, revision: str, archive: Path, directory: Path, mode: str) -> Path:
    return diagnostic(checkout, revision, archive, directory, mode,
                      Path(os.environ.get("NOKO_IMAGE_DIAGNOSTIC_REVIEW", "")),
                      os.environ.get("NOKO_IMAGE_DIAGNOSTIC_REVIEW_SHA256", ""))


def diagnostic(checkout, revision, archive, directory, mode, review, review_sha):
    _require(mode in check_modes.select(("none", "speed")) and directory.name == mode, "invalid diagnostic mode")
    canonical_operand(directory)
    managed = checkout / ".raven"
    _require(directory.is_relative_to(managed) and directory.parent != managed,
             "diagnostic requires a private run directory under checkout .raven")
    dispatch._directory(directory.parent)
    dispatch._mkdir(directory)
    manifest = directory / "manifest.json"
    report = {"kind": "replay-only", "accepted": False, "result": "failed", "mode": mode,
              "checkout": checkout, "revision": revision, "archive": archive,
              "build": [], "positive": [], "probes": []}
    try:
        check_revision(checkout, revision)
        _require(not directory.is_relative_to(archive) and not archive.is_relative_to(directory.parent),
                 "overlapping work and archive roots")
        review_mark, reviewed, compiler, version, tools, closure = load_review(
            review, review_sha, checkout, revision, archive, mode)
        report["independentReview"] = review_mark.evidence()
        bound, fixture = read_checkout(checkout, revision)
        report["checkoutInputs"] = [item.evidence() for item in bound]
        model = checkout / MODEL
        plan = inventory(model, Input(VECTOR, VECTOR_SHA))
        history, report["historical"] = historical(path_value(reviewed["custody"]), read(model)[1])
        report["custodyInputs"] = [item.evidence() for item in history]
        for sub in ("home", "tmp", "logs", "home/config", "home/data", "home/cache", "home/state"):
            dispatch._mkdir(directory / sub)
        with custody(archive):
            held = Archive(archive, plan)
            dest = directory / "snapshots"
            directories, copies = held.copy(dest, directory / "staging", reviewed["source"])
            report["artifacts"] = [
                {"stream": key[0], "name": key[1], "rows": entry.case.rows, "rowsSha256": entry.rows_sha256,
                 "original": held.files[key].evidence(), "snapshot": copies[key].evidence()}
                for logical in ("directed", "random")
                for entry in getattr(plan, logical) for key in [(logical, entry.case.name)]
            ]
            binary, graph, bindings, before = build(checkout, directory, mode, compiler, version, tools, closure, report)
            held.recheck(dest, directories, copies)
            run_held(plan, held, directory, binary, copies, mode, report["positive"])
            run_probes(fixture, checkout, binary, mode, directory, reviewed["refusal"], report["probes"])

            for record in (*report["build"], *report["positive"], *report["probes"]):
                _require(record["complete"], "incomplete child evidence")
                for name in ("stdout", "stderr"):
                    dispatch._intact(record[name], private=True)
            held.recheck(dest, directories, copies)
            for mark in (*bound, *history, binary, graph, review_mark):
                recheck(mark)
            _require(file_marks(bindings) == before, "build input changed during replay")
            check_revision(checkout, revision)
            report["counts"] = {
                logical: {"files": len(getattr(plan, logical)), "rows": sum(entry.case.rows for entry in getattr(plan, logical))}
                for logical in ("directed", "random")
            }
        report["totalRows"] = sum(lane["rows"] for lane in report["counts"].values())
        sync_directory(directory.parent)
        report["result"] = "complete"
    except BaseException as error:
        report["failure"] = str(error) or type(error).__name__
        raise Rejected(f"{error or type(error).__name__}; evidence: {manifest}") from error
    finally:
        dispatch._write(manifest, canonical(evidence_value(report)) + b"\n")
    return manifest


@contextmanager
def interruptible():
    def stop(signum, frame):
        raise InterruptedError(f"received signal {signum}")

    previous = signal.signal(signal.SIGTERM, stop)
    try:
        yield
    finally:
        signal.signal(signal.SIGTERM, previous)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--replay-only", nargs=2, metavar=("ARCHIVE", "D"))
    parser.add_argument("--revision", help="full independently reviewed checkout revision")
    args = parser.parse_args()
    if args.replay_only is None or args.revision is None:
        parser.error("the ordinary image owner is open; --replay-only ARCHIVE D and --revision are required")
    modes = check_modes.select(("none", "speed"))
    archive, run = map(path_value, args.replay_only)
    _require(run.parent.is_relative_to(ROOT / ".raven") and not run.is_relative_to(archive)
             and not archive.is_relative_to(run), "D must be fresh private scratch under this checkout's .raven")
    dispatch._directory(run.parent)
    dispatch._mkdir(run)
    sync_directory(run.parent)
    with interruptible():
        for mode in modes:
            print(replay_only(ROOT, args.revision, archive, run / mode, mode), flush=True)


if __name__ == "__main__":
    try:
        main()
    except (Rejected, OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print(error, file=sys.stderr)
        raise SystemExit(2) from None
