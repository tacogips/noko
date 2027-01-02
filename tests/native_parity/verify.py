"""Independent verification of one output directory against the contract."""
from collections import Counter
import json

from contract import CONTRACT, MODES

FIELDS = {"case", "backend", "mode", "passed", "actions", "expected", "observed", "exitCode"}


class EvidenceError(Exception):
    pass


def require(condition, what):
    if not condition:
        raise EvidenceError(what)


def unique_keys(pairs):
    keys = [key for key, _ in pairs]
    require(len(set(keys)) == len(keys), "duplicate JSON key")
    return dict(pairs)


def check_record(record, case, mode, log):
    """One record: identity, pass state, every action outcome and its log line."""
    require(isinstance(record, dict) and set(record) == FIELDS, f"{case}: wrong fields")
    require(case in CONTRACT, f"{case}: unsupported case")
    backend, actions = CONTRACT[case]
    require(record["case"] == case, f"{case}: mislabeled")
    require(record["backend"] == backend, f"{case}: wrong backend")
    require(mode in MODES and record["mode"] == mode, f"{case}: wrong mode")
    require(record["passed"] is True, f"{case}: not passed")
    require(type(record["exitCode"]) is int and record["exitCode"] == 0, f"{case}: nonzero exit")
    require(record["actions"] == [name for name, _ in actions], f"{case}: missing, extra or reordered actions")
    expected, observed = record["expected"], record["observed"]
    require(isinstance(expected, list) and isinstance(observed, list)
            and len(expected) == len(observed) == len(actions), f"{case}: incomplete outcomes")
    require(bool(log.strip()), f"{case}: empty log")
    lines = log.splitlines()
    for (name, code), want, got in zip(actions, expected, observed):
        require(isinstance(want, dict) and isinstance(got, dict) and len(got) > 1, f"{case}: {name}: empty outcome")
        require(type(got.get("code")) is type(code) and got["code"] == code, f"{case}: {name}: wrong outcome code")
        require(json.dumps(want, sort_keys=True) == json.dumps(got, sort_keys=True), f"{case}: {name}: mismatch")
        require(lines.count(f"action {name}: ok") >= 1, f"{case}: {name}: not logged")


def verify(folder, cases, mode):
    """The directory holds exactly one real record and log per requested case."""
    require(len(cases) > 0 and len(set(cases)) == len(cases), "empty or duplicate selection")
    names = sorted(path.name for path in folder.iterdir())
    require(names == sorted(case + suffix for case in cases for suffix in (".json", ".log")),
            f"missing or excess results: {names}")
    records = []
    for case in cases:
        try:
            record = json.loads((folder / f"{case}.json").read_text(), object_pairs_hook=unique_keys)
        except ValueError as error:
            raise EvidenceError(f"{case}: unreadable record: {error}")
        records.append((case, record))
    # Multiplicities are compared before any record is indexed by its case.
    require(Counter(record.get("case") if isinstance(record, dict) else None for _, record in records)
            == Counter(cases), "recorded cases differ from the selection")
    for case, record in records:
        check_record(record, case, mode, (folder / f"{case}.log").read_text())
