"""Offline journeys through the shipped catalog and native mutation entry points."""

import json
from concurrent.futures import ThreadPoolExecutor

from fixture_fds import fixture_fds


class Journey:
    def __init__(self, operation, scratch, label):
        self.operation = operation
        self.label = label
        self.home = scratch / ("stored-" + label)
        self.home.mkdir(mode=0o700)
        for name in ("config", "store", "project", "runs"):
            (self.home / name).mkdir(mode=0o700)
        self.call("seed", ["fixture-seed"])
        with fixture_fds(self.home) as fds:
            self.call("init", ["workflow", "catalog", "init"], fds=fds)

    def call(self, label, args, expected=0, *, fds=(), raw=False, **cuts):
        return self.operation(self.home, f"stored-{self.label}-{label}", args, expected,
                              catalog_fds=fds, raw=raw, **cuts)

    def register(self, name, native, *, step="effect", replace=False):
        source = json.dumps({
            "format": "noko-plan-2", "id": name, "entryStepId": "start",
            "nodes": [{"id": "start", "kind": "literal", "text": "ready"},
                      {"id": "target", "kind": "native", "native": native}],
            "steps": [{"id": "start", "nodeId": "start"}, {"id": step, "nodeId": "target"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": step}}],
        }, separators=(",", ":")).encode() + b"\n"
        definition = self.home / "project" / (name + ".json")
        definition.write_bytes(source)
        definition.chmod(0o600)
        with fixture_fds(self.home) as fds:
            self.call(name + "-register" + ("-new" if replace else ""),
                      ["workflow", "register", definition.name, *(["--overwrite"] if replace else [])],
                      fds=fds)
            result = self.call(name + "-show" + ("-new" if replace else ""),
                               ["workflow", "catalog", "show", name], fds=fds)
            assert self.call(name + "-export" + ("-new" if replace else ""),
                             ["workflow", "catalog", "export", name], fds=fds, raw=True) == source
        return result["snapshot"]

    def workflow(self, label, verb, rid, *tail, expected=0, snapshot=None, **cuts):
        args = ["workflow", verb, "--store", self.home / "runs", "--run-id", str(rid)]
        if snapshot is not None:
            with fixture_fds(self.home) as fds:
                data = self.call(label, [*args, "--catalog-snapshot", snapshot, *tail],
                                 expected, fds=fds, raw=True, **cuts)
        else:
            data = self.call(label, [*args, *tail], expected, raw=True, **cuts)
        return json.loads(data.splitlines()[0]) if data.startswith(b"{") else None

    def preview(self, base, snapshot, step="effect", label="plan", expected=0):
        with fixture_fds(self.home) as fds:
            return self.call(label, [*base, "--plan", "--snapshot", snapshot, "--step", step],
                             expected, fds=fds)

    def mark(self, name, text=""):
        (self.home / name).write_text(text)

    def events(self):
        return read_events(self.home)

    def results(self, rid):
        folder = self.home / "runs" / f"h-{rid:016x}"
        return [json.loads(data) for path in folder.glob("r-*")
                if (data := path.read_bytes()).startswith(b"{")]

    def records(self, pattern):
        return private_records(self.home, pattern)


def read_events(home):
    transcript = home / "transcript"
    return transcript.read_text().splitlines() if transcript.exists() else []


def private_records(home, pattern):
    files = list(home.rglob(pattern))
    for file in files:
        assert b"fixture-token" not in file.read_bytes(), file
    return files


def native_route(name, account, args):
    return {"op": "google-service." + name, "account": account,
            **{key[2:]: value for key, value in zip(args[::2], args[1::2])}}


def command(name, account):
    return ["connector", "google-service", name, "--account", account, "--grant", name]


def grant(native, approval):
    return ["--authorize-launch", "--connector-grant", native["op"] + "@" + native["account"],
            "--connector-apply", approval["id"], "--connector-confirm", approval["confirmation"]]


def status(journey, base, approval, expected, label="intent-status"):
    return journey.call(label, [*base, "--status", approval["id"]], expected)["status"]


def descriptor_journeys(operation, scratch, cases):
    for case, name, account, args, initial, read, send, poll in cases:
        if case in ("enable", "enable-lost"):
            continue
        j = Journey(operation, scratch, case)
        if initial:
            j.mark("resource-state", initial)
        native = native_route(name, account, args)
        base = command(name, account)
        snapshot = j.register("target", native)
        approval = j.preview(base, snapshot)
        assert (approval["status"], approval["snapshot"], approval["step"]) == ("planned", snapshot, "effect")
        for option, value in zip(args[::2], args[1::2]):
            assert approval[option[2:]] == (int(value) if option == "--value" else value)
        j.workflow("apply", "run", 1, *grant(native, approval), snapshot=snapshot)
        assert j.results(1) == [{"status": "succeeded"}]
        assert status(j, base, approval, 0) == "succeeded"
        assert j.events() == [read, read, send, *([poll] if poll else []),
                              "key" if case == "key-create" else read]
        assert len(j.records("*.consumed")) == len(j.records("*.terminal-v1")) == 1


ENABLE_TARGET = ["--project", "123", "--service", "api.example"]
ENABLE = native_route("services.enable", "writer", ENABLE_TARGET)
ENABLE_BASE = command("services.enable", "writer")
ENABLE_STALE_EVENTS = ["state", "state", "enable", "poll-enable", "poll-enable"]
ENABLE_SUCCESS_EVENTS = [*ENABLE_STALE_EVENTS, "state"]
ENABLE_RECOVERY_EVENTS = [*ENABLE_STALE_EVENTS, "poll-enable", "state"]
ENABLE_SUCCEEDED = b'{"status":"succeeded"}\n'


def assert_enable_events(home, label, expected):
    actual = read_events(home)
    assert actual == expected, f"{label}: expected events {expected!r}, actual events {actual!r}"


def assert_enable_preview(home, label, approval):
    assert (approval["status"], approval["operation"], approval["account"],
            approval["project"], approval["service"]) == (
                "planned", "services.enable", "writer", "123", "api.example"), label
    assert_enable_events(home, label, ["state"])
    assert not (home / "pending-first-seen").exists(), label


def assert_enable_checkpoint(home, label, approval_id, events, *, saved, terminal):
    assert_enable_events(home, label, events)
    assert (home / "enabled").is_file(), label
    assert (home / "pending-first-seen").is_file(), label
    for suffix, present in (("consumed", True), ("pending-v1", True),
                            ("dispatch-v1", saved), ("terminal-v1", terminal)):
        actual = [path.name for path in private_records(home, f"*.{suffix}")]
        expected = [f"{approval_id}.{suffix}"] if present else []
        assert actual == expected, f"{label}: unexpected {suffix} records"


def stored_enable_pending(operation, scratch, *, stale=False):
    label = "enable-pending-stale" if stale else "enable-pending-success"
    j = Journey(operation, scratch, label)
    snapshot = j.register("target", ENABLE)
    approval = j.preview(ENABLE_BASE, snapshot)
    assert_enable_preview(j.home, f"stored-{label}-plan", approval)
    assert (approval["snapshot"], approval["step"]) == (snapshot, "effect")
    right = grant(ENABLE, approval)
    j.mark("pending-first")
    if stale:
        j.mark("swap-poll")

    events = ENABLE_STALE_EVENTS if stale else ENABLE_SUCCESS_EVENTS
    expected_exit = 1 if stale else 0
    cause = "ambiguous" if stale else "succeeded"
    results = [] if stale else [{"status": "succeeded"}]

    def checkpoint(phase, events, *, terminal):
        assert_enable_checkpoint(j.home, f"stored-{label}-{phase}", approval["id"],
                                 events, saved=True, terminal=terminal)
        assert j.results(1) == results, phase
        assert j.results(2) == [], phase

    def terminal_view(view):
        assert view["snapshot"] == snapshot
        assert view["terminal"]["cause"] == cause
        return view["terminal"]

    applied = j.workflow("apply", "run", 1, *right, snapshot=snapshot, expected=expected_exit)
    checkpoint("apply", events, terminal=not stale)
    terminal = terminal_view(applied)
    if stale:
        assert len(terminal["uncertain"]) == 1

    resumed = j.workflow("resume", "resume", 1, *right, expected=expected_exit)
    checkpoint("resume", events, terminal=not stale)
    assert terminal_view(resumed) == terminal
    before_recovery = j.workflow("workflow-status", "status", 1)
    checkpoint("workflow-status", events, terminal=not stale)
    assert terminal_view(before_recovery) == terminal

    with fixture_fds(j.home) as fds:
        denied = j.call("replay", ["workflow", "run", "--store", j.home / "runs",
                                  "--run-id", "2", "--catalog-snapshot", snapshot, *right],
                        1, fds=fds, raw=True)
    checkpoint("replay", events, terminal=not stale)
    assert denied == b"noko: workflow run: denied\n"

    if stale:
        (j.home / "swap-poll").unlink()
        events = ENABLE_RECOVERY_EVENTS
    status_args = [*ENABLE_BASE, "--status", approval["id"]]
    reply = j.call("intent-status", status_args, raw=True)
    checkpoint("intent-status", events, terminal=True)
    assert reply == ENABLE_SUCCEEDED
    if stale:
        reply = j.call("intent-status-cached", status_args, raw=True)
        checkpoint("intent-status-cached", events, terminal=True)
        assert reply == ENABLE_SUCCEEDED
        view = j.workflow("workflow-status-after-recovery", "status", 1)
        checkpoint("workflow-status-after-recovery", events, terminal=True)
        assert terminal_view(view) == terminal
        assert view["revision"] == before_recovery["revision"]
        assert view["digest"] == before_recovery["digest"]


def frozen_and_refused(operation, scratch):
    j = Journey(operation, scratch, "frozen")
    snapshot = j.register("target", ENABLE)
    j.preview(ENABLE_BASE, snapshot, step="start", label="literal-step", expected=3)
    j.preview(command("services.enable", "reader"), snapshot, label="wrong-account", expected=3)
    j.preview(ENABLE_BASE, "bad", label="malformed-snapshot", expected=2)
    assert j.events() == []
    direct_args = ["--project", "123", "--service", "api.example"]
    standalone = j.call("direct-preview", [*ENABLE_BASE, *direct_args, "--plan"])
    approval = j.preview(ENABLE_BASE, snapshot)
    right = grant(ENABLE, approval)
    other = j.register("other", ENABLE, step="other")
    j.workflow("swapped-snapshot", "run", 1, *right, snapshot=other, expected=1)
    j.workflow("missing-confirm", "run", 1, *right[:-2], snapshot=snapshot, expected=2)
    bad_digest = ("0" if right[-1][0] != "0" else "1") + right[-1][1:]
    j.workflow("wrong-confirm", "run", 1, *right[:-1], bad_digest, snapshot=snapshot, expected=1)
    j.workflow("wrong-grant", "run", 1, *grant(dict(ENABLE, account="reader"), approval),
               snapshot=snapshot, expected=1)
    j.workflow("direct-intent", "run", 1, *grant(ENABLE, standalone), snapshot=snapshot, expected=1)
    j.call("cross-to-direct", [*ENABLE_BASE, *direct_args, "--apply", approval["id"],
                               "--confirm", approval["confirmation"]], 2)
    assert j.events() == ["state", "state"]
    assert not j.records("*.consumed")
    j.workflow("before-dispatch", "run", 1, *right, snapshot=snapshot, expected=42, receipt_cut=1)
    replacement = j.register("target", dict(ENABLE, project="999"), replace=True)
    assert replacement != snapshot
    j.workflow("stale-start", "run", 2, *right, snapshot=snapshot, expected=1)
    j.workflow("swapped-head", "run", 2, *right, snapshot=replacement, expected=1)
    j.workflow("no-resume-grant", "resume", 1, expected=1)
    done = j.workflow("resume-pinned", "resume", 1, *right)
    assert done["snapshot"] == snapshot and done["terminal"]["cause"] == "succeeded"
    assert j.results(1) == [{"status": "succeeded"}]
    j.workflow("resume-terminal", "resume", 1, *right)
    assert status(j, ENABLE_BASE, approval, 0) == "succeeded"
    assert j.events() == ["state", "state", "state", "enable", "poll-enable", "state"]
    assert len(j.records("*.consumed")) == len(j.records("*.dispatch-v1")) == len(j.records("*.terminal-v1")) == 1
    dispatch, = j.records("*.dispatch-v1")
    original = dispatch.read_bytes()
    try:
        dispatch.write_bytes(original[:3] + bytes([original[3] ^ 1]) + original[4:])
        assert status(j, ENABLE_BASE, approval, 4, "foreign-dispatch") == "outcome_unknown"
    finally:
        dispatch.write_bytes(original)
    assert j.events().count("enable") == 1


def interruptions(operation, scratch):
    for mode, outcome in (
        ("drop-reply", "outcome_unknown"),
        ("exit-after-effect", "outcome_unknown"),
        ("swap-poll", "succeeded"),
        ("cancel-before-send", "outcome_unknown"),
        ("block-dispatch", "outcome_unknown"),
        ("cancel-poll", "succeeded"),
        ("result-cut", "succeeded"),
        ("fingerprint-drift", "planned"),
        ("failed-operation", "failed"),
    ):
        j = Journey(operation, scratch, mode)
        snapshot = j.register("target", ENABLE)
        approval = j.preview(ENABLE_BASE, snapshot)
        right = grant(ENABLE, approval)
        if mode == "fingerprint-drift":
            j.mark("enabled")
        elif mode != "result-cut":
            j.mark(mode, approval["id"] if mode == "block-dispatch" else "")
        if mode == "result-cut":
            j.workflow("apply", "run", 1, *right, snapshot=snapshot, expected=42, crash_point="after_result_sync")
        else:
            j.workflow("apply", "run", 1, *right, snapshot=snapshot,
                       expected=42 if mode == "exit-after-effect" else 1)
        j.workflow("reopen", "resume", 1, *right, expected=1)
        view = j.workflow("workflow-status", "status", 1)
        no_send = mode in ("fingerprint-drift", "cancel-before-send", "block-dispatch")
        events = ["state", "state", *([] if no_send else ["enable"])]
        if mode in ("result-cut", "swap-poll", "cancel-poll", "failed-operation"):
            events.append("poll-enable")
        if mode == "result-cut":
            events.append("state")
        assert j.events() == events
        if mode not in ("fingerprint-drift", "failed-operation"):
            assert view["terminal"]["cause"] == "ambiguous"
            assert len(view["terminal"]["uncertain"]) == 1
        if mode in ("swap-poll", "cancel-poll"):
            (j.home / mode).unlink()
            events.extend(["poll-enable", "state"])
        expected = {"outcome_unknown": 4, "succeeded": 0, "planned": 0, "failed": 1}[outcome]
        assert status(j, ENABLE_BASE, approval, expected) == outcome
        assert j.events() == events
        assert len(j.records("*.consumed")) == (0 if mode == "fingerprint-drift" else 1)
        assert len(j.records("*.terminal-v1")) == (1 if outcome in ("succeeded", "failed") else 0)


def replaced_login(operation, scratch):
    j = Journey(operation, scratch, "replaced-login")
    snapshot = j.register("target", ENABLE)
    approval = j.preview(ENABLE_BASE, snapshot)
    j.call("replace-login", ["fixture-seed"])
    j.workflow("apply", "run", 1, *grant(ENABLE, approval), snapshot=snapshot, expected=1)
    j.call("status-denied", [*ENABLE_BASE, "--status", approval["id"]], 3)
    assert j.events() == ["state"]
    assert not j.records("*.consumed")

    j = Journey(operation, scratch, "replaced-before-send")
    snapshot = j.register("target", ENABLE)
    approval = j.preview(ENABLE_BASE, snapshot)
    j.mark("replace-before-send")
    j.workflow("apply", "run", 1, *grant(ENABLE, approval), snapshot=snapshot, expected=1)
    view = j.workflow("workflow-status", "status", 1)
    assert view["terminal"]["cause"] == "ambiguous"
    j.call("status-denied", [*ENABLE_BASE, "--status", approval["id"]], 3)
    assert j.events() == ["state", "state"]
    assert len(j.records("*.consumed")) == 1
    assert not (j.home / "enabled").exists()


def race(operation, scratch):
    j = Journey(operation, scratch, "race")
    snapshot = j.register("target", ENABLE)
    approval = j.preview(ENABLE_BASE, snapshot)

    def contender(rid):
        return j.workflow(f"race-{rid}", "run", rid, *grant(ENABLE, approval), snapshot=snapshot, expected=(0, 1))

    with ThreadPoolExecutor(max_workers=2) as workers:
        list(workers.map(contender, (1, 2)))
    assert j.events().count("enable") == 1
    assert (j.home / "enabled").is_file()
    assert len(j.records("*.consumed")) == len(j.records("*.terminal-v1")) == 1
    assert (j.results(1) + j.results(2)).count({"status": "succeeded"}) == 1
    assert status(j, ENABLE_BASE, approval, 0) == "succeeded"


def stored_mutations(operation, scratch, cases):
    descriptor_journeys(operation, scratch, cases)
    frozen_and_refused(operation, scratch)
    interruptions(operation, scratch)
    replaced_login(operation, scratch)
    race(operation, scratch)
    stored_enable_pending(operation, scratch)
    stored_enable_pending(operation, scratch, stale=True)
