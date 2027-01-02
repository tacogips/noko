"""Compare independently pinned desktop image trace snapshots without running a producer."""
import json
import os
from pathlib import Path
import stat

import review_schema_v1 as schema
from inventory import MAX_BYTES, Case, Entry, Input, Inventory, Rejected, _require
import check_modes
from held import directory, identity, read, recheck, canonical, read_trace
from alias_evidence import EvidenceError, invalid_number, unique_object
from derive_inventory import digest


MAX_DEPTH = 32
LANE_LIMITS = {"directed": 107, "random": 1000}
SEED = 12345


def _decode(raw):
    # Bound nesting before handing the document to the recursive JSON decoder.
    # Escapes and brackets in a string have no effect on structural depth.
    depth = 0
    quoted = escaped = False
    for byte in raw:
        if escaped:
            escaped = False
        elif quoted:
            escaped = byte == 92
            quoted = byte != 34
        elif byte == 34:
            quoted = True
        elif byte in (91, 123):
            depth += 1
            _require(depth <= MAX_DEPTH, "JSON nesting limit exceeded")
        elif byte in (93, 125):
            depth -= 1
            _require(depth >= 0, "unmatched JSON closing delimiter")
    return json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object,
                      parse_int=schema.number_token, parse_float=invalid_number,
                      parse_constant=invalid_number)


def _profile(raw):
    value = _decode(raw)
    schema.fields(value, ("version", "revision", "raven", "variables", "versions", "lanes"), "profile")
    schema.literal(value["version"], 1, "profile.version")
    for key in ("revision", "raven"):
        schema.hex_string(value[key], 40, f"profile.{key}")
    schema.fields(value["lanes"], schema.LANES, "profile.lanes")
    sources = {}
    for lane in schema.LANES:
        record = value["lanes"][lane]
        schema.fields(record, ("metadata", "generated", "heldSample", "currentSample"), f"profile.{lane}")
        schema.literal(record["generated"], {}, f"profile.{lane}.generated must be empty")
        meta = record["metadata"]
        _require(type(meta) is dict, f"profile.{lane}.metadata")
        source = meta.get("source")
        allowed = (schema.MODEL,)
        if lane == "directed":
            allowed += (schema.MODEL + "::{test}", schema.MODEL + " {test}")
        _require(source in allowed, f"profile.{lane}.metadata.source")
        sources[lane] = source
    schema.profile(value, {"source": sources}, schema.Pins())
    return value


def _private_directory(fd, path):
    info = os.fstat(fd)
    _require(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700,
             f"expected private directory: {path}")
    return info


def _listing(path, names=None):
    with directory(path) as fd:
        before = identity(_private_directory(fd, path))
        if names is not None:
            remaining = set(names)
            with os.scandir(fd) as entries:
                for item in entries:
                    _require(item.name in remaining, f"unexpected inventory member: {path / item.name}")
                    remaining.remove(item.name)
            if remaining:
                raise Rejected(f"missing inventory member: {path / min(remaining)}")
        _require(identity(os.fstat(fd)) == before, f"directory changed during listing: {path}")
    return before


def _descriptor(value, path, at):
    schema.fields(value, ("path", "sha256", "length"), at)
    schema.literal(value["path"], str(path), f"{at}.path")
    schema.hex_string(value["sha256"], 64, f"{at}.sha256")
    schema.integer(value["length"], 1, MAX_BYTES, f"{at}.length")


def _current_pins(root, entries, lane, record):
    """Join records from Dispatch.produce() by name and by product position."""
    label = f"image-{lane}"
    schema.literal(record["label"], label, "producer label")
    schema.literal(record["tracePlan"]["seed"], SEED, f"{label}.seed")
    products = record["products"]
    originals = record["origin"]["products"]
    schema.array(products, len(entries), len(entries), f"{label}.products")
    schema.array(originals, len(entries), len(entries), f"{label}.origin.products")
    origin_root = root / "restore" / label
    by_name = {}
    for item in originals:
        schema.fields(item, ("path", "sha256", "length"), f"{label}.origin file")
        schema.absolute(item["path"], f"{label}.origin path")
        name = Path(item["path"]).name
        _descriptor(item, origin_root / name, f"{label}.origin file")
        _require(name not in by_name, f"duplicate origin product: {lane}/{name}")
        by_name[name] = item

    for entry, product in zip(entries, products, strict=True):
        name = entry.case.name
        at = f"{lane}/{name}"
        schema.fields(product, ("name", "run", "rows", "file"), at)
        schema.literal(product["name"], name, f"{at}.name")
        run = name.removesuffix(".itf.json") if lane == "directed" else None
        schema.literal(product["run"], run, f"{at}.run")
        schema.literal(product["rows"], entry.case.rows, f"{at}.rows")
        path = root / "products" / lane / name
        _descriptor(product["file"], path, at)
        original = by_name.get(name)
        _require(original is not None and product["file"] == {**original, "path": str(path)},
                 f"current product differs from origin descriptor: {at}")
        yield product["file"], original


def _rows(raw, count):
    doc = _decode(raw)
    schema.fields(doc, ("#meta", "vars", "states"), "trace")
    schema.literal(doc["vars"], schema.VARIABLES, "trace.vars")
    schema.array(doc["states"], count, count, "trace.states row count")
    schema.require(type(doc["#meta"]) is dict, "trace.#meta")
    schema.metadata_value(doc["#meta"], "trace.#meta")
    rows = read_trace(raw)
    for row, values in enumerate(rows):
        schema.integer(values["s"]["origInstall"], 0, 2, f"states[{row}].s.origInstall")
    return doc, rows


def _difference(left, right, field):
    """Find the first type, key or value difference by field path."""
    if type(left) is type(right):
        if type(left) is dict:
            for key in sorted(left.keys() | right.keys()):
                path = (*field, key)
                if key not in left or key not in right:
                    return {"field": list(path), "held": left.get(key), "current": right.get(key),
                            "heldPresent": key in left, "currentPresent": key in right}
                found = _difference(left[key], right[key], path)
                if found is not None:
                    return found
            return None
        if type(left) is list and len(left) == len(right):
            for index, (a, b) in enumerate(zip(left, right, strict=True)):
                found = _difference(a, b, (*field, index))
                if found is not None:
                    return found
            return None
        if left == right:
            return None
    return {"field": list(field), "held": left, "current": right,
            "heldPresent": True, "currentPresent": True}


def _pair(entry, at, pin, original, held_path, record, lane, position, capture):
    held, held_raw = capture(held_path, entry.file_sha256)
    current, current_raw = capture(Path(pin["path"]), pin["sha256"], cap=pin["length"])
    _require(current.identity[6] == pin["length"], f"{at}: product length differs from descriptor")
    try:
        decoded = {}
        for origin, raw in (("held", held_raw), ("current", current_raw)):
            try:
                doc, rows = _rows(raw, entry.case.rows)
            except (ValueError, RecursionError) as error:
                raise Rejected(f"{origin}: {error}") from error
            decoded[origin] = doc["#meta"], rows, digest(canonical(rows))
        held_meta, held_rows, held_sha = decoded["held"]
        current_meta, current_rows, current_sha = decoded["current"]
        result = {"lane": lane, "position": position, "file": entry.case.name, "rows": entry.case.rows,
                  "expectedRowsSha256": entry.rows_sha256, "originProduct": original,
                  "held": {**held.evidence(), "rowsSha256": held_sha},
                  "current": {**current.evidence(), "rowsSha256": current_sha}}
        difference = _difference(held_meta, current_meta, ("#meta",))
        if difference is not None:
            return result, {"row": None, **difference}
        for index, (left, right) in enumerate(zip(held_rows, current_rows, strict=True)):
            # read_trace checks both wire indices against this exact position.
            difference = _difference(left, right, ())
            if difference is not None:
                return result, {"row": index, **difference}
        run = entry.case.name.removesuffix(".itf.json") if lane == "directed" else None
        schema.trace_metadata(record, held_meta, run=run,
                              actual_sha256=held.sha256, expected_sha256=entry.file_sha256)
        schema.trace_metadata(record, current_meta, run=run,
                              actual_sha256=current.sha256, expected_sha256=pin["sha256"])
        _require(held_sha == current_sha == entry.rows_sha256,
                 f"row digest differs from inventory: held={held_sha} current={current_sha} expected={entry.rows_sha256}")
        return result, None
    except (ValueError, RecursionError) as error:
        raise Rejected(f"{at}: {error}") from error


def _write_record(path, report, expected_directory):
    raw = canonical(report) + b"\n"
    with directory(path.parent) as parent:
        _require(identity(_private_directory(parent, path.parent)) == expected_directory,
                 f"comparison directory changed: {path.parent}")
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        with os.fdopen(os.open(path.name, flags, 0o600, dir_fd=parent), "wb") as stream:
            _require(stream.write(raw) == len(raw), f"short comparison write: {path}")
            stream.flush()
            os.fsync(stream.fileno())
            written = identity(os.fstat(stream.fileno()))
        os.fsync(parent)
        pin = digest(raw)
        mark, _ = read(path, expected=pin, cap=len(raw), private=True)
        _require(written == mark.identity == identity(os.stat(path.name, dir_fd=parent, follow_symlinks=False)),
                 f"comparison record replaced: {path}")
    return Input(path, pin)


def compare_corpora(run: Path, plan: Inventory, mode: str, profile: Input, *, current: dict,
                    held_original: Path | None = None) -> Input:
    """Compare private held and current files and create one exclusive mode record.

    The caller supplies the reviewed inventory, independently pinned profile,
    and authenticated Dispatch producer records by label. The owner keeps
    custody and revalidates receipts and inputs around use and at closure.
    With the archive root, a file-level failure keeps both original paths.
    """
    try:
        return _compare(run, plan, mode, profile, current, held_original)
    except Rejected:
        raise
    except (OSError, ValueError, TypeError, KeyError, RecursionError) as error:
        raise Rejected(f"corpus comparison rejected: {error}") from error


def _compare(run, plan, mode, profile, current, held_original):
    _require(isinstance(run, Path) and type(plan) is Inventory, "expected a run path and ordered inventory")
    _require(type(mode) is str and mode in check_modes.select(("none", "speed")), "invalid comparison mode")
    _require(type(profile) is Input and isinstance(profile.path, Path), "expected a pinned comparison profile")
    schema.absolute(str(run), "comparison run path")
    schema.absolute(str(profile.path), "profile path")
    schema.hex_string(profile.sha256, 64, "profile pin")
    current_root = run / "current"
    mode_root = run / mode
    held_root = mode_root / "snapshots"
    live_root = current_root / "products"
    schema.fields(current, ("image-directed", "image-random"), "current producer roster")
    directory_specs = {run: None, current_root: None, mode_root: None,
                       held_root: schema.LANES, live_root: schema.LANES}
    pins = {}
    for lane in schema.LANES:
        entries = getattr(plan, lane)
        _require(type(entries) is tuple and 1 <= len(entries) <= LANE_LIMITS[lane],
                 f"invalid inventory size: {lane}")
        names = []
        for position, entry in enumerate(entries):
            _require(type(entry) is Entry and type(entry.case) is Case, f"invalid inventory entry: {lane}")
            name = entry.case.name
            _require(name.endswith("_run.itf.json") if lane == "directed" else name == f"{position}.itf.json",
                     f"invalid inventory name or position: {lane}/{name}")
            names.append(name)
        _require(len(set(names)) == len(names), f"duplicate inventory name: {lane}")
        directory_specs[held_root / lane] = names
        directory_specs[live_root / lane] = names
        pins[lane] = tuple(_current_pins(current_root, entries, lane, current[f"image-{lane}"]))

    before = {path: _listing(path, names) for path, names in directory_specs.items()}
    devices = {mark[0] for mark in before.values()}
    _require(len(devices) == 1, "comparison directories cross a device boundary")
    marks = []
    identities = set()

    def capture(path, expected, *, cap=MAX_BYTES, private=True):
        mark, raw = read(path, expected=expected, cap=cap, private=private)
        _require(not private or mark.identity[0] in devices, f"comparison file is on another device: {path}")
        _require(mark.identity[:2] not in identities, f"reused input identity: {path}")
        identities.add(mark.identity[:2])
        marks.append((mark, private))
        return mark, raw

    profile_mark, profile_raw = capture(profile.path, profile.sha256, private=False)
    reviewed = _profile(profile_raw)
    report = {"version": 1, "revision": reviewed["revision"], "raven": reviewed["raven"], "mode": mode,
              "profile": profile_mark.evidence(), "seed": SEED, "files": [], "firstDifference": None}
    for lane in schema.LANES:
        for position, (entry, (pin, original)) in enumerate(zip(getattr(plan, lane), pins[lane], strict=True)):
            name = entry.case.name
            held_path = held_root / lane / name
            archive_path = (held_path if held_original is None else
                            held_original / ("sim" if lane == "random" else lane) / name)
            try:
                result, difference = _pair(entry, f"{lane}/{name}", pin, original, held_path,
                                           reviewed["lanes"][lane], lane, position, capture)
            except (OSError, ValueError, TypeError, KeyError, RecursionError) as error:
                if held_original is not None:
                    failure = dict(report, equal=False, failure=str(error), lane=lane, position=position,
                                   file=name, heldOriginal=str(archive_path), currentOriginal=original["path"])
                    _write_record(mode_root / "corpus-comparison.json", failure, before[mode_root])
                raise
            report["files"].append(result)
            if difference is not None:
                report["firstDifference"] = {"lane": lane, "position": position, "file": name, **difference}
                if held_original is not None:
                    report["firstDifference"].update(heldOriginal=str(archive_path),
                                                     currentOriginal=original["path"])
                break
        if report["firstDifference"] is not None:
            break

    for mark, private in marks:
        recheck(mark, private=private)
    for path, names in directory_specs.items():
        _require(_listing(path, names) == before[path], f"comparison directory changed: {path}")
    report["equal"] = report["firstDifference"] is None
    saved = _write_record(mode_root / "corpus-comparison.json", report, before[mode_root])
    difference = report["firstDifference"]
    if difference is not None:
        raise Rejected(f"corpora differ at {difference['lane']}/{difference['file']} "
                       f"row {difference['row']} field {difference['field']!r}. Evidence at {saved.path}")
    return saved
