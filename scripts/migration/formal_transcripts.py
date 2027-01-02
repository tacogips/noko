"""Read-only compatibility for the previous single-name verdict parser.

This edge covers local records with equal inputs. Always validate the current
verdict against the original bytes. Never edit an attempt, promote a failed
index or translate a timeout, adverse verdict or interrupted run.
"""
from pathlib import Path
import sys

import formal_evidence as evidence

OLD_DRIVER = "2e1d00eb5ab76a5a92fa828e01d04b06a5beb582700bbc664d7e36f19d7ccda7"
CURRENT_DRIVER = "d079d6929af0cb878fb16436017d59003aa992e69f6d3949cfa83e980bc975cd"


def prior_inputs(inputs):
    drivers = dict(inputs.get("drivers", {}))
    if inputs.get("version") != 3 or drivers.get("formal.py") != CURRENT_DRIVER:
        return None
    if drivers.pop("formal_transcripts.py", None) != evidence.digest(Path(__file__)):
        return None
    argv = inputs.get("argv")
    if (isinstance(argv, list) and len(argv) == 3 and argv[:2] == ["lean", "--run"]
            and isinstance(argv[2], str)
            and argv[2].endswith("/odin/connectors/googledocs/proofs/Upload.lean")):
        # Neither historic driver admitted this producer.
        return None
    tools = inputs.get("tools")
    if (inputs.get("cwd") == "." or isinstance(tools, dict) and isinstance(tools.get("raven"), str)
            or any(name in inputs for name in ("place", "home", "environmentSha256", "generated"))
            or isinstance(argv, list) and any(isinstance(arg, str) and arg.endswith(".lean") for arg in argv)):
        return None
    drivers["formal.py"] = OLD_DRIVER
    return dict(inputs, drivers=drivers)


def previous_pass(folder, inputs, traces, separate, lookup, expected):
    previous = prior_inputs(inputs)
    if not previous:
        return None
    key = evidence.key(previous)
    row = lookup(folder, folder / (key + ".json"), key, previous, traces, separate)
    if not row:
        return None
    log = Path(row["streams"]["stdout"]["path"])
    if expected and not expected(log):
        return None
    print(f"reused verified input {key}: {log}", file=sys.stderr)
    return row


def review_combined(folder, history, inputs, argv, expected):
    """Reparse a successful Veil process whose combined verdict was rejected.

    Require an independently recorded search receipt AND the complete original
    immutable attempt. Leave the historical failure untouched. The new record
    identifies the current parser, old inputs and hashes of all reviewed bytes.
    """
    previous = prior_inputs(inputs)
    if (not previous or history.get("state") != "complete" or history.get("exit") != 0
            or argv[1:3] != ["quint", "verify"] or "--invariants" not in argv):
        return None
    key = evidence.key(previous)
    try:
        log = Path(history["log"])
        attempt = log.parent
        source = attempt / "result.json"
        if (attempt.parent != folder or attempt.resolve() != attempt or log.name != "output.log"
                or not attempt.name.startswith(key[:12] + ".") or not evidence.regular(source)):
            return None
        record = evidence.describe(source)
        row = evidence.read(source)
        if (row["key"] != key or row["inputs"] != previous or row["argv"] != argv
                or row["result"] != "unexpected verdict" or row["exit"] != 1 or row["processExit"] != 0
                or row["cleanup"] != "complete" or row["products"] != []
                or any(row[name] != history[name] for name in ("started", "streams", "retry"))
                or row["streams"] != {"stdout": evidence.describe(log)}
                or not expected(log) or not evidence.intact(record, attempt)):
            return None
        receipt = dict(verdict="verified from combined transcript", source=record,
                       inputs=inputs, key=evidence.key(inputs), streams=row["streams"])
        path = folder / ("review-" + evidence.key(receipt) + ".json")
        if not path.exists():
            evidence.write(path, receipt)
        if not evidence.regular(path) or evidence.read(path) != receipt:
            return None
        return dict(receipt, exit=0)
    except (KeyError, TypeError, ValueError, OSError):
        return None
