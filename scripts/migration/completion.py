#!/usr/bin/env python3
"""Finish the Odin migration in rounds: plan, slices, merge, checks, and plan again.

Each round runs the workflow noko-completion-plan, then noko-completion-slice for
every planned slice in its own copy of the checkout, merges what was accepted and
runs the checks again. Only a plan that its gate accepts as complete ends the loop.
All state is under .raven/completion. A stopped run continues where it was.
"""
import argparse
import concurrent.futures
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
WORK = ROOT / ".raven/completion"
COPIES = Path(os.environ.get("NOKO_SLICES", Path.home() / ".builds/noko-slices"))
LOCK = threading.Lock()


def say(text):
    with LOCK:
        line = f"{time.strftime('%m-%d %H:%M:%S')} {text}"
        print(line, flush=True)
        with open(WORK / "progress.log", "a") as out:
            out.write(line + "\n")


def git(*args, cwd=ROOT, check=True):
    done = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True)
    if check and done.returncode:
        raise RuntimeError(f"git {' '.join(args)}: {done.stderr.strip()}")
    return done.stdout.strip() if check else done


def load(path, default=None):
    return json.loads(path.read_text()) if path.is_file() else default


def save(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    part = path.with_name(path.name + ".part")
    part.write_text(json.dumps(value, indent=1, ensure_ascii=False) + "\n")
    part.replace(path)


def riela(workflow, cwd, log, attempts=3):
    """Run a workflow, and resume its session after a failure of the infrastructure."""
    session = load(log.with_suffix(".session.json"), {}).get("id")
    for attempt in range(attempts):
        cancelled = None
        if session:
            listing = subprocess.run(["riela", "session", "list", "--scope", "project", "--output", "json"],
                                     cwd=cwd, capture_output=True, text=True, check=True)
            cancelled = next((row["currentStepId"] for row in json.loads(listing.stdout)
                              if row["sessionId"] == session and row["status"] == "cancelled"), None)
        if cancelled:
            command = ["riela", "session", "rerun", session, cancelled,
                       "--scope", "project", "--output", "jsonl"]
            session = None
        elif session:
            command = ["riela", "session", "resume", session, "--retry-failed-step", "--output", "jsonl"]
        else:
            command = ["riela", "workflow", "run", workflow, "--scope", "project", "--max-steps", "80",
                       "--output", "jsonl"]
        log.parent.mkdir(parents=True, exist_ok=True)
        with open(log, "a") as out:
            process = subprocess.Popen(command, cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                       stderr=out, text=True)
            for line in process.stdout:
                out.write(line)
                out.flush()
                found = re.search(r'"(?:sessionId|workflowExecutionId)"\s*:\s*"([^"]+)"', line)
                if found and not session:
                    session = found.group(1)
                    save(log.with_suffix(".session.json"), {"id": session, "cwd": str(cwd)})
            status = process.wait()
        if status == 0:
            return True
        say(f"{workflow} in {cwd.name}: attempt {attempt + 1} ended with status {status}, see {log}")
        time.sleep(60 * (attempt + 1))
    return False


def detach_build_links(target):
    """Discard copied output links so each build prepares its own directories."""
    for package in (target, *(target / "vendor").iterdir()):
        if package.is_symlink() or not package.is_dir():
            continue
        for name in (".raven", "_apalache-out"):
            link = package / name
            if link.is_symlink():
                link.unlink()


def copy_checkout(name):
    """An independent copy with submodules. Its Raven output links must not point here."""
    target = COPIES / name
    if (target / ".raven/completion/slice.json").is_file():
        return target
    if target.exists():
        shutil.rmtree(target)
    COPIES.mkdir(parents=True, exist_ok=True)
    with LOCK:
        flags = "-cR" if ROOT.stat().st_dev == COPIES.stat().st_dev else "-R"
        subprocess.run(["cp", flags, str(ROOT), str(target)], check=True)
    detach_build_links(target)
    shutil.rmtree(target / ".riela/sessions", ignore_errors=True)
    git("checkout", "-q", "-B", f"slice/{name}", cwd=target)
    for command in (["mise", "trust"], ["mise", "run", "build:cli"]):
        subprocess.run(command, cwd=target, check=True, capture_output=True)
    if (target / ".raven").resolve() == (ROOT / ".raven").resolve():
        raise RuntimeError(f"{target} shares the Raven output of the main checkout")
    return target


def run_slice(piece, number):
    name = f"r{number}-{piece['id']}"
    result = WORK / f"round-{number}/{piece['id']}.json"
    if (done := load(result)) is not None:
        return done
    say(f"slice {piece['id']} starts")
    target = copy_checkout(name)
    work = target / ".raven/completion"
    if not (work / "slice.json").is_file():
        save(work / "slice.json", dict(piece, base=git("rev-parse", "HEAD", cwd=target)))
    finished = riela("noko-completion-slice", target, WORK / f"round-{number}/{piece['id']}.jsonl")
    accepted = load(work / "accepted.json", {})
    outcome = {"id": piece["id"], "accepted": bool(finished and accepted.get("accepted")),
               "commit": accepted.get("commit") or git("rev-parse", "HEAD", cwd=target),
               "stillFailing": accepted.get("stillFailing", []), "checkout": str(target),
               "checks": str(work / "checks.json"), "review": str(work / "implementation-review.json"),
               "log": str(WORK / f"round-{number}/{piece['id']}.jsonl")}
    # Keep the work reachable here, also when it was not accepted.
    git("fetch", "-q", str(target), f"+{outcome['commit']}:refs/noko-slices/{name}")
    outcome["ref"] = f"refs/noko-slices/{name}"
    if outcome["accepted"]:
        with LOCK:
            outcome["merged"] = merge(piece, outcome["ref"])
    save(result, outcome)
    say(f"slice {piece['id']}: accepted={outcome['accepted']} merged={outcome.get('merged', False)}")
    return outcome


def merge(piece, ref):
    if git("status", "--porcelain"):
        raise RuntimeError("the main checkout has local changes")
    done = git("merge", "--no-ff", "-m", f"Merge {piece['id']}: {piece['title']}", ref, check=False)
    if done.returncode:
        git("merge", "--abort", check=False)
        return False
    subprocess.run(["git", "submodule", "update", "--init", "--recursive"], cwd=ROOT, check=True,
                   capture_output=True)
    return True


def run_round(plan, number, width):
    """Start a slice when its dependencies ended. One that needs a failed slice waits for the next plan."""
    waiting, running, ended = {p["id"]: p for p in plan["slices"]}, {}, {}
    with concurrent.futures.ThreadPoolExecutor(width) as threads:
        while waiting or running:
            for name, piece in list(waiting.items()):
                needs = piece.get("dependsOn") or []
                if any(n in ended and not ended[n].get("merged") for n in needs):
                    ended[name] = {"id": name, "accepted": False, "skipped": "a dependency was not merged"}
                    del waiting[name]
                elif all(n in ended for n in needs) and len(running) < width:
                    running[threads.submit(run_slice, piece, number)] = name
                    del waiting[name]
            if not running:
                continue
            done, _ = concurrent.futures.wait(running, return_when=concurrent.futures.FIRST_COMPLETED)
            for future in done:
                name = running.pop(future)
                try:
                    ended[name] = future.result()
                except Exception as error:  # one broken slice must not lose the others
                    say(f"slice {name} broke: {error!r}")
                    ended[name] = {"id": name, "accepted": False, "error": repr(error)}
    return list(ended.values())


def run_checks(report, names):
    subprocess.run(["mise", "exec", "--", "python", "-B", "scripts/migration/run_checks.py", "--jobs", "4",
                    "--report", str(report), *names], cwd=ROOT, stdin=subprocess.DEVNULL)
    result = load(report)
    if not result or not result["finished"]:
        raise RuntimeError(f"the checks did not finish, see {report}")
    return result


def check_round(state, plan, number):
    """Failed and touched checks first. The complete suite only when nothing known fails."""
    folder = WORK / f"round-{number}"
    known = set(state.get("knownFailures", []))
    for piece in plan["slices"]:
        known |= set(piece.get("checks") or []) | set(piece.get("newChecks") or [])
    table = subprocess.run(["mise", "exec", "--", "python", "-B", "-c",
                            "import sys; sys.path.insert(0, 'scripts/migration'); import run_checks;"
                            "print(' '.join(run_checks.tasks()))"], cwd=ROOT, check=True, capture_output=True,
                           text=True).stdout.split()
    head = git("rev-parse", "HEAD")
    partial = load(folder / "checks.json")
    if not partial or not partial["finished"] or partial["commit"] != head:
        say(f"round {number}: {len(known)} known checks run")
        partial = run_checks(folder / "checks.json", sorted(known & set(table)))
    state.update(checks=str(folder / "checks.json"), knownFailures=partial["failed"])
    if not partial["failed"]:
        say(f"round {number}: the complete suite runs")
        suite = run_checks(folder / "suite.json", ["--all"])
        state.update(suite=suite, suiteReport=str(folder / "suite.json"), knownFailures=suite["failed"])
    say(f"round {number}: {len(state['knownFailures'])} checks fail")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--width", type=int, default=3, help="slices at the same time")
    parser.add_argument("--rounds", type=int, default=12)
    args = parser.parse_args()
    WORK.mkdir(parents=True, exist_ok=True)
    path = WORK / "state.json"
    state = load(path, {"round": 1, "history": []})
    while state["round"] <= args.rounds:
        number = state["round"]
        folder = WORK / f"round-{number}"
        plan = load(folder / "plan.json")
        if plan is None:
            state["commit"] = git("rev-parse", "HEAD")
            save(path, state)
            say(f"round {number}: planning at {state['commit'][:12]}")
            if not riela("noko-completion-plan", ROOT, folder / "plan.jsonl"):
                say("the planning workflow failed")
                return 1
            if load(WORK / "plan-errors.json") != []:
                say("the plan was not accepted by its gate")
                return 1
            plan = load(WORK / "plan.json")
            save(folder / "plan.json", plan)
        if plan["complete"]:
            say("complete: " + plan["summary"])
            return 0
        say(f"round {number}: {', '.join(p['id'] for p in plan['slices'])}")
        outcomes = run_round(plan, number, args.width)
        check_round(state, plan, number)
        state["history"].append({"round": number, "summary": plan["summary"], "slices": outcomes,
                                 "gaps": plan.get("gaps", []), "failed": state["knownFailures"]})
        state["round"] = number + 1
        save(path, state)
    say("the round limit is reached")
    return 1


if __name__ == "__main__":
    sys.exit(main())
