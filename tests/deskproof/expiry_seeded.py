"""Diagnose the four retained seeded Prepare-expiry inventories offline."""
import argparse
from collections import Counter
from dataclasses import dataclass
import json
import os
from pathlib import Path
import stat

import expiry_join as join
import expiry_witnesses as loss


SAMPLES = 1000
ITF_LIMIT = 4 * 1024 * 1024
MANIFEST_LIMIT = 512 * 1024
RECEIPT_SHA = {
    "logical_summary": "53eb95e90c375d7d84b3028946a167a3e5d3054f71b3c849622470d9a3e4c419",
    "frozen_manifest": "e93aa9653c44f7136c528174a763992f1f29e2f0a56e18b8f4d8ab7c6933a8d4",
    "lossh2": "fc4ddc107e35b0d22fe2b315c9861f0c061b6814ac0f8983a2358ab60d575428",
    "lossh6a": "04622bca5afe8254b96f311f2f02b06ac499e5c8c903e476eb12e4269a8ee4cd",
    "lossh6s": "5d489a481e8a6ba27a33440e518eca767b1f258b74b88b1da3992ea2d17632cd",
}


@dataclass(frozen=True)
class Lane:
    name: str
    receipt: str
    start: str
    edges: int
    cuts: int

    @property
    def complete(self):
        return self.edges == 140


PAIRS = (
    (Lane("sim", "lossh2", "init", 60, 7), Lane("full140", "lossh6a", "init", 140, 12)),
    (Lane("serial60", "lossh2", "serialInit", 60, 7),
     Lane("serial140", "lossh6s", "serialInit", 140, 12)),
)


def original_bytes(path, limit):
    # NOFOLLOW rejects links. NONBLOCK keeps a special file from blocking before fstat.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        join.require(stat.S_ISREG(info.st_mode), f"{path}: expected a regular original file")
        join.require(info.st_size <= limit, f"{path}: exceeds {limit} bytes")
        data = stream.read(limit + 1)
        join.require(len(data) <= limit, f"{path}: exceeds {limit} bytes")
        return data


def checked_receipts(args):
    docs, identities = {}, {}
    for key, wanted in RECEIPT_SHA.items():
        path = getattr(args, key)
        data = original_bytes(path, MANIFEST_LIMIT)
        join.require(join.sha(data) == wanted, f"{path}: historical receipt SHA-256 differs")
        docs[key] = join.read_json(data)
        identities[key] = dict(path=str(path), sha256=wanted)
    return docs, identities


def trace_name(index):
    return f"{index}.itf.json"


def command(lane, original_root):
    return ["quint", "run", loss.MODEL, "--main", "handoff_loss", "--init", lane.start,
            "--step", "step", "--invariant", "safe", f"--max-samples={SAMPLES}",
            f"--max-steps={lane.edges}", "--backend", "rust", "--seed=12345",
            "--verbosity=1", f"--n-traces={SAMPLES}",
            "--out-itf", str(original_root / lane.name / "{seq}.itf.json")]


def lane_receipts(docs, identities, root, directed, named):
    short = docs["lossh2"]
    original_root = join.absolute(short["logdir"], "lossh2.logdir")
    join.require(root == Path(original_root), "--trace-root must be the original manifest logdir")
    join.require(root.is_dir() and root.resolve(strict=True) == root,
                 "--trace-root must be a canonical original directory")
    evidence, digests = {}, {}
    seen = {member.sha256 for member in [*directed, *named]}
    expected_short = {f"directed/{member.name}.itf.json" for member in directed}
    for pair in PAIRS:
        for lane in pair:
            doc = docs[lane.receipt]
            for field in ("commit", "pin", "raven", "model", "modelSha256", "imports"):
                join.require(doc[field] == short[field], f"{lane.name}: historical {field} differs")
            argv = doc["commands"][lane.name]
            join.require(argv == command(lane, original_root), f"{lane.name}: historical command differs")
            receipt = doc if lane.complete else short["steps"][lane.name]
            join.require(type(receipt["exit"]) is int and receipt["exit"] == 0
                         and receipt["status"] == "passed", f"{lane.name}: historical exit or status differs")
            duration = receipt["duration"]
            join.require(type(duration) in (int, float) and 0 < duration < float("inf"),
                         f"{lane.name}: invalid historical duration")
            log = join.absolute(receipt["log"], f"{lane.name}.log")
            log_digest = join.digest(receipt["sha256"], f"{lane.name}.log")

            expected = [f"{lane.name}/{trace_name(index)}" for index in range(SAMPLES)]
            actual = {path for path in doc["traces"] if path.startswith(lane.name + "/")}
            wanted = set(expected)
            join.require(wanted == actual,
                         f"{lane.name} manifest: missing {sorted(wanted - actual)}, extra {sorted(actual - wanted)}")
            if lane.complete:
                join.require(set(doc["traces"]) == wanted, f"{lane.name}: extra manifest families")
                join.require(doc["adapted"] is True, f"{lane.name}: transport identity differs")
                join.require(type(doc["receipt"]["count"]) is int and doc["receipt"]["count"] == SAMPLES,
                             f"{lane.name}: transport count differs")
            else:
                expected_short.update(wanted)
            digests[lane.name] = []
            for path in expected:
                digest = join.digest(doc["traces"][path], path)
                join.require(digest not in seen, f"{path}: duplicate original trace digest")
                seen.add(digest)
                digests[lane.name].append(digest)
            evidence[lane.name] = dict(
                manifest=identities[lane.receipt], command=argv, status=receipt["status"],
                exit=receipt["exit"], duration=duration, originalLog=dict(path=str(log), sha256=log_digest),
                expectedStart=lane.start, expectedRows=lane.edges + 1, expectedCuts=lane.cuts,
                transport={key: doc[key] for key in ("raw", "receipt", "artifacts", "node", "nodeOptions",
                                                      "seconds", "cmd", "key", "compare") if key in doc}
                if lane.complete else None,
            )
    join.require(set(short["traces"]) == expected_short, "lossh2: extra manifest families")
    return evidence, digests


def differences(expected, actual, field):
    # The inputs are strictly typed. The fast path still leaves order-insensitive
    # EdgeSet comparisons to the reviewed differ when print order varies.
    if expected == actual:
        return []
    return list(join.fields_diff(expected, actual, field))


def locate(witness, index):
    if witness.member.model == join.HANDOFF:
        return dict(index=index, row=index)
    x = witness.rows[index]["x"]
    return dict(index=index, row=x["row"], edge=x["op"])


def index_seeded(witness, lane, emit_error):
    def check(index, fields, detail):
        if fields:
            emit_error(dict(source=str(witness.file), sha256=witness.member.sha256,
                            **locate(witness, index), detail=detail, fields=fields, prefixThrough=index,
                            preimageIndex=index - 1 if index else None))

    first = witness.rows[0]["x"]
    check(0, differences(loss.initial(lane.start), first, "x"), "initial state differs")
    rank = -1
    previous = None
    for index, row in enumerate(witness.rows):
        x = row["x"]
        check(index, differences(lane.start, x["start"], "x.start"), "lane start differs")
        if previous is not None:
            try:
                expected = loss.successor(previous, x, "None")
            except ValueError as error:
                prior_fields = differences(loss.projection(previous), x["prior"], "x.prior")
                emit_error(dict(source=str(witness.file), sha256=witness.member.sha256,
                                **locate(witness, index), detail=str(error), prefixThrough=index,
                                preimageIndex=index - 1, fields=prior_fields))
            else:
                check(index, differences(expected, x, "x"), "transition differs")
        if x["dispatched"]:
            rank += 1
            witness.cuts.append((index, join.projection(x)))
            check(index, differences(join.operand(x["last"]), join.operand(x["operand"]), "x.operand"),
                  "dispatched operand differs from last")
        else:
            edge = x["op"]
            witness.epsilon.append([index, edge["kind"], edge["row"], edge["site"]])
        check(index, differences(rank, x["row"], "x.row"), "cut rank differs")
        previous = x

    endpoint = dict(kind=x["op"]["kind"], parent=x["parent"], row=x["row"], spent=len(x["spent"]),
                    cuts=len(witness.cuts))
    wanted = dict(kind="stutter", parent="Terminal", row=11, spent=131, cuts=lane.cuts)
    if not lane.complete:
        wanted = dict(kind="probeReturn", parent="Active", row=6, spent=lane.edges, cuts=lane.cuts)
    check(index, differences(wanted, endpoint, "endpoint"), "lane endpoint differs")
    return endpoint


def compare_named(named, physical, lane):
    # Use the physical operand from the dispatched state, then compare the
    # independently decoded logical projections only once the words match.
    physical_operands = [(index, {"last": physical.rows[index]["x"]["operand"]})
                         for index, _ in physical.cuts]
    expected_cuts = named.cuts[:lane.cuts]
    wanted_key = join.cut_key(expected_cuts, named.start)
    actual_key = join.cut_key(physical_operands, physical.start)
    matched = actual_key == wanted_key and len(expected_cuts) == len(physical.cuts) == lane.cuts
    comparisons = []
    changes = differences(named.start, physical.start, "start")
    if changes:
        comparisons.append(dict(logical=locate(named, 0), physical=locate(physical, 0), fields=changes))

    points = []
    for (left_index, left), (right_index, right), (_, dispatched) in zip(
            expected_cuts, physical.cuts, physical_operands):
        points.append([left_index, right_index])
        if matched:
            changes = differences(left, right, "projection")
        else:
            changes = differences(join.operand(left["last"]), join.operand(dispatched["last"]), "operand")
        if changes:
            comparisons.append(dict(logical=locate(named, left_index), physical=locate(physical, right_index),
                                    logicalPreimageIndex=left_index - 1 if left_index else None,
                                    physicalPreimageIndex=right_index - 1 if right_index else None,
                                    fields=changes))
    return dict(matched=matched, comparedCuts=points, differences=comparisons,
                missingCuts=[locate(named, index) for index, _ in expected_cuts[len(physical.cuts):]],
                extraCuts=[locate(physical, index) for index, _ in physical.cuts[len(expected_cuts):]])


def positional(short, long, emit):
    """Describe same-index overlap independently of the named-word relation."""
    first, changed, endpoint_equal = None, 0, None
    for index, (left, right) in enumerate(zip(short.rows, long.rows)):
        fields = differences(left["x"], right["x"], "x")
        if fields:
            if first is None:
                first = index
            changed += 1
            emit(dict(type="positionalDifference", short=short.member.name, long=long.member.name,
                      shortRow=locate(short, index), longRow=locate(long, index),
                      preimageIndex=index - 1 if index else None, fields=fields))
        endpoint_equal = not fields
    emit(dict(type="positionalOverlap", short=short.member.name, long=long.member.name,
              comparedRows=len(short.rows), endpointIndex=len(short.rows) - 1,
              endpointEqual=endpoint_equal, firstDifferentRow=first, differingRows=changed))


def occurrence(witness):
    return dict(witness.occurrence(), metadata=witness.metadata, states=len(witness.rows))


def inventory(directory, expected, error):
    remaining = set(expected)
    if directory.is_symlink() or not directory.is_dir():
        error(dict(source=str(directory), detail="expected original ITF directory"))
        return set()
    with os.scandir(directory) as entries:
        for entry in entries:
            if entry.name in remaining:
                remaining.remove(entry.name)
            else:
                error(dict(source=entry.path, detail="extra inventory entry"))
    for name in sorted(remaining):
        error(dict(source=str(directory / name), detail="missing inventory entry"))
    return set(expected) - remaining


def load_named(args, members, emit, error):
    expected = {member.name + ".itf.json" for member in members}
    present = inventory(args.named_dir, expected, error)
    named = {}
    for member in members:
        filename = member.name + ".itf.json"
        if filename not in present:
            continue
        path = args.named_dir / filename
        witness = join.decode(member, path, original_bytes(path, ITF_LIMIT))
        failures = join.index_witness(witness)
        for failure in failures:
            error(failure)
        if not failures:
            named[witness.start] = witness
            emit(dict(type="named", **occurrence(witness), cuts=[index for index, _ in witness.cuts]))
    join.require(set(named) == set(join.STARTS), "expected both validated named references")
    return named


def audit(args, emit):
    counts = Counter()

    def error(detail):
        counts["errors"] += 1
        emit(dict(type="error", **detail))

    emit(dict(type="format", version=1, scope="historical seeded Prepare-expiry ITFs",
              currentAcceptance=False,
              openGates=["native replay", "cross-wire acceptance", "compiler and exhaustive verification",
                         "application", "final integration"],
              epsilonColumns=["index", "kind", "edgeRow", "site"],
              comparedCutColumns=["logicalIndex", "physicalIndex"]))
    try:
        docs, identities = checked_receipts(args)
        members, directed, named_evidence, historical = join.selected_manifests(
            args.logical_summary, args.frozen_manifest, args.lossh2)
        join.require((named_evidence["logical"]["summary"], named_evidence["logical"]["frozen"],
                      named_evidence["physical"]["summary"])
                     == (identities["logical_summary"], identities["frozen_manifest"], identities["lossh2"]),
                     "named reader receipt identities changed after authentication")
        sources = join.sources(args.model_root, historical)
        evidence, digests = lane_receipts(docs, identities, args.trace_root, directed, members)
        emit(dict(type="provenance", named=named_evidence["logical"], lanes=evidence, sources=sources,
                  traceRoot=str(args.trace_root), revision=loss.REVISION, pin=loss.RAVEN,
                  executableSha256=docs["lossh2"]["raven"],
                  priorFailedSimulation=docs["lossh2"]["failedPrior"],
                  isolatedRetry=docs["lossh2"]["isolatedRetry"]))
        named = load_named(args, members, emit, error)

        for pair in PAIRS:
            forward = {lane.name: [] for lane in pair}
            unexpected = {lane.name: [] for lane in pair}
            observed = {lane.name: Counter() for lane in pair}
            filenames = [trace_name(index) for index in range(SAMPLES)]
            present = {lane.name: inventory(args.trace_root / lane.name, filenames, error) for lane in pair}
            for index, filename in enumerate(filenames):
                pair_witnesses = []
                for lane in pair:
                    relative = f"{lane.name}/{filename}"
                    if filename not in present[lane.name]:
                        continue
                    path = args.trace_root / relative
                    member = join.Member(relative, lane.start, loss.MODEL, digests[lane.name][index],
                                         lane.edges + 1, str(path))
                    try:
                        witness = join.decode(member, path, original_bytes(path, ITF_LIMIT))
                    except (OSError, ValueError) as failure:
                        detail = failure.diagnostic() if isinstance(failure, loss.AuditError) else dict(
                            source=str(path), detail=str(failure))
                        error(dict(detail, witness=relative, sha256=member.sha256, expectedStart=lane.start))
                        continue
                    endpoint = index_seeded(witness, lane, error)
                    # Use the decoded start for the join. Record a match from
                    # another start as an extra occurrence in this lane.
                    reference = named.get(witness.start, named[lane.start])
                    result = compare_named(reference, witness, lane)
                    matches = [reference.member.name] if result["matched"] else []
                    extra = not matches or witness.start != lane.start
                    tally = observed[lane.name]
                    tally.update(decoded=1, rows=len(witness.rows),
                                 cuts=len(witness.cuts), epsilon=len(witness.epsilon))
                    if matches and not extra:
                        forward[lane.name].append(index)
                    elif matches:
                        unexpected[lane.name].append(dict(sample=index, logical=reference.member.name))
                        error(dict(witness=relative, detail="match belongs to a different start",
                                   logical=reference.member.name))
                    else:
                        error(dict(witness=relative, detail="empty word match", expected=1, actual=0))
                    if result["differences"] or result["missingCuts"] or result["extraCuts"]:
                        error(dict(witness=relative, detail="named cut comparison differs"))
                    emit(dict(type="seeded", **occurrence(witness), lane=lane.name, sample=index,
                              extent="complete" if lane.complete else "prefix", endpoint=endpoint,
                              endpointIndex=len(witness.rows) - 1, cuts=[i for i, _ in witness.cuts],
                              epsilon=witness.epsilon, reverse=dict(matches=matches, multiplicity=len(matches),
                                                                  extra=extra),
                              comparison=dict(logical=reference.member.name, **result)))
                    pair_witnesses.append(witness)
                if len(pair_witnesses) == 2:
                    positional(*pair_witnesses, emit)

            for lane in pair:
                matches = forward[lane.name]
                missing = sorted(set(range(SAMPLES)) - set(matches))
                if missing:
                    error(dict(lane=lane.name, detail="word multiplicity differs",
                               expected=SAMPLES, actual=len(matches)))
                emit(dict(type="forward", lane=lane.name, logical=named[lane.start].member.name,
                          multiplicity=len(matches), expected=SAMPLES, matches=matches, missing=missing,
                          unexpectedMatches=unexpected[lane.name], totals=dict(observed[lane.name])))
    except loss.AuditError as failure:
        error(failure.diagnostic())
    except (OSError, ValueError, KeyError, TypeError, IndexError, RecursionError) as failure:
        error(dict(detail=str(failure)))
    emit(dict(type="summary", status="differences" if counts["errors"] else "matched",
              errors=counts["errors"], currentAcceptance=False))
    return int(bool(counts["errors"]))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    for option in ("logical-summary", "frozen-manifest", "lossh2", "lossh6a", "lossh6s",
                   "model-root", "named-dir", "trace-root"):
        parser.add_argument("--" + option, required=True, type=Path)
    args = parser.parse_args(argv)
    return audit(args, lambda record: print(json.dumps(record, separators=(",", ":"), allow_nan=False)))


if __name__ == "__main__":
    raise SystemExit(main())
