"""Offline authorization, installation validation and verdicts for Apalache."""

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat

from local_quint_native import control_states, itf_value, json_unique, sha, supervise

JDK_PIN = "temurin-21.0.13.1+2.0.LTS"
FALLBACK_LIMITS = {
    "quint-induction-step": (
        600, "Step took 293 s alone and 498 s under load. Allow startup and load margin."),
    "quint-induction-control": (
        300, "Weak control took 225 s under load. Allow startup and load margin."),
}


def authorization(case, row, entry):
    """Bind a coordinator's authorization to one complete native attempt."""
    selection = dict(suite=case.suite, step=case.step, invariant=case.invariant, init=case.init,
                     action=case.action, depth=case.depth, expect=case.expect,
                     source=case.logical_source, original=case.inputs()["original"],
                     model=sha(case.staged.source))
    if any(entry.get(key) != value for key, value in selection.items()):
        raise ValueError("fallback authorization is for a different bounded case")
    if (row.get("result") != "no verdict" or row.get("accepted") or row.get("launch_error")
            or row.get("cancelled") or row.get("cleanup") != "complete"
            or not (row.get("exit") == 3 or row.get("timeout") is True)):
        raise ValueError("fallback requires a genuine native no verdict")
    key = row.get("key")
    log_hash = row.get("logHash")
    log = Path(row.get("logPath") or "")
    if (not key or not log_hash or (entry.get("native_key"), entry.get("native_log_sha256")) != (key, log_hash)
            or not log.is_absolute() or not log.is_file() or sha(log) != log_hash):
        raise ValueError("fallback requires the linked complete native log and key")
    if case.suite == "search-index" and case.step in FALLBACK_LIMITS:
        if case.depth != 1 or case.init != "anywhere":
            raise ValueError("extended fallback requires the reviewed depth-one anywhere case")
        seconds, reason = FALLBACK_LIMITS[case.step]
        if (entry.get("seconds"), entry.get("reason")) != (seconds, reason):
            raise ValueError("extended fallback requires the reviewed limit and reason")
    else:
        seconds = 180
        reason = entry.get("reason")
        if entry.get("seconds") != seconds or not isinstance(reason, str) or not reason.strip():
            raise ValueError("ordinary fallback requires 180 seconds and a nonblank reason")
    return seconds, reason, {"key": key, "logHash": log_hash}


def tree_digest(root):
    """Hash an offline installation by relative path, bytes, mode and links."""
    root = Path(root).resolve(strict=True)
    if not root.is_dir():
        raise ValueError(f"expected tool directory: {root}")
    manifest = []
    for path in sorted(root.rglob("*")):
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            target = os.readlink(path)
            if Path(target).is_absolute() or not path.resolve(strict=True).is_relative_to(root):
                raise ValueError(f"escaping installation link: {path}")
            value = ["link", target]
        elif stat.S_ISDIR(mode):
            value = ["directory"]
        elif stat.S_ISREG(mode):
            value = ["file", sha(path)]
        else:
            raise ValueError(f"unsupported installation entry: {path}")
        manifest.append([str(path.relative_to(root)), stat.S_IMODE(mode), value])
    if not any(item[2][0] == "file" for item in manifest):
        raise ValueError(f"empty installation: {root}")
    return hashlib.sha256(json.dumps(manifest, separators=(",", ":")).encode()).hexdigest()


def installation(entry, env):
    def resolve(name):
        value = Path(env.get(name) or "")
        if not value.is_absolute():
            raise ValueError(f"{name} must name an absolute offline installation")
        return value.resolve(strict=True)

    dist = resolve("NOKO_APALACHE_DIST")
    jdk = resolve("NOKO_FALLBACK_JDK")
    identities = entry.get("installation", {})
    if (not dist.name.startswith("apalache-dist-") or identities.get("distribution") != dist.name
            or identities.get("jdk") != JDK_PIN):
        raise ValueError("fallback installation pins do not match")
    if identities.get("distribution_sha256") != tree_digest(dist) or identities.get("jdk_sha256") != tree_digest(jdk):
        raise ValueError("fallback installation digests do not match")
    java = jdk / "bin/java"
    release = jdk / "release"
    if (not java.is_file() or not os.access(java, os.X_OK) or not release.is_file()
            or not re.search(r'^JAVA_VERSION="21\.0\.13(?:\.1)?"$', release.read_text(), re.M)):
        raise ValueError("fallback JDK is incomplete or has the wrong release")
    return dist, jdk, identities


def stage_environment(cwd, dist, jdk, identities, env):
    home = cwd / "home"
    quint_home = home / ".quint"
    home.mkdir(mode=0o700)
    quint_home.mkdir(mode=0o700)
    dest = quint_home / dist.name
    if tree_digest(dist) != identities["distribution_sha256"] or tree_digest(jdk) != identities["jdk_sha256"]:
        raise ValueError("fallback source installation changed before staging")
    shutil.copytree(dist, dest, symlinks=True)
    if tree_digest(dest) != identities["distribution_sha256"]:
        raise ValueError("staged Apalache distribution is incomplete")
    tmp = cwd / "tmp"
    tmp.mkdir(mode=0o700)
    env = dict(env, HOME=str(home), QUINT_HOME=str(quint_home), JAVA_HOME=str(jdk),
               PATH=str(jdk / "bin") + os.pathsep + env.get("PATH", ""),
               TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp),
               XDG_CONFIG_HOME=str(home / ".config"), XDG_DATA_HOME=str(home / ".local/share"),
               XDG_STATE_HOME=str(home / ".local/state"), XDG_CACHE_HOME=str(home / ".cache"),
               LC_ALL="en_US.UTF-8", LANG="en_US.UTF-8",
               JAVA_TOOL_OPTIONS="-Duser.language=en -Duser.country=US")
    if shutil.which("java", path=env["PATH"]) != str(jdk / "bin/java"):
        raise ValueError("Java does not resolve to the verified executable")
    return env


def supervised_java(argv, cwd, stdout, stderr, seconds, env):
    result = supervise(argv, cwd, stdout, stderr, seconds, env)
    try:
        if result["cleanup"] == "complete":
            shutil.rmtree(cwd / "home")
            shutil.rmtree(cwd / "tmp")
    except OSError as error:
        result["cleanup"] = f"fallback scratch cleanup failed: {error}"
    return result


def validate_fallback_trace(target, case):
    trace = json_unique(target.read_text())
    states = trace["states"]
    if len(trace.get("vars", ())) != len(case.variables) or set(trace["vars"]) != set(case.variables):
        raise ValueError("unexpected Java control variable schema")
    control_states([itf_value(state) for state in states], case.variables)
    return len(states) - 1


def judge(case, execution, cwd):
    from local_quint import BIND_CONFLICT, EXISTING_SERVER, INFRASTRUCTURE, classify

    code = execution["exit"]
    log = Path(execution["stdout"]).read_text() + "\n" + Path(execution["stderr"]).read_text()
    apalache = cwd / "_apalache-out"
    ran = apalache.is_dir() and not apalache.is_symlink() and any(apalache.iterdir())
    clean = execution["cleanup"] == "complete" and not execution.get("cancelled")
    if clean:
        result = classify(log, code, case.invariant, case.expect, int(case.endpoint.rsplit(":", 1)[1]),
                          ran, execution["timeout"], execution["launch_error"])
    else:
        result = dict(accepted=False, bind_conflict=False, reason="fallback cleanup or cancellation failure")
    if result["bind_conflict"] and any(
            EXISTING_SERVER.search(line) or (INFRASTRUCTURE.search(line) and not BIND_CONFLICT.search(line))
            for line in log.splitlines()):
        result = dict(accepted=False, bind_conflict=False, reason="ambiguous Java launch failure")
    artifacts = {}
    depth = None
    if result["accepted"] and case.expect == "reachable":
        positions = re.findall(r"(?m)^\[State ([0-9]+)\]", log)
        depth = len(positions) - 1
        if positions != [str(i) for i in range(len(positions))] or not 0 <= depth <= case.depth:
            result = dict(accepted=False, bind_conflict=False, reason="out-of-bound or unordered Java witness")
        elif case.artifact:
            target = cwd / case.artifact.name
            try:
                if validate_fallback_trace(target, case) != depth:
                    raise ValueError("Java witness and control trace have different depths")
                artifacts[target.name] = str(target)
            except (KeyError, OSError, TypeError, ValueError) as error:
                result = dict(accepted=False, bind_conflict=False, reason=str(error))
    status = ("passed" if result["accepted"] else "bind conflict" if result["bind_conflict"] else
              "no verdict" if clean and execution["timeout"] else "failed")
    return dict(result=status, accepted=result["accepted"], verdict=result["reason"],
                engine="apalache", seed=None, state_count=None, witness_depth=depth, artifacts=artifacts)
