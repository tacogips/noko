"""Native X race journey and driver/oracle coordination."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from dataclasses import asdict, dataclass, replace
from functools import partial
import json
import os
from pathlib import Path
import stat
from subprocess import TimeoutExpired
import sys
from time import monotonic_ns

import race_oracle
from race_bridge_admission import DELETE_POST, verify_right_removed, writer_account
from race_bridge_controls import pair_mutations, rejected, singleton_mutations, terminal_mutations
from race_bridge_inspection import (RECORDS, KINDS, RECORD_BYTES, Inventory, Recipe,
                                    inspect_snapshot, oracle_inventory, unique_json)
from race_oracle_events import decode_events
from race_harness_io import (ATTACH1_DRIVER, FORBIDDEN, OPEN_FLAGS, SAFE4_DRIVER, WAIT_SECONDS,
                             Hold, RaceError, RaceFiles, check_binding, observe_peer, oracle_peer,
                             private_directory, quiet_interval, require)


COMPLETE = "0 Complete 1 true"
UNKNOWN = "1 Unknown 0 false"
DENIED = "2 Denied 0 false"
UNSENT = "1 Unsent 0 false"
SELECTED = b'{"id":"81"}\n'
OVERLAP_ROWS = {
    "busy", "stale-missing", "short-consumed", "missing-action", "short-action",
    "missing-claim", "short-claim", "outstanding", "short-receipt",
}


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
    require(len(output) <= 32768 and not any(secret in output for secret in FORBIDDEN),
            "oversize or prohibited native stdout")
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


def check_prediction(prediction, verdict):
    require(prediction.winner in (1, 2) and len(prediction.roles) == 2, "invalid prediction roles")
    writer = prediction.roles[prediction.winner - 1]
    observer = prediction.roles[2 - prediction.winner]
    require(writer.selected is True and (writer.header, writer.phase) == (COMPLETE, 1)
            and observer.selected is False, "prediction lacks exactly one selected writer")
    overlap = observer.cause in OVERLAP_ROWS
    require(verdict["all"] is not overlap, "literal historical all differs from proved observer row")
    require(observer.header == UNKNOWN if overlap else observer.header in (COMPLETE, DENIED),
            "unrecognized causal prediction")


def oracle_terminal(terminal):
    if terminal is None:
        return race_oracle.Terminal(None, b"", b"")
    return race_oracle.Terminal(terminal["returncode"] if terminal["error"] is None else None,
                                terminal["stdout"], terminal["stderr"])


def expected_records(prefix, partial=None, invalid=None):
    return {kind: ("Partial" if kind == partial else "Invalid" if kind == invalid else
                   "Verified" if index < prefix else "Missing")
            for index, kind in enumerate(RECORDS)}


def check_inventory(before, after, allowed):
    require({name: value for name, value in after.items() if name not in allowed} ==
            {name: value for name, value in before.items() if name not in allowed},
            "unexpected or changed unrelated effects-directory entry")


class Fixture:
    def __init__(self, work, journey, case, args, pair, *, files, prior, account, integrated):
        self.j = journey
        self.args = args
        self.pair = pair
        self.work = work
        self.files = files
        self.reader_bindings = {}
        self.intent, self.confirm = pair[1], pair[3]
        self.status = (*case.argv()[:5], "--status", self.intent)
        self.recipe = Recipe(case, self.intent, self.confirm, journey.clock, self.files.bindings[0].nonce)
        self.source = Inventory(self.files.directory)
        self.account = account
        self.preview = self.prefix(expected_records(1))
        require(self.preview.records[KINDS["Preview"]].commitments[4] ==
                self.recipe.commit(6, self.account.generation_digest()),
                "authenticated Preview generation differs from the independent writer account")
        names = self.recipe.names
        created = {names["Preview"], names["Clock"]}
        if "x-journal-key" not in prior:
            created.add("x-journal-key")
        require(set(self.preview.inventory) - set(prior) == created, "unexpected preview inventory")
        check_inventory(prior, self.preview.inventory, created)
        require(self.preview.locks == ("Missing", "Verified" if integrated else "Missing"),
                "unexpected initial persistent lock inventory")

    def invoke(self, args, *, now=None, capability=None, fault=None):
        self.files.check_bindings(self.files.bindings)
        self.files.image.check(self.j.driver)
        try:
            return capture(lambda: self.j.call(self.j.driver, self.j.session, self.j.cert, self.j.peer,
                                              *args, now=self.recipe.issued if now is None else now,
                                              capability=capability, fault=fault, terminal=True))
        finally:
            self.files.image.check(self.j.driver)

    def operands(self, wrong):
        alternate = "11" * 32 if self.confirm != "11" * 32 else "22" * 32
        return (*self.pair[:3], alternate) if wrong else self.pair

    def apply(self, role, hold=None, wrong=False, now=None):
        return self.invoke((*self.args, *self.operands(wrong)), now=now,
                           capability=self.files.capability(role, hold))

    def inspect(self, *, partial=None):
        env, fds = self.files.pin()
        env["NOKO_X_RACE_NONCE"] = self.recipe.nonce.hex()
        if partial is not None:
            env["NOKO_X_RACE_PARTIAL"] = partial
        terminal = self.invoke(("inspect-race-journal", self.intent, self.confirm), capability=(env, fds))
        raw = physical_terminal(terminal)
        return inspect_snapshot(raw, recipe=self.recipe, source=self.source,
                                identity=self.files.identity, partial=partial)

    def prefix(self, expected, *, partial=None, bad_submission=False):
        observed = self.inspect(partial=partial)
        require(observed.states == expected, "unexpected authenticated journal prefix")
        require(observed.locks[0] == "Invalid" if bad_submission else observed.locks[0] in ("Missing", "Verified"),
                "unexpected submission lock state")
        require(observed.locks[1] in ("Missing", "Verified"), "invalid resource lock state")
        if all(expected[kind] == "Verified" for kind in RECORDS[:5]):
            require(observed.locks == ("Verified", "Verified"), "missing terminal lock evidence")
        if hasattr(self, "preview"):
            require(observed.issued_tick == self.preview.issued_tick
                    and observed.records[KINDS["Preview"]] == self.preview.records[KINDS["Preview"]],
                    "authenticated Preview changed")
        return observed

    def audit_input(self, files, initial, final, records, now, confirms, tickets, *, barriers=(), fault=False):
        recipe = self.recipe
        require(files is self.files and files.bindings[0].nonce == recipe.nonce,
                "fixture uses a different journey binding")
        files.check_bindings(files.bindings)
        leaves = recipe.leaves
        return race_oracle.Fixture(
            uid=os.geteuid(), directory_fd=files.directory_fds,
            issued=recipe.issued, expires=recipe.expires, now=now,
            issued_tick=self.preview.issued_tick, records=records,
            initial=oracle_inventory(recipe, initial.inventory), final=oracle_inventory(recipe, final.inventory),
            confirmation=tuple(recipe.commit(4, bytes.fromhex(confirm)) for confirm in confirms),
            clock=leaves["Clock"], submission=leaves["Submission"], resource=leaves["Resource"],
            resolution=leaves["Resolution"], ticket_count=tickets, barrier_tickets=barriers,
            fault_consumed=leaves["Consumed"] if fault else bytes(32))

    def check_account(self, expected):
        require(writer_account(self.source, self.files.identity, self.recipe.issued, right=expected.right)
                == expected, "isolated writer account changed during evidence collection")
        return True

    def reader(self, name, now, *, status):
        with ExitStack() as stack:
            files = RaceFiles(stack, self.work / name, self.j.session, self.files.image, 1, parent=self.files)
            binding, = files.bindings
            require(name not in self.reader_bindings and binding.invocation not in
                    {prior.invocation for prior in self.reader_bindings.values()},
                    "reader reused a parent-issued invocation")
            self.reader_bindings[name] = binding
            args = self.status if status else (*self.args, *self.pair)
            # The reader inherits the original effects fd and owns its event area and counter.
            terminal = self.invoke(args, now=now, capability=files.capability(1))
            try:
                evidence = files.read()
            except (RaceError, OSError):
                evidence = None
            self.files.pin()
            return ReaderCapture(terminal, evidence, binding)

    def check_reader(self, name, capture):
        require(capture is not None and capture.evidence is not None, "missing sealed reader evidence")
        check_binding(capture.binding, self.reader_bindings.get(name))
        self.files.check_bindings(self.files.bindings)

    def check_settlement(self, initial, final, terminals, peers, now):
        require(final is not None and all(snapshot == final for snapshot in initial),
                "settlement mutated pinned evidence")
        for peer in peers:
            check_zero_peer(peer)
        return race_oracle.Settlement(
            status=oracle_terminal(terminals[0]), apply=oracle_terminal(terminals[1]),
            inventory_after_status=oracle_inventory(self.recipe, initial[0].inventory),
            inventory_after_apply=oracle_inventory(self.recipe, initial[1].inventory),
            status_now=now, apply_now=now, peer_after_status=oracle_peer(peers[0]),
            peer_after_apply=oracle_peer(peers[1]))


def check_peer(peer, case):
    requests = peer["requests"]
    require(len(peer["accepts"]) == len(requests) == 1 and not peer["errors"] and not peer["overflow"]
            and peer["pending"] == peer["unexpected"] == 0, "expected one closed-pair connection")
    request, = requests
    connection, _, accepted_ns = peer["accepts"][0]
    require(request["connection"] == connection and request["method"] == "POST"
            and request["path"] == "/2/tweets" and request["content_type"] == "application/json"
            and request["body"] == b'{"text":"Hi"}' and unique_json(request["body"]) == case.body
            and request["authority"] == "api.x.com" and request["authorized"]
            and request["reply_status"] == 200 and unique_json(request["reply_body"]) == case.provider,
            "wrong peer authority, credential or response")
    require(accepted_ns <= request["head_ns"] <= request["received_ns"] <= request["reply_started_ns"]
            <= request["reply_finished_ns"], "incomplete peer request/reply boundaries")
    if peer["hold"]:
        require(request["received_ns"] < peer["release_ns"] <= request["reply_started_ns"],
                "peer replied outside release boundary")


def historical_take(journey):
    result, = journey.take()
    return result


def historical_wire(result, case, write_wire):
    write_wire(result, case)
    return True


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


@dataclass(frozen=True)
class ReaderCapture:
    terminal: dict
    evidence: tuple | None
    binding: race_oracle.Binding


class RaceCoordinator:
    def __init__(self, report, image, *, diagnostics=None):
        self.report = report
        self.image = image
        self.diagnostics = sys.stderr if diagnostics is None else diagnostics
        self.failed = []
        self.unrestricted_started = False

    def record(self, sample, stage, *, diagnostic=False, **fields):
        # The acceptance receipt has a fixed stage set. The foreground log
        # also retains successful supplemental evidence and predictions.
        output = self.diagnostics if diagnostic else self.report
        output.write(json.dumps({"sample": sample, "stage": stage, **fields}, sort_keys=True) + "\n")
        output.flush()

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

    def mutation(self, sample, name, operation):
        detected = self.attempt(sample, "mutation-" + name, operation)
        self.record(sample, "sensitivity", diagnostic=True, mutation=name, rejected=detected is True)

    @staticmethod
    def reset_peer(peer):
        peer.drain()
        with peer.lock:
            peer.requests.clear()
            peer.content_types.clear()
            peer.script = None
            peer.unexpected = 0

    def prepare(self, stack, work, journey, case, *, count=2, integrated=False):
        from journeys import approval
        args = (*case.argv(), "--correlation", "concurrent")
        files = RaceFiles(stack, work, journey.session, self.image, count)
        source = Inventory(files.directory)
        prior = source.snapshot()
        account = writer_account(source, files.identity, journey.clock)
        with observe_peer(journey.peer) as no_traffic:
            self.image.check(journey.driver)
            try:
                raw = journey.invoke(*args, "--plan", raw=True)
            finally:
                self.image.check(journey.driver)
            header, approval_frame, metadata, eof = raw.split(b"\n")
            require(header == b"0 Complete 0 true" and eof == b"", "malformed race preview terminal")
            coordinates = unique_json(approval_frame)
            require(set(coordinates) == {"intent", "confirm", "issued", "expires"}
                    and type(coordinates["issued"]) is type(coordinates["expires"]) is int
                    and coordinates["issued"] == journey.clock and coordinates["expires"] == journey.clock + 300,
                    "race preview coordinates disagree with fixture")
            projection = unique_json(metadata)
            pair = approval(raw.decode("utf-8").splitlines())
            fixture = Fixture(work, journey, case, args, pair, files=files, prior=prior, account=account,
                              integrated=integrated)
            require(projection == {"operation": "create_post", "phases": 1,
                                   "requestSha256": fixture.recipe.wire.hex(),
                                   "resourceSha256": fixture.recipe.resource.hex()}
                    and type(projection["phases"]) is int, "preview differs from independent recipe")
            fixture.check_account(account)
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
        checkpoints = {}
        trace = {"checkpoints": checkpoints, "status": None, "contender_reaped_ns": None,
                 "barriers": []}

        def hold(role, checkpoint):
            barrier = Hold(stack, checkpoint, fixture.files.next_ticket)
            checkpoints[role] = barrier
            return barrier

        def start(role, barrier=None, wrong=False):
            futures[role] = workers.submit(fixture.apply, role, barrier, wrong)

        def stamp(name):
            trace[name + "_ns"] = monotonic_ns()
            trace[name + "_ticket"] = fixture.files.next_ticket()
            trace["barriers"].append(trace[name + "_ticket"])

        def reap(role):
            result = futures[role].result()
            stamp("contender_reaped" if role == contender else "writer_reaped")
            return result

        def unchanged(expected, *, local_status=False, partial=None):
            before = fixture.prefix(expected, partial=partial)
            start(contender)
            reap(contender)
            after = fixture.prefix(expected, partial=partial)
            require(after == before, "apply changed held authenticated prefix")
            trace["held_prefix"] = before, after
            if local_status:
                peer_before = observation.snapshot()
                trace["status"] = fixture.reader("held-status", fixture.recipe.issued, status=True)
                trace["status_reaped_ns"] = monotonic_ns()
                require(fixture.prefix(expected) == before, "status or inspection changed held evidence")
                trace["status_peer"] = quiet_interval(peer_before, observation.snapshot())

        planned = scheduling_plan(name)
        try:
            if name == "unrestricted":
                # Both invocations are submitted before either future is joined.
                start(1)
                start(2)
                self.unrestricted_started = True
            elif planned is not None:
                checkpoint, expected, _ = planned
                writer = hold(owner, checkpoint)
                start(owner, writer)
                writer.wait()
                partial = name.removeprefix("Exclusive_") if name.startswith("Exclusive_") else None
                unchanged(expected, local_status=name == "Before_Consume@0", partial=partial)
            elif name == "peer-held":
                start(owner)
                require(observation.ready.wait(WAIT_SECONDS), "peer did not receive held POST")
                stamp("peer_ack")
                unchanged(expected_records(4), local_status=True)
            elif name == "settled":
                start(owner)
                reap(owner)
                trace["held_prefix"] = fixture.prefix(expected_records(5))
                start(contender)
            elif name == "wrong-confirmation":
                start(contender, wrong=True)
                reap(contender)
                trace["held_prefix"] = fixture.prefix(expected_records(1))
                start(owner)
            elif name == "stale-missing":
                loser = hold(contender, "Consumed_Missing")
                start(contender, loser)
                loser.wait()
                trace["held_prefix"] = fixture.prefix(expected_records(1))
                start(owner)
                reap(owner)
                fixture.prefix(expected_records(5))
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
                fixture.prefix(expected_records(5))
            else:
                raise RaceError("unrecognized race schedule")
        finally:
            for barrier in checkpoints.values():
                self.attempt(sample, "release", barrier.unblock)
            if observation.hold:
                try:
                    stamp("peer_release")
                finally:
                    observation.unblock()
            for barrier in checkpoints.values():
                trace["barriers"].extend(t for t in (barrier.ack_ticket, barrier.release_ticket) if t is not None)
        return trace

    def pair(self, name, journey, case, work, *, owner=1):
        from journeys import write_wire

        sample = f"{name}-{owner}" if name != "unrestricted" else name
        with ExitStack() as stack:
            fixture = self.prepare(stack, work, journey, case, integrated=name == "unrestricted")
            self.record(sample, "binding", binary_sha256=fixture.files.bindings[0].binary_sha256.hex(),
                        device=fixture.files.identity[0], inode=fixture.files.identity[1])
            journey.script(case.provider)
            with observe_peer(journey.peer, hold=name == "peer-held",
                              ticket=fixture.files.next_ticket) as observation:
                futures = {}
                with ThreadPoolExecutor(max_workers=2) as workers:
                    schedule = self.attempt(sample, "schedule", lambda: self.schedule(
                        sample, name, fixture, workers, futures, owner, observation, stack))
                    terminals = tuple(self.attempt(sample, f"reap-{role}", futures[role].result)
                                      if role in futures else None for role in (1, 2))
                journey.peer.drain()
                final = self.attempt(sample, "post-reap-inspection", lambda: fixture.prefix(expected_records(5)))
                journey.peer.drain()
                peer = observation.snapshot()
            capture_data = self.attempt(sample, "read-evidence", fixture.files.read)
            checkpoints = {}
            if schedule is not None:
                for role, barrier in schedule["checkpoints"].items():
                    self.attempt(sample, f"checkpoint-{role}", barrier.check)
                    checkpoints[role] = barrier.observation()
            self.record(sample, "peer-observation", accepts=peer["accepts"],
                        requests=[{key: request[key] for key in (
                            "connection", "head_ns", "received_ns", "head_ticket", "reply_ticket",
                            "reply_started_ns", "reply_finished_ns")} for request in peer["requests"]],
                        errors=peer["errors"], pending=peer["pending"], unexpected=peer["unexpected"],
                        release_ns=peer["release_ns"], checkpoints=checkpoints,
                        barrier_tickets=None if schedule is None else schedule["barriers"])

            prediction = held_prediction = None
            if final is not None and capture_data is not None and schedule is not None:
                event_files, tickets = capture_data
                confirms = tuple(fixture.operands(name == "wrong-confirmation" and role != owner)[3]
                                 for role in (1, 2))
                oracle_fixture = self.attempt(sample, "pair-binding", lambda: fixture.audit_input(
                    fixture.files, fixture.preview, final, final.records, (fixture.recipe.issued,) * 2,
                    confirms, tickets, barriers=tuple(schedule["barriers"])))
                if oracle_fixture is not None:
                    new = {fixture.recipe.names[kind] for kind in (*RECORDS[1:5], "Submission", "Resource")
                           if fixture.recipe.names[kind] not in fixture.preview.inventory}
                    self.attempt(sample, "unrelated-inventory", lambda: check_inventory(
                        fixture.preview.inventory, final.inventory, new))
                    if self.attempt(sample, "account-inventory", lambda: fixture.check_account(fixture.account)):
                        prediction = self.attempt(sample, "audit", lambda: self.audit_pair(fixture.files,
                            event_files=event_files, bindings=fixture.files.bindings, fixture=oracle_fixture,
                            peer=oracle_peer(peer)))
            if prediction is None:
                self.failure(sample, "prediction", "insufficient evidence")
            else:
                self.record(sample, "prediction", value=dict(winner=prediction.winner, bounds=prediction.bounds,
                                                            roles=[asdict(row) for row in prediction.roles]))
                self.record(sample, "submission-creation", diagnostic=True,
                            role=prediction.submission_creator)
                if name != "unrestricted":
                    self.attempt(sample, "control-prediction", lambda: self.check_control(
                        name, owner, prediction, oracle_fixture, fixture, schedule))
                self.attempt(sample, "native-evidence-sensitivity", lambda: pair_mutations(
                    lambda label, operation: self.mutation(sample, label, operation),
                    audit=partial(self.audit_pair, fixture.files),
                    event_files=event_files, bindings=fixture.files.bindings, fixture=oracle_fixture,
                    peer=oracle_peer(peer), prediction=prediction,
                    held_post_ack=schedule.get("peer_ack_ticket")))
                if schedule["status"] is not None:
                    held_prediction = self.verify_reader(
                        sample, "held-status", fixture, schedule["status"], oracle_fixture,
                        schedule["held_prefix"][0], schedule["status_peer"], fixture.recipe.issued)
            # The pair is sealed and the prediction (or failed audit) is flushed
            # before inspecting either process's terminal. Take uses this same peer.
            verdict = self.historical_sample(sample, terminals)
            taken = self.attempt(sample, "historical-take", lambda: historical_take(journey))
            self.record(sample, "historical_take", diagnostic=True, passed=taken is not None)
            wire_pass = None
            if taken is not None:
                wire_pass = self.attempt(sample, "historical-wire", lambda: historical_wire(
                    taken, case, write_wire))
            self.record(sample, "historical_wire", passed=wire_pass is True, tested=taken is not None)
            self.attempt(sample, "peer", lambda: check_peer(peer, case))
            if not verdict["any"]:
                self.failure(sample, "historical_any", "missing Complete header")
            self.record(sample, "terminals", values=[terminal_summary(t) for t in terminals])
            for role, terminal in enumerate(terminals, 1):
                self.attempt(sample, f"terminal-framing-{role}", lambda: terminal_framing(terminal))

            settlement = self.attempt(sample, "settlement", lambda: self.settle(sample, fixture, final))
            if prediction is not None:
                self.attempt(sample, "historical-replacement", lambda: check_prediction(prediction, verdict))
                self.attempt(sample, "native-terminal-sensitivity", lambda: terminal_mutations(
                    lambda label, operation: self.mutation(sample, label, operation),
                    prediction=prediction, terminals=tuple(map(oracle_terminal, terminals)), forbidden=FORBIDDEN))
                if settlement is not None:
                    self.attempt(sample, "raw-comparison", lambda: race_oracle.verify_pair(
                        prediction=prediction, terminals=tuple(map(oracle_terminal, terminals)),
                        settlement=settlement, forbidden=FORBIDDEN))
                else:
                    for row, terminal in zip(prediction.roles, terminals, strict=True):
                        self.attempt(sample, "raw-comparison", lambda: race_oracle.verify_terminal(
                            row=row, terminal=oracle_terminal(terminal), forbidden=FORBIDDEN))
            if name != "unrestricted" and prediction is not None:
                self.attempt(sample, "scheduled-terminals",
                             lambda: self.check_scheduled(name, owner, terminals, schedule, peer, held_prediction))

    @staticmethod
    def audit_pair(files, *, event_files, bindings, fixture, peer):
        files.check_bindings(bindings)
        return race_oracle.audit_pair(event_files=event_files, bindings=bindings, fixture=fixture, peer=peer)

    @staticmethod
    def audit_fault(files, *, event_file, binding, fixture, peer, fault):
        files.check_bindings((binding,))
        return race_oracle.audit_fault(event_file=event_file, binding=binding, fixture=fixture, peer=peer, fault=fault)

    @staticmethod
    def audit_reader(fixture, name, capture, base, snapshot, peer, *, now, reapply=False):
        fixture.check_reader(name, capture)
        binding = capture.binding
        (raw,), tickets = capture.evidence
        observed = oracle_inventory(fixture.recipe, snapshot.inventory)
        require(all(base.records.get(kind) == record for kind, record in snapshot.records.items()),
                "reader snapshot differs from the authenticated record chain")
        inputs = replace(base, directory_fd=fixture.files.directory_fds[:1], now=(now,),
                         initial=observed, final=observed,
                         confirmation=(fixture.recipe.commit(4, fixture.recipe.confirm),),
                         ticket_count=tickets, barrier_tickets=())
        return race_oracle.audit_status(event_file=raw, binding=binding, fixture=inputs, peer=peer, reapply=reapply)

    def verify_reader(self, sample, label, fixture, capture, base, snapshot, peer, now, *, reapply=False):
        name = label.replace("settlement-", "settled-", 1)

        def audit(evidence):
            return self.audit_reader(fixture, name, evidence, base, snapshot, peer, now=now, reapply=reapply)

        row = self.attempt(sample, label + "-audit", lambda: audit(capture))
        if row is not None:
            self.record(sample, label + "-prediction", diagnostic=True, **asdict(row))

            def audit_changed(binding, raw):
                return audit(replace(capture, binding=binding, evidence=((raw,), capture.evidence[1])))

            singleton_mutations(
                lambda mutation, operation: self.mutation(sample, label + "-" + mutation, operation),
                binding=capture.binding, raw=capture.evidence[0][0], audit=audit_changed)
            self.attempt(sample, label + "-comparison", lambda: race_oracle.verify_terminal(
                row=row, terminal=oracle_terminal(capture.terminal), forbidden=FORBIDDEN))
        return row

    @staticmethod
    def check_reapply_evidence(fixture, capture, peer):
        fixture.check_reader("settled-apply", capture)
        (raw,), tickets = capture.evidence
        stream = decode_events(raw, capture.binding)
        require(stream.directory_fd == fixture.files.directory_fds[0], "reapply used a foreign directory descriptor")
        require({slot.ticket for slot in stream.slots} == set(range(1, tickets + 1)),
                "reapply has missing, duplicate or foreign tickets")
        require(not any(stream.all(code) for code in (2, 5, 32, 34, 35)),
                "settled reapply attempted publication, locking or sending")
        check_zero_peer(peer)
        return True

    def settle(self, sample, fixture, final):
        now = fixture.recipe.issued + 301
        captures, inventories, peers = [], [], []
        for name in ("status", "apply"):
            def collect():
                with observe_peer(fixture.j.peer) as observation:
                    captures.append(self.attempt(sample, "settlement-" + name, lambda: fixture.reader(
                        "settled-" + name, now, status=name == "status")))
                    fixture.j.peer.drain()
                    peer = observation.snapshot()
                    inventories.append(self.attempt(sample, "after-" + name + "-inspection",
                                                    lambda: fixture.prefix(expected_records(5))))
                    fixture.j.peer.drain()
                    peers.append(observation.snapshot())
                    require(peer == peers[-1], "settlement inspection generated peer traffic")

            self.attempt(sample, "settlement-" + name + "-capture", collect)
        require(len(captures) == len(inventories) == len(peers) == 2, "incomplete ordered settlement evidence")
        require(all(capture is not None for capture in captures)
                and captures[0].binding.invocation != captures[1].binding.invocation,
                "settlement needs two separately bound invocations")
        require(final is not None and all(snapshot == final for snapshot in inventories),
                "settlement changed the authenticated final snapshot")
        fixture.check_account(fixture.account)
        for peer in peers:
            check_zero_peer(peer)
        base = fixture.audit_input(fixture.files, final, final, final.records, (now, now),
                                   (fixture.confirm, fixture.confirm), 0)
        clean_reapply = self.attempt(sample, "settlement-apply-evidence", lambda: self.check_reapply_evidence(
            fixture, captures[1], peers[1]))
        if clean_reapply and captures[0].evidence is not None:
            reapply = captures[1]
            for label, changed in (
                ("swapped-reader", replace(captures[0], evidence=reapply.evidence)),
                ("downgraded-grammar", replace(reapply, binding=replace(reapply.binding, lock_grammar=1))),
                ("missing-grammar", replace(reapply, binding=replace(reapply.binding, lock_grammar=None))),
            ):
                self.mutation(sample, "reapply-evidence-" + label, lambda: rejected(
                    lambda: self.check_reapply_evidence(fixture, changed, peers[1]),
                    error=RaceError, detail="parent-issued journey binding"))
        predictions = tuple(self.verify_reader(
            sample, "settlement-" + name, fixture, capture, base, final, oracle_peer(peer), now,
            reapply=name == "apply")
            for name, capture, peer in zip(("status", "apply"), captures, peers, strict=True))
        require(all(prediction is not None for prediction in predictions), "missing settlement prediction")
        status, reapply = (capture.terminal for capture in captures)
        self.record(sample, "settlement-terminals", status=terminal_summary(status), reapply=terminal_summary(reapply),
                    predictions=[asdict(row) for row in predictions])
        for name, terminal in zip(("status", "apply"), (status, reapply), strict=True):
            self.attempt(sample, "settlement-" + name + "-terminal", lambda: exact_terminal(terminal, COMPLETE, 1))
        return self.attempt(sample, "settlement-evidence", lambda: fixture.check_settlement(
            inventories, final, (status, reapply), peers, now))

    def check_control(self, name, owner, prediction, oracle_fixture, fixture, schedule):
        causes = {
            "Before_Consume@0": "busy", "After_Consume@0": "missing-action",
            "After_Action_Claim@0": "missing-claim", "After_Phase_Claim@1": "outstanding",
            "After_Receipt@1": "verified-receipt", "settled": "verified-receipt",
            "peer-held": "outstanding", "stale-missing": "stale-missing",
            "late-outstanding": "outstanding", "wrong-confirmation": "wrong-confirmation",
            "Written_Consumed": "missing-action", "Written_Action": "missing-claim",
            "Written_Claim": "outstanding", "Written_Receipt": "verified-receipt",
        }
        cause = "short-" + name.removeprefix("Exclusive_").lower() if name.startswith("Exclusive_") else causes[name]
        race_oracle.verify_control(prediction=prediction, expected_observer=cause, winner=owner,
                                   issued_overlap=name == "peer-held")
        if name in {hold[0] for hold in HOLDS} | {"peer-held"}:
            before, after = schedule["held_prefix"]
            barrier = schedule["checkpoints"].get(owner)
            if barrier is None:
                acknowledged, released = schedule["peer_ack_ticket"], schedule["peer_release_ticket"]
                checkpoint = "Held_POST"
            else:
                acknowledged, released = barrier.ack_ticket, barrier.release_ticket
                checkpoint = name.removesuffix("@0")
            hold = race_oracle.Hold(acknowledged, schedule["contender_reaped_ticket"], released,
                                    oracle_inventory(fixture.recipe, before.inventory),
                                    oracle_inventory(fixture.recipe, after.inventory))
            race_oracle.verify_hold(prediction=prediction, fixture=oracle_fixture, hold=hold, checkpoint=checkpoint)
        if name.startswith(("Exclusive_", "Written_")):
            barrier = schedule["checkpoints"][owner]
            lo, hi = prediction.bounds[2 - owner]
            require(barrier.ack_ticket < lo <= hi < schedule["contender_reaped_ticket"] < barrier.release_ticket,
                    "publication observer outside its barrier")
            before, after = schedule["held_prefix"]
            kind = name.split("_", 1)[1]
            leaf = fixture.recipe.names[kind]
            published = oracle_fixture.final[fixture.recipe.leaves[kind]]
            entry = before.inventory[leaf].entry
            expected = published.metadata
            require((entry.metadata.device, entry.metadata.inode) == (expected.device, expected.inode)
                    and before == after, "held publication on a different or changed inode")
            if name.startswith("Written_"):
                require(entry == published, "held full write differs from authenticated final bytes")
        if name == "settled":
            require(prediction.bounds[owner - 1][1] < schedule["writer_reaped_ticket"]
                    < prediction.bounds[2 - owner][0], "settled observer started before writer reap")
        if name == "wrong-confirmation":
            require(prediction.bounds[2 - owner][1] < schedule["contender_reaped_ticket"]
                    < prediction.bounds[owner - 1][0], "writer started before denial reap")
        if name in ("stale-missing", "late-outstanding"):
            barrier = schedule["checkpoints"][3 - owner]
            lo, hi = prediction.bounds[owner - 1]
            require(barrier.ack_ticket < lo if name == "stale-missing" else barrier.ack_ticket < hi,
                    "writer did not reach settlement under the held observer")
            require(hi < schedule["writer_reaped_ticket"] < barrier.release_ticket,
                    "writer not reaped within contender barrier")

    @staticmethod
    def check_scheduled(name, owner, terminals, schedule, peer, held_prediction):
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
                require(held_prediction is not None, "missing held status prediction")
                exact_terminal(schedule["status"].terminal, UNSENT, 0)
                require(schedule["status_reaped_ns"] <= interval["release_ns"],
                        "status did not finish within the callback hold")
        elif name == "peer-held":
            require(held_prediction is not None, "missing held status prediction")
            exact_terminal(contender, UNKNOWN, 1)
            exact_terminal(schedule["status"].terminal, UNKNOWN, 1)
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
        self.run_sample("unrestricted", journey, lambda: self.pair(
            "unrestricted", journey, case, journey.session.with_name("race-unrestricted")))

    def run_sample(self, name, journey, operation):
        try:
            self.attempt(name, "fixture", operation)
        finally:
            self.reset_peer(journey.peer)

    @staticmethod
    def provision_submission_lock(fixture, *, unsafe):
        fixture.files.pin()
        directory = fixture.files.directory
        fd = os.open(fixture.recipe.names["Submission"], os.O_WRONLY | os.O_CREAT | os.O_EXCL |
                     OPEN_FLAGS, 0o600, dir_fd=directory)
        try:
            mode = 0o644 if unsafe else 0o600
            os.fchmod(fd, mode)
            info = os.fstat(fd)
            require((info.st_dev & 0xffffffff, info.st_mode, info.st_uid, info.st_nlink, info.st_size) ==
                    (fixture.files.identity[0], stat.S_IFREG | mode, os.geteuid(), 1, 0)
                    and not fixture.source.acl(fd), "unsafe provisioned submission lock")
            if not unsafe:
                os.fsync(fd)
        finally:
            os.close(fd)
        if not unsafe:
            os.fsync(directory)

    def fault(self, name, journey, case, work):
        with ExitStack() as stack:
            fixture = self.prepare(stack, work, journey, case, count=1)
            directory = fixture.files.directory
            leaves = fixture.recipe.names
            expected = expected_records(1)
            if name in ("unsafe-lock", "unused-expiry"):
                self.provision_submission_lock(fixture, unsafe=name == "unsafe-lock")
            elif name == "symlink-lock":
                os.symlink(leaves["Preview"], leaves["Submission"], dir_fd=directory)
            elif name in ("truncated-consumed", "bad-consumed-mac"):
                self.seed_bad_consumed(fixture, name, leaves["Consumed"])
                expected["Consumed"] = "Invalid"

            with observe_peer(journey.peer, ticket=fixture.files.next_ticket) as observation:
                account = fixture.account
                grant_absent = False
                if name == "current-right":
                    fixture.check_account(account)
                    raw = fixture.invoke(("drop-race-create-post-right",), capability=fixture.files.pin())
                    require(physical_terminal(raw) == b"", "unexpected current-right fixture output")
                    account = writer_account(fixture.source, fixture.files.identity, fixture.recipe.issued,
                                             right=DELETE_POST)
                    grant_absent = verify_right_removed(fixture.account, account)
                bad_submission = name in ("unsafe-lock", "symlink-lock")
                initial = fixture.prefix(expected, bad_submission=bad_submission)
                if name == "current-right":
                    require(initial == fixture.preview, "right removal changed the original effects snapshot")
                if name == "unused-expiry":
                    require(initial.locks[0] == "Verified", "unused approval lacks its pre-provisioned lock")
                now = fixture.recipe.issued + (301 if name == "unused-expiry" else 0)
                terminal = fixture.apply(1, now=now)
                journey.peer.drain()
                final = self.attempt(name, "fault-inspection",
                                     lambda: fixture.prefix(expected, bad_submission=bad_submission))
                journey.peer.drain()
                peer = observation.snapshot()
                capture_data = self.attempt(name, "read-evidence", fixture.files.read)
                fixture.check_account(account)
                cause = {"current-right": "missing-grant", "unsafe-lock": "lock-unsafe-mode",
                         "symlink-lock": "lock-symlink"}.get(name, name)
                prediction = None
                if final is not None and capture_data is not None:
                    (event_file,), tickets = capture_data
                    inputs = self.attempt(name, "fault-binding", lambda: fixture.audit_input(
                        fixture.files, initial, final, initial.records, (now,), (fixture.confirm,),
                        tickets, fault=True))
                    if inputs is not None:
                        def audit(binding, raw):
                            return self.audit_fault(
                                fixture.files, event_file=raw, binding=binding,
                                fixture=replace(inputs, grant_absent=grant_absent), peer=oracle_peer(peer), fault=cause)

                        binding, = fixture.files.bindings
                        prediction = self.attempt(name, "audit", lambda: audit(binding, event_file))
                        if prediction is not None:
                            singleton_mutations(lambda label, operation: self.mutation(name, label, operation),
                                                binding=binding, raw=event_file, audit=audit)
                if prediction is None:
                    self.failure(name, "prediction", "insufficient fault evidence")
                else:
                    self.record(name, "prediction", value=asdict(prediction), grant_absent=grant_absent)
                self.record(name, "terminal", value=terminal_summary(terminal))
                self.attempt(name, "zero-peer", lambda: check_zero_peer(peer))
                self.attempt(name, "fault-inventory", lambda: require(
                    initial == final, "fault changed authenticated journal"))
                if prediction is not None:
                    self.attempt(name, "raw-comparison", lambda: race_oracle.verify_terminal(
                        row=prediction, terminal=oracle_terminal(terminal), forbidden=FORBIDDEN))
                    if name in ("current-right", "unused-expiry"):
                        exact_terminal(terminal, DENIED, None if name == "current-right" else 0)
                    else:
                        exact_terminal(terminal, UNKNOWN, 0)

    @staticmethod
    def seed_bad_consumed(fixture, name, leaf):
        j = fixture.j
        with observe_peer(j.peer) as observation:
            terminal = fixture.invoke((*fixture.args, *fixture.pair), fault="After_Consume@0")
            exact_terminal(terminal, UNKNOWN, 0)
            j.peer.drain()
            check_zero_peer(observation.snapshot())
        fixture.prefix(expected_records(2))
        directory = fixture.files.directory
        fd = os.open(leaf, os.O_RDWR | OPEN_FLAGS, dir_fd=directory)
        try:
            info = os.fstat(fd)
            require(info.st_mode == stat.S_IFREG | 0o600 and info.st_nlink == 1 and info.st_size == RECORD_BYTES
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
        for name, driver, source, lines in (
            ("safe4", SAFE4_DRIVER, ".riela/incoming/xdiag-safe4.log", [225, 230]),
            ("attach1", ATTACH1_DRIVER, "xdiag-attach1.log", [34, 38]),
        ):
            data = Path(__file__).with_name(f"race_oracle_{name}.txt").read_bytes()
            extracted = race_oracle.historical_extract(data, name=name)
            headers = [line.removeprefix(b"observation ").decode("ascii") for line in data.splitlines()
                       if line.startswith(b"observation ")][-2:]
            verdict = historical([[header] for header in headers])
            require(verdict["any"] and not verdict["all"] and verdict["offending_indexes"] == [0],
                    "frozen historical failure lost")
            trace = {"traceback": [["xmatrix7.py", "<module>", 82], ["probe.py", "main", 312],
                                   ["xmatrix7.py", "case_only", 78], ["journeys.py", "serious_outcomes", 271]]
                     } if name == "safe4" else {}
            self.record("xdiag-" + name, "frozen-negative" if name == "safe4" else "historical-reference",
                        **verdict, binary_sha256=driver, source=source, lines=lines, evidence=extracted, **trace)

    def inspector_pin_control(self, journey, case, work):
        with ExitStack() as stack:
            fixture = self.prepare(stack, work, journey, case, count=1)
            other = work / "foreign-directory"
            other.mkdir(mode=0o700)
            fd = os.open(other, os.O_RDONLY | os.O_DIRECTORY | OPEN_FLAGS)
            stack.callback(os.close, fd)
            require(private_directory(fd) != fixture.files.identity, "foreign inspector pin aliases fixture")
            args = ("inspect-race-journal", fixture.intent, fixture.confirm)
            with observe_peer(journey.peer) as peer:
                for name, env, fds in (
                    ("foreign-pin", {"NOKO_X_RACE_DIR_FD": str(fd),
                                     "NOKO_X_RACE_NONCE": fixture.recipe.nonce.hex()}, (fd,)),
                    ("missing-nonce", *fixture.files.pin()),
                ):
                    terminal = fixture.invoke(args, capability=(env, fds))
                    require(terminal["error"] is None and terminal["returncode"] == 1
                            and terminal["stdout"] == b"" and len(terminal["stderr"]) <= 1024
                            and all(secret not in terminal["stderr"] for secret in
                                    (*FORBIDDEN, fixture.confirm.encode())), "inspector capability refusal differs")
                    self.record("inspector-pin", name, diagnostic=True, returncode=terminal["returncode"])
                require(fixture.prefix(expected_records(1)) == fixture.preview,
                        "refused inspector capability changed journal")
                journey.peer.drain()
                check_zero_peer(peer.snapshot())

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
        self.control_fixture(Journey, "inspector-pin", driver, root, cert, peer, call, case,
                             lambda j, work: self.inspector_pin_control(j, case, work))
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
