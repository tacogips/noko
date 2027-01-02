#!/usr/bin/env python3
"""Finish the Odin migration in rounds: plan, slices, merge, checks, and plan again.

Each round runs the workflow noko-completion-plan, then noko-completion-slice for
every planned slice in its own copy of the checkout, merges what was accepted and
runs the complete suite only on a nominated final candidate. Only a plan that its gate accepts as complete ends the loop.
All state is under .raven/completion. A stopped run continues where it was.
"""
import argparse
import concurrent.futures
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time

import run_workflow as rw

ROOT = Path(__file__).resolve().parents[2]
WORK = ROOT / ".raven/completion"
COPIES = Path(os.environ.get("NOKO_SLICES", Path.home() / ".builds/noko-slices"))
LOCK = threading.Lock()
ROOT_MUTATION = threading.Lock()


def say(text):
    with LOCK:
        line = f"{time.strftime('%m-%d %H:%M:%S')} {text}"
        print(line, flush=True)
        with open(WORK / "progress.log", "a") as out:
            out.write(line + "\n")


def git(*args, cwd=None, check=True):
    done = subprocess.run(["git", *args], cwd=ROOT if cwd is None else cwd, capture_output=True, text=True,
                          env=dict(os.environ, GIT_OPTIONAL_LOCKS="0"))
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
    # A slice may contain an older copy of the ignored project workflows.
    # Check it against the coordinator's current policy before any Riela call.
    policy = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-workflow-roles.py"))
    policy["check_completion"](workflow, cwd / ".riela/workflows")
    binding = {"cwd": str(cwd), "workflow": workflow, "models": policy["COMPLETION"][workflow]}
    saved = load(log.with_suffix(".session.json"), {})
    session = saved.get("id")
    if session and any(saved.get(k) != v for k, v in binding.items()):
        raise RuntimeError(f"{log}: session predates the current role policy, preserve it and start a fresh session")
    env = os.environ.copy()
    if cwd != ROOT and rw.raven_setup(ROOT) is not None:
        # copy_checkout already validated the reservation, branch and marker.
        trust = env.get("MISE_TRUSTED_CONFIG_PATHS")
        manifest = str(cwd / "mise.toml")
        env["MISE_TRUSTED_CONFIG_PATHS"] = os.pathsep.join([trust, manifest]) if trust else manifest
    for attempt in range(attempts):
        cancelled = None
        if session:
            listing = subprocess.run(["riela", "session", "list", "--scope", "project", "--output", "json"],
                                     cwd=cwd, env=env, capture_output=True, text=True, check=True)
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
            process = subprocess.Popen(command, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                       stdout=subprocess.PIPE, stderr=out, text=True)
            for line in process.stdout:
                out.write(line)
                out.flush()
                found = re.search(r'"(?:sessionId|workflowExecutionId)"\s*:\s*"([^"]+)"', line)
                if found and not session:
                    session = found.group(1)
                    save(log.with_suffix(".session.json"), {"id": session, **binding})
            status = process.wait()
        if status == 0:
            return True
        say(f"{workflow} in {cwd.name}: attempt {attempt + 1} ended with status {status}, see {log}")
        time.sleep(60 * (attempt + 1))
    return False


@contextmanager
def root_mutation():
    """Serialize the copy interval with coordinator writes to this repository."""
    with ROOT_MUTATION:
        git_dir = Path(git("rev-parse", "--absolute-git-dir")).resolve(strict=True)
        # Keep this inode for waiters that already opened it.
        fd = os.open(git_dir / "noko-completion.lock",
                     os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        with os.fdopen(fd, "ab") as lock:
            info = os.fstat(lock.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise RuntimeError("completion lock must be a private regular file")
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield


def entry(path):
    try:
        return path.lstat()
    except FileNotFoundError:
        return None


def physical_dir(path):
    info = entry(path)
    return info is not None and stat.S_ISDIR(info.st_mode)


def contains(parent, path):
    """Also compare directory identities, for paths on case-insensitive volumes."""
    info = entry(parent)
    return path.is_relative_to(parent) or (info is not None and any(
        (other := entry(ancestor)) is not None and os.path.samestat(info, other)
        for ancestor in (path, *path.parents)
    ))


def overlaps(first, second):
    return contains(first, second) or contains(second, first)


def output_slots(target):
    vendor = target / "vendor"
    packages = (package for package in vendor.iterdir() if physical_dir(package)) if physical_dir(vendor) else ()
    for package in (target, *packages):
        for name in (".raven", "_apalache-out"):
            yield package / name


def detach_build_links(target):
    """Discard copied output links so each build prepares its own directories."""
    for link in output_slots(target):
        if link.is_symlink():
            link.unlink()


def strip_session_data(staged):
    detach_build_links(staged)
    setup = rw.raven_setup(staged)
    if setup is not None:
        for slot in output_slots(staged):
            if physical_dir(slot):
                shutil.rmtree(slot)
            elif entry(slot) is not None:
                raise RuntimeError(f"unsafe copied output: {slot}")
    bin_dir = staged / "bin"
    if setup is not None and entry(bin_dir) is not None:
        with setup["directory"](bin_dir) as fd:
            for name in setup["output_entries"](fd, receipt=True):
                os.unlink(name, dir_fd=fd)
    for parent, child in ((".raven", "completion"), (".riela", "sessions")):
        folder = staged / parent
        if physical_dir(folder):
            path = folder / child
            if physical_dir(path):
                shutil.rmtree(path)
            elif entry(path) is not None:
                path.unlink()


def source_outputs():
    return [ROOT.resolve(), *(path.resolve() for path in output_slots(ROOT))]


def isolated_output(target, configured=None):
    for name in ("vendor", ".riela"):
        path = target / name
        if entry(path) is not None and not physical_dir(path):
            raise RuntimeError(f"{path} must be a physical directory")
    protected = source_outputs()
    for path in output_slots(target):
        if entry(path) is None:
            continue
        resolved = path.resolve(strict=True)
        if (not resolved.is_dir() or contains(resolved, target)
                or (path.is_symlink() and contains(target, resolved))
                or any(overlaps(resolved, source) for source in protected)):
            raise RuntimeError(f"{path} is not an isolated output directory")
        if path.is_symlink() and path.parent == target:
            if configured is None:
                configured = configured_output(target)
            expected = configured if path.name == ".raven" else configured / "_apalache-out"
            if not expected.is_dir() or not expected.samefile(resolved):
                raise RuntimeError(f"{path} does not point to this checkout's output at {expected}")
    completion = target / ".raven/completion"
    if entry(completion) is not None and not physical_dir(completion):
        raise RuntimeError(f"{completion} must be a physical directory")
    return completion / "slice.json"


def independent_git(target):
    local = target / ".git"
    if (not physical_dir(local)
            or Path(git("rev-parse", "--show-toplevel", cwd=target)).resolve() != target
            or Path(git("rev-parse", "--absolute-git-dir", cwd=target)).resolve() != local
            or Path(git("rev-parse", "--path-format=absolute", "--git-common-dir", cwd=target)).resolve() != local):
        raise RuntimeError(f"{target} is not an independent Git checkout")


def require_clean(checkout, head):
    def require_stable_head():
        if git("rev-parse", "HEAD", cwd=checkout) != head:
            raise RuntimeError(f"{checkout} is stale: expected HEAD {head}")
        updates = ["index.lock", "HEAD.lock", "packed-refs.lock", "config.lock", "shallow.lock",
                   "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD",
                   "rebase-apply", "rebase-merge", "sequencer", "BISECT_START"]
        ref = git("symbolic-ref", "-q", "HEAD", cwd=checkout, check=False)
        if ref.returncode == 0:
            updates.append(ref.stdout.strip() + ".lock")
        elif ref.returncode != 1:
            raise RuntimeError(f"{checkout}: {ref.stderr.strip()}")
        options = [arg for update in updates for arg in ("--git-path", update)]
        paths = git("rev-parse", "--path-format=absolute", *options, cwd=checkout)
        for path in map(Path, paths.splitlines()):
            if entry(path) is not None:
                raise RuntimeError(f"{checkout} has a Git update in progress: {path}")

    require_stable_head()
    status = git("status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none", cwd=checkout)
    require_stable_head()
    if status:
        raise RuntimeError(f"{checkout} has local changes:\n{status}")


def require_branch(target, branch):
    ref = git("symbolic-ref", "--quiet", "HEAD", cwd=target, check=False)
    if ref.returncode or ref.stdout.strip() != f"refs/heads/{branch}":
        raise RuntimeError(f"{target} must be on {branch}")


def snapshot_ownership(target, output):
    checkout_info = target.stat()
    output_info = output.stat()
    return {"checkout": str(target), "checkoutIdentity": [checkout_info.st_dev, checkout_info.st_ino],
            "output": str(output), "outputIdentity": [output_info.st_dev, output_info.st_ino]}


def resume_checkout(target, branch, piece):
    independent_git(target)
    require_branch(target, branch)
    ownership = None
    if rw.raven_setup(ROOT) is not None:
        configured = configured_output(target)
        for name, expected in ((".raven", configured), ("_apalache-out", configured / "_apalache-out")):
            slot = target / name
            if not slot.is_symlink() or not physical_dir(expected) or not slot.samefile(expected):
                raise RuntimeError(f"{slot} does not point to this checkout's output at {expected}")
        ownership = snapshot_ownership(target, configured)
        marker = isolated_output(target, configured)
    else:
        marker = isolated_output(target)
    info = entry(marker)
    if info is None or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise RuntimeError(f"{target} has no regular slice marker")
    try:
        saved = json.loads(marker.read_text())
        base = saved.get("base") if isinstance(saved, dict) else None
        if not isinstance(base, str) or piece.get("base", base) != base:
            raise ValueError("marker does not match the assigned base")
        expected = dict(piece, base=base)
        if ownership is not None:
            expected["snapshot"] = ownership
        if saved != expected:
            raise ValueError("marker does not match the planned slice and its checkout")
        if (not re.fullmatch(r"[0-9a-f]{40}(?:[0-9a-f]{24})?", base)
                or git("rev-parse", "--verify", f"{base}^{{commit}}") != base
                or git("merge-base", "--is-ancestor", base, "HEAD", cwd=target, check=False).returncode):
            raise ValueError("marker base must be a full source commit and an ancestor of HEAD")
    except (ValueError, OSError, RuntimeError) as error:
        raise RuntimeError(f"{marker}: {error}") from error
    return target


def publish_marker(marker, value):
    marker.parent.mkdir(parents=True, exist_ok=True)
    out = tempfile.NamedTemporaryFile(mode="w", dir=marker.parent, prefix=".slice-", delete=False)
    pending = Path(out.name)
    try:
        with out:
            out.write(json.dumps(value, indent=1, ensure_ascii=False) + "\n")
        os.link(pending, marker)
    finally:
        pending.unlink()


def configured_output(target):
    try:
        path = rw.raven_path(rw.raven_executable(ROOT), target, "builds", "path")
    except (ValueError, OSError) as exc:
        raise RuntimeError(str(exc)) from exc
    if path.resolve() != path or (entry(path) is not None and not physical_dir(path)):
        raise RuntimeError(f"{path} is not a physical build destination")
    return path.resolve()


def check_build_destination(target):
    # builds:prepare can attach an existing output directory. Refuse old
    # completion state before setup can make it visible in the reservation.
    path = configured_output(target)
    if (overlaps(path, target) or any(overlaps(path, source) for source in source_outputs())
            or entry(path) is not None):
        raise RuntimeError(f"{path} is occupied or overlaps a checkout's output")
    return path


def copy_checkout(name, piece):
    """Prepare a validated snapshot or return an existing slice unchanged."""
    if not name or Path(name).name != name or name in (".", ".."):
        raise RuntimeError(f"invalid slice checkout name: {name!r}")
    target = COPIES.resolve() / name
    if any(overlaps(source, target) for source in source_outputs()):
        raise RuntimeError(f"{target} overlaps the main checkout or its outputs")
    branch = f"slice/{name}"
    reservation = None

    def require_reservation():
        current = entry(target)
        if current is None or not os.path.samestat(reservation, current):
            raise RuntimeError("slice reservation was replaced")

    try:
        with root_mutation():
            existing = entry(target)
            if existing is not None:
                if not stat.S_ISDIR(existing.st_mode):
                    raise RuntimeError(f"{target} must be a physical directory")
                return resume_checkout(target, branch, piece)
            target.parent.mkdir(parents=True, exist_ok=True)
            target.mkdir()
            reservation = target.lstat()
            staged = Path(tempfile.mkdtemp(prefix=".snapshot-", dir=target))
            flags = "-cR" if sys.platform == "darwin" and ROOT.stat().st_dev == staged.stat().st_dev else "-R"
            contents = f"{ROOT}/" if sys.platform == "darwin" else f"{ROOT}/."
            head = git("rev-parse", "HEAD")
            require_clean(ROOT, head)
            subprocess.run(["cp", flags, contents, str(staged)], check=True)
            require_clean(ROOT, head)
            require_reservation()
            independent_git(staged)
            require_clean(staged, head)
            strip_session_data(staged)
            for path in staged.iterdir():
                dest = target / path.name
                if entry(dest) is not None:
                    raise RuntimeError(f"copy would replace {dest}")
                path.rename(dest)
            staged.rmdir()
            isolated_output(target)
            require_clean(target, head)
            # A contender may inspect the reservation as soon as the lock is released.
            require_reservation()
            git("checkout", "-q", "-B", branch, head, cwd=target)

        require_reservation()
        configured = check_build_destination(target)
        require_reservation()
        setup = rw.raven_setup(target)
        if setup is None:
            for command in (["mise", "trust"], ["mise", "run", "build:cli"]):
                subprocess.run(command, cwd=target, check=True, capture_output=True)
        else:
            exe = setup["bootstrap"](target)
            if setup["placement"](exe, target, prepare=True) != configured:
                raise RuntimeError("target Raven placement changed during snapshot setup")

        with root_mutation():
            require_reservation()
            independent_git(target)
            require_branch(target, branch)
            marker = isolated_output(target, configured)
            if entry(marker) is not None:
                raise RuntimeError(f"unexpected marker at {marker}")
            require_clean(target, head)
            require_clean(ROOT, head)
            if setup is not None and (configured_output(target) != configured
                                      or not (target / ".raven").samefile(configured)):
                raise RuntimeError("target Raven placement changed before publishing the marker")
            value = dict(piece, base=head)
            if setup is not None:
                value["snapshot"] = snapshot_ownership(target, configured)
            publish_marker(marker, value)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        if reservation is not None:
            raise RuntimeError(f"snapshot preparation failed at {target}: {error}") from error
        raise
    return target


def run_slice(piece, number):
    name = f"r{number}-{piece['id']}"
    result = WORK / f"round-{number}/{piece['id']}.json"
    if (done := load(result)) is not None:
        return done
    say(f"slice {piece['id']} starts")
    target = copy_checkout(name, piece)
    work = target / ".raven/completion"
    finished = riela("noko-completion-slice", target, WORK / f"round-{number}/{piece['id']}.jsonl")
    accepted = load(work / "accepted.json", {})
    outcome = {"id": piece["id"], "accepted": bool(finished and accepted.get("accepted")),
               "commit": accepted.get("commit") or git("rev-parse", "HEAD", cwd=target),
               "stillFailing": accepted.get("stillFailing", []), "checkout": str(target),
               "checks": str(work / "checks.json"), "review": str(work / "implementation-review.json"),
               "log": str(WORK / f"round-{number}/{piece['id']}.jsonl")}
    fetch_slice(piece, name, target, outcome)
    save(result, outcome)
    say(f"slice {piece['id']}: accepted={outcome['accepted']} merged={outcome.get('merged', False)}")
    return outcome


def fetch_slice(piece, name, target, outcome):
    with root_mutation():
        # Keep the work reachable here, also when it was not accepted.
        ref = f"refs/noko-slices/{name}"
        git("fetch", "-q", str(target), f"+{outcome['commit']}:{ref}")
        outcome["ref"] = ref
        if outcome["accepted"]:
            outcome["merged"] = merge_locked(piece, ref)


def merge_locked(piece, ref):
    require_clean(ROOT, git("rev-parse", "HEAD"))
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


def validate_report(report, head, full, expected, status, missing=()):
    """Accept finished failures only if the report can explain the process exit."""
    if (not isinstance(report, dict) or report.get("finished") is not True
            or report.get("all") is not full or report.get("dirty") is not False
            or report.get("commit") != head or type(report.get("runnerExit")) is not int
            or report["runnerExit"] != status or status < 0):
        raise ValueError("invalid completion, revision, phase or runner exit")
    results = report.get("results")
    if not isinstance(results, dict) or not set(expected) <= results.keys():
        raise ValueError("missing expected results")
    failed = []
    explained = False
    for name, row in results.items():
        if not isinstance(row, dict):
            raise ValueError(f"invalid result for {name}")
        outcome, code = row.get("outcome"), row.get("exit")
        if outcome == "not run":
            valid = code is None
        else:
            valid = (name not in missing and outcome in ("passed", "failed", "timed out")
                     and type(code) is int and (code == 0) == (outcome == "passed"))
        if not valid:
            raise ValueError(f"invalid outcome or exit for {name}")
        if outcome != "passed":
            failed.append(name)
            explained |= outcome != "not run" or name in missing
    if report.get("failed") != sorted(failed):
        raise ValueError("failed list disagrees with results")
    if bool(status) != bool(failed) or failed and not explained:
        raise ValueError("results do not explain the process exit")


def check_round(state, plan, number):
    """Run known checks and, on success, the remaining suite in one attempt."""
    folder = WORK / f"round-{number}"
    head = git("rev-parse", "HEAD")
    if git("status", "--porcelain"):
        raise RuntimeError("integration checks require a clean checkout")
    planned = sorted({name for piece in plan["slices"] for key in ("checks", "newChecks")
                      for name in piece.get(key) or []})
    discovery = subprocess.run(
        ["mise", "exec", "--", "python", "-B", "-c",
         "import sys,json; sys.path.insert(0, 'scripts/migration'); import run_checks;"
         "print(json.dumps(run_checks.round_graph(run_checks.tasks(), *json.loads(sys.argv[1]))))",
         json.dumps([planned, state.get("knownFailures", [])])],
        cwd=ROOT, check=True, capture_output=True, text=True,
    )
    graph = json.loads(discovery.stdout)
    folder.mkdir(parents=True, exist_ok=True)
    path = Path(tempfile.mkdtemp(prefix="integration.", dir=folder)) / "report.json"
    say(f"round {number}: {len(graph['known'])} known check roots, {len(graph['missing'])} missing")
    command = ["mise", "exec", "--", "python", "-B", "scripts/migration/run_checks.py", "--jobs", "2",
               "--integration", head, "--report", str(path)]
    for name in graph["missing"]:
        command += ["--missing", name]
    done = subprocess.run([*command, *graph["known"]], cwd=ROOT, stdin=subprocess.DEVNULL)
    try:
        terminal = load(path)
        if not isinstance(terminal, dict):
            raise ValueError("no terminal report")
        full = terminal.get("all")
        if full is True:
            if graph["missing"]:
                raise ValueError("full run with missing current requirements")
            partial = terminal.get("known")
            validate_report(partial, head, False, graph["partial"], 0)
            validate_report(terminal, head, True, graph["full"], done.returncode)
            if any(terminal["results"].get(name) != row for name, row in partial["results"].items()):
                raise ValueError("full results disagree with the known snapshot")
        else:
            partial = terminal
            if done.returncode == 0 or "known" in terminal:
                raise ValueError("integration stopped at a successful known phase")
            validate_report(partial, head, False, graph["partial"], done.returncode, graph["missing"])
        if git("rev-parse", "HEAD") != head or git("status", "--porcelain"):
            raise ValueError("integration checkout changed")
    except (OSError, ValueError, RuntimeError) as error:
        raise RuntimeError(f"integration evidence rejected (exit {done.returncode}), see {path}: {error}") from error

    partial_path = folder / "checks.json"
    save(partial_path, partial)
    if full:
        suite_path = folder / "suite.json"
        suite = {key: value for key, value in terminal.items() if key != "known"}
        save(suite_path, suite)
        state.update(suite=suite, suiteReport=str(suite_path))
    else:
        state.pop("suite", None)
        state.pop("suiteReport", None)
    state.update(checks=str(partial_path), knownFailures=terminal["failed"])
    say(f"round {number}: {len(state['knownFailures'])} checks fail")


def final_candidate(state, number):
    """Run the full dependency graph once, then only the test body."""
    import run_checks as checks
    head = git("rev-parse", "HEAD")
    if git("status", "--porcelain"):
        raise RuntimeError("final candidate must be clean")
    if state.get("finalAttempt") == head:
        raise RuntimeError("final candidate already tested, inspect its evidence")
    import formal
    formal.ensure_ready(ROOT / ".raven/raven")
    table = checks.tasks()
    covered = set(sum(checks.closure(table, checks.complete(table)), []))
    missing = set(checks.needs(table, "test")) - covered
    if missing:
        raise RuntimeError(f"uncovered test dependencies: {sorted(missing)}")
    state["finalAttempt"] = head
    state.pop("testBody", None)
    save(WORK / "state.json", state)
    check_round(state, {"slices": []}, number)
    if state.get("knownFailures") or not state.get("suite"):
        return
    log = WORK / f"round-{number}" / "test-body.log"
    root = subprocess.check_output([sys.executable, "-B", "scripts/odin_paths.py"], cwd=ROOT, text=True).strip()
    with checks.pool.Control() as control, checks.checkout_owner(control), checks.take_slot(control), \
            tempfile.TemporaryDirectory(dir=root, prefix="run.") as tmp, log.open("wb") as out:
        if git("rev-parse", "HEAD") != head or git("status", "--porcelain"):
            raise RuntimeError("candidate changed before final test body")
        base = dict(os.environ, MISE_JOBS="1", LEAN_NUM_THREADS="1", NOKO_CHECK_IN_SLOT="1",
                    NOKO_CHECK_SLOTS=str(checks.slot_directory().resolve()))
        for key, xdg, default in (("DATA", "XDG_DATA_HOME", ".local/share"),
                                  ("CACHE", "XDG_CACHE_HOME", ".cache"),
                                  ("STATE", "XDG_STATE_HOME", ".local/state")):
            base.setdefault(f"MISE_{key}_DIR", str(Path(base.get(xdg) or Path.home() / default) / "mise"))
        base.setdefault("ODIN_BUILD_ROOT", str(Path.home() / ".builds/odin"))
        env = checks.private_environment(tmp, base)
        code = subprocess.call(["mise", "run", "--jobs", "1", "--skip-deps", "test"],
                               env=env, cwd=ROOT, stdout=out, stderr=subprocess.STDOUT)
        if git("rev-parse", "HEAD") != head or git("status", "--porcelain"):
            raise RuntimeError("candidate changed during final test body")
    state["testBody"] = dict(commit=head, exit=code, log=str(log))
    if code:
        state["knownFailures"] = ["final test body"]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--width", type=int, default=3, help="slices at the same time")
    parser.add_argument("--rounds", type=int, default=12)
    args = parser.parse_args()
    from run_checks import checkout_owner, pool

    with pool.Control() as control, checkout_owner(control):
        setup = rw.raven_setup(ROOT)
        exe = rw.raven_executable(ROOT, bootstrap=True)
        if setup is not None:
            home = setup["placement"](exe, ROOT, prepare=True, local=True)
            if WORK.parent.resolve(strict=True) != home:
                raise RuntimeError("completion directory is outside the validated Raven output")
        if entry(WORK) is not None and not physical_dir(WORK):
            raise RuntimeError(f"{WORK} must be a physical directory")
        if physical_dir(WORK):
            for path in WORK.rglob("*"):
                info = path.lstat()
                if not (stat.S_ISDIR(info.st_mode) or (stat.S_ISREG(info.st_mode) and info.st_nlink == 1)):
                    raise RuntimeError(f"unsafe completion state: {path}")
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
        if plan.get("readyForFinal") is True:
            if plan.get("commit") != git("rev-parse", "HEAD") or plan["slices"]:
                raise RuntimeError("expected a current final candidate without open slices")
            outcomes = []
            final_candidate(state, number)
        else:
            outcomes = run_round(plan, number, args.width)
            state["knownFailures"] = sorted(set(state.get("knownFailures", [])) |
                    {name for row in outcomes for name in row.get("stillFailing", [])})
            say("scoped checks recorded, full suite deferred to final candidate")
        state["history"].append({"round": number, "summary": plan["summary"], "slices": outcomes,
                                 "gaps": plan.get("gaps", []), "failed": state["knownFailures"]})
        state["round"] = number + 1
        save(path, state)
    say("the round limit is reached")
    return 1


if __name__ == "__main__":
    sys.exit(main())
