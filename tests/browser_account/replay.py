#!/usr/bin/env python3
"""Replay one reviewed Slice A ITF corpus through the compiled native guard.

Usage: python3 -B tests/browser_account/replay.py WORK BINARY LEDGER TRACE_ROOT SUITE
SUITE is nominal, sim, or mutant. The trusted coordinator supplies the ledger,
the exact ITF bytes named in it, and BINARY built from this checkout. The five
disabled Quint actions have no ITF export and are a separate test obligation.
"""
import argparse
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
MODEL = Path("odin/localweb/account.qnt")
RUNS = {
    "nominal": (r"[A-Za-z][A-Za-z0-9]*_run", 37),
    "disabled": (r"[A-Za-z][A-Za-z0-9]*_disabled", 5),
    "mutant": (r"[A-Za-z][A-Za-z0-9]*_counterexample_run", 10),
}
SUITES = ("nominal", "sim", "mutant")
STATE = ("phase", "origin", "mixed", "listener", "control", "record", "pins", "lost", "failed", "slot")
VARS = ("s", "inp", "result", "effect", "wasLost", "priorRecord")
OPERANDS = ("op", "arg", "host")
FIELDS = (*STATE, "result", "effect", "wasLost", "priorRecord", "return", "port")
BOOLEAN = {"mixed", "control", "lost", "failed", "wasLost"}
WORD = re.compile(r"[A-Za-z0-9_]+")
SHA256 = re.compile(r"[a-f0-9]{64}")
MAX_TRACE_BYTES = 256 * 1024
MAX_SIM_STEPS = 40

# (row, op, arg, host, changed field, model value, native value).
# The first three mutants diverge before the later readiness violation.
COUNTEREXAMPLE_CUTS = {
    "numericOrigin": (1, "parse", "numeric_origin", "none", "result", "parsed", "exit_2"),
    "wrongPort": (4, "bind", "wrong_port", "none", "result", "bound", "exit_1"),
    "mixedGrant": (2, "mount", "grant", "none", "result", "mounted_mixed", "exit_2"),
    "prematureReady": (6, "announce", "sent", "none", "return", "ready_numeric", "disabled"),
    "overwriteRecord": (7, "publish", "commit", "none", "record", "ours", "foreign"),
    "stalePublication": (8, "announce", "sent", "none", "result", "ready_numeric", "exit_1"),
    "localhostDocument": (8, "route", "root_absent_origin", "localhost",
                          "result", "selected_localhost_document", "route_refused"),
    "protectedFallback": (8, "route", "account_environment", "localhost",
                          "effect", "protected_dispatch", "none"),
    "restoreLost": (10, "restore", "record", "none", "phase", "live", "drain"),
    "staleSend": (12, "send", "complete", "none", "effect", "numeric_document_bytes", "none"),
}


class ReplayError(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise ReplayError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def unique_object(pairs):
    obj = {}
    for key, value in pairs:
        require(key not in obj, f"duplicate JSON key {key!r}")
        obj[key] = value
    return obj


def invalid_constant(value):
    raise ReplayError(f"invalid JSON constant {value}")


def decode(data, label):
    try:
        return json.loads(data.decode("utf-8"), object_pairs_hook=unique_object,
                          parse_constant=invalid_constant)
    except (ValueError, RecursionError) as error:
        raise ReplayError(f"{label}: {error}") from error


def exact_object(value, keys, label):
    require(isinstance(value, dict) and value.keys() == set(keys), f"{label}: incorrect fields")
    return value


def label_value(value, field, location):
    if field in BOOLEAN:
        require(type(value) is bool, f"{location}: {field} must be a boolean")
        return "true" if value else "false"
    require(isinstance(value, str) and WORD.fullmatch(value),
            f"{location}: {field} must be a symbolic value")
    return value


@dataclass(frozen=True)
class Row:
    inp: dict
    expected: dict


def decode_trace(data, filename, suite):
    trace = decode(data, filename)
    require(isinstance(trace, dict), f"{filename}: expected ITF object")
    keys = ("vars", "states", "#meta") if "#meta" in trace else ("vars", "states")
    exact_object(trace, keys, filename)
    if "#meta" in trace:
        meta = trace["#meta"]
        require(isinstance(meta, dict) and meta.get("format") == "ITF", f"{filename}: invalid ITF metadata")
        source = meta.get("source")
        require(isinstance(source, str) and
                (source == MODEL.as_posix() or source.endswith("/" + MODEL.as_posix())),
                f"{filename}: unexpected model source")
    variables = trace["vars"]
    require(isinstance(variables, list) and all(isinstance(var, str) for var in variables)
            and sorted(variables) == sorted(VARS), f"{filename}: incorrect ITF variables")
    states = trace["states"]
    minimum = 1 if suite == "sim" else 2
    require(isinstance(states, list) and len(states) >= minimum, f"{filename}: missing states")
    if suite == "sim":
        require(len(states) <= 1 + MAX_SIM_STEPS, f"{filename}: simulation exceeds the reviewed bound")

    rows = []
    for index, row in enumerate(states):
        location = f"{filename} row {index}"
        exact_object(row, (*VARS, "#meta"), location)
        metadata = row["#meta"]
        require(isinstance(metadata, dict) and type(metadata.get("index")) is int
                and metadata["index"] == index, f"{location}: missing, duplicate or out-of-order row index")
        state = exact_object(row["s"], STATE, location + " s")
        inp = exact_object(row["inp"], OPERANDS, location + " inp")
        for field in OPERANDS:
            label_value(inp[field], field, location)
        if index == 0:
            require(inp == {"op": "init", "arg": "none", "host": "none"}, f"{location}: expected init")
        else:
            require(inp["op"] != "init", f"{location}: repeated init")
        expected = {field: label_value(state[field], field, location) for field in STATE}
        for field in ("result", "effect", "wasLost", "priorRecord"):
            expected[field] = label_value(row[field], field, location)
        # The port is an additional native observation of the parse fixture.
        expected["port"] = "0" if expected["origin"] == "none" else "4100"
        expected["return"] = expected["result"]
        rows.append(Row(inp, expected))
    return rows


def reviewed_inventory(model):
    runs = re.findall(r"^\s*run ([A-Za-z0-9_]+)\s*=", model, re.MULTILINE)
    groups = {}
    for group, (pattern, count) in RUNS.items():
        matched = [name for name in runs if re.fullmatch(pattern, name)]
        require(len(matched) == count and len(set(matched)) == count, f"wrong {group} run inventory")
        groups[group] = set(matched)
    require(set.union(*groups.values()) == set(runs), "unclassified account model run")
    require(groups["mutant"] == {name + "_counterexample_run" for name in COUNTEREXAMPLE_CUTS},
            "mutant witnesses differ from the reviewed divergence cuts")
    return groups


def ledger_inventory(ledger, model_bytes):
    require(isinstance(ledger, dict) and ledger.get("module") == "account" and ledger.get("model") == str(MODEL),
            "ledger is for a different model")
    require(ledger.get("modelSha256") == digest(model_bytes), "stale ledger model digest")
    reviewed = reviewed_inventory(model_bytes.decode("utf-8"))
    groups = exact_object(ledger.get("expected"), reviewed, "ledger run groups")
    for group, names in reviewed.items():
        supplied = groups[group]
        require(isinstance(supplied, list) and all(isinstance(name, str) for name in supplied)
                and sorted(supplied) == sorted(names), f"wrong ledger {group} names")
    steps = ledger.get("steps")
    require(isinstance(steps, dict), "missing model execution ledger")
    for step in ("check", "nominal", "disabled", "mutant", "sim"):
        entry = steps.get(step)
        require(isinstance(entry, dict) and entry.get("status") == "passed" and
                type(entry.get("exit")) is int and entry["exit"] == 0 and
                isinstance(entry.get("log"), str) and entry["log"], f"incomplete model evidence for {step}")
    filenames = {group: {name + ".itf.json" for name in reviewed[group]} for group in ("nominal", "mutant")}
    filenames["sim"] = {f"{index}.itf.json" for index in range(1000)}
    inventory = {f"{group}/{name}" for group, names in filenames.items() for name in names}
    hashes = exact_object(ledger.get("traces"), inventory, "ledger trace inventory")
    for name, checksum in hashes.items():
        require(isinstance(checksum, str) and SHA256.fullmatch(checksum), f"invalid digest for {name}")
    return filenames, hashes


def load_corpus(directory, suite, names, hashes):
    require(directory.is_dir() and not directory.is_symlink(), f"missing or linked {suite} directory")
    paths = {path.name: path for path in directory.iterdir() if path.name.endswith(".itf.json")}
    missing = sorted(names - paths.keys())
    extra = sorted(paths.keys() - names)
    require(not missing and not extra, f"{suite}: missing {missing}, unexpected {extra}")
    traces = {}
    for name in sorted(names):
        path = paths[name]
        require(path.is_file() and not path.is_symlink(), f"{suite}/{name}: expected regular trace")
        with path.open("rb") as stream:
            data = stream.read(MAX_TRACE_BYTES + 1)
        require(len(data) <= MAX_TRACE_BYTES, f"{name}: oversized trace")
        require(digest(data) == hashes[f"{suite}/{name}"], f"{name}: trace digest mismatch")
        traces[name] = decode_trace(data, name, suite)
    return traces


def compare(traces, output, suite):
    observations = iter(output.splitlines())
    rows_checked = 0
    for trace_index, (name, rows) in enumerate(traces.items()):
        first = None
        for row_index, row in enumerate(rows):
            location = f"{suite}/{name} row {row_index}"
            line = next(observations, None)
            require(line is not None, f"{location}: missing native observation")
            columns = line.split("\t")
            require(len(columns) == 2 + len(FIELDS)
                    and columns[:2] == [str(trace_index), str(row_index)]
                    and all(WORD.fullmatch(value) for value in columns[2:]),
                    f"{location}: malformed, duplicate or out-of-order native observation")
            actual = dict(zip(FIELDS, columns[2:]))
            for field in ("record", "priorRecord"):
                if actual[field] == "foreign_record":
                    actual[field] = "foreign"
            differences = {field: (row.expected[field], actual[field]) for field in FIELDS
                           if row.expected[field] != actual[field]}
            if differences and first is None:
                first = (row_index, row.inp, differences)
            rows_checked += 1
        if suite == "mutant":
            stem = name.removesuffix("_counterexample_run.itf.json")
            index, op, arg, host, field, expected, actual = COUNTEREXAMPLE_CUTS[stem]
            cut = {"op": op, "arg": arg, "host": host}
            require(first is not None and first[:2] == (index, cut)
                    and first[2].get(field) == (expected, actual),
                    f"{name}: missing intended first divergence at row {index} {cut}, observed {first}")
            print(f"expected divergence {name} row {index} {op} {arg} {host}: {first[2]}", flush=True)
        else:
            require(first is None, f"{suite}/{name}: first divergence {first}")
    require(next(observations, None) is None, "unexpected extra native observations")
    return rows_checked


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path, help="existing private coordinator scratch under .raven")
    parser.add_argument("binary", type=Path, help="native replay built with the pinned compiler")
    parser.add_argument("ledger", type=Path, help="trusted account model evidence JSON")
    parser.add_argument("trace_root", type=Path, help="directory with the ledger's suite subdirectories")
    parser.add_argument("suite", choices=SUITES)
    args = parser.parse_args()
    try:
        ledger_bytes = args.ledger.read_bytes()
        model_bytes = (ROOT / MODEL).read_bytes()
        names, hashes = ledger_inventory(decode(ledger_bytes, args.ledger), model_bytes)
        traces = load_corpus(args.trace_root / args.suite, args.suite, names[args.suite], hashes)
        binary = args.binary.resolve(strict=True)
        print(f"{args.suite} model sha256 {digest(model_bytes)} ledger sha256 {digest(ledger_bytes)} "
              f"consumer sha256 {digest(binary.read_bytes())}", flush=True)
        with tempfile.TemporaryDirectory(prefix="account-guard-replay.", dir=args.work) as scratch:
            # Serialize only checked operands. The native executable never sees
            # a model state, expected result, or expected divergence.
            inputs = Path(scratch) / "inputs.json"
            inputs.write_text(json.dumps([[row.inp for row in rows] for rows in traces.values()]),
                              encoding="utf-8")
            native = subprocess.run([binary, inputs], cwd=scratch, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, text=True, timeout=180)
            print(f"{args.suite} native exit {native.returncode}", flush=True)
            require(native.returncode == 0, f"native replay exited {native.returncode}")
            count = compare(traces, native.stdout, args.suite)
        print(f"{args.suite}: {len(traces)} traces, {count} observed rows including init", flush=True)
        return 0
    except (ReplayError, OSError, UnicodeError, subprocess.SubprocessError) as error:
        print(f"account guard replay: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
