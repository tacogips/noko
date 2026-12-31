"""Compare the planned and completed social dispatch against its fixed matrix."""
import csv
import hashlib
import json
from pathlib import Path
import sys


HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
sys.path.insert(0, str(HERE.parents[2] / "scripts"))
import check_modes  # noqa: E402
from native_tests import Rejected, clean, exact  # noqa: E402

BASE = ["-debug", "-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
        "-custom-attribute:raven_checked,raven_wrap"]
UNITS = ["-build-mode:test", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
         "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_LOG_STATE_CHANGES=true"]


def rows(path):
    with path.open(newline="") as stream:
        return list(csv.reader(stream, delimiter="\t"))


def require(actual, expected, description):
    if actual != expected:
        raise ValueError(f"{description} differs from the social matrix")


def expected(matrix, modes, requested):
    if modes != check_modes.select(["none", "speed"]):
        raise ValueError("invalid social mode matrix")
    if len(set(requested)) != len(requested) or not set(requested) <= matrix.keys():
        raise ValueError("invalid social diagnostic selection")
    cases, dispatch, selections, recipes = [], [], [], {}
    for case, entry in matrix.items():
        if requested and case not in requested:
            continue
        cases.append(case)
        if "names" in entry:
            for mode in modes:
                label = f"{case}-{mode}"
                names = entry["names"]
                dispatch.append([case, label])
                selections.append([label, str(len(names)), ",".join(names)])
                if "source" in entry:
                    recipes[label] = ["build", entry["source"], f"-o:{mode}", *BASE, *UNITS, *entry["flags"]]
        else:
            dispatch.append([case, case])
            if "driver" in entry:
                recipes[entry["driver"]] = ["build", entry["source"], f"-o:{modes[-1]}", *BASE, *entry["flags"]]
    return cases, dispatch, selections, recipes


def check_plan(evidence, cases, dispatch, selections, recipes):
    require((evidence / "planned-cases").read_text().splitlines(), cases, "case order")
    require(rows(evidence / "dispatch.tsv"), dispatch, "command dispatch")
    require(rows(evidence / "planned-selections.tsv"), selections, "named test selections")
    path = evidence / "build-plan.json"
    plan = json.loads(path.read_text()) if path.exists() else {"labels": {}, "builds": {}}
    require({label: plan["builds"][key]["recipe"] for label, key in plan["labels"].items()},
            recipes, "build recipes")


def check_complete(evidence, cases, dispatch, selections):
    require(rows(evidence / "cases.tsv"), [["case", "exit"], *[[case, "0"] for case in cases]], "case receipts")
    require(rows(evidence / "selections.tsv"), selections, "executed selections")
    plan = json.loads((evidence / "build-plan.json").read_text())
    producers = {entry["producer"] + "-build" for entry in plan["builds"].values()}
    header, *commands = rows(evidence / "commands.tsv")
    require(header, ["command", "exit", "log"], "command receipt header")
    require([label for label, _, _ in commands if label not in producers],
            [label for _, label in dispatch], "ordered command receipts")
    require(sorted(label for label, _, _ in commands if label in producers), sorted(producers), "producer receipts")
    named = {label: names.split(",") for label, _, names in selections}
    for label, status, path in commands:
        log = evidence / "logs" / f"{label}.log"
        output = log.read_text(errors="replace")
        if status != "0" or Path(path) != log or not output.endswith("\nExit status: 0\n"):
            raise ValueError(f"incomplete or failed receipt: {label}")
        if label in named:
            verify = clean if label.startswith("instagram-tls-") else exact
            try:
                verify(named[label], 0, output)
            except Rejected as error:
                raise ValueError(f"invalid named test receipt: {label}") from error
        if label == "x-reader-probe" and output.splitlines().count("X reader TLS assertions completed.") != 1:
            raise ValueError("missing strict X reader completion")


def main(argv):
    action, directory, mode_list, *requested = argv
    evidence = Path(directory)
    matrix = json.loads((HERE / "matrix.json").read_text())
    for name, digest in matrix["sha256"].items():
        if hashlib.sha256(Path(name).read_bytes()).hexdigest() != digest:
            raise ValueError(f"social control input differs: {name}")
    cases, dispatch, selections, recipes = expected(matrix["cases"], mode_list.split(), requested)
    check_plan(evidence, cases, dispatch, selections, recipes)
    if action == "complete":
        check_complete(evidence, cases, dispatch, selections)
    elif action != "plan":
        raise ValueError("unknown social coverage operation")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (KeyError, OSError, ValueError) as error:
        print(f"Social coverage: {error}", file=sys.stderr)
        sys.exit(1)
