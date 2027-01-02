"""Reconstruct the version 1 dispatch TSV offline from the historical ledgers.

This tool has no archive or replay operand. Run it separately; review its
output against the committed vector before authorizing diagnostic dispatch.
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path, PurePosixPath
import re


MODEL = "specs/desktopimage.qnt"
MODEL_SHA = "4f2993a5ef06cce2c64e75e5fc595324dd49f75c682a7d339f827b07f75ae203"
HISTORICAL_PIN = "9fb5bc05a5e8e5299daec843e15e59b1f72c0258"
HISTORICAL_RAVEN_SHA = "6dfcb23778358a2fa3c8edbe7ee96b3638016df957f896de544fe1acbafffbd9"
SOURCE_REVISION = "7cff006fd22c8359d1e158f2c720bb19b33e2467"
CONSUMER_REVISION = "4dd6eede84ddd036803efde21e5c25a908268012"
PINS = {
    "image3.json": "24ed07e520322d6809d98423aa90d7314a995aaabd66ce6831fdbabc494898c5",
    "imgalias3.json": "4759f091442221210e48f186973ea3123663eeac00143e264a740124563e213a",
    "imrun2-inventory.json": "9e75d26f7134cee792ee198f26866786dba4afcf64ec11b2d3a6cfa235d25777",
    "imcust182.tsv": "cea13b076c79eda6c5b68c8fadaeca696435febe2782af379b18f3153bfe1ec2",
}
BATCH_SHA = "d6c4bf325258bab7d40cd4a9f359efea24b9c50c0edd5c38ca9d91d3cb46b2bb"
HEX = re.compile(r"[0-9a-f]{64}")
RUN = re.compile(r"^[ \t]*run[ \t]+([A-Za-z_]\w*_run)[ \t]*=", re.M | re.ASCII)
DIRECTED_ROWS = (
    64, 64, 3, 4, 5, 4, 5, 6, 7, 8, 9, 9,
    11, 20, 29, 11, 20, 20, 29, 29, 21, 35,
    36, 36, 46, 54, 38, 38, 38, 39, 57, 48,
    49, 49, 50, 51, 59, 15, 15, 52, 51, 60,
    61, 61, 65, *range(4, 66),
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(raw):
    return sha256(raw).hexdigest()


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode("utf-8")


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, f"duplicate JSON key: {key}")
        result[key] = value
    return result


def bad_constant(value):
    raise ValueError(f"invalid JSON constant: {value}")


def decode(raw):
    return json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object, parse_constant=bad_constant)


def verify_bytes(raw, expected, name):
    require(digest(raw) == expected, f"wrong digest for {name}")
    return raw


def model_runs(raw):
    source = verify_bytes(raw, MODEL_SHA, MODEL).decode("utf-8")
    require(re.findall(r"^module\s+(\w+)\s*\{", source, re.M) == ["desktopimage"]
            and not re.search(r"^\s*import\b", source, re.M), "unexpected model closure")
    runs = tuple(RUN.findall(source))
    require(len(runs) == len(set(runs)) == 107, "unexpected model declarations")
    return runs


def absolute(value):
    require(type(value) is str and "\0" not in value, "invalid historical path")
    path = PurePosixPath(value)
    require(path.is_absolute() and path.anchor == "/" and ".." not in path.parts
            and str(path) == value, f"ambiguous historical path: {value!r}")
    return path


def origin(source, batch, runs):
    require(source["commit"] == SOURCE_REVISION and source["pin"] == HISTORICAL_PIN
            and source["raven"] == HISTORICAL_RAVEN_SHA
            and source["module"] == "desktopimage" and source["model"] == MODEL
            and source["modelSha256"] == MODEL_SHA and source["imports"] == []
            and source["expected"] == {"directed": list(runs)}, "historical source provenance drift")
    require(batch["revision"] == CONSUMER_REVISION and batch["consumer"] == BATCH_SHA
            and batch["pin"] == HISTORICAL_PIN and batch["model"] == MODEL_SHA
            and batch["sourceLedger"] == PINS["image3.json"]
            and batch["rowLedger"] == PINS["imgalias3.json"], "historical batch provenance drift")
    parent = absolute(source["logdir"])
    commands = {
        "check": ["raven", "quint", "check", MODEL],
        "directed": ["quint", "test", MODEL, "--main", "desktopimage", "--match", "_run$",
                     "--backend", "rust", "--seed=12345", "--out-itf",
                     str(parent / "directed/{test}.itf.json")],
        "sim": ["quint", "run", MODEL, "--main", "desktopimage", "--init", "init", "--step", "step",
                "--invariant", "safe", "--max-samples=1000", "--max-steps=80", "--backend", "rust",
                "--seed=12345", "--verbosity=1", "--n-traces=1000", "--out-itf",
                str(parent / "sim/{seq}.itf.json")],
    }
    require(source["commands"] == commands and source["steps"].keys() == commands.keys(),
            "historical command roster drift")
    log_parent = absolute(source["steps"]["check"]["log"]).parent
    for stream, step in source["steps"].items():
        require(type(step["exit"]) is int and step["exit"] == 0 and step["status"] == "passed"
                and absolute(step["log"]) == log_parent / f"image3-{stream}.log"
                and type(step["sha256"]) is str and HEX.fullmatch(step["sha256"]),
                f"invalid recorded historical step: {stream}")
    executions = batch["executions"]
    require(type(executions) is list and len(executions) == 2, "invalid historical execution roster")
    batch_parent = absolute(executions[0]["stdout"]).parent
    for record, (stream, files, rows) in zip(executions, (("directed", 107, 3620), ("sim", 1000, 81000))):
        require(record["suite"] == stream and type(record["exit"]) is int and record["exit"] == 0
                and absolute(record["stdout"]) == batch_parent / f"{stream}.out"
                and absolute(record["stderr"]) == batch_parent / f"{stream}.err"
                and record["stdoutSha256"] == digest(f"Replayed {files} traces and {rows} rows\n".encode())
                and record["stderrSha256"] == digest(b""), f"invalid recorded batch: {stream}")
    return parent


def reconstruct(model, inputs):
    runs = model_runs(model)
    source, alias, batch = (
        decode(verify_bytes(inputs[name], PINS[name], name))
        for name in ("image3.json", "imgalias3.json", "imrun2-inventory.json")
    )
    parent = origin(source, batch, runs)
    corpora = alias["corpora"]
    require(corpora.keys() == batch["inventory"].keys() == {"directed", "sim"} and alias["errors"] == [],
            "unexpected historical corpus roster")
    names_by_lane = (
        ("directed", "directed", tuple(f"{name}.itf.json" for name in runs), DIRECTED_ROWS, 3620),
        ("sim", "random", tuple(f"{index}.itf.json" for index in range(1000)), (81,) * 1000, 81000),
    )
    used = set()
    dispatch = []
    lexical = []
    for original, logical, names, lengths, total in names_by_lane:
        corpus = corpora[original]
        directory = parent / original
        files = corpus["files"]
        require(absolute(corpus["directory"]) == directory and files.keys() == set(names),
                f"ambiguous or incomplete names: {original}")
        totals = dict(traceCount=len(names), validatedTraces=len(names), rows=total, edges=total - len(names))
        require(all(type(corpus[k]) is int and corpus[k] == count for k, count in totals.items()),
                f"historical totals drift: {original}")
        expected_paths = {}
        lines = {}
        for name, length in zip(names, lengths, strict=True):
            member = files[name]
            require(member.keys() == {"rows", "fileSha256", "rowsSha256"},
                    f"unexpected row ledger fields: {original}/{name}")
            file_sha, rows_sha = member["fileSha256"], member["rowsSha256"]
            key = f"{original}/{name}"
            require(type(member["rows"]) is int and member["rows"] == length and 1 <= length <= 81
                    and all(type(value) is str and HEX.fullmatch(value) for value in (file_sha, rows_sha))
                    and source["traces"].get(key) == file_sha, f"ledger join failed: {key}")
            used.add(key)
            expected_paths[str(directory / name)] = length
            lines[name] = f"{logical}\t{name}\t{length}\t{file_sha}\t{rows_sha}\n"
        measured = batch["inventory"][original]
        require(all(type(count) is int for count in measured.values()) and measured == expected_paths
                and sum(lengths) == total, f"historical batch join failed: {original}")
        for key in ("fileSha256", "rowsSha256"):
            require(corpus[key] == digest(canonical({name: files[name][key] for name in names})),
                    f"historical aggregate drift: {original}/{key}")
        dispatch.extend(lines[name] for name in names)
        lexical.extend(lines[name] for name in sorted(names))
    require(source["traces"].keys() == used, "unjoined historical artifacts")
    approved = verify_bytes(inputs["imcust182.tsv"], PINS["imcust182.tsv"], "imcust182.tsv")
    require("".join(lexical).encode("ascii") == approved, "reconstruction differs from approved lexical vector")
    return "".join(dispatch).encode("ascii")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    parser.add_argument("ledgers", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    raw = reconstruct(args.model.read_bytes(), {name: (args.ledgers / name).read_bytes() for name in PINS})
    with args.output.open("xb") as output:
        output.write(raw)
    print(digest(raw), args.output)


if __name__ == "__main__":
    main()
