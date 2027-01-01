"""Bind the two source alias reports to the exact compared corpora."""
from copy import deepcopy
from hashlib import sha256
import json
import os
from pathlib import Path
import stat

from inventory import (ROOT, VECTOR_SHA, Command, Input, Rejected, _require, canonical_operand,
                       environment, expected_inventory)
from held import Archive, Mark, READ_FLAGS, directory, identity, read, recheck, sync_directory
from corpus_compare import SEED, _current_pins, _decode, _listing, _profile, compare_corpora
from alias_evidence import REQUIRED
from derive_inventory import PINS, absolute, canonical, digest
import proof_dispatch as dispatch
import review_schema_v1 as schema


SCRIPT = ROOT / "tests/desktop_delivery/image/alias_evidence.py"
LANES = (("directed", "directed"), ("random", "sim"))
TOTALS = {"directed": (107, 3620), "random": (1000, 81000)}
REPORT_LIMIT = 16 * 1024 * 1024
INTERPRETER_CHUNK = 256 * 1024


def _equal(value, expected, message):
    # JSON equality retains the distinction between booleans and integers.
    _require(canonical(value) == canonical(expected), message)


def _interpreter_mark(path, expected, *, prior=None):
    """Hash the independently pinned physical executable by its opened extent."""
    canonical_operand(path)
    with directory(path.parent) as parent:
        named = os.stat(path.name, dir_fd=parent, follow_symlinks=False)
        _require(stat.S_ISREG(named.st_mode) and named.st_nlink == 1 and named.st_size > 0
                 and named.st_mode & 0o111, f"invalid single-link interpreter executable: {path}")
        mark = identity(named)
        _require(prior is None or mark == prior, f"interpreter identity changed: {path}")
        with os.fdopen(os.open(path.name, READ_FLAGS, dir_fd=parent), "rb", buffering=0) as stream:
            _require(identity(os.fstat(stream.fileno())) == mark, f"interpreter replaced at open: {path}")
            remaining = named.st_size
            hasher = sha256()
            while remaining:
                chunk = stream.read(min(remaining, INTERPRETER_CHUNK))
                _require(chunk, f"short interpreter read: {path}")
                hasher.update(chunk)
                remaining -= len(chunk)
            _require(not stream.read(1), f"interpreter grew during read: {path}")
            _require(mark == identity(os.fstat(stream.fileno()))
                     == identity(os.stat(path.name, dir_fd=parent, follow_symlinks=False)),
                     f"interpreter changed during read: {path}")
    actual = hasher.hexdigest()
    _require(actual == expected, f"pinned interpreter changed: {path}")
    return Mark(path, mark, actual)


def _recheck_interpreter(mark):
    _interpreter_mark(mark.path, mark.sha256, prior=mark.identity)


def _bind_profile(profile, revision, raven, sources, entries, pins):
    schema.fields(sources, ("directed", "random"), "reviewed diagnostic sources")
    mark, raw = read(profile.path, expected=profile.sha256)
    reviewed = _profile(raw)
    for name, expected in (("revision", revision), ("raven", raven)):
        schema.literal(reviewed[name], expected, f"profile.{name} differs from the owner identity")

    samples = []
    for lane, _ in LANES:
        record = reviewed["lanes"][lane]
        schema.literal(record["metadata"]["source"], sources[lane], f"profile.{lane} diagnostic source")
        held = {entry.case.name: entry.file_sha256 for entry in entries[lane]}
        current = {Path(pin["path"]).name: pin["sha256"] for pin, _ in pins[lane]}
        held_sample, live_sample = (record[key] for key in ("heldSample", "currentSample"))
        name = Path(held_sample["path"]).name
        _require(Path(live_sample["path"]).name == name and name in held and name in current,
                 f"profile.{lane} samples do not identify the same inventory position")
        for sample, expected in ((held_sample, held[name]), (live_sample, current[name])):
            _require(sample["sha256"] == expected, f"profile.{lane} sample differs from the corpus pin")
            samples.append(read(Path(sample["path"]), expected=expected)[0])
    return mark, samples


def _members(entries, marks):
    return {entry.case.name: {"rows": entry.case.rows, "rowsSha256": entry.rows_sha256,
                             "fileSha256": marks[entry.case.name].sha256} for entry in entries}


def _report_corpora(report, entries, marks, root):
    schema.fields(report, ("scope", "limitations", "corpora", "errors", "counts", "gaps"), "alias report")
    schema.fields(report["corpora"], ("directed", "sim"), "alias corpora")
    schema.literal(report["errors"], [], "alias report errors")
    schema.literal(report["gaps"], [], "combined alias gaps")
    counts = dict.fromkeys(REQUIRED, 0)
    for lane, physical in LANES:
        corpus = report["corpora"][physical]
        schema.fields(corpus, ("directory", "traceCount", "validatedTraces", "rows", "edges",
                               "counts", "files", "witnesses", "fileSha256", "rowsSha256", "gaps"),
                      f"alias {physical}")
        files, rows = TOTALS[lane]
        members = _members(entries[lane], marks[lane])
        expected = {"directory": str(root / physical), "traceCount": files, "validatedTraces": files,
                    "rows": rows, "edges": rows - files, "files": members}
        for key in ("fileSha256", "rowsSha256"):
            expected[key] = digest(canonical({name: info[key] for name, info in members.items()}))
        for key, value in expected.items():
            _equal(corpus[key], value, f"alias {physical}.{key} differs from the bound corpus")

        schema.fields(corpus["counts"], REQUIRED, f"alias {physical} counts")
        gaps = []
        for name, count in corpus["counts"].items():
            schema.integer(count, 0, rows - files, f"alias {physical} count {name}")
            counts[name] += count
            if count == 0:
                gaps.append(name)
        schema.literal(corpus["gaps"], sorted(gaps), f"alias {physical} gaps")
        schema.fields(corpus["witnesses"], REQUIRED.keys() - set(gaps), f"alias {physical} witnesses")
        for name, witness in corpus["witnesses"].items():
            fields = ("file", "predecessorIndex", "successorIndex", "predecessor", "successor",
                      "expectedSuccessor", "predicates")
            if name.startswith("tickets_"):
                fields += ("appSubmission",)
            schema.fields(witness, fields, f"alias {physical} witness {name}")
            _equal(witness["successor"], witness["expectedSuccessor"], f"alias {physical} witness successor")
            member = members[witness["file"]]
            schema.integer(witness["successorIndex"], 1, member["rows"] - 1, "alias witness successor index")
            schema.literal(witness["predecessorIndex"], witness["successorIndex"] - 1, "alias witness predecessor index")
    _equal(report["counts"], counts, "combined alias counts")
    _require(all(counts.values()), "missing combined alias witnesses")


def _relocate(historical, root, entries, marks):
    expected = deepcopy(historical)
    for lane, physical in LANES:
        corpus = expected["corpora"][physical]
        corpus["directory"] = str(root / physical)
        # File encodings have independent pins. All decoded and witness
        # evidence remains exact across both generations.
        raw = {name: mark.sha256 for name, mark in marks[lane].items()}
        for entry in entries[lane]:
            name = entry.case.name
            corpus["files"][name]["fileSha256"] = raw[name]
        corpus["fileSha256"] = digest(canonical(raw))
    return expected


def _bind_comparison(run, mode, archive, entries, pins, profile_mark, revision, raven, saved):
    mark, raw = read(saved.path, expected=saved.sha256, cap=REPORT_LIMIT, private=True)
    report = _decode(raw)
    fields = ("version", "revision", "raven", "mode", "profile", "seed", "files", "firstDifference", "equal")
    schema.fields(report, fields, "comparison readback")
    expected = {"version": 1, "revision": revision, "raven": raven, "mode": mode,
                "profile": profile_mark.evidence(), "seed": SEED, "firstDifference": None, "equal": True}
    for key, value in expected.items():
        _equal(report[key], value, f"comparison readback {key}")
    count = sum(files for files, _ in TOTALS.values())
    schema.array(report["files"], count, count, "comparison file inventory")
    pairs = iter(report["files"])
    current = {}
    inputs = [mark]
    identities = set()
    for lane, physical in LANES:
        current[lane] = {}
        for position, (entry, (product, original)) in enumerate(zip(entries[lane], pins[lane], strict=True)):
            name = entry.case.name
            held = archive.files[lane, name]
            _require(held.path == archive.root / physical / name and held.sha256 == entry.file_sha256,
                     f"archive mark differs from inventory: {lane}/{name}")
            held_copy, _ = read(run / mode / "snapshots" / lane / name, expected=entry.file_sha256, private=True)
            live, _ = read(Path(product["path"]), expected=product["sha256"], cap=product["length"], private=True)
            restored, _ = read(Path(original["path"]), expected=original["sha256"], cap=original["length"])
            _require(live.identity[6] == restored.identity[6] == product["length"],
                     f"producer length differs: {lane}/{name}")
            for source in (held, held_copy, live, restored):
                key = source.identity[:2]
                _require(key not in identities, f"aliased corpus file: {source.path}")
                identities.add(key)
            _equal(next(pairs), {
                "lane": lane, "position": position, "file": name, "rows": entry.case.rows,
                "expectedRowsSha256": entry.rows_sha256, "originProduct": original,
                "held": {**held_copy.evidence(), "rowsSha256": entry.rows_sha256},
                "current": {**live.evidence(), "rowsSha256": entry.rows_sha256},
            }, f"comparison readback differs at {lane}/{name}")
            inputs.extend((held, held_copy, live, restored))
            current[lane][name] = live
    _require(sum(pair["rows"] for pair in report["files"]) == sum(rows for _, rows in TOTALS.values()),
             "comparison row total differs")
    return current, inputs


def _make_view(root, current):
    dispatch._mkdir(root)
    copies = []
    for lane, physical in LANES:
        target = root / physical
        dispatch._mkdir(target)
        with directory(target) as parent:
            for name, original in current[lane].items():
                mark, raw = read(original.path, expected=original.sha256, cap=original.identity[6], private=True)
                _require(mark == original, f"source replaced while making alias view: {original.path}")
                path = target / name
                flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
                with os.fdopen(os.open(name, flags, 0o600, dir_fd=parent), "wb") as stream:
                    _require(stream.write(raw) == len(raw), f"short alias view write: {path}")
                    dispatch._sync(stream)
                    written = identity(os.fstat(stream.fileno()))
                copy, copied = read(path, expected=original.sha256, cap=len(raw), private=True)
                _require(copy.identity == written and raw == copied and written[:2] != original.identity[:2],
                         f"alias view differs from producer bytes: {path}")
                copies.append(copy)
            os.fsync(parent)
    sync_directory(root)
    sync_directory(root.parent)
    return copies


def _launch(foreground, root, folder, mode_dir, mode, interpreter, script):
    env = environment(mode_dir)
    for key, value in env:
        if key in ("HOME", "TMPDIR") or key.startswith("XDG_"):
            dispatch._directory(Path(value))
    command = Command(f"alias-{folder.name}", (str(interpreter.path), "-B", str(script.path),
                                               "--root", str(root / "directed"), "--sim"),
                      ROOT, env, (Input(script.path, script.sha256),), 180, mode=mode)
    records = []
    request = dispatch._write(folder.parent / f"{folder.name}-request.json", canonical({
        "argv": command.argv, "cwd": str(command.cwd), "timeout": command.timeout,
        "environment": {key: digest(value.encode()) for key, value in command.env},
        "interpreter": interpreter.evidence(), "script": script.evidence(),
    }) + b"\n")
    _recheck_interpreter(interpreter)
    try:
        result = foreground(command, folder, records)
    finally:
        _recheck_interpreter(interpreter)
    outcome, raw = read(folder / "outcome.json", cap=REPORT_LIMIT, private=True)
    body = _decode(raw)
    schema.fields(body, ("command", "state", "exit", "complete", "stdout", "stderr"), "alias outcome")
    schema.literal(body["state"], "exited", "alias child state")
    schema.literal(body["complete"], True, "alias child completeness")
    schema.literal(body["exit"], 0, "alias child exit")
    _equal(body["command"]["argv"], command.argv, "alias outcome argv")
    _equal(body["command"]["cwd"], str(command.cwd), "alias outcome cwd")
    _equal(body["command"]["env"], command.env, "alias outcome environment")
    schema.literal(body["command"]["timeout"], command.timeout, "alias outcome timeout")
    for stream in ("stdout", "stderr"):
        pin = body[stream]
        schema.fields(pin, ("path", "length", "sha256"), f"alias {stream}")
        schema.literal(pin["path"], str(folder / stream), f"alias {stream} path")
        schema.integer(pin["length"], 0, REPORT_LIMIT, f"alias {stream} length")
        schema.hex_string(pin["sha256"], 64, f"alias {stream} digest")
        _equal(pin, result[stream], f"alias {stream} descriptor readback")
    stderr = dispatch._intact(body["stderr"], private=True, data=True)
    _require(stderr == b"", f"unexpected alias stderr: {folder}")
    stdout = dispatch._intact(body["stdout"], private=True, data=True)
    report = _decode(stdout)
    _require(stdout == (json.dumps(report, indent=2, sort_keys=True) + "\n").encode(),
             f"inexact alias report encoding: {folder}")
    return report, {"request": request, "outcome": {"path": str(outcome.path), "length": len(raw),
                                                   "sha256": outcome.sha256},
                    "argv": body["command"]["argv"], "script": script.evidence(),
                    "stdout": body["stdout"], "stderr": body["stderr"], "exit": body["exit"],
                    "report": body["stdout"]}


def capture(run, mode, archive, profile, *, revision, raven, sources, historical,
            historical_root, interpreter, script, current, foreground):
    """Compare once, then capture the historical and current alias children."""
    mode_dir = run / mode
    folder = mode_dir / "aliases"
    dispatch._mkdir(folder)
    try:
        return _capture(run, mode, archive, profile, revision, raven, sources, historical,
                        historical_root, interpreter, script, current, foreground, folder)
    except (OSError, ValueError, TypeError, KeyError, RecursionError) as error:
        dispatch._write(folder / "failure.json", canonical({
            "seed": SEED, "failure": str(error), "heldOriginal": str(archive.root),
            "currentOriginal": str(run / "current" / "restore"),
            "comparison": str(mode_dir / "corpus-comparison.json"),
        }) + b"\n")
        raise Rejected(f"alias capture rejected: {error}. Evidence at {folder}") from error


def _compare_mode(run, mode, archive, profile, revision, raven, sources, current):
    plan = expected_inventory()
    _require(type(archive) is Archive and archive.plan == plan, "archive does not bind the frozen alias inventory")
    schema.fields(current, ("image-directed", "image-random"), "alias producer roster")
    entries = {lane: getattr(plan, lane) for lane, _ in LANES}
    pins = {}
    for lane, _ in LANES:
        files, rows = TOTALS[lane]
        _require(len(entries[lane]) == files and sum(item.case.rows for item in entries[lane]) == rows,
                 f"wrong alias inventory totals: {lane}")
        record = current[f"image-{lane}"]
        dispatch._record_check(record)
        pins[lane] = tuple(_current_pins(run / "current", entries[lane], lane, record))
    _require(archive.files.keys() == {(lane, item.case.name) for lane in entries for item in entries[lane]},
             "archive marks do not match the alias inventory")
    _require(type(profile) is Input, "alias input requires an independent pin")
    schema.hex_string(profile.sha256, 64, "alias input digest")
    profile_mark, samples = _bind_profile(profile, revision, raven, sources, entries, pins)
    saved = compare_corpora(run, plan, mode, profile, current=current, held_original=archive.root)
    live, inputs = _bind_comparison(run, mode, archive, entries, pins, profile_mark, revision, raven, saved)
    for record in current.values():
        dispatch._record_check(record)
    return entries, live, [*inputs, profile_mark, *samples]


def compare_mode(run, mode, archive, profile, *, revision, raven, sources, current):
    """Check this mode's held snapshot against the original Dispatch product."""
    _, _, inputs = _compare_mode(run, mode, archive, profile, revision, raven, sources, current)
    _require(archive.closed_listings(archive.root, ("directed", "sim")) == archive.directories,
             "archive inventory changed during mode comparison")
    for mark in inputs:
        recheck(mark)
    report = inputs[0]
    return {
        "path": str(report.path), "length": report.identity[6], "sha256": report.sha256,
    }


def _capture(run, mode, archive, profile, revision, raven, sources, historical,
             historical_root, interpreter, script, current, foreground, folder):
    for item in (historical, interpreter, script):
        _require(type(item) is Input, "alias input requires an independent pin")
        schema.hex_string(item.sha256, 64, "alias input digest")
    absolute(str(historical_root))
    _require(script.path == SCRIPT and historical.sha256 == PINS["imgalias3.json"],
             "unrecognized alias script path or historical report pin")
    ledger, raw = read(historical.path, expected=historical.sha256, cap=REPORT_LIMIT)
    baseline = _decode(raw)
    executable = _interpreter_mark(interpreter.path, interpreter.sha256)
    script_mark, _ = read(script.path, expected=script.sha256)
    entries, live, inputs = _compare_mode(run, mode, archive, profile, revision, raven, sources, current)
    held = {lane: {entry.case.name: archive.files[lane, entry.case.name] for entry in entries[lane]}
            for lane, _ in LANES}
    _report_corpora(baseline, entries, held, historical_root)

    view = folder / "current-view"
    copies = _make_view(view, live)
    directory_specs = {view: ("directed", "sim")}
    snapshot_root = run / mode / "snapshots"
    live_root = run / "current" / "products"
    directory_specs[snapshot_root] = directory_specs[live_root] = tuple(entries)
    for lane, physical in LANES:
        directory_specs[view / physical] = tuple(live[lane])
        directory_specs[snapshot_root / lane] = directory_specs[live_root / lane] = tuple(live[lane])
    view_marks = {path: _listing(path, names) for path, names in directory_specs.items()}
    _require(all(item.identity[0] == view_marks[view][0] for item in copies)
             and all(mark[0] == view_marks[view][0] for mark in view_marks.values()), "alias view crosses devices")
    inputs.extend((ledger, script_mark, *copies))

    def revalidate_inputs():
        _require(archive.closed_listings(archive.root, ("directed", "sim")) == archive.directories,
                 "archive inventory changed during alias capture")
        for mark in inputs:
            recheck(mark)
        for path, names in directory_specs.items():
            _require(_listing(path, names) == view_marks[path], f"alias view directory changed: {path}")

    revalidate_inputs()
    launches = {}
    for generation, root, marks in (("held", archive.root, held), ("current", view, live)):
        report, launches[generation] = _launch(foreground, root, folder / generation, run / mode,
                                               mode, executable, script_mark)
        _report_corpora(report, entries, marks, root)
        _equal(report, _relocate(baseline, root, entries, marks), f"{generation} alias payload differs")
        revalidate_inputs()

    _recheck_interpreter(executable)
    evidence = {"version": 1, "seed": SEED, "mode": mode, "vectorSha256": VECTOR_SHA,
                "comparison": inputs[0].evidence(), "historical": ledger.evidence(),
                "interpreter": executable.evidence(), "script": script_mark.evidence(),
                "view": {"directories": [{"path": str(path), "identity": view_marks[path],
                                          "names": directory_specs[path]}
                                         for path in (view, *(view / physical for _, physical in LANES))],
                         "files": [item.evidence() for item in copies]},
                "runs": launches}
    path = folder / "alias-evidence.json"
    raw = canonical(evidence) + b"\n"
    descriptor = dispatch._write(path, raw)
    _require(dispatch._intact(descriptor, private=True, data=True) == raw, "alias evidence changed at write")
    return descriptor


def revalidate(descriptor):
    """Recheck the journal's alias links before closing the dispatch."""
    body = _decode(dispatch._intact(descriptor, private=True, data=True))
    for field in ("comparison", "historical", "script"):
        item = body[field]
        recheck(Mark(Path(item["path"]), tuple(item["identity"]), item["sha256"]), private=field == "comparison")
    item = body["interpreter"]
    _recheck_interpreter(Mark(Path(item["path"]), tuple(item["identity"]), item["sha256"]))
    for item in body["view"]["files"]:
        recheck(Mark(Path(item["path"]), tuple(item["identity"]), item["sha256"]), private=True)
    for item in body["view"]["directories"]:
        _require(_listing(Path(item["path"]), item["names"]) == tuple(item["identity"]),
                 f"alias view directory changed: {item['path']}")
    for record in body["runs"].values():
        _equal(record["report"], record["stdout"], "alias report digest differs from stdout")
        for field in ("request", "outcome", "stdout", "stderr"):
            dispatch._intact(record[field], private=True)
