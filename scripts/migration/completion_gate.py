#!/usr/bin/env python3
"""Command steps of the noko-completion workflows. Never trusts a claim of an agent."""
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
WORK = ROOT / ".raven/completion"
sys.path.insert(0, str(Path(__file__).resolve().parent))


def git(*args, check=True):
    return subprocess.run(["git", *args], cwd=ROOT, check=check, capture_output=True, text=True).stdout.strip()


def read(name, default=None):
    path = WORK / name
    return json.loads(path.read_text()) if path.is_file() else default


def write(name, value):
    WORK.mkdir(parents=True, exist_ok=True)
    (WORK / name).write_text(json.dumps(value, indent=1, ensure_ascii=False) + "\n")


def message(envelope):
    """Payload of the step that led here."""
    metadata = envelope["input"]["_rielaInput"]
    messages = metadata.get("messages") or []
    return (messages[-1].get("payload") or {}) if messages else {}


def commit(text):
    git("add", "-A")
    if git("status", "--porcelain"):
        subprocess.run(["git", "commit", "-q", "-m", text], cwd=ROOT, check=True, stdout=sys.stderr)
    if git("status", "--porcelain"):
        raise SystemExit("the tree is not clean after the commit")
    return git("rev-parse", "HEAD")


def seal(_):
    piece = read("slice.json")
    design = ROOT / piece["design"]
    if not design.is_file():
        raise SystemExit(f"missing design {piece['design']}")
    return {"commit": commit(f"Design {piece['id']}: {piece['title']}")}


def verify(envelope):
    from run_checks import tasks
    piece, claims = read("slice.json"), message(envelope).get("outOfScope")
    if claims is None:  # accept sent the work back
        claims = (read("checks.json") or {}).get("outOfScope", [])
    head = commit(f"{piece['title']}")
    table = tasks()
    names = list(dict.fromkeys(piece["checks"] + piece.get("newChecks", [])))
    missing = [name for name in names if name not in table]
    report = WORK / "checks-run.json"
    report.unlink(missing_ok=True)
    present = [name for name in names if name in table]
    if present:
        subprocess.run([sys.executable, "-B", str(ROOT / "scripts/migration/run_checks.py"), "--report", str(report),
                        *present], cwd=ROOT, stdin=subprocess.DEVNULL, stdout=sys.stderr, stderr=sys.stderr)
    result = json.loads(report.read_text()) if report.is_file() else {"finished": False, "failed": present, "results": {}}
    failed = result["failed"] + missing
    claimed = {c.get("check") for c in claims if isinstance(c, dict)}
    changed_by_checks = git("status", "--porcelain")
    passed = result["finished"] and not failed and not changed_by_checks
    reviewable = result["finished"] and not missing and not changed_by_checks and set(failed) <= claimed
    write("checks.json", {"commit": head, "base": piece["base"], "passed": passed, "failed": failed,
                          "missingTasks": missing, "outOfScope": claims, "changedByChecks": changed_by_checks,
                          "results": result["results"]})
    return {"passed": passed, "reviewable": reviewable, "failed": failed, "commit": head,
            "report": ".raven/completion/checks.json"}


def accept(_):
    checks = read("checks.json")
    same = git("rev-parse", "HEAD") == checks["commit"] and not git("status", "--porcelain")
    accepted = same and set(checks["failed"]) <= {c["check"] for c in checks["outOfScope"] if "check" in c}
    result = {"accepted": accepted, "commit": checks["commit"], "stillFailing": checks["failed"]}
    if not same:
        result["reason"] = "the tree changed after the checks"
    write("accepted.json", result)
    return result


def plan_errors(plan, state, table):
    errors = []
    head = git("rev-parse", "HEAD")
    if plan.get("commit") != head:
        errors.append("commit is not HEAD")
    dirty = git("status", "--porcelain")
    if dirty:
        errors.append("tracked files were edited: " + dirty[:500])
    slices = plan.get("slices") or []
    if plan.get("readyForFinal") is True:
        if plan.get("complete") is not False or slices or plan.get("gaps"):
            errors.append("a final candidate has no pending work and is not yet complete")
        if state.get("finalAttempt") == head:
            errors.append("this candidate already has a final test attempt")
        return errors
    if plan.get("complete") is True:
        body = state.get("testBody") or {}
        if (body.get("commit") != head or type(body.get("exit")) is not int or body["exit"] != 0
                or not Path(body.get("log", "")).is_file()):
            errors.append("no successful final test body for HEAD")
        from run_checks import closure, complete, passed, result_keys
        suite = state.get("suite")
        if slices:
            errors.append("a complete plan has no slices")
        if (not isinstance(suite, dict) or suite.get("commit") != head
                or suite.get("all") is not True or suite.get("finished") is not True):
            errors.append("no finished run of the complete suite exists for HEAD")
        else:
            expected = result_keys(*closure(table, complete(table)))
            results = suite.get("results")
            status = suite.get("runnerExit")
            if (suite.get("dirty") is not False or suite.get("failed") != [] or type(status) is not int
                    or status != 0 or not isinstance(results, dict) or not expected <= results.keys()
                    or not all(passed(row) for row in results.values())):
                errors.append(f"the complete suite did not pass: {suite.get('failed')}")
        if len(plan.get("evidence") or {}) < 5:
            errors.append("evidence for the five points is missing")
        return errors
    if not slices:
        errors.append("an incomplete plan needs slices")
    if len(slices) > 8:
        errors.append("more than eight slices")
    known = set()
    for piece in slices:
        name = piece.get("id", "")
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]{2,60}", name) or name in known:
            errors.append(f"bad or repeated id {name!r}")
        known.add(name)
        for key in ("title", "design", "instructions", "scope", "checks"):
            if not piece.get(key) and not (key == "checks" and piece.get("newChecks")):
                errors.append(f"{name}: {key} is missing")
        if not str(piece.get("design", "")).startswith("docs/migration/"):
            errors.append(f"{name}: the design belongs under docs/migration")
        unknown = [c for c in piece.get("checks") or [] if c not in table]
        if unknown:
            errors.append(f"{name}: unknown tasks {unknown}")
    seen = set()
    for piece in slices:  # listed in an order that satisfies dependsOn
        if not set(piece.get("dependsOn") or []) <= seen:
            errors.append(f"{piece.get('id')}: list its dependencies before it")
        seen.add(piece.get("id"))
    return errors


def plan(_):
    from run_checks import tasks
    try:
        errors = plan_errors(read("plan.json", {}), read("state.json", {}), tasks())
    except (ValueError, TypeError, AttributeError, KeyError) as error:
        errors = [f"plan.json cannot be read: {error!r}"]
    write("plan-errors.json", errors)
    return {"passed": not errors, "errors": errors}


if __name__ == "__main__":
    action = {"seal": seal, "verify": verify, "accept": accept, "plan": plan}[sys.argv[1]]
    print(json.dumps(action(json.load(sys.stdin))))
