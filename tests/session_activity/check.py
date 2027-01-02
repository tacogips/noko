#!/usr/bin/env python3
"""Acceptance for the session health and progress reports.

    .raven/raven builds run -- python -B tests/session_activity/check.py BINARY [BINARY ...]

Each BINARY is a freshly built `noko`. Stores are synthetic and private under
RAVEN_RUN_DIR. The monitored run uses the local synthetic provider of the run
progress checks, so the backend event times come from the real observation
path. Loopback requests go to the real one-shot host. The process, store and
socket helpers are those of the session views acceptance. Stdlib only.
"""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("views_check", ROOT / "tests" / "graphql_session_views" / "check.py")
views = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(views)
check, cli, tree, parse, token = views.check, views.cli, views.tree, views.parse, views.token

HEALTH_QUERY = "query($id: String!) { sessionHealth(sessionId: $id) }"
PROGRESS_QUERY = (
    "{ sessionProgress { code view { sessionId revision terminal status engine { engineRevision attempts receipts "
    "allowanceUsed allowanceLeft } latestBackendEventAgeMs parentSessionId workflowId previousStatus failureKind "
    "currentStep currentStage newExecutionCount effectiveStepBudget gateVisitCounts activeBackend createdAt updatedAt } } }"
)
UNAVAILABLE = [
    "parentSessionId", "workflowId", "previousStatus", "failureKind", "currentStep", "currentStage",
    "newExecutionCount", "effectiveStepBudget", "gateVisitCounts", "activeBackend", "createdAt", "updatedAt",
]
KEYS = ["sessionId", "revision", "terminal", "status", "engine", "latestBackendEventAgeMs", *UNAVAILABLE]
SERVE_USAGE = "usage: noko workflow serve --session-activity N --store ROOT --once --allow health|progress\n"
# Plain and timed wire lengths of single and paired entries.
PLAIN_BYTES, TIMED_BYTES = 332, 344
PAIR_PLAIN_BYTES, PAIR_TIMED_BYTES = 572, 584
PAIR_HEADER_BYTES, COMMIT_BYTES = 12, 32
# The last byte of the committed time precedes the entry commitment. A pair holds
# the whole timed entry after its header.
TIME_OFFSETS = {
    TIMED_BYTES: TIMED_BYTES - COMMIT_BYTES - 1,
    PAIR_TIMED_BYTES: PAIR_HEADER_BYTES + TIMED_BYTES - COMMIT_BYTES - 1,
}
SLACK_MS = 5


def now_ms():
    return time.time_ns() // 1_000_000


def activity_of(age):
    if age is None:
        return "unknown"
    if age <= 30000:
        return "active"
    return "quiet" if age <= 180000 else "stalled-suspect"


def usage_of(verb):
    if verb == "health":
        return "usage: noko session health N --store ROOT [--output json|text]\n"
    return f"usage: noko graphql|gql {verb} N --store ROOT [--output json|text]\n"


COMMANDS = {
    "health": ["session", "health"],
    "session-health": ["graphql", "session-health"],
    "session-progress": ["graphql", "session-progress"],
}


def grammar(binary, fx):
    store = fx.store("grammar-untouched")
    for verb, head in COMMANDS.items():
        for flag in ("--help", "-h"):
            code, out, err = cli(binary, [*head, flag])
            check((code, out, err) == (0, usage_of(verb), ""), f"{verb} {flag}: {code} {out!r} {err!r}")
        bad = [
            [], ["9"], ["9", "--store"], ["0", "--store", store], ["09", "--store", store], ["+9", "--store", store],
            ["-9", "--store", store], ["18446744073709551616", "--store", store], ["owner-a", "--store", store],
            ["9", "--store", "relative"], ["9", "--store", store, "--output", "yaml"],
            ["9", "--store", store, "--include-children"], ["9", "--store", store, "--store", store],
        ]
        for tail in bad:
            code, out, err = cli(binary, [*head, *tail])
            check((code, out, err) == (2, "", "INVALID_SESSION_ID\n" + usage_of(verb)), f"{verb} {tail}: {code} {out!r} {err!r}")
    code, out, err = cli(binary, ["workflow", "serve", "--session-activity", "--help"])
    check((code, out, err) == (0, SERVE_USAGE, ""), f"serve help: {code} {out!r} {err!r}")
    for bad in (["9"], ["9", "--store", store, "--once"], ["9", "--store", store, "--once", "--allow", "family"],
                ["09", "--store", store, "--once", "--allow", "health"],
                ["9", "--store", store, "--once", "--allow", "health", "--allow", "progress"]):
        code, out, err = cli(binary, ["workflow", "serve", "--session-activity", *bad])
        check((code, out, err) == (2, "", SERVE_USAGE), f"serve {bad}: {code} {out!r} {err!r}")
    check(list(store.iterdir()) == [], "invalid operands touched the store")


def report(binary, head, store, run_id, *extra):
    before = tree(store)
    code, out, err = cli(binary, [*head, run_id, "--store", store, *extra])
    check(tree(store) == before, f"{head}: the store changed")
    return code, out, err


def check_progress(view, store_status, window, what):
    check(list(view) == KEYS, f"{what}: keys {list(view)}")
    check(view["sessionId"] == store_status["sessionId"] and view["revision"] == store_status["revision"], f"{what}: id or revision")
    cause = store_status["terminal"]["cause"] if store_status.get("terminal") else None
    check(view["terminal"] == cause and view["status"] == cause, f"{what}: terminal {view['terminal']} {cause}")
    check(all(view[k] is None for k in UNAVAILABLE), f"{what}: an unavailable key has a value")
    age = view["latestBackendEventAgeMs"]
    low, high = window
    check(isinstance(age, int) and low <= age <= high, f"{what}: age {age} outside [{low}, {high}]")


def parity(binary, fx, store, run_id, started, ended):
    status = views.expected_status(binary, store, run_id)

    def window(sample_start):
        return max(0, sample_start - ended - SLACK_MS), now_ms() - started + SLACK_MS

    # The committed evidence holds real receipt times beside unchanged entries.
    sizes = sorted({p.stat().st_size for p in (store / ("h-%016x" % run_id)).glob("e-*")})
    wire = {PLAIN_BYTES, TIMED_BYTES, PAIR_PLAIN_BYTES, PAIR_TIMED_BYTES}
    check(bool(set(sizes) & set(TIME_OFFSETS)) and set(sizes) <= wire, f"evidence sizes {sizes}")

    progress_views = []
    healths = []
    for head in (["session", "health"], ["graphql", "session-health"], ["gql", "session-health"]):
        start = now_ms()
        code, out, err = report(binary, head, store, run_id)
        check(code == 0 and err == "" and out.endswith("\n") and out.count("\n") == 1, f"{head}: {code} {out!r} {err!r}")
        if code != 0:
            continue
        health = json.loads(out)
        check(list(health) == ["sessionId", "backendActivity", "progress"], f"{head}: keys {list(health)}")
        check(health["sessionId"] == str(run_id), f"{head}: id")
        check_progress(health["progress"], status, window(start), str(head))
        check(health["backendActivity"] == activity_of(health["progress"]["latestBackendEventAgeMs"]), f"{head}: activity")
        healths.append(health)
    for head in (["graphql", "session-progress"], ["gql", "session-progress"]):
        start = now_ms()
        code, out, err = report(binary, head, store, run_id)
        check(code == 0 and err == "", f"{head}: {code} {err!r}")
        if code != 0:
            continue
        view = json.loads(out)
        check_progress(view, status, window(start), str(head))
        progress_views.append(view)

    for head in (["session", "health"], ["graphql", "session-health"], ["gql", "session-progress"]):
        code, out, err = report(binary, head, store, run_id, "--output", "text")
        check(code == 0 and err == "", f"{head} text: {code} {err!r}")
        pairs = dict(line.split(": ", 1) for line in out.splitlines())
        prefix = "" if head[1] == "session-progress" else "progress."
        check(pairs.get(prefix + "sessionId") == str(run_id) and pairs.get(prefix + "createdAt") == "null", f"{head} text: {out}")

    def stable(view):
        return {k: v for k, v in view.items() if k != "latestBackendEventAgeMs"}

    objects = [h["progress"] for h in healths] + progress_views
    check(len(objects) == 5 and all(stable(o) == stable(objects[0]) for o in objects), "health and progress objects differ")
    engine = objects[0]["engine"] if objects else None
    check(bool(engine) and list(engine) == ["engineRevision", "attempts", "receipts", "allowanceUsed", "allowanceLeft"],
          f"engine: {engine}")
    return (stable(objects[0]) if objects else {}), window


def serve(binary, store, run_id, grant, send):
    tail = ["workflow", "serve", "--session-activity", str(run_id), "--store", str(store), "--once", "--allow", grant]
    host = views.Host(binary, store, run_id, grant, token(), tail=tail)
    if not check(host.port is not None, f"no announced URL for {store.name}/{grant}: {host.line!r}"):
        host.finish(5)
        return None, None, None
    before = tree(store)
    reply = send(host)
    code, _, _ = host.finish()
    check(tree(store) == before, f"{store.name}/{grant}: the store changed")
    try:
        socket.create_connection(("127.0.0.1", host.port), timeout=2).close()
        check(False, f"{store.name}/{grant}: a second connection was accepted")
    except OSError:
        pass
    views.LEAKS.append((host.token, (reply or b"").decode("utf-8", "replace")))
    status, body = parse(reply)
    return status, body, code


def health_post(run_id, document=HEALTH_QUERY, **kwargs):
    body = json.dumps({"query": document, "variables": {"id": str(run_id)}})
    return lambda host: host.post(body=body, **kwargs)


def error_code(body):
    try:
        return json.loads(body)["errors"][0]["extensions"]["code"]
    except (ValueError, KeyError, IndexError, TypeError):
        return None


def loopback(binary, store, run_id, expected, window):
    def stable(view):
        return {k: v for k, v in view.items() if k != "latestBackendEventAgeMs"}

    literal = 'query { h: sessionHealth(sessionId: "%d") }' % run_id
    for name, send, key in (("variables", health_post(run_id), "sessionHealth"),
                            ("literal alias", lambda h: h.post(literal), "h")):
        start = now_ms()
        status, body, code = serve(binary, store, run_id, "health", send)
        check(status == 200 and code == 0 and "errors" not in json.loads(body or "{}"), f"loopback health {name}: {body}")
        if status != 200:
            continue
        health = json.loads(body)["data"][key]
        check(stable(health["progress"]) == expected, f"loopback health {name}: differs from the commands")
        low, high = window(start)
        age = health["progress"]["latestBackendEventAgeMs"]
        check(isinstance(age, int) and low <= age <= high, f"loopback health {name}: age {age}")
    status, body, code = serve(binary, store, run_id, "progress", lambda h: h.post(PROGRESS_QUERY))
    check(status == 200 and code == 0, f"loopback progress: {body}")
    if status == 200:
        envelope = json.loads(body)["data"]["sessionProgress"]
        check(envelope["code"] == "OK" and stable(envelope["view"]) == expected, f"loopback progress: {envelope}")


def denials(binary, store, run_id):
    foreign = []
    for requested in (run_id + 1, "owner-a", "0%d" % run_id, ""):
        status, body, code = serve(binary, store, run_id, "health", health_post(requested))
        check(error_code(body) == "FORBIDDEN" and code in (0, 1), f"foreign id {requested!r}: {status} {body}")
        foreign.append(body)
    check(len(set(foreign)) == 1, "foreign, absent and malformed ids differ on the wire")
    cases = {
        "health grant, progress query": ("health", lambda h: h.post(PROGRESS_QUERY)),
        "progress grant, health query": ("progress", health_post(run_id)),
        "other field": ("health", lambda h: h.post("{ sessionFamily { code } }")),
        "mutation": ("progress", lambda h: h.post("mutation { sessionProgress { code } }")),
        "two aliases": ("health", health_post(run_id, "query($id: String!) { a: sessionHealth(sessionId: $id) b: sessionHealth(sessionId: $id) }")),
        "number literal": ("health", lambda h: h.post("{ sessionHealth(sessionId: %d) }" % run_id)),
        "progress argument": ("progress", lambda h: h.post('{ sessionProgress(sessionId: "%d") { code } }' % run_id)),
        "private field": ("progress", lambda h: h.post("{ sessionProgress { code view { digest } } }")),
        "skipped root": ("health", health_post(run_id, "query($id: String!) { sessionHealth(sessionId: $id) @skip(if: true) }")),
        "oversized document": ("progress", lambda h: h.post(PROGRESS_QUERY + " " * 8300)),
        "wrong bearer": ("health", health_post(run_id, token="0" * 64)),
        "missing bearer": ("health", health_post(run_id, auth=False)),
        "wrong host": ("health", lambda h: health_post(run_id, host="localhost:%d" % h.port)(h)),
        "duplicate host": ("health", lambda h: health_post(run_id, extra=["Host: 127.0.0.1:%d" % h.port])(h)),
    }
    for name, (grant, send) in cases.items():
        status, body, code = serve(binary, store, run_id, grant, send)
        check(body is not None and '"sessionId":"' not in body and str(store) not in body, f"{name}: data or path: {body}")
        check(status != 200 or "errors" in body or body == '{"data":{}}', f"{name}: HTTP 200 without errors: {body}")
        check(code in (0, 1), f"{name}: exit {code}")
        if name.endswith("bearer"):
            check(status == 401 and error_code(body) == "UNAUTHENTICATED", f"{name}: {status} {body}")


def refused(binary, store, run_id, category, wire_code, what, health_code="RESOLVER"):
    for head in COMMANDS.values():
        code, out, err = report(binary, head, store, run_id)
        check(code == 1 and out == "" and err.rstrip("\n") in category and err.count("\n") == 1,
              f"{what} {head}: {code} {out!r} {err!r}")
        check(str(store) not in err, f"{what}: the path leaked")
    alias_refused(binary, store, run_id, category, what)
    status, body, _ = serve(binary, store, run_id, "health", health_post(run_id))
    check(status == 200 and error_code(body) == health_code and json.loads(body)["data"] is None, f"{what} health: {body}")
    status, body, _ = serve(binary, store, run_id, "progress", lambda h: h.post(PROGRESS_QUERY))
    envelope = (json.loads(body).get("data") or {}).get("sessionProgress") if status == 200 else None
    check(bool(envelope) and envelope["code"] in wire_code and envelope["view"] is None, f"{what} progress: {body}")


def refusals(binary, fx, singleton, sid, monitored, mid):
    def copy(name, source):
        target = fx.dir / name
        shutil.copytree(source, target, symlinks=True)
        return target

    def host(store):
        return store / ("h-%016x" % mid)

    def categories(codes):
        return {f"SESSION_STORE_ERROR {c}" for c in codes}

    refused(binary, singleton, sid, categories({"UNMONITORED"}), {"UNMONITORED"}, "ordinary run")
    refused(binary, monitored, 99, {"SESSION_NOT_FOUND"}, {"MISSING"}, "absent run", "SESSION_NOT_FOUND")

    store = copy("activity-manifest-missing", monitored)
    (host(store) / "monitor").unlink()
    refused(binary, store, mid, categories({"MISSING"}), {"MISSING"}, "missing manifest")

    store = copy("activity-manifest-short", monitored)
    manifest = host(store) / "monitor"
    os.truncate(manifest, manifest.stat().st_size - 1)
    alias_refused(binary, store, mid, categories({"CORRUPT"}), "short manifest")

    # A monitor manifest beside an ordinary run is a mixed layout.
    store = copy("activity-manifest-stray", singleton)
    shutil.copy(host(monitored) / "monitor", store / ("h-%016x" % sid) / "monitor")
    refused(binary, store, sid, categories({"MIXED"}), {"MIXED"}, "stray manifest")

    # Damage one entry of every timed form the run committed, each in its own copy.
    forms = sorted({p.stat().st_size for p in host(monitored).glob("e-*")} & set(TIME_OFFSETS))
    check(bool(forms), "no timed evidence to damage")
    for size in forms:
        store = copy(f"activity-evidence-flipped-{size}", monitored)
        entry = min(p for p in host(store).glob("e-*") if p.stat().st_size == size)
        data = bytearray(entry.read_bytes())
        data[TIME_OFFSETS[size]] ^= 1  # inside the committed time
        entry.write_bytes(bytes(data))
        codes = {"CORRUPT", "STALE", "MIXED"}
        refused(binary, store, mid, categories(codes), codes, f"damaged time suffix of {size} bytes")

    store = copy("activity-evidence-torn", monitored)
    entry = sorted(host(store).glob("e-*"))[-1]
    os.truncate(entry, entry.stat().st_size - 1)
    codes = {"CORRUPT", "STALE", "MIXED"}
    refused(binary, store, mid, categories(codes), codes, "torn entry")


def failed_output(binary, store, run_id):
    read_end, write_end = os.pipe()
    os.close(read_end)
    try:
        for head in COMMANDS.values():
            p = subprocess.run([str(binary), *head, str(run_id), "--store", str(store)], stdout=write_end,
                               stderr=subprocess.PIPE, env=views.ENV, cwd=views.RUN, timeout=30)
            check(p.returncode == 1, f"{head}: failed output exits {p.returncode}")
    finally:
        os.close(write_end)


def suite(binary):
    print(f"== {binary.parent.name}/{binary.name}", flush=True)
    fx = views.Fixtures(binary)
    grammar(binary, fx)
    singleton, sid = fx.singleton()
    started = now_ms()
    monitored, mid = fx.monitored()
    ended = now_ms()
    expected, window = parity(binary, fx, monitored, mid, started, ended)
    alias_reports(binary, monitored, mid, expected, window)
    loopback(binary, monitored, mid, expected, window)
    denials(binary, monitored, mid)
    refusals(binary, fx, singleton, sid, monitored, mid)
    failed_output(binary, monitored, mid)


def alias_heads():
    for prefix in ("graphql", "gql"):
        for verb in ("session-health", "session-progress"):
            yield prefix, verb


def alias_refused(binary, store, run_id, category, what):
    expected = {(1, "", detail + "\n") for detail in category}
    for head in alias_heads():
        for mode in ((), ("--output", "json"), ("--output", "text")):
            got = report(binary, head, store, run_id, *mode)
            check(got in expected, f"{what} {head} {mode}: {got!r}")


def dotted_lines(fields, prefix=""):
    lines = []
    for name, value in fields.items():
        key = prefix + name
        if isinstance(value, dict):
            lines.extend(dotted_lines(value, key + "."))
        else:
            lines.append(f"{key}: {'null' if value is None else value}\n")
    return lines


def alias_reports(binary, store, run_id, stable, window):
    status = views.expected_status(binary, store, run_id)
    if not check(bool(stable), "missing monitored progress baseline"):
        return
    age_key = "latestBackendEventAgeMs"
    for head in alias_heads():
        verb = head[1]
        health = verb == "session-health"
        for bad_id, extra in (("09", ()), (run_id, ("--output", "jsonl")),
                              (run_id, ("--include-children",))):
            got = report(binary, head, store, bad_id, *extra)
            check(got == (2, "", "INVALID_SESSION_ID\n" + usage_of(verb)), f"{head} {bad_id} {extra}: {got!r}")

        for mode in ("json", "text"):
            label = f"{head} {mode}"
            start = now_ms()
            code, out, err = report(binary, head, store, run_id, "--output", mode)
            bounds = window(start)
            if not check((code, err) == (0, ""), f"{label}: {code} {out!r} {err!r}"):
                continue
            try:
                if mode == "json":
                    decoded = json.loads(out)
                    age = (decoded["progress"] if health else decoded)[age_key]
                else:
                    key = ("progress." if health else "") + age_key + ": "
                    age = int(next(line[len(key):] for line in out.splitlines() if line.startswith(key)))
            except (ValueError, KeyError, TypeError, StopIteration):
                check(False, f"{label}: missing or malformed event age in {out!r}")
                continue
            if not check(type(age) is int, f"{label}: event age is not an integer: {age!r}"):
                continue

            progress = {key: age if key == age_key else stable[key] for key in KEYS}
            value = {"sessionId": str(run_id), "backendActivity": activity_of(age), "progress": progress} if health else progress
            if mode == "json":
                expected = json.dumps(value, separators=(",", ":")) + "\n"
                if check(out == expected, f"{label}: {out!r}, expected {expected!r}"):
                    check_progress(decoded["progress"] if health else decoded, status, bounds, label)
            else:
                expected = "".join(dotted_lines(value))
                check(out == expected, f"{label}: {out!r}, expected {expected!r}")
                low, high = bounds
                check(low <= age <= high, f"{label}: age {age} outside [{low}, {high}]")


def main():
    binaries = sys.argv[1:]
    if not binaries:
        sys.exit("usage: check.py BINARY [BINARY ...]")
    try:
        for binary in binaries:
            suite(Path(binary).resolve())
        for secret, text in views.LEAKS:
            check(secret not in text and views.PROMPT_SENTINEL not in text, "a secret or prompt sentinel reached a response or log")
    finally:
        print(f"checked={views.CHECKED[0]} failures={len(views.FAILURES)} scratch={views.RUN}", flush=True)
    if views.FAILURES:
        print("FAILED:", *views.FAILURES, sep="\n  ")
        return 1
    print("session activity acceptance ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
