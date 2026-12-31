"""Join the original named and directed Prepare-expiry ITFs without replay."""
import argparse
from collections import Counter
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path, PurePosixPath
import re

import expiry_witnesses as loss


HANDOFF = "tests/deskproof/handoff.qnt"
HANDOFF_SHA = "07e0c0182b568cbb38bb85ec84c89028c91bec250709002443e9cb2a195924c3"
HANDOFF_REVISION = "18db90911d6f78f0cab015be5a8efefa55ef6288"
ITF_URL = "https://apalache-mc.org/docs/adr/015adr-trace.html"
STARTS = {"init": "physicalInit", "serialInit": "physicalSerialInit"}
LOGICAL_RUNS = {
    "physical_expiry_pre_sync_regression_run": "init",
    "physical_serial_expiry_pre_sync_regression_run": "serialInit",
}
SCHEDULES = (
    ("Held", "late"), ("Free", "early"), ("Free", "late"), ("Held", "early"),
)
PHYSICAL_RUNS = {
    f"{prefix}{sample.lower()}_completion_{completion}_run": (start, sample, completion)
    for start, prefix in (("init", ""), ("serialInit", "serial_"))
    for sample, completion in SCHEDULES
}
CUT_COUNT = 12
DIRECTED_COUNT = 133

SLOT = loss.fields(
    (str, "phase child disk durable pending ack mode peer winner loss status sendCut childFailure childResult waited"),
    (int, "offer serial ticket lastTicket generation nextSession issued takenSerial takenKey offerKey hubCounter pid birth elapsed"),
    (bool, "visible premature committed reviewed owner live stop exited locked uncertain blocked retryable reaped orphan "
           "reserved abandoned mkdir started physical keyHeld fileSynced termSent killSent"),
    frozen=loss.BINDING, actual=loss.BINDING,
)
LOGICAL = dict(dispatched=bool, history=loss.HISTORY, last=loss.EVENT, s=SLOT)
PHYSICAL = dict(x=loss.STATE)
OPERAND_FIELDS = ("op", "arg", "key", "input")


@dataclass(frozen=True)
class Member:
    name: str
    start: str
    model: str
    sha256: str
    count: int
    original_path: str


@dataclass
class Witness:
    member: Member
    file: Path
    metadata: dict
    rows: list
    cuts: list
    epsilon: list

    @property
    def start(self):
        if self.member.model == loss.MODEL:
            return self.rows[0]["x"]["start"]
        serial = self.rows[0]["s"]["serial"]
        return {0: "init", loss.SERIAL_MAX - 1: "serialInit"}.get(serial)

    def occurrence(self, index=None):
        key = dict(witness=self.member.name, source=str(self.file), sha256=self.member.sha256,
                   start=self.start, expectedStart=self.member.start, originalPath=self.member.original_path)
        if self.member.model == HANDOFF:
            key["initializer"] = STARTS.get(self.start)
        if index is not None:
            key["index"] = index
            if self.member.model == loss.MODEL:
                state = self.rows[index]["x"]
                key.update(row=state["row"], edge=state["op"])
            else:
                key["row"] = index
        return key


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def digest(value, field):
    require(type(value) is str and re.fullmatch(r"[0-9a-f]{64}", value), f"{field}: invalid SHA-256")
    return value


def members(value, fields, path):
    require(type(value) is dict, f"{path}: expected object")
    missing, extra = set(fields) - value.keys(), value.keys() - set(fields)
    require(not (missing or extra), f"{path}: missing {sorted(missing)}, extra {sorted(extra)}")
    return value


def read_json(data):
    return json.loads(data, object_pairs_hook=loss.unique_object, parse_constant=loss.invalid_constant)


def typed(value, shape, path):
    if shape is int:
        members(value, {"#bigint"}, path)
        literal = value["#bigint"]
        require(type(literal) is str and re.fullmatch(r"0|-?[1-9][0-9]*", literal),
                f"{path}: expected canonical #bigint")
        return int(literal)
    if shape is loss.EdgeSet:
        members(value, {"#set"}, path)
        entries = value["#set"]
        require(type(entries) is list, f"{path}.#set: expected list")
        decoded = loss.EdgeSet(typed(edge, loss.EDGE, f"{path}.#set[{index}]")
                               for index, edge in enumerate(entries))
        seen = set()
        for index, edge in enumerate(decoded):
            identity = loss.edge_id(edge)
            require(identity not in seen, f"{path}.#set[{index}]: duplicate edge {identity!r}")
            seen.add(identity)
        return decoded
    if shape is str or shape is bool:
        require(type(value) is shape, f"{path}: expected {shape.__name__}")
        return value
    members(value, shape, path)
    return {field: typed(value[field], kind, f"{path}.{field}") for field, kind in shape.items()}


def decode(member, file, data):
    """Decode one digest-bound member, preserving every original index and ITF metadata."""
    index, previous = None, None
    try:
        require(sha(data) == member.sha256, "trace SHA-256 differs from manifest")
        document = members(read_json(data), {"#meta", "vars", "states"}, "ITF")
        meta = members(document["#meta"], {"format", "format-description", "source", "status",
                                          "description", "timestamp"}, "ITF.#meta")
        require((meta["format"], meta["format-description"], meta["source"], meta["status"])
                == ("ITF", ITF_URL, member.model, "ok"), "ITF.#meta: format, model source or status differs")
        description, stamp = meta["description"], meta["timestamp"]
        require(type(description) is str and re.fullmatch(r"Created by Quint on [ -~]{1,180}", description),
                "ITF.#meta.description: expected Quint recording description")
        require(type(stamp) is int and 0 < stamp < 2**53, "ITF.#meta.timestamp: expected epoch milliseconds")
        shape = PHYSICAL if member.model == loss.MODEL else LOGICAL
        require(document["vars"] == list(shape), f"ITF.vars: expected {list(shape)!r}")
        raw_rows = document["states"]
        require(type(raw_rows) is list and len(raw_rows) == member.count,
                f"ITF.states: expected exactly {member.count} original states")
        rows = []
        for index, raw in enumerate(raw_rows):
            members(raw, {"#meta", *shape}, f"states[{index}]")
            row_meta = members(raw["#meta"], {"index"}, f"states[{index}].#meta")
            require(type(row_meta["index"]) is int and row_meta["index"] == index,
                    f"states[{index}].#meta.index: expected {index}, got {row_meta['index']!r}")
            row = {name: typed(raw[name], kind, f"states[{index}].{name}") for name, kind in shape.items()}
            rows.append(row)
            previous = row
    except (ValueError, RecursionError) as error:
        raise loss.AuditError(file, str(error), index, previous) from error
    return Witness(member, file, meta, rows, [], [])


def fields_diff(expected, actual, path):
    """Report every unequal leaf. Edge sets compare by identity, with no deduplication."""
    if isinstance(expected, loss.EdgeSet) and isinstance(actual, loss.EdgeSet):
        expected = sorted(map(loss.edge_id, expected))
        actual = sorted(map(loss.edge_id, actual))
    if type(expected) is dict and type(actual) is dict:
        for key in sorted(expected.keys() | actual.keys()):
            field = f"{path}.{key}"
            if key not in expected:
                yield dict(field=field, extra=actual[key])
            elif key not in actual:
                yield dict(field=field, missing=expected[key])
            else:
                yield from fields_diff(expected[key], actual[key], field)
    elif type(expected) is not type(actual) or expected != actual:
        yield dict(field=path, expected=expected, actual=actual)


def operand(event):
    return {field: event[field] for field in OPERAND_FIELDS}


def cut_key(cuts, start):
    return start, tuple((cut["last"]["op"], cut["last"]["arg"], cut["last"]["key"],
                         tuple(cut["last"]["input"][key] for key in loss.BINDING))
                        for _, cut in cuts)


def projection(x):
    """Map a dispatched physical post-state to schema 3 using the reviewed field map."""
    row = x["row"]
    slot = {name: x[name] for name in (
        "child", "pending", "offer", "serial", "ticket", "generation", "nextSession", "mode", "owner",
        "takenSerial", "takenKey", "offerKey", "pid", "birth",
    )}
    slot.update(
        phase="Idle" if row < 5 else "Enqueued" if row == 5 else "Active",
        disk=x["named"], durable=x["saved"], ack="None", lastTicket=x["acceptedTicket"],
        frozen=x["binding"], actual=x["binding"], reviewed=row >= 4,
        live=row < 9, stop=x["logicalStop"], peer="None", issued=0, winner="None",
        loss="None" if row < 9 else "expiry", status=x["logicalStatus"], physical=True,
        hubCounter=x["hub"], keyHeld=x["referenceHeld"], sendCut="None", childFailure=x["failure"],
        childResult=x["observed"], waited="None", elapsed=0,
    )
    slot.update(dict.fromkeys(
        ("visible", "premature", "committed", "exited", "locked", "uncertain", "blocked",
         "retryable", "reaped", "orphan", "reserved", "abandoned", "mkdir", "started",
         "fileSynced", "termSent", "killSent"), False))
    return dict(s=slot, last=x["last"], dispatched=x["dispatched"], history=x["history"])


def index_witness(witness):
    errors = []

    def check(index, rule, expected, actual):
        differences = list(fields_diff(expected, actual, rule))
        if differences:
            errors.append(dict(witness.occurrence(index), differences=differences,
                               preimage=witness.rows[index - 1] if index else None,
                               prefixThrough=index))

    first = witness.rows[0]
    start = witness.member.start
    initial = loss.initial(start)
    if witness.member.model == HANDOFF:
        check(0, "initial", projection(initial), first)
        for index, row in enumerate(witness.rows):
            check(index, "dispatched", True, row["dispatched"])
            if row["dispatched"]:
                witness.cuts.append((index, row))
            else:
                witness.epsilon.append(dict(witness.occurrence(index), last=row["last"]))
        return errors

    check(0, "x", initial, first["x"])
    rank = -1
    for index, row in enumerate(witness.rows):
        x = row["x"]
        check(index, "x.start", start, x["start"])
        if index:
            try:
                expected = loss.successor(witness.rows[index - 1]["x"], x, "None")
            except ValueError as error:
                errors.append(dict(witness.occurrence(index), detail=str(error), prefixThrough=index,
                                   preimage=witness.rows[index - 1]))
            else:
                check(index, "x", expected, x)
        if x["dispatched"]:
            rank += 1
            witness.cuts.append((index, projection(x)))
            check(index, "x.operand", operand(x["last"]), operand(x["operand"]))
        else:
            witness.epsilon.append(dict(witness.occurrence(index), operand=x["operand"], prior=x["prior"],
                                        probe=x["probe"], clock=x["clock"], actualHeld=x["actualHeld"]))
        check(index, "x.row", rank, x["row"])

    last = witness.rows[-1]["x"]
    check(len(witness.rows) - 1, "terminal",
          dict(kind="stutter", parent="Terminal", edges=131, row=11),
          dict(kind=last["op"]["kind"], parent=last["parent"], edges=len(last["spent"]), row=last["row"]))
    if len(witness.cuts) == CUT_COUNT:
        check_schedule(witness, check)
    return errors


def check_schedule(witness, check):
    _, sample, completion = PHYSICAL_RUNS[witness.member.name]
    cut9 = witness.cuts[9][0]
    cut10 = witness.cuts[10][0]
    cut11 = witness.cuts[11][0]
    positions = {}
    for edge in witness.epsilon:
        positions.setdefault(loss.edge_id(edge["edge"]), []).append(edge["index"])

    def once(kind, row, site=""):
        indices = positions.get((kind, row, site), [])
        check(cut9, f"occurrences.{kind}.{row}.{site}", 1, len(indices))
        return indices[0] if len(indices) == 1 else -1

    child_exit = once("childExit", 8)
    completed = once("writeCompletion", 8)
    release = once("release", 8)
    request = once("probeRequest", 9, "loss")
    sampled = once("probeSample", 9, "loss")
    returned = once("probeReturn", 9, "loss")
    loss_cut = witness.rows[cut9]["x"]
    check(cut9, "schedule.loss", dict(sample=sample, early=completion == "early",
                                      completeAtSample=(sample, completion) == ("Free", "early")),
          dict(sample=loss_cut["lossSample"], early=loss_cut["completeAtLossRow"],
               completeAtSample=loss_cut["completeAtLossSample"]))
    if min(child_exit, completed, release, request, sampled, returned) >= 0:
        placements = {
            ("Held", "late"): cut9 < release < completed and cut11 < child_exit,
            ("Free", "early"): release < completed < child_exit < request,
            ("Free", "late"): request < release < sampled < cut9 < completed and cut10 < child_exit < cut11,
            ("Held", "early"): sampled < release < completed < returned and cut10 < child_exit < cut11,
        }
        check(cut9, "schedule.edgePlacement", True, placements[(sample, completion)])
    if (sample, completion) == ("Free", "early"):
        pre = once("probeReturn", 9, "pre")
        if pre >= 0:
            check(pre, "schedule.preExpiryBracket",
                  dict(requestAt="Live", sampleAt="Live", returnAt="Expired", outcome="Held"),
                  witness.rows[pre]["x"]["probe"])
    if (sample, completion) == ("Held", "early"):
        post = once("probeReturn", 9, "post")
        if post >= 0:
            check(post, "schedule.postLossProbe", "Free", witness.rows[post]["x"]["probe"]["outcome"])
    report = once("probeSample", 10, "report")
    if report >= 0:
        x = witness.rows[report]["x"]
        check(report, "schedule.report", dict(parent="Parked", outcome="Free", stopAt=False),
              dict(parent=x["parent"], outcome=x["probe"]["outcome"], stopAt=x["stopAt"]))
    x = witness.rows[cut10]["x"]
    check(cut10, "schedule.logicalAndPhysicalHold",
          dict(referenceHeld=True, actualHeld=False),
          dict(referenceHeld=x["referenceHeld"], actualHeld=x["actualHeld"]))


def absolute(value, field):
    require(type(value) is str and PurePosixPath(value).is_absolute() and ".." not in PurePosixPath(value).parts,
            f"{field}: expected an original absolute path")
    return PurePosixPath(value)


def directed_command(command, model, group, tail=()):
    expected = ["quint", "test", model, *tail, "--match", "_run$", "--backend", "rust",
                "--seed=12345", "--out-itf"]
    require(type(command) is list and command[:-1] == expected, f"{group}: directed command differs")
    output = absolute(command[-1], f"{group}.out-itf")
    require(output.name == "{test}.itf.json" and output.parent.name == group,
            f"{group}: output pattern differs")
    return output.parent


def manifest(path):
    try:
        data = path.read_bytes()
        value = read_json(data)
        require(type(value) is dict, "expected manifest object")
    except (OSError, ValueError, RecursionError) as error:
        raise loss.AuditError(path, str(error)) from error
    return value, dict(path=str(path), sha256=sha(data))


def selected_manifests(logical_path, frozen_path, physical_path):
    logical, logical_identity = manifest(logical_path)
    frozen_document, frozen_identity = manifest(frozen_path)
    physical, physical_identity = manifest(physical_path)
    frozen = frozen_document["desk-handoff7"]
    for key in ("commit", "commands", "raven", "path", "primary", "extras", "status"):
        require(logical[key] == frozen[key], f"desk-handoff7: manifest disagreement in {key}")
    require((logical["commit"], logical["raven"], logical["path"], logical["extras"], logical["status"])
            == (HANDOFF_REVISION, loss.RAVEN, HANDOFF, [], "passed"), "desk-handoff7: historical identity differs")
    require(frozen["vars"] == list(LOGICAL), "desk-handoff7: frozen vars differ")
    require(type(logical["steps"]) is list and len(logical["steps"]) == 5
            and all(type(code) is int and code == 0 for code in logical["steps"]),
            "desk-handoff7: historical exits differ")
    require(type(logical["commands"]) is list and len(logical["commands"]) == 5,
            "desk-handoff7: expected five historical commands")
    named_dir = directed_command(logical["commands"][1], HANDOFF, "named")
    require(logical["inputs"][HANDOFF] == HANDOFF_SHA, "desk-handoff7: source digest differs")
    logical_log = dict(path=str(absolute(logical["log"], "desk-handoff7.log")),
                       sha256=digest(logical["logSha256"], "desk-handoff7.log"))
    primary = logical["primary"]
    require(type(primary) is list and all(type(name) is str for name in primary)
            and len(primary) == len(set(primary)), "desk-handoff7: invalid named run inventory")
    logical_members = []
    for run, start in LOGICAL_RUNS.items():
        filename = run + ".itf.json"
        require(run in primary, f"desk-handoff7: missing primary run {run}")
        selected = frozen["named"][filename]
        require(type(selected) is list and len(selected) == 2
                and type(selected[0]) is int and selected[0] == CUT_COUNT, f"{filename}: frozen count differs")
        wanted = digest(selected[1], filename)
        require(logical["outputs"][f"named/{filename}"] == wanted, f"{filename}: manifest digest disagreement")
        logical_members.append(Member(run, start, HANDOFF, wanted, selected[0], str(named_dir / filename)))

    require((physical["commit"], physical["pin"], physical["model"], physical["modelSha256"],
             physical["module"], physical["imports"])
            == (loss.REVISION, loss.RAVEN, loss.MODEL, loss.MODEL_SHA, "handoff_loss", []),
            "lossh2: historical identity differs")
    digest(physical["raven"], "lossh2.raven executable")
    directed_dir = directed_command(physical["commands"]["directed"], loss.MODEL, "directed",
                                    ("--main", "handoff_loss"))
    require(directed_dir.parent == absolute(physical["logdir"], "lossh2.logdir"),
            "lossh2: directed output and logdir disagree")
    receipt = members(physical["steps"]["directed"], {"exit", "status", "duration", "log", "sha256"},
                      "lossh2.steps.directed")
    require(type(receipt["exit"]) is int and receipt["exit"] == 0 and receipt["status"] == "passed",
            "lossh2: directed exit or status differs")
    require(type(receipt["duration"]) in (int, float) and 0 < receipt["duration"] < float("inf"),
            "lossh2: invalid directed duration")
    absolute(receipt["log"], "lossh2.directed.log")
    digest(receipt["sha256"], "lossh2.directed.log")
    require(physical["expected"]["directed"] == list(PHYSICAL_RUNS), "lossh2: directed run list differs")
    trace_names = {key for key in physical["traces"] if key.startswith("directed/")}
    expected_names = {f"directed/{run}.itf.json" for run in PHYSICAL_RUNS}
    require(trace_names == expected_names,
            f"lossh2 directed manifest: missing {sorted(expected_names - trace_names)}, "
            f"extra {sorted(trace_names - expected_names)}")
    physical_members = []
    for run, (start, _, _) in PHYSICAL_RUNS.items():
        filename = run + ".itf.json"
        wanted = digest(physical["traces"][f"directed/{filename}"], filename)
        physical_members.append(Member(run, start, loss.MODEL, wanted, DIRECTED_COUNT,
                                       str(directed_dir / filename)))
    digests = Counter(member.sha256 for member in logical_members + physical_members)
    require(all(count == 1 for count in digests.values()), "duplicate original trace digest in selected inventory")
    provenance = dict(
        logical=dict(summary=logical_identity, frozen=frozen_identity, commit=logical["commit"], pin=logical["raven"],
                     command=logical["commands"][1], originalLog=logical_log, exits=logical["steps"]),
        physical=dict(summary=physical_identity, commit=physical["commit"], pin=physical["pin"],
                      executableSha256=physical["raven"], command=physical["commands"]["directed"],
                      originalReceipt=receipt),
    )
    return logical_members, physical_members, provenance, logical["inputs"]


def sources(root, historical):
    result = {}
    for model, wanted in ((HANDOFF, HANDOFF_SHA), (loss.MODEL, loss.MODEL_SHA)):
        data = (root / model).read_bytes()
        require(sha(data) == wanted, f"{model}: source differs from historical bytes")
        require(re.search(rb"(?m)^\s*import\b", data) is None, f"{model}: unexpected imports")
        result[model] = dict(sha256=wanted, imports=[])
    drift = []
    for file in ("custody", "approval", "owner", "overlap", "install"):
        path = f"tests/deskproof/{file}.qnt"
        original = digest(historical[path], path)
        current_path = root / path
        current = sha(current_path.read_bytes()) if current_path.is_file() else None
        if original != current:
            drift.append(dict(source=path, historical=original, current=current))
    return dict(models=result, unrelatedReportInputDrift=drift)


def read_inventory(directory, entries, errors):
    expected = {member.name + ".itf.json" for member in entries}
    try:
        present = {path.name for path in directory.iterdir()}
    except OSError as error:
        errors.append(dict(source=str(directory), detail=str(error), missing=sorted(expected)))
        return []
    if present != expected:
        errors.append(dict(source=str(directory), missing=sorted(expected - present), extra=sorted(present - expected)))
    witnesses = []
    for member in entries:
        name = member.name + ".itf.json"
        if name not in present:
            continue
        path = directory / name
        try:
            require(path.is_file() and not path.is_symlink(), "expected a regular original ITF file")
            witness = decode(member, path, path.read_bytes())
        except loss.AuditError as error:
            errors.append(dict(error.diagnostic(), witness=member.name, start=member.start, sha256=member.sha256))
        except (OSError, ValueError) as error:
            errors.append(dict(source=str(path), witness=member.name, start=member.start,
                               sha256=member.sha256, detail=str(error)))
        else:
            witnesses.append(witness)
            errors.extend(index_witness(witness))
    return witnesses


def compare_cuts(logical, physical, matched):
    differences = []
    cuts = []
    for (left_index, left), (right_index, right) in zip(logical.cuts, physical.cuts):
        cuts.append(dict(logicalIndex=left_index, physicalIndex=right_index))
        if not matched:
            left, right = operand(left["last"]), operand(right["last"])
        changes = list(fields_diff(left, right, "projection" if matched else "operand"))
        if changes:
            differences.append(dict(logical=logical.occurrence(left_index),
                                    physical=physical.occurrence(right_index), fields=changes))
    missing = [logical.occurrence(index) for index, _ in logical.cuts[len(physical.cuts):]]
    extra = [physical.occurrence(index) for index, _ in physical.cuts[len(logical.cuts):]]
    comparison = dict(logical=logical.occurrence(), physical=physical.occurrence(),
                      matched=matched, cuts=cuts, differences=differences, missingCuts=missing, extraCuts=extra)
    if differences:
        first = differences[0]
        left_index, right_index = first["logical"]["index"], first["physical"]["index"]
        comparison["firstDifference"] = dict(
            first, logicalPrefixThrough=left_index, physicalPrefixThrough=right_index,
            logicalPreimage=logical.rows[left_index - 1] if left_index else None,
            physicalPreimage=physical.rows[right_index - 1] if right_index else None,
        )
    return comparison


def inventory_entry(witness):
    cuts = []
    for index, cut in witness.cuts:
        record = dict(witness.occurrence(index), projection=cut)
        if witness.member.model == loss.MODEL:
            record["operand"] = witness.rows[index]["x"]["operand"]
        cuts.append(record)
    return dict(witness.occurrence(), metadata=witness.metadata, states=len(witness.rows),
                cuts=cuts, epsilon=witness.epsilon)


def join(logical, physical, errors):
    # Use occurrence positions throughout. Equal projected words still contribute
    # one match per recording, and neither results nor schedule labels enter the key.
    forward = [[] for _ in logical]
    reverse = [[] for _ in physical]
    comparisons = []
    for left, named in enumerate(logical):
        named_key = cut_key(named.cuts, named.start)
        for right, directed in enumerate(physical):
            if named.start not in STARTS or named.start != directed.start:
                continue
            matched = (len(named.cuts) == len(directed.cuts) == CUT_COUNT
                       and named_key == cut_key(directed.cuts, directed.start))
            if matched:
                forward[left].append(right)
                reverse[right].append(left)
            comparisons.append(compare_cuts(named, directed, matched))
    for items, other, links, side, count in (
        (logical, physical, forward, "forward", len(SCHEDULES)),
        (physical, logical, reverse, "reverse", 1),
    ):
        for witness, matches in zip(items, links):
            if len(matches) != count:
                errors.append(dict(witness.occurrence(), direction=side, expected=count, actual=len(matches),
                                   detail="empty word match" if not matches else "word multiplicity differs",
                                   matches=[other[index].occurrence() for index in matches]))
            if len(witness.cuts) != CUT_COUNT:
                errors.append(dict(witness.occurrence(), detail="dispatch-cut count differs",
                                   expected=CUT_COUNT, actual=len(witness.cuts)))
    for comparison in comparisons:
        if (not comparison["matched"] or comparison["differences"]
                or comparison["missingCuts"] or comparison["extraCuts"]):
            errors.append(dict(logical=comparison["logical"], physical=comparison["physical"],
                               detail="projection differs" if comparison["matched"] else "ordered operands differ"))
    return dict(
        logical=[inventory_entry(witness) for witness in logical],
        physical=[inventory_entry(witness) for witness in physical],
        forward=[dict(witness=witness.occurrence(), multiplicity=len(matches),
                      matches=[physical[index].occurrence() for index in matches])
                 for witness, matches in zip(logical, forward)],
        reverse=[dict(witness=witness.occurrence(), multiplicity=len(matches),
                      matches=[logical[index].occurrence() for index in matches])
                 for witness, matches in zip(physical, reverse)],
        missing=[witness.occurrence() for witness, matches in zip(logical, forward) if not matches],
        extra=[witness.occurrence() for witness, matches in zip(physical, reverse) if not matches],
        comparisons=comparisons,
    )


def audit(args):
    report = dict(scope="historical named and directed ITFs", currentAcceptance=False,
                  openGates=["seeded histories", "native replay", "cross-wire acceptance",
                             "compiler and exhaustive verification", "application"], errors=[])
    errors = report["errors"]
    try:
        named, directed, provenance, historical = selected_manifests(
            args.logical_summary, args.frozen_manifest, args.physical_summary)
        report["provenance"] = provenance
        report["sources"] = sources(args.model_root, historical)
    except loss.AuditError as error:
        errors.append(error.diagnostic())
    except (OSError, KeyError, TypeError, ValueError, IndexError) as error:
        errors.append(dict(detail=str(error), logicalSummary=str(args.logical_summary),
                           frozenManifest=str(args.frozen_manifest), physicalSummary=str(args.physical_summary),
                           modelRoot=str(args.model_root)))
    else:
        logical = read_inventory(args.named_dir, named, errors)
        physical = read_inventory(args.directed_dir, directed, errors)
        report.update(join(logical, physical, errors))
    report["status"] = "differences" if errors else "matched"
    return report


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("logical-summary", "frozen-manifest", "physical-summary",
                   "model-root", "named-dir", "directed-dir"):
        parser.add_argument("--" + option, required=True, type=Path)
    report = audit(parser.parse_args(argv))
    print(json.dumps(report, sort_keys=True, indent=2))
    return 1 if report["errors"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
