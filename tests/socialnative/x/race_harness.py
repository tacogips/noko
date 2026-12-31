"""Native X race journey and driver/oracle coordination."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import json
import os
import re
import stat
import struct
from subprocess import TimeoutExpired
from time import monotonic_ns

import race_oracle
from race_harness_io import (FORBIDDEN, OPEN_FLAGS, WAIT_SECONDS, Hold, RaceError,
                             RaceFiles, observe_peer, require)


RECORDS = ("Preview", "Consumed", "Action", "Claim", "Receipt", "Resolution")
COMPLETE = "0 Complete 1 true"
UNKNOWN = "1 Unknown 0 false"
DENIED = "2 Denied 0 false"
UNSENT = "1 Unsent 0 false"
SELECTED = b'{"id":"81"}\n'
OVERLAP_ROWS = {
    "busy", "stale-missing", "short-consumed", "action-missing", "short-action",
    "claim-missing", "short-claim", "outstanding", "short-receipt",
}
SAFE4 = """observation 0 Complete 0 true
observation 1 Unknown 0 false
observation 0 Complete 1 true
peer serious_outcomes pending 0 unexpected 0 methods ['POST'] paths ['/2/tweets']
case index 271
diagnostic result AssertionError [('xmatrix7.py', '<module>', 82), ('probe.py', 'main', 312), ('xmatrix7.py', 'case_only', 78), ('journeys.py', 'serious_outcomes', 271)]"""
SAFE4_DRIVER = "f711cc553a7101ec4dc7d1301bfa0e791c6fe97169eb99e7dda81332fd7bd9c2"
ATTACH1_DRIVER = "354d042bfe80d83e262da4cbfb545c50c3a9bdf3c3e3d7f58285a4cce5dde876"


def unique_json(raw):
    def object_from_pairs(pairs):
        fields = dict(pairs)
        require(len(fields) == len(pairs), "duplicate JSON member")
        return fields

    def invalid_constant(_):
        raise RaceError("invalid JSON constant")

    return json.loads(raw, object_pairs_hook=object_from_pairs, parse_constant=invalid_constant)


def historical(results):
    # Keep the two original predicates literal and executable under python -O.
    any_complete = any(lines[0] == "0 Complete 1 true" for lines in results)
    all_complete_or_denied = all(lines[0] in ("0 Complete 1 true", "2 Denied 0 false") for lines in results)
    offending = [index for index, lines in enumerate(results)
                 if lines[0] not in ("0 Complete 1 true", "2 Denied 0 false")]
    return {"any": any_complete, "all": all_complete_or_denied, "offending_indexes": offending,
            "failure_location": "journeys.py:271" if offending else None}


def frame_bytes(header, phase):
    _, category, confirmed, durable = header.split()
    return (f'{{"category":"{category}","phase":{phase},"confirmed":{confirmed},'
            f'"acknowledged":0,"durable":{durable}}}\n').encode()


def terminal_bytes(header, phase, *, selected=False):
    frame = frame_bytes(header, phase) if phase is not None else b""
    return header.encode() + b"\n" + frame + (SELECTED if selected else b"")


def capture(invoke):
    try:
        process = invoke()
    except TimeoutExpired as error:
        return {"returncode": None, "stdout": error.stdout or b"", "stderr": error.stderr or b"",
                "error": "subprocess timeout"}
    except OSError:
        return {"returncode": None, "stdout": b"", "stderr": b"", "error": "subprocess launch"}
    return {"returncode": process.returncode, "stdout": process.stdout, "stderr": process.stderr,
            "error": None}


def physical_terminal(terminal):
    require(terminal is not None and terminal["error"] is None and terminal["returncode"] == 0,
            "native process did not exit normally")
    require(terminal["stderr"] == b"", "unexpected native stderr")
    output = terminal["stdout"]
    require(not any(secret in output for secret in FORBIDDEN), "credential or canary in native stdout")
    return output


def exact_terminal(terminal, header, phase, *, selected=False):
    output = physical_terminal(terminal)
    require(output == terminal_bytes(header, phase, selected=selected), "native terminal differs from expected bytes")
    for line in output.splitlines()[1:]:
        unique_json(line)
    return output


def terminal_framing(terminal):
    output = physical_terminal(terminal)
    lines = output.split(b"\n")
    require(2 <= len(lines) <= 4 and lines[-1] == b"", "invalid native terminal line boundaries")
    require(lines[0] in (COMPLETE.encode(), UNKNOWN.encode(), DENIED.encode()),
            "unexpected race header")
    for frame in lines[1:-1]:
        require(isinstance(unique_json(frame), dict), "invalid native terminal JSON object")


def terminal_summary(terminal):
    if terminal is None:
        return None
    header = terminal["stdout"].partition(b"\n")[0]
    safe_headers = {item.encode() for item in (COMPLETE, UNKNOWN, DENIED, UNSENT)}
    return {"returncode": terminal["returncode"], "error": terminal["error"],
            "header": header.decode() if header in safe_headers else None,
            "stdout_bytes": len(terminal["stdout"]), "stderr_bytes": len(terminal["stderr"])}


def check_prediction(prediction, terminals, verdict):
    roles = prediction["roles"]
    require(type(prediction["winner"]) is int and prediction["winner"] in (1, 2)
            and [item["role"] for item in roles] == [1, 2], "invalid prediction roles")
    writer = roles[prediction["winner"] - 1]
    observer = roles[2 - prediction["winner"]]
    require(writer["selected"] is True and (writer["header"], writer["phase"]) == (COMPLETE, 1)
            and observer["selected"] is False, "prediction lacks exactly one selected writer")
    overlap = observer["row"] in OVERLAP_ROWS
    require(verdict["all"] is not overlap, "literal historical all differs from proved observer row")
    require(observer["header"] == UNKNOWN if overlap else observer["header"] in (COMPLETE, DENIED),
            "unrecognized causal prediction")
    for expected, terminal in zip(roles, terminals, strict=True):
        exact_terminal(terminal, expected["header"], expected["phase"], selected=expected["selected"])


def expected_records(prefix, partial=None, invalid=None):
    return {kind: ("Partial" if kind == partial else "Invalid" if kind == invalid else
                   "Verified" if index < prefix else "Missing")
            for index, kind in enumerate(RECORDS)}


def check_inventory(before, after, allowed):
    require({name: value for name, value in after.items() if name not in allowed} ==
            {name: value for name, value in before.items() if name not in allowed},
            "unexpected or changed unrelated effects-directory entry")


def inventory(fd):
    names = os.listdir(fd)
    require(len(names) <= 1024, "effects directory entry limit")
    result = {}
    for name in names:
        info = os.stat(name, dir_fd=fd, follow_symlinks=False)
        # Directory metadata also changes on read-only credential database opens.
        shape = (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_nlink)
        if stat.S_ISDIR(info.st_mode):
            result[name] = shape
            continue
        content = None
        if stat.S_ISREG(info.st_mode) and name.startswith(("social-", "x-time-")):
            require(info.st_size <= 32768, "journal inventory entry exceeds fixture bound")
            item = os.open(name, os.O_RDONLY | OPEN_FLAGS | os.O_NONBLOCK, dir_fd=fd)
            try:
                opened = os.fstat(item)
                require((opened.st_dev, opened.st_ino, opened.st_size) ==
                        (info.st_dev, info.st_ino, info.st_size), "journal changed during inventory")
                content = hashlib.sha256(RaceFiles.read_exact(item, info.st_size)).hexdigest()
            finally:
                os.close(item)
        result[name] = (*shape, info.st_size, info.st_mtime_ns, content)
    return result


class Fixture:
    def __init__(self, stack, work, journey, case, args, pair, *, count=2, inherited=None):
        self.j = journey
        self.case = case
        self.args = args
        self.pair = pair
        self.files = RaceFiles(stack, work, journey.session, journey.driver, count)
        self.intent, self.confirm = pair[1], pair[3]
        self.status = (*case.argv()[:5], "--status", self.intent)
        self.initial = inventory(self.files.directory)
        clock_leaf = "x-time-" + self.intent
        clock_data = struct.pack("<qq", journey.clock, journey.clock + 300)
        clock = self.initial.get(clock_leaf)
        require(clock is not None and clock[2:6] == (stat.S_IFREG | 0o600, os.geteuid(), 1, len(clock_data))
                and clock[-1] == hashlib.sha256(clock_data).hexdigest(), "clock leaf disagrees with preview")
        self.prior = inherited
        self.binding = {
            "operation": 18, "account": "xw", "owner": "local", "subject": "9",
            "origin": "api.x.com", "credential": "bearer", "select": ["id"],
            "intent": self.intent, "confirmation": self.confirm, "correlation": "concurrent",
            "issued": journey.clock, "expires": journey.clock + 300, "launch": bytes(32),
            "body": case.body, "response": case.provider,
            "device": self.files.identity[0], "inode": self.files.identity[1],
            "initial_inventory": self.initial, "prior_inventory": inherited,
            "nonce": self.files.bindings[0].nonce,
        }

    def invoke(self, args, *, now=None, capability=None):
        return capture(lambda: self.j.call(self.j.driver, self.j.session, self.j.cert, self.j.peer,
                                          *args, now=self.j.clock if now is None else now,
                                          capability=capability, terminal=True))

    def apply(self, role, hold=None, wrong=False, now=None):
        pair = self.pair
        if wrong:
            replacement = "11" * 32 if self.confirm != "11" * 32 else "22" * 32
            pair = (*self.pair[:3], replacement)
        return self.invoke((*self.args, *pair), now=now, capability=self.files.capability(role, hold))

    def inspect(self, *, held=False):
        mode = "observe" if held else "verify"
        terminal = self.invoke(("inspect-race-journal", self.intent, self.confirm, mode,
                                self.binding["nonce"].hex()), capability=self.files.pin())
        raw = physical_terminal(terminal)
        require(len(raw) <= 32768 and raw.endswith(b"\n") and raw.count(b"\n") == 1,
                "invalid inspector framing")
        observed = unique_json(raw)
        require(set(observed) == {"records", "bindings", "leaves"}
                and set(observed["records"]) == set(RECORDS), "incomplete inspector result")
        require(all(state in ("Missing", "Partial", "Invalid", "Verified")
                    for state in observed["records"].values()), "unrecognized inspector record state")
        require(isinstance(observed["bindings"], dict), "invalid inspector bindings")
        leaves = observed["leaves"]
        require(isinstance(leaves, dict) and set(leaves) == set(RECORDS) | {"SubmissionLock", "ResourceLock"},
                "incomplete inspector leaf map")
        prefix = f"social-v1-{self.intent}-"
        for kind, suffix in (("Preview", "1"), ("Consumed", "2"), ("Claim", "400000001"),
                             ("Receipt", "500000001"), ("Resolution", "600000001"),
                             ("SubmissionLock", "7")):
            require(leaves[kind] == prefix + suffix, "inspector named unrelated record")
        require(re.fullmatch(r"social-action-v1-[0-9a-f]{96}", leaves["Action"])
                and re.fullmatch(r"social-lock-v1-[0-9a-f]{64}", leaves["ResourceLock"]),
                "invalid logical action or resource leaf")
        return observed

    def prefix(self, expected, *, held=True):
        observed = self.inspect(held=held)
        require(observed["records"] == expected, "unexpected authenticated journal prefix")
        return observed

    def settlement(self, observation):
        # Capture all three independently, including when inspection or either apply failed.
        observed, failure = None, None
        try:
            observed = self.prefix(expected_records(5), held=False)
        except (RaceError, OSError, ValueError, TypeError, KeyError):
            failure = "post-reap authenticated inspection failed"
        before = inventory(self.files.directory)
        now = self.j.clock + 301
        before_peer = observation.snapshot()
        status = self.invoke(self.status, now=now)
        reapply = self.invoke((*self.args, *self.pair), now=now)
        self.j.peer.drain()
        comparison = None
        try:
            comparison = self.prefix(expected_records(5), held=False)
        except (RaceError, OSError, ValueError, TypeError, KeyError):
            failure = "post-settlement authenticated inspection failed"
        return {"inspection": observed, "comparison": comparison, "status": status, "reapply": reapply,
                "before": before, "after": inventory(self.files.directory), "peer_before": before_peer,
                "peer_after": observation.snapshot(), "error": failure}


def check_peer(peer, case):
    requests = peer["requests"]
    require(len(peer["accepts"]) == len(requests) == 1 and not peer["errors"] and not peer["overflow"]
            and peer["pending"] == peer["unexpected"] == 0, "expected one closed-pair connection")
    request, = requests
    require(request["method"] == "POST" and request["path"] == "/2/tweets"
            and request["content_type"] == "application/json" and unique_json(request["body"]) == case.body
            and request["authority"] == "api.x.com" and request["authorized"]
            and request["reply_status"] == 200 and unique_json(request["reply_body"]) == case.provider,
            "wrong peer authority, credential or response")
    require(peer["accepts"][0] <= request["received_ns"] <= request["reply_started_ns"]
            <= request["reply_finished_ns"], "incomplete peer request/reply boundaries")
    if peer["hold"]:
        require(request["received_ns"] < peer["release_ns"] <= request["reply_started_ns"],
                "peer replied outside release boundary")


def historical_wire(journey, case, write_wire):
    result, = journey.take()
    write_wire(result, case)
    return True


def check_settlement(fixture, settlement, peer):
    require(not settlement["error"] and settlement["inspection"] == settlement["comparison"],
            "settlement authentication changed")
    require(settlement["before"] == settlement["after"], "settlement mutated effects state")
    require(settlement["peer_before"] == settlement["peer_after"] == peer, "settlement generated traffic")
    expected = terminal_bytes(COMPLETE, 1)
    require(exact_terminal(settlement["status"], COMPLETE, 1) == expected
            and exact_terminal(settlement["reapply"], COMPLETE, 1) == expected, "different settlement bytes")
    before, after = fixture.initial, settlement["after"]
    leaves = settlement["inspection"]["leaves"]
    expected_paths = {leaves[kind] for kind in (*RECORDS[:5], "SubmissionLock", "ResourceLock")}
    require(expected_paths <= set(after) and leaves["Resolution"] not in after, "incomplete terminal inventory")
    for name in expected_paths:
        require(after[name][2:5] == (stat.S_IFREG | 0o600, os.geteuid(), 1),
                "non-private terminal journal entry")
        if name in before:
            require(before[name] == after[name], "changed preexisting journal leaf")
    check_inventory(before, after, expected_paths)
    if fixture.prior is not None:
        created = {leaves["Preview"], f"x-time-{fixture.intent}"}
        if "x-journal-key" not in fixture.prior:
            created.add("x-journal-key")
        require(set(before) - set(fixture.prior) == created, "unexpected preview inventory")
        check_inventory(fixture.prior, before, created)


HOLDS = (
    ("Before_Consume@0", 1, UNKNOWN, 0),
    ("After_Consume@0", 2, UNKNOWN, 0),
    ("After_Action_Claim@0", 3, UNKNOWN, 1),
    ("After_Phase_Claim@1", 4, UNKNOWN, 1),
    ("After_Receipt@1", 5, COMPLETE, 1),
)
PUBLICATIONS = (("Consumed", 1, UNKNOWN, 0), ("Action", 2, UNKNOWN, 0),
                ("Claim", 3, UNKNOWN, 1), ("Receipt", 4, UNKNOWN, 1))


def scheduling_plan(name):
    for checkpoint, prefix, header, phase in HOLDS:
        if name == checkpoint:
            return checkpoint, expected_records(prefix), (header, phase)
    for kind, prefix, header, phase in PUBLICATIONS:
        if name == f"Exclusive_{kind}":
            return name, expected_records(prefix, partial=kind), (header, phase)
        if name == f"Written_{kind}":
            complete = kind == "Receipt"
            phase = 0 if kind == "Consumed" else 1
            return name, expected_records(prefix + 1), (COMPLETE if complete else UNKNOWN, phase)
    return None


def check_zero_peer(peer):
    require(not any(peer[key] for key in ("accepts", "requests", "errors", "unexpected", "pending", "overflow")),
            "unexpected connection or request on zero-send path")


class RaceCoordinator:
    def __init__(self, report):
        self.report = report
        self.failed = []
        self.unrestricted_started = False

    def record(self, sample, stage, **fields):
        self.report.write(json.dumps({"sample": sample, "stage": stage, **fields}, sort_keys=True) + "\n")
        self.report.flush()

    def failure(self, sample, stage, detail):
        self.failed.append((sample, stage))
        self.record(sample, stage, failure=detail)

    def attempt(self, sample, stage, operation):
        try:
            return operation()
        except (RaceError, race_oracle.AuditError) as error:
            self.failure(sample, stage, str(error))
        except Exception as error:
            # Raw fixture commands and parser errors can contain private values.
            self.failure(sample, stage, type(error).__name__)
        return None

    @staticmethod
    def reset_peer(peer):
        peer.drain()
        with peer.lock:
            peer.requests.clear()
            peer.content_types.clear()
            peer.script = None
            peer.unexpected = 0

    def prepare(self, stack, work, journey, case, *, count=2):
        from journeys import approval
        args = (*case.argv(), "--correlation", "concurrent")
        fd = os.open(journey.session, os.O_RDONLY | os.O_DIRECTORY | OPEN_FLAGS)
        stack.callback(os.close, fd)
        prior = inventory(fd)
        with observe_peer(journey.peer) as no_traffic:
            raw = journey.invoke(*args, "--plan", raw=True)
            header, approval_frame, metadata, eof = raw.split(b"\n")
            require(header == b"0 Complete 0 true" and eof == b"", "malformed race preview terminal")
            coordinates = unique_json(approval_frame)
            require(set(coordinates) == {"intent", "confirm", "issued", "expires"}
                    and coordinates["issued"] == journey.clock and coordinates["expires"] == journey.clock + 300,
                    "race preview coordinates disagree with fixture")
            projection = unique_json(metadata)
            require(projection["operation"] == "create_post" and projection["phases"] == 1,
                    "wrong race preview operation or phase count")
            pair = approval(raw.decode("utf-8").splitlines())
            fixture = Fixture(stack, work, journey, case, args, pair, count=count, inherited=prior)
            original, pinned = os.fstat(fd), os.fstat(fixture.files.directory)
            require((original.st_dev, original.st_ino) == (pinned.st_dev, pinned.st_ino),
                    "preview and apply directory pins differ")
            fixture.binding["preview"] = fixture.prefix(expected_records(1), held=False)
            journey.peer.drain()
            check_zero_peer(no_traffic.snapshot())
            journey.empty()
        return fixture

    def historical_sample(self, sample, terminals):
        results = []
        for terminal in terminals:
            raw = terminal["stdout"] if terminal is not None else b""
            results.append([raw.partition(b"\n")[0].decode("ascii", errors="replace")])
        verdict = historical(results)
        self.record(sample, "historical_headers", **verdict)
        return verdict

    def schedule(self, sample, name, fixture, workers, futures, owner, observation, stack):
        contender = 3 - owner
        j = fixture.j
        checkpoints = {}
        trace = {"checkpoints": checkpoints, "status": None, "contender_reaped_ns": None}

        def hold(role, checkpoint):
            barrier = Hold(stack, checkpoint)
            checkpoints[role] = barrier
            return barrier

        def start(role, barrier=None, wrong=False):
            futures[role] = workers.submit(fixture.apply, role, barrier, wrong)

        def reap(role):
            result = futures[role].result()
            if role == contender:
                trace["contender_reaped_ns"] = monotonic_ns()
            return result

        def unchanged(expected, *, local_status=False):
            before = fixture.prefix(expected)
            start(contender)
            reap(contender)
            require(fixture.prefix(expected) == before, "apply changed held authenticated prefix")
            if local_status:
                trace["status"] = fixture.invoke(fixture.status)
                trace["status_reaped_ns"] = monotonic_ns()
                require(fixture.prefix(expected) == before, "status changed held authenticated prefix")
            trace["held_prefix"] = before

        planned = scheduling_plan(name)
        try:
            if name == "unrestricted":
                # Both invocations are submitted before either future is joined.
                start(1)
                start(2)
            elif planned is not None:
                checkpoint, expected, _ = planned
                writer = hold(owner, checkpoint)
                start(owner, writer)
                writer.wait()
                unchanged(expected, local_status=name == "Before_Consume@0")
            elif name == "peer-held":
                start(owner)
                require(observation.ready.wait(WAIT_SECONDS), "peer did not receive held POST")
                unchanged(expected_records(4), local_status=True)
            elif name == "settled":
                start(owner)
                reap(owner)
                trace["writer_reaped_ns"] = monotonic_ns()
                trace["held_prefix"] = fixture.prefix(expected_records(5), held=False)
                start(contender)
            elif name == "wrong-confirmation":
                start(contender, wrong=True)
                reap(contender)
                trace["held_prefix"] = fixture.prefix(expected_records(1), held=False)
                start(owner)
            elif name == "stale-missing":
                loser = hold(contender, "Consumed_Missing")
                start(contender, loser)
                loser.wait()
                trace["held_prefix"] = fixture.prefix(expected_records(1))
                start(owner)
                reap(owner)
                trace["writer_reaped_ns"] = monotonic_ns()
                fixture.prefix(expected_records(5), held=False)
            elif name == "late-outstanding":
                writer = hold(owner, "Before_Wire@1")
                loser = hold(contender, "Resolution_Missing@1")
                start(owner, writer)
                writer.wait()
                before = fixture.prefix(expected_records(4))
                start(contender, loser)
                loser.wait()
                require(fixture.prefix(expected_records(4)) == before, "outstanding prefix changed")
                trace["held_prefix"] = before
                writer.unblock()
                reap(owner)
                trace["writer_reaped_ns"] = monotonic_ns()
                fixture.prefix(expected_records(5), held=False)
            else:
                raise RaceError("unrecognized race schedule")
        finally:
            for barrier in checkpoints.values():
                self.attempt(sample, "release", barrier.unblock)
            if observation.hold:
                observation.unblock()
        return trace

    def pair(self, name, journey, case, work, *, owner=1):
        from journeys import write_wire

        sample = f"{name}-{owner}" if name != "unrestricted" else name
        with ExitStack() as stack:
            fixture = self.prepare(stack, work, journey, case)
            if name == "wrong-confirmation":
                fixture.binding["wrong_confirmation_role"] = 3 - owner
            self.record(sample, "binding", binary_sha256=fixture.files.bindings[0].binary_sha256.hex(),
                        device=fixture.files.identity[0], inode=fixture.files.identity[1])
            journey.script(case.provider)
            with observe_peer(journey.peer, hold=name == "peer-held", response=case.provider) as observation:
                futures = {}
                with ThreadPoolExecutor(max_workers=2) as workers:
                    schedule = self.attempt(sample, "schedule", lambda: self.schedule(
                        sample, name, fixture, workers, futures, owner, observation, stack))
                    terminals = tuple(self.attempt(sample, f"reap-{role}", futures[role].result)
                                      if role in futures else None for role in (1, 2))
                journey.peer.drain()
                peer = observation.snapshot()
                settlement = self.attempt(sample, "capture-settlement", lambda: fixture.settlement(observation))
                capture_data = self.attempt(sample, "read-evidence", fixture.files.read)
                if schedule is not None:
                    fixture.binding["schedule"] = {
                        key: value for key, value in schedule.items() if key not in ("checkpoints", "status")}
                    fixture.binding["schedule"]["checkpoints"] = {
                        role: hold.observation() for role, hold in schedule["checkpoints"].items()}
                    for role, barrier in schedule["checkpoints"].items():
                        self.attempt(sample, f"checkpoint-{role}", barrier.check)
                self.record(sample, "peer-observation", accepts=peer["accepts"],
                            requests=[{key: request[key] for key in (
                                "received_ns", "reply_started_ns", "reply_finished_ns")}
                                for request in peer["requests"]],
                            errors=peer["errors"], pending=peer["pending"], unexpected=peer["unexpected"],
                            release_ns=peer["release_ns"],
                            checkpoints=fixture.binding.get("schedule", {}).get("checkpoints", {}))

                prediction = None
                if capture_data is not None and settlement is not None:
                    event_files, tickets = capture_data
                    fixture.binding["final"] = settlement["inspection"]
                    fixture.binding["ticket_count"] = tickets
                    prediction = self.attempt(sample, "audit", lambda: race_oracle.audit_pair(
                        event_files=event_files, bindings=fixture.files.bindings,
                        fixture=fixture.binding, peer=peer))
                if prediction is None:
                    self.failure(sample, "prediction", "insufficient evidence")
                else:
                    # This write is flushed before reading either terminal's bytes.
                    self.record(sample, "prediction", value=prediction)

                verdict = self.historical_sample(sample, terminals)
                wire_pass = self.attempt(sample, "historical-wire", lambda: historical_wire(
                    journey, case, write_wire))
                self.record(sample, "historical_wire", passed=wire_pass is True)
                self.attempt(sample, "peer", lambda: check_peer(peer, case))
                if not verdict["any"]:
                    self.failure(sample, "historical_any", "missing Complete header")
                self.record(sample, "terminals", values=[terminal_summary(t) for t in terminals])
                for role, terminal in enumerate(terminals, 1):
                    self.attempt(sample, f"terminal-framing-{role}", lambda: terminal_framing(terminal))
                if settlement is not None:
                    self.record(sample, "settlement_terminals",
                                status=terminal_summary(settlement["status"]),
                                reapply=terminal_summary(settlement["reapply"]))
                    self.attempt(sample, "settlement", lambda: check_settlement(fixture, settlement, peer))
                if prediction is not None:
                    self.attempt(sample, "predicted-bytes",
                                 lambda: check_prediction(prediction, terminals, verdict))
                    self.attempt(sample, "raw-comparison", lambda: race_oracle.verify_pair(
                        prediction=prediction, terminals=terminals, settlement=settlement, forbidden=FORBIDDEN))
                if name != "unrestricted":
                    self.attempt(sample, "scheduled-terminals",
                                 lambda: self.check_scheduled(name, owner, terminals, schedule, peer))

    @staticmethod
    def check_scheduled(name, owner, terminals, schedule, peer):
        require(schedule is not None, "missing controlled schedule")
        writer, contender = terminals[owner - 1], terminals[2 - owner]
        exact_terminal(writer, COMPLETE, 1, selected=True)
        planned = scheduling_plan(name)
        if planned is not None:
            exact_terminal(contender, *planned[2])
            interval = schedule["checkpoints"][owner].observation()
            require(interval["ready_ns"] <= schedule["contender_reaped_ns"] <= interval["release_ns"],
                    "contender did not finish within the callback hold")
            if name == "Before_Consume@0":
                exact_terminal(schedule["status"], UNSENT, 0)
                require(schedule["status_reaped_ns"] <= interval["release_ns"],
                        "status did not finish within the callback hold")
        elif name == "peer-held":
            exact_terminal(contender, UNKNOWN, 1)
            exact_terminal(schedule["status"], UNKNOWN, 1)
            request, = peer["requests"]
            require(request["received_ns"] <= schedule["contender_reaped_ns"]
                    <= schedule["status_reaped_ns"] <= peer["release_ns"],
                    "contender did not finish within the POST hold")
        elif name == "settled":
            exact_terminal(contender, COMPLETE, 1)
            require(contender["stdout"].splitlines()[1] == writer["stdout"].splitlines()[1],
                    "settled receipt bytes differ")
        elif name == "wrong-confirmation":
            exact_terminal(contender, DENIED, 0)
        elif name in ("stale-missing", "late-outstanding"):
            exact_terminal(contender, UNKNOWN, 0 if name == "stale-missing" else 1)
            interval = schedule["checkpoints"][3 - owner].observation()
            require(interval["ready_ns"] <= schedule["writer_reaped_ns"] <= interval["release_ns"],
                    "writer did not finish within the contender hold")

    def integrated(self, journey, case):
        self.unrestricted_started = True
        self.run_sample("unrestricted", journey, lambda: self.pair(
            "unrestricted", journey, case, journey.session.with_name("race-unrestricted")))

    def run_sample(self, name, journey, operation):
        try:
            self.attempt(name, "fixture", operation)
        finally:
            self.reset_peer(journey.peer)

    def fault(self, name, journey, case, work):
        with ExitStack() as stack:
            fixture = self.prepare(stack, work, journey, case, count=1)
            directory = fixture.files.directory
            leaves = fixture.binding["preview"]["leaves"]
            expected = expected_records(1)
            if name == "unsafe-lock":
                fd = os.open(leaves["SubmissionLock"], os.O_WRONLY | os.O_CREAT | os.O_EXCL |
                             OPEN_FLAGS, 0o600, dir_fd=directory)
                try:
                    os.fchmod(fd, 0o644)
                finally:
                    os.close(fd)
            elif name == "symlink-lock":
                os.symlink(leaves["Preview"], leaves["SubmissionLock"], dir_fd=directory)
            elif name in ("truncated-consumed", "bad-consumed-mac"):
                self.seed_bad_consumed(fixture, name, leaves["Consumed"])
                expected["Consumed"] = "Partial" if name == "truncated-consumed" else "Invalid"
            elif name == "current-right":
                raw = fixture.invoke(("drop-race-create-post-right",), capability=fixture.files.pin())
                require(physical_terminal(raw) == b"", "unexpected current-right fixture output")

            with observe_peer(journey.peer) as observation:
                initial = fixture.prefix(expected)
                before = inventory(directory)
                now = journey.clock + 301 if name == "unused-expiry" else None
                terminal = fixture.apply(1, now=now)
                journey.peer.drain()
                peer = observation.snapshot()
                final = fixture.prefix(expected)
                after = inventory(directory)
                event_files, tickets = fixture.files.read()
                fixture.binding.update(fault=name, fault_before=initial, final=final, ticket_count=tickets,
                                       fault_inventory_before=before, fault_inventory_after=after, now=now)
                prediction = self.attempt(name, "audit", lambda: race_oracle.audit_fault(
                    event_file=event_files[0], binding=fixture.files.bindings[0],
                    fixture=fixture.binding, peer=peer))
                if prediction is None:
                    self.failure(name, "prediction", "insufficient fault evidence")
                else:
                    self.record(name, "prediction", value=prediction)
                self.record(name, "terminal", value=terminal_summary(terminal))
                self.attempt(name, "zero-peer", lambda: check_zero_peer(peer))
                allowed = {leaves["SubmissionLock"]} if name == "unused-expiry" else set()
                check_inventory(before, after, allowed)
                require(initial == final, "fault changed authenticated journal")
                if name in ("current-right", "unused-expiry"):
                    exact_terminal(terminal, DENIED, None if name == "current-right" else 0)
                    if name == "unused-expiry":
                        require(leaves["SubmissionLock"] in after, "expiry missed locked freshness check")
                else:
                    exact_terminal(terminal, UNKNOWN, 0)
                if prediction is not None:
                    self.attempt(name, "raw-comparison", lambda: race_oracle.verify_fault(
                        prediction=prediction, terminal=terminal, forbidden=FORBIDDEN))

    @staticmethod
    def seed_bad_consumed(fixture, name, leaf):
        j = fixture.j
        with observe_peer(j.peer) as observation:
            terminal = capture(lambda: j.call(
                j.driver, j.session, j.cert, j.peer, *fixture.args, *fixture.pair,
                now=j.clock, fault="After_Consume@0", terminal=True))
            exact_terminal(terminal, UNKNOWN, 0)
            j.peer.drain()
            check_zero_peer(observation.snapshot())
        fixture.prefix(expected_records(2), held=False)
        directory = fixture.files.directory
        fd = os.open(leaf, os.O_RDWR | OPEN_FLAGS, dir_fd=directory)
        try:
            info = os.fstat(fd)
            require(info.st_mode == stat.S_IFREG | 0o600 and info.st_nlink == 1 and info.st_size > 32
                    and info.st_uid == os.geteuid(), "invalid seeded Consumed file")
            if name == "truncated-consumed":
                os.ftruncate(fd, info.st_size - 1)
            else:
                offset = info.st_size - 1  # The last byte belongs to the stored MAC.
                original = os.pread(fd, 1, offset)
                require(len(original) == 1 and os.pwrite(fd, bytes([original[0] ^ 1]), offset) == 1,
                        "failed to mutate seeded Consumed MAC")
        finally:
            os.close(fd)

    def historical_controls(self):
        for first, second, any_expected, all_expected in (
            (COMPLETE, UNKNOWN, True, False), (UNKNOWN, COMPLETE, True, False),
            (COMPLETE, COMPLETE, True, True), (COMPLETE, DENIED, True, True),
            (DENIED, COMPLETE, True, True), (DENIED, DENIED, False, True),
        ):
            actual = historical([[first], [second]])
            require((actual["any"], actual["all"]) == (any_expected, all_expected),
                    "literal historical predicate self-check")
            self.record("historical-predicates", "control", first=first, second=second, **actual)
        preview, first, second, peer, location, traceback = SAFE4.splitlines()
        require(preview == "observation 0 Complete 0 true"
                and peer == "peer serious_outcomes pending 0 unexpected 0 methods ['POST'] paths ['/2/tweets']"
                and location == "case index 271" and "AssertionError" in traceback, "frozen safe4 excerpt changed")
        verdict = historical([[first.removeprefix("observation ")], [second.removeprefix("observation ")]])
        require(verdict["any"] and not verdict["all"] and verdict["offending_indexes"] == [0],
                "frozen safe4 failure lost")
        self.record("xdiag-safe4", "frozen-negative", **verdict, binary_sha256=SAFE4_DRIVER,
                    source=".riela/incoming/xdiag-safe4.log", lines=[225, 230],
                    wire_body="untested", classification="insufficient evidence")
        self.record("xdiag-attach1", "historical-reference", binary_sha256=ATTACH1_DRIVER,
                    source="xdiag-attach1.log", lines=[34, 38], wire_body="untested",
                    classification="insufficient evidence")

    def controls(self, driver, root, cert, peer, call):
        from journeys import Journey
        from writer_vectors import VECTORS

        case = next(case for case in VECTORS if case.id == 18)
        self.attempt("historical", "controls", self.historical_controls)
        if not self.unrestricted_started:
            self.failure("unrestricted", "fixture", "integrated journey did not reach both applies")
        root.mkdir(mode=0o700)
        controls = ([hold[0] for hold in HOLDS] + ["settled", "peer-held", "stale-missing",
                    "late-outstanding", "wrong-confirmation"] +
                    [f"{at}_{kind}" for at in ("Exclusive", "Written") for kind, _, _, _ in PUBLICATIONS])
        for name in controls:
            for owner in (1, 2):
                label = f"{name}-{owner}"
                self.control_fixture(Journey, label, driver, root, cert, peer, call, case,
                                     lambda j, work: self.pair(name, j, case, work, owner=owner))
        for name in ("current-right", "unused-expiry", "unsafe-lock", "symlink-lock",
                     "truncated-consumed", "bad-consumed-mac"):
            self.control_fixture(Journey, name, driver, root, cert, peer, call, case,
                                 lambda j, work: self.fault(name, j, case, work))

    def control_fixture(self, journey_class, name, driver, root, cert, peer, call, case, invoke):
        def run():
            journey = journey_class(driver, root / name, cert, peer, call)
            try:
                journey.provision("xw", "writer", [(case.id, case.name)])
                invoke(journey, root / (name + "-evidence"))
            finally:
                self.reset_peer(journey.peer)
        self.attempt(name, "fixture", run)
