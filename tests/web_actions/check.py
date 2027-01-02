#!/usr/bin/env python3
"""Gate for the loopback instance writes, run by `verify:web-instance-actions`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch.
Stages: package boundaries, private probe, Lean proof, counted native tests,
public consumer, Quint witnesses, seeded traces and invariant, (in debug, and in
speed with ODIN_CHECK_RELEASE=1)
production replay with corrupted expectations and targeted mutants, real
loopback acceptance with durable read-back, and the fault controls of the
independent oracle. Every stage is a foreground command with a complete log. A log is read back only for a stage whose report is judged,
and the named witness traces are checked against the scenarios written here.
"""
import copy
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = "odin/webactions/model.qnt"
PROOF = "odin/webactions/proofs/Bound.lean"
REPLAY = "tests/web_actions/replay"
MODES = check_modes.select({"debug": ["-debug", "-o:none"], "speed": ["-o:speed"]})
SEED = "12345"
SAMPLES = 20
# The cases tests/web_actions/http.py reports for each binary, in its order.
HTTP_CASES = ["startup", "disabled", "granted", "gates", "lifecycle", "shutdown", "reload", "faults"]
MAX_VERSION = 2 ** 64 - 1
PROBE = "tests/web_actions/probe_private/main.odin"
# The line, name and package of each private access of the probe.
PRIVATE = [(9, "take", "webactions"), (10, "read_string", "webactions"), (11, "accept", "webactions"),
           (12, "select_write", "webhost"), (13, "dispatch_write", "webhost"), (14, "publication_live", "webhost")]
# The statements the proof must establish, written here and not read from it.
TOP_U64 = "18446744073709551615"
THEOREMS = [
    ("version_fits_iff", f"∀ (generation change : Nat), generation ≤ {TOP_U64} → "
                         f"(WebActions.versionFits generation change = true ↔ generation + change ≤ {TOP_U64})"),
    ("accepted_change_increases", "∀ (generation : Nat), WebActions.versionFits generation 1 = true → "
                                  "generation < WebActions.advance generation 1"),
    ("unchanged_preserves", "∀ (generation : Nat), WebActions.advance generation 0 = generation"),
    ("refused_preserves", "∀ (generation change : Nat), WebActions.versionFits generation change = false → "
                          "WebActions.advance generation change = generation"),
]
AXIOMS = {"propext", "Classical.choice", "Quot.sound"}
# The #guard rows the proof must hold: only the last addition leaves u64.
VECTORS = [(0, 0, "true"), (0, 1, "true"), (MAX_VERSION - 1, 1, "true"), (MAX_VERSION, 0, "true"),
           (MAX_VERSION, 1, "false")]
TESTS = {
    "webactions": ["routes_match_only_the_six_shapes", "bodies_need_exact_string_members",
                   "transitions_reserve_one_session_and_replay_receipts",
                   "failed_effects_and_exhaustion_change_nothing", "replies_carry_only_public_values"],
    "webcli": ["host_options_take_separate_or_attached_values", "bad_arguments_are_usage_errors",
               "probes_and_help_are_exact", "store_selectors_are_paired",
               "session_allocation_failures_release_everything",
               "editor_options_need_an_explicit_root_and_profile",
               "configuration_grant_needs_one_absolute_root",
               "session_lock_wait_stops_at_its_limit", "run_root_probe_refuses_a_failed_release",
               "session_allocation_sweep_refuses_faulty_constructors",
               "session_release_failure_is_recorded_apart_from_the_commit",
               "session_release_failure_is_told_after_the_join",
               "session_fixture_refusals_close_once_and_keep_no_session",
               "launch_rechecks_the_privacy_of_the_run_root", "definition_read_refuses_a_file_that_changed",
               "reload_keeps_the_old_plan_when_the_definition_grows",
               "output_stalls_and_setup_failures_are_bounded",
               "output_reaches_a_real_pipe_and_restores_its_flags",
               "directory_count_needs_a_complete_scan",
               "writer_fixture_uses_no_path_after_a_refused_allocation",
               "launch_leaves_a_replaced_run_directory_as_it_is",
               "definition_read_publishes_nothing_after_a_failed_close",
               "a_substituted_store_is_refused_before_any_projection",
               "committed_success_refuses_unfinished_failed_and_other_runs",
               "webcli_catalog_registry_flags_need_the_catalog_and_pair_the_project"],
}
RUNS = ["create", "action", "launch", "cancel", "cancelSession", "reload", "cancelFirst", "staleCompletion",
        "uncertain", "exhausted", "failedSwap", "isolation"]
# name -> (production text, mutated text, witness, the field and state that must diverge first)
MUTANTS = {
    "stale_generation": ("if c.generation != t.generation {return answer(t, .Stale)}",
                         "if c.generation > t.generation {return answer(t, .Stale)}", "launch", "receipt", 5),
    "foreign_session": ("foreign_session := c.kind == .Cancel_Session && c.session != t.session",
                        "foreign_session := false", "cancelSession", "receipt", 4),
    "unbounded_version": ("return change <= max(u64) - generation", "return change <= max(u64)",
                          "exhausted", "receipt", 3),
    "partial_publication": ("if !effected && d.effect != .None {", "if !effected && d.effect == .Signal {",
                            "failedSwap", "receipt", 2),
    "late_completion": ("if !active(t.phase) || session != t.session {return t, false}",
                        "if !active(t.phase) {return t, false}", "staleCompletion", "target", 4),
}
# The last state of launch, where each damaged expectation must first differ.
LAUNCH_LAST = 9
MAPS = ("targets", "launches", "signals", "swaps")
# The most of a report that is read back, and of a failed stage's log that is shown.
REPORT_MAX = 4 * 1024 * 1024
TAIL = 6000
REAP_SECONDS = 10
# How long the descendants of an ended command have to be reaped by the system.
GONE_SECONDS = 1
# The longest one wait for a running command before a recorded stop is looked at.
SLICE_SECONDS = 0.125
# The stops that are held back while a stage owns a command.
STOPS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


# ---- the named runs of model.qnt, written out by hand ----------------------------
# One input is (op, key, kind, gen, session, plan, existing, authority, effected,
# uncertain).

def send(kind, gen=0, session=0, plan=0, key="a:x", existing=False, authority=True, effected=True):
    return ("request", key, kind, gen, session, plan, existing, authority, effected, False)


def settle(session, uncertain=False):
    return ("settle", "a:x", "create", 0, session, 0, False, False, False, uncertain)


INIT = ("init", "a:x", "create", 0, 0, 0, False, False, False, False)
SEEDED = ("seed", "a:x", "create", 0, 0, 0, False, False, False, False)
CREATE, START = send("create", plan=1), send("start", 1)
STARTED_RUN = [CREATE, START, send("run", 2, 7)]
# name -> (inputs after init, decisive observations as (state, what, ...))
SCENARIOS = {
    "create": ([CREATE, CREATE, send("create", plan=1, key="a:y", existing=True)],
               [(1, "out", "created"), (2, "out", "unchanged"), (3, "out", "admitted"),
                (3, "phase", "a:y", "stopped")]),
    "action": ([CREATE, START, START, send("start", 2), send("stop", 2), send("stop", 3), send("run", 3, 7)],
               [(2, "phase", "a:x", "open"), (3, "replayed", True), (4, "out", "unchanged"),
                (5, "phase", "a:x", "stopped"), (6, "out", "unchanged"), (7, "out", "closed")]),
    "launch": ([*STARTED_RUN, send("run", 2, 8), send("run", 1, 8), send("run", 3, 8), send("stop", 3), settle(7),
                send("run", 3, 8)],
               [(3, "out", "accepted"), (3, "launches", "a:x", 1), (4, "replayed", True),
                (4, "launches", "a:x", 1), (5, "out", "stale"), (6, "out", "busy"), (7, "out", "busy"),
                (8, "phase", "a:x", "open"), (9, "launches", "a:x", 2)]),
    "cancel": ([*STARTED_RUN, send("cancel", 3), send("cancel", 3), send("cancel_session", 3, 7), settle(7)],
               [(4, "out", "accepted"), (4, "signals", "a:x", 1), (5, "replayed", True), (5, "signals", "a:x", 1),
                (6, "out", "unchanged"), (7, "gen", "a:x", 3)]),
    "cancelSession": ([*STARTED_RUN, send("cancel_session", 3, 9), send("cancel_session", 3, 7), settle(7),
                       send("cancel_session", 3, 7), send("cancel", 3)],
                      [(4, "out", "unknown_execution"), (5, "out", "accepted"), (7, "replayed", True),
                       (8, "out", "not_running")]),
    "reload": ([CREATE, send("reload", 1, plan=1), send("reload", 1, plan=2), send("reload", 1, plan=1),
                send("start", 2), send("run", 3, 7), send("reload", 4, plan=1)],
               [(2, "out", "unchanged"), (2, "swaps", "a:x", 0), (3, "plan", "a:x", 2), (3, "swaps", "a:x", 1),
                (4, "replayed", True), (7, "out", "busy")]),
    "cancelFirst": ([CREATE, START, send("cancel", 2), send("run", 2, 7)],
                    [(3, "out", "not_running"), (4, "phase", "a:x", "running")]),
    "staleCompletion": ([*STARTED_RUN, settle(9), settle(7), send("run", 3, 8), settle(7)],
                        [(4, "phase", "a:x", "running"), (7, "phase", "a:x", "running")]),
    "uncertain": ([*STARTED_RUN, settle(7, uncertain=True), send("run", 3, 8), CREATE],
                  [(4, "phase", "a:x", "frozen"), (5, "out", "frozen"), (6, "out", "frozen"),
                   (6, "phase", "a:x", "frozen")]),
    "exhausted": ([CREATE, SEEDED, send("start", 1000), send("reload", 1000, plan=2)],
                  [(2, "gen", "a:x", 1000), (3, "out", "exhausted"), (4, "out", "exhausted"),
                   (4, "plan", "a:x", 1)]),
    "failedSwap": ([CREATE, send("reload", 1, plan=2, effected=False), START,
                    send("run", 2, 7, effected=False)],
                   [(2, "out", "unavailable"), (2, "plan", "a:x", 1), (2, "swaps", "a:x", 0),
                    (4, "out", "unavailable"), (4, "launches", "a:x", 0), (4, "phase", "a:x", "open")]),
    "isolation": ([CREATE, send("create", plan=2, key="b:x"), send("start", 1, key="b:y"),
                   send("start", 1, authority=False)],
                  [(2, "isolated"), (3, "out", "unknown"), (4, "out", "forbidden"),
                   (4, "phase", "a:x", "stopped"), (4, "isolated")]),
}


def itf_int(value):
    return int(value["#bigint"]) if isinstance(value, dict) else value


def itf_map(state, name):
    return dict(state[name]["#map"])


def decoded_input(state):
    given, command = state["input"], state["input"]["command"]
    return (given["op"], given["key"], command["kind"], itf_int(command["gen"]), itf_int(command["session"]),
            itf_int(command["plan"]), command["existing"], given["authority"], given["effected"],
            given["uncertain"])


def holds(state, what, *rest):
    if what == "isolated":
        now, before, key = itf_map(state, "targets"), itf_map(state, "prior"), state["input"]["key"]
        return all(now[other] == before[other] for other in now if other != key)
    if what == "out":
        return state["seen"]["receipt"]["out"] == rest[0]
    if what == "replayed":
        return state["seen"]["replayed"] is rest[0]
    key, wanted = rest
    if what == "phase":
        return itf_map(state, "targets")[key]["phase"] == wanted
    if what in ("plan", "gen"):
        return itf_int(itf_map(state, "targets")[key][what]) == wanted
    return itf_int(itf_map(state, what)[key]) == wanted


def witness_problems(name, document):
    """The trace of this name takes exactly its inputs and shows its outcomes."""
    wanted, observations = SCENARIOS[name]
    try:
        states = document["states"]
        inputs = [decoded_input(state) for state in states]
        if inputs != [INIT, *wanted]:
            return [f"{name}: the inputs differ: {inputs}"]
        return [f"{name}: state {at} does not show {what}" for at, *what in observations
                if not holds(states[at], *what)]
    except (KeyError, TypeError, ValueError, IndexError) as error:
        return [f"{name}: malformed trace: {type(error).__name__} {error}"]


def witness_controls(documents):
    """Each decoded witness passes; another run under its name, a run cut before
    its last decisive state and a changed outcome do not."""
    found = [problem for name in RUNS for problem in witness_problems(name, documents[name])]
    if found:
        return found
    damaged = {"create as uncertain": witness_problems("uncertain", documents["create"]),
               "stale completion as cancel first": witness_problems("cancelFirst", documents["staleCompletion"]),
               "cancel first as stale completion": witness_problems("staleCompletion", documents["cancelFirst"])}
    for name in RUNS:
        cut = SCENARIOS[name][1][-1][0]
        damaged[f"{name} cut"] = witness_problems(name, {"states": documents[name]["states"][:cut]})

    def changed(name, at, change):
        state = copy.deepcopy(documents[name]["states"][at])
        change(state)
        states = list(documents[name]["states"])
        states[at] = state
        damaged[f"{name} outcome"] = witness_problems(name, {"states": states})

    changed("uncertain", 4, lambda s: itf_map(s, "targets")["a:x"].update(phase="open"))
    changed("isolation", 2, lambda s: itf_map(s, "targets")["a:x"].update(phase="open"))
    changed("failedSwap", 2, lambda s: itf_map(s, "targets")["a:x"].update(plan={"#bigint": "2"}))
    changed("exhausted", 3, lambda s: s["seen"]["receipt"].update(out="applied"))
    return [f"witness control accepted: {label}" for label, problems in damaged.items() if not problems]


# ---- one stage and its evidence ----------------------------------------------------

def read_report(log, opener=open):
    with opener(log, "rb") as source:
        return source.read(REPORT_MAX + 1)


def read_tail(log, opener=open):
    with opener(log, "rb") as source:
        source.seek(max(0, source.seek(0, os.SEEK_END) - TAIL))
        return source.read(TAIL)


def interruption(number):
    """What a stop raises once nothing is left to clean up."""
    return KeyboardInterrupt() if number == signal.SIGINT else SystemExit(128 + number)


class Stops:
    """SIGINT, SIGTERM and SIGHUP while one stage is owned. The handler only
    records the first one, so no stop can lose the child between its start and
    its handle, end a reaping call, or cut the cleanup and the record short. An
    ignored stop stays ignored. Leaving restores the handlers and then raises the
    recorded stop."""

    def __init__(self, signals):
        self.signals, self.first, self.previous = signals, None, []

    def note(self, number, _):
        if self.first is None:
            self.first = number

    def __enter__(self):
        mask = self.signals.pthread_sigmask(signal.SIG_BLOCK, STOPS)
        try:
            for number in STOPS:
                if self.signals.getsignal(number) != signal.SIG_IGN:
                    self.previous.append((number, self.signals.signal(number, self.note)))
        finally:
            self.signals.pthread_sigmask(signal.SIG_SETMASK, mask)
        return self

    def __exit__(self, *_):
        mask = self.signals.pthread_sigmask(signal.SIG_BLOCK, STOPS)
        try:
            for number, handler in self.previous:
                self.signals.signal(number, handler)
        finally:
            try:
                # A stop still pending is delivered here, to the restored handler.
                self.signals.pthread_sigmask(signal.SIG_SETMASK, mask)
            finally:
                if self.first is not None:
                    raise interruption(self.first)


def group_gone(group, killpg):
    """Whether the process group has no member. Signal 0 delivers nothing, and a
    refused question is an error, not an answer."""
    try:
        killpg(group, 0)
    except ProcessLookupError:
        return True
    return False


def watch_group(group, until, problems, attempt, killpg, clock, sleep):
    """Watches the group of a stage, without ever signalling it, until it is gone
    or until has passed: "gone", "present" or "unknown" when the last question
    failed. The first failed question stays among the problems."""
    failed = False
    while True:
        before = len(problems)
        asked, gone = attempt(lambda: group_gone(group, killpg))
        if asked and gone:
            return "gone"
        if not asked:
            if failed:
                del problems[before:]
            failed = True
        if clock() >= until or not attempt(lambda: sleep(0.01))[0]:
            return "present" if asked else "unknown"


def run_stage(label, command, log, *, fails=False, code=0, timeout=1800, report=False,
              private=False, spawn=subprocess.Popen, opener=open, read=read_report, tail=read_tail, record=print,
              size=os.path.getsize,
              killpg=os.killpg, clock=time.monotonic, sleep=time.sleep, signals=signal):
    """One command with its whole output in log, in a process group of its own,
    so that what it started can be ended with it. The group is signalled only
    while its leader is known not to be reaped, after a timeout or a stop. After
    that its id may name another job, so it is only watched. The record names the
    exit, or says that none was confirmed, and the log on every path. A failed
    private stage tells the size of its output instead of its tail. Only a
    report is read back, and only an unbroken stage with a confirmed exit and a
    group seen gone can pass."""
    log = Path(log).absolute()
    problems, interrupted = [], []

    def attempt(action):
        try:
            return True, action()
        except BaseException as error:
            problems.append(type(error).__name__)
            if not isinstance(error, Exception):
                interrupted.append(error)
            return False, None

    with Stops(signals) as stops:
        process, status = None, None
        _, output = attempt(lambda: opener(log, "xb"))
        if output is not None and stops.first is None:
            _, process = attempt(lambda: spawn([str(c) for c in command], stdout=output, stderr=subprocess.STDOUT,
                                               stdin=subprocess.DEVNULL, cwd=ROOT, process_group=0))
        if process is not None:
            end = clock() + timeout
            # Whether the leader is known not to be reaped, so that its id, which
            # names the group, is still its own.
            owned = True
            while stops.first is None:
                left = end - clock()
                if left <= 0:
                    problems.append(subprocess.TimeoutExpired.__name__)
                    break
                try:
                    status = process.wait(timeout=min(left, SLICE_SECONDS))
                    owned = False
                    break
                except subprocess.TimeoutExpired:
                    continue
                except BaseException as error:
                    # The child may have been reaped before the wait failed.
                    owned = False
                    problems.append(type(error).__name__)
                    if not isinstance(error, Exception):
                        interrupted.append(error)
                    break
            deadline = clock() + REAP_SECONDS
            signalled = owned and status is None
            if signalled and not attempt(lambda: killpg(process.pid, signal.SIGKILL))[0]:
                attempt(process.kill)
            if status is None:
                waited, status = attempt(lambda: process.wait(timeout=max(0, deadline - clock())))
                if not waited:
                    status = process.returncode
            until = deadline if signalled else min(deadline, clock() + GONE_SECONDS)
            seen = watch_group(process.pid, until, problems, attempt, killpg, clock, sleep)
            if seen == "unknown":
                problems.append("group-unobserved")
            elif seen == "present":
                problems.append("group-unconfirmed" if signalled else "descendant-survived")
        if output is not None:
            attempt(output.close)

        def passed():
            return not problems and stops.first is None and status is not None and (
                status != 0 if fails else status == code)

        text = None
        if passed() and report:
            _, data = attempt(lambda: read(log))
            if data is not None and len(data) > REPORT_MAX:
                problems.append(f"report longer than {REPORT_MAX} bytes")
            if passed():
                text = data.decode(errors="replace")
        if stops.first is not None:
            problems.append(f"stopped-{signal.Signals(stops.first).name}")
        good = passed()
        ended = "not started" if process is None else "unconfirmed" if status is None else status
        record(f"{'ok  ' if good else 'FAIL'} {label}: exit {ended}{''.join(' ' + p for p in problems)} log {log}",
               flush=True)
        if interrupted:
            raise interrupted[0]
        if not good:
            if private:
                _, length = attempt(lambda: size(log))
                record(f"{label}: {length} bytes of output kept in {log}", flush=True)
                raise SystemExit(1)
            _, data = attempt(lambda: tail(log))
            if data is not None:
                record(data.decode(errors="replace"), flush=True)
            raise SystemExit(1)
        return text


def stage_controls():
    """run_stage over a recording child, process group, log, readers, clock and
    signal table. No process is started and no signal is delivered."""
    # A wait outcome of a command that runs until it is killed, and of one that
    # cannot be reaped at all.
    hang, stuck = object(), object()
    term, hup, interrupt, ignored = signal.SIGTERM, signal.SIGHUP, signal.SIGINT, signal.SIG_IGN

    class Log:
        def __init__(self, world, refuses):
            self.world, self.size, self.closed, self.refuses = world, 0, 0, refuses

        def write(self, data):
            self.size += len(data)

        def close(self):
            self.closed += 1
            self.world.reach("close")
            if self.refuses:
                raise OSError("close refused")

    class Process:
        pid = 4242

        def __init__(self, world, waits):
            self.world, self.waits, self.timeouts, self.returncode = world, list(waits), [], None

        def wait(self, timeout):
            self.timeouts.append(timeout)
            self.world.reach("wait")
            if self.returncode is not None:
                return self.returncode
            outcome = self.waits[0]
            if outcome is hang or outcome is stuck:
                self.world.now += timeout
                raise subprocess.TimeoutExpired("child", timeout)
            self.waits.pop(0)
            if isinstance(outcome, tuple):  # interrupted after the child was reaped
                outcome, self.returncode = outcome
            if isinstance(outcome, BaseException):
                raise outcome
            self.returncode = outcome
            return outcome

        def release(self):
            if self.waits and self.waits[0] is hang:
                self.waits.pop(0)

        def kill(self):
            self.world.destroyed("child")
            self.release()

    class World:
        """The group of one stage: the child until it is reaped, maybe a host, and
        maybe another job under the same number. Its clock and signal table."""
        def __init__(self, waits, host=False, refused=False, faults=(), vanishes=None, replaced=False,
                     stops=(), hup_ignored=False):
            self.process = Process(self, waits)
            self.host, self.refused, self.faults, self.vanishes = host, refused, list(faults), vanishes
            self.replaced, self.stops = replaced, list(stops)
            self.now, self.probes, self.kills, self.targets, self.spawns = 0.0, 0, [], set(), []
            self.handlers = {interrupt: object(), term: object(), hup: ignored if hup_ignored else object()}
            self.before = dict(self.handlers)
            self.error = None

        def reach(self, point):
            """Delivers the stops scripted for this point to whatever handles them."""
            due = [number for where, number in self.stops if where == point]
            self.stops = [stop for stop in self.stops if stop[0] != point]
            for number in due:
                if self.handlers[number] != ignored:
                    self.handlers[number](number, None)

        def getsignal(self, number):
            return self.handlers[number]

        def signal(self, number, handler):
            previous, self.handlers[number] = self.handlers[number], handler
            return previous

        def pthread_sigmask(self, how, numbers):
            return set()

        def clock(self):
            if self.spawns and not self.process.timeouts:
                self.reach("handoff")
            return self.now

        def sleep(self, seconds):
            self.now += seconds

        def destroyed(self, target):
            # The second value says whether the number was still the child's.
            self.kills.append((target, self.process.returncode is None))
            self.reach("cleanup")

        def killpg(self, group, number):
            self.targets.add(group)
            if number:
                self.destroyed("group")
                if self.refused:
                    raise PermissionError("signal refused")
                self.host = False
                self.process.release()
                return
            self.probes += 1
            if self.faults:
                raise self.faults.pop(0)
            if self.vanishes is not None and self.now >= self.vanishes:
                self.host = False
            if self.process.returncode is not None and not self.host and not self.replaced:
                raise ProcessLookupError

    where = Path("control.log").absolute()

    def stage(waits, refuses=False, data=b"", spawn_error=None, scripted=None, **options):
        world = World(waits, **(scripted or {}))
        log, reads, lines = Log(world, refuses), [], []

        def spawn(_, stdout, **how):
            world.spawns.append(how.get("process_group"))
            if spawn_error is not None:
                raise spawn_error
            stdout.write(b"verbose\n" * 100_000)
            world.reach("spawn")
            return world.process

        def opener(*_):
            world.reach("open")
            return log

        def read(_):
            reads.append("report")
            world.reach("read")
            return data

        def tail(_):
            reads.append("tail")
            return b"the end synthetic-canary"

        def record(line, **_):
            lines.append(line)
            world.reach("record")

        value = None
        world.lines = lines
        try:
            value = run_stage("control", ["child"], where, spawn=spawn, opener=opener, read=read,
                              tail=tail, record=record, size=lambda _: log.size, killpg=world.killpg,
                              clock=world.clock, sleep=world.sleep, signals=world, **options)
        except BaseException as caught:
            world.error = caught
        terminal = [line for line in lines if line.startswith(("ok  ", "FAIL"))]
        if len(terminal) != 1 or world.stops:
            sys.exit(f"control stage: records {terminal}, stops never reached {world.stops}")
        return value, type(world.error), reads, terminal[0], world, log

    def expect(label, got, value, error, reads, line, kills=(), limit=REAP_SECONDS + 1, spawns=(0,)):
        wanted = (value, error, reads, f"{line} log {where}")
        world, log = got[4:]
        if (got[:4] != wanted or log.closed != 1 or world.kills != [(target, True) for target in kills]
                or world.targets - {world.process.pid} or world.now > limit
                or world.spawns != list(spawns) or world.handlers != world.before):
            sys.exit(f"control stage {label}: {got[:4]!r}, wanted {wanted!r}; kills {world.kills}, "
                     f"closes {log.closed}, groups {world.targets}, {world.now} seconds, spawns {world.spawns}")
        return world

    def waited(label, world, wanted):
        if world.process.timeouts != wanted:
            sys.exit(f"control stage {label}: waits {world.process.timeouts}, wanted {wanted}")

    none = type(None)
    passed = "ok   control: exit 0"

    child = expect("status only", stage([0]), None, none, [], passed)
    if child.probes != 1:
        sys.exit(f"control stage: {child.probes} questions about a group that was gone")
    expect("report", stage([0], data=b"r\n", report=True), "r\n", none, ["report"], passed)
    expect("expected failure", stage([1], fails=True), None, none, [], "ok   control: exit 1")
    expect("expected code", stage([1], code=1), None, none, [], "ok   control: exit 1")
    # A private stage with an unexpected exit reads nothing back.
    world = expect("private failure", stage([1], report=True, private=True), None, SystemExit, [],
                   "FAIL control: exit 1")
    # The double's command writes 100 000 lines of eight bytes.
    kept = f"control: 800000 bytes of output kept in {where}"
    if world.lines[1:] != [kept] or any("synthetic-canary" in line for line in world.lines):
        sys.exit(f"control stage private failure: {world.lines}")
    expect("other code", stage([0], code=1), None, SystemExit, ["tail"], "FAIL control: exit 0")
    expect("refusal ended by a signal", stage([-6], code=1, report=True), None, SystemExit, ["tail"],
           "FAIL control: exit -6")
    expect("overlong", stage([0], data=b"x" * (REPORT_MAX + 1), report=True), None, SystemExit,
           ["report", "tail"], f"FAIL control: exit 0 report longer than {REPORT_MAX} bytes")
    expect("close", stage([0], refuses=True, report=True), None, SystemExit, ["tail"],
           "FAIL control: exit 0 OSError")
    expect("spawn failure", stage([0], spawn_error=OSError("no such program")), None, SystemExit, ["tail"],
           "FAIL control: exit not started OSError")

    # A timeout: the whole budget in short waits, one kill of the owned group
    # before the reap, and no pass for a later exit zero.
    late = expect("late", stage([hang, 0], report=True, scripted={"host": True}), None, SystemExit, ["tail"],
                  "FAIL control: exit 0 TimeoutExpired", ["group"], limit=1800 + REAP_SECONDS + 1)
    slices = late.process.timeouts[:-1]
    if late.now < 1800 or max(slices) > SLICE_SECONDS or late.process.timeouts[-1] != REAP_SECONDS:
        sys.exit(f"control stage late: {late.now} seconds, last wait {late.process.timeouts[-1]}")
    short = expect("short budget", stage([hang, 0], timeout=1), None, SystemExit,
                   ["tail"], "FAIL control: exit 0 TimeoutExpired", ["group"])
    waited("short budget", short, [SLICE_SECONDS] * 8 + [REAP_SECONDS])
    expect("reap", stage([stuck], fails=True, timeout=1), None, SystemExit, ["tail"],
           "FAIL control: exit unconfirmed TimeoutExpired TimeoutExpired group-unconfirmed", ["group"],
           limit=1 + REAP_SECONDS + 1)
    expect("signal refused", stage([hang, -9], timeout=1, scripted={"host": True, "refused": True}), None,
           SystemExit, ["tail"], "FAIL control: exit -9 TimeoutExpired PermissionError group-unconfirmed",
           ["group", "child"], limit=1 + REAP_SECONDS + 1)

    # Once the leader may be reaped, or the number may be another job's, nothing
    # is signalled.
    expect("host survives", stage([0], report=True, scripted={"host": True}), None, SystemExit, ["tail"],
           "FAIL control: exit 0 descendant-survived")
    expect("replaced after the reap", stage([0], scripted={"replaced": True}), None, SystemExit, ["tail"],
           "FAIL control: exit 0 descendant-survived")
    expect("interrupted wait", stage([KeyboardInterrupt(), 0], scripted={"host": True}), None,
           KeyboardInterrupt, [], "FAIL control: exit 0 KeyboardInterrupt descendant-survived")
    expect("interrupted after the reap", stage([(KeyboardInterrupt(), 0)], scripted={"host": True}), None,
           KeyboardInterrupt, [], "FAIL control: exit 0 KeyboardInterrupt descendant-survived")
    expect("first question interrupted", stage([0], scripted={"faults": [KeyboardInterrupt()]}), None,
           KeyboardInterrupt, [], "FAIL control: exit 0 KeyboardInterrupt")
    expect("question refused once", stage([0], scripted={"faults": [PermissionError()]}), None, SystemExit,
           ["tail"], "FAIL control: exit 0 PermissionError")
    expect("questions all refused", stage([0], scripted={"faults": [PermissionError()] * 1000}), None,
           SystemExit, ["tail"], "FAIL control: exit 0 PermissionError group-unobserved")
    expect("gone at the end of the grace", stage([0], scripted={"host": True, "vanishes": GONE_SECONDS}),
           None, none, [], passed)

    # Stops are held until the cleanup and the record are done. The first one
    # wins, and none is taken for a spawn failure.
    def stopped(label, waits, stops, error, status, problem, kills=(), exit_code=None, spawns=(0,)):
        got = stage(waits, scripted={"host": bool(kills), "stops": stops})
        world = expect(label, got, None, error, ["tail"], f"FAIL control: exit {status} {problem}", kills,
                       spawns=spawns)
        if exit_code is not None and world.error.code != exit_code:
            sys.exit(f"control stage {label}: exit code {world.error.code}")
        return world

    world = stopped("stop at the start", [hang, -9], [("spawn", term), ("cleanup", interrupt)], SystemExit,
                    -9, "stopped-SIGTERM", ["group"], 128 + term)
    waited("stop at the start", world, [REAP_SECONDS])
    world = stopped("stop before the first wait", [hang, -9], [("handoff", interrupt), ("cleanup", term)],
                    KeyboardInterrupt, -9, "stopped-SIGINT", ["group"])
    waited("stop before the first wait", world, [REAP_SECONDS])
    world = stopped("stop during a wait", [hang, -9], [("wait", hup)], SystemExit, -9, "stopped-SIGHUP",
                    ["group"], 128 + hup)
    waited("stop during a wait", world, [SLICE_SECONDS, REAP_SECONDS])
    stopped("stop during the close", [0], [("close", interrupt)], KeyboardInterrupt, 0, "stopped-SIGINT")
    stopped("stop before the start", [0], [("open", term)], SystemExit, "not started", "stopped-SIGTERM",
            exit_code=128 + term, spawns=())
    got = stage([0], data=b"r\n", report=True, scripted={"stops": [("read", term)]})
    expect("stop during the report", got, None, SystemExit, ["report", "tail"],
           "FAIL control: exit 0 stopped-SIGTERM")
    got = stage([0], scripted={"stops": [("record", hup)]})
    if expect("stop during the record", got, None, SystemExit, [], passed).error.code != 128 + hup:
        sys.exit("control stage: a late stop lost its exit code")
    expect("ignored stop", stage([0], scripted={"stops": [("spawn", hup)], "hup_ignored": True}), None, none,
           [], passed)

    long = b"a" * (REPORT_MAX + 100) + b"END"
    if len(read_report(where, lambda *_: io.BytesIO(long))) != REPORT_MAX + 1:
        sys.exit("control stage: a report was read past its bound")
    shown = read_tail(where, lambda *_: io.BytesIO(long))
    if len(shown) != TAIL or not shown.endswith(b"END"):
        sys.exit("control stage: the tail is not the bounded end")


def suite_problems(declared, names):
    """The declared tests and the listed ones, compared name by name."""
    if sorted(declared) == sorted(names):
        return []
    return [f"missing {sorted(set(names) - set(declared))}, unlisted {sorted(set(declared) - set(names))}"]


# Every line that says something about the outcome of a test run, whole or not.
SUMMARY = re.compile(r"^\s*Finish|tests? (?:was|were) (?:successful|left)|(?:All tests|The test) (?:were|was|failed)|"
                     r"\d+ tests? failed")
# A duration as core:fmt prints it.
DURATION = r"(?:0s|\d+(?:\.\d+)?(?:ns|µs|ms)|(?:(?:\d+h)?\d+m)?\d+(?:\.\d+)?s)"


def finished_problems(text, count):
    """One whole runner summary that says every one of count tests passed, and no
    other or partial one."""
    text = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", text)
    verdict = (f"1 test in {DURATION}\\. The test was successful\\." if count == 1
               else f"{count} tests in {DURATION}\\. All tests were successful\\.")
    said = [line.rstrip("\r") for line in text.split("\n") if SUMMARY.search(line)]
    if len(said) == 1 and re.fullmatch("Finished " + verdict, said[0]) and "No test found for the name" not in text:
        return []
    return [f"no single summary of {count} passed tests: {said}"]


def replay_problems(text, traces):
    """traces is (basename, states) in the order they were given to the replay."""
    wanted = "".join(f"replayed {states} states {name}\n" for name, states in traces)
    return [] if text == wanted else [f"replay report differs: {text[-2000:]!r}"]


def count_problems(witnesses, samples):
    found = []
    if witnesses != len(RUNS):
        found.append(f"{witnesses} witness traces, not {len(RUNS)}")
    if samples != SAMPLES:
        found.append(f"{samples} seeded traces, not {SAMPLES}")
    return found


def line_problems(text, wanted):
    return [] if text == wanted else [f"not only {wanted!r}: {text[-2000:]!r}"]


def divergence_problems(text, field, state):
    return line_problems(text, f"MISMATCH {field} state {state}\n")


def lean_code(text):
    """The source without its comments: line comments and nested block comments."""
    kept, depth, at = [], 0, 0
    while at < len(text):
        pair = text[at:at + 2]
        if pair == "/-":
            depth, at = depth + 1, at + 2
        elif depth and pair == "-/":
            depth, at = depth - 1, at + 2
        elif not depth and pair == "--":
            end = text.find("\n", at)
            at = len(text) if end < 0 else end
        else:
            if not depth or text[at] == "\n":
                kept.append(text[at])
            at += 1
    return "".join(kept)


def active_guards(text):
    """(line index, row) of each #guard row that Lean elaborates. #exit would end
    the file before them. lean_code keeps every newline, so the index is that of
    text too."""
    code = lean_code(text)
    if re.search(r"^\s*#exit\b", code, re.M):
        return []
    found = []
    for at, line in enumerate(code.split("\n")):
        match = re.fullmatch(r"#guard versionFits (\d+) (\d+) == (true|false)", line)
        if match:
            found.append((at, match.groups()))
    return found


def guard_rows(text):
    return [row for _, row in active_guards(text)]


def commented_guards(source):
    """source with a block comment around the lines from its first active #guard
    row to its last, and every other byte as it was."""
    found, lines = active_guards(source), source.split("\n")
    lines.insert(found[-1][0] + 1, "-/")
    lines.insert(found[0][0], "/-")
    return "\n".join(lines)


def obligations(source):
    """A copy of the proof followed by the typed obligations, the axiom audit of
    each theorem and the five decisions, with the lines that name each theorem."""
    lines, named = source.rstrip("\n").split("\n"), {}
    for name, statement in THEOREMS:
        lines.append(f"example : {statement} := @WebActions.{name}")
        typed = len(lines)
        lines.append(f"#print axioms WebActions.{name}")
        named[name] = (typed, len(lines))
    for generation, change, _ in VECTORS:
        lines.append(f'#eval IO.println s!"decision {generation} {change} '
                     f'{{WebActions.versionFits {generation} {change}}}"')
    return "\n".join(lines) + "\n", named


def proof_problems(text):
    """The whole output of the checked copy: one audit per theorem over the
    allowed axioms, then the five decisions, and nothing else."""
    lines = text.splitlines()
    if len(lines) != len(THEOREMS) + len(VECTORS):
        return [f"proof evidence differs: {text[-2000:]!r}"]
    found = []
    for (name, _), line in zip(THEOREMS, lines):
        head = f"'WebActions.{name}' "
        if line == head + "does not depend on any axioms":
            continue
        used = re.fullmatch(re.escape(head) + r"depends on axioms: \[([^\]]*)\]", line)
        if not used or not set(used[1].split(", ")) <= AXIOMS:
            found.append(f"axiom audit of {name}: {line!r}")
    decisions = [f"decision {generation} {change} {fits}" for generation, change, fits in VECTORS]
    if lines[len(THEOREMS):] != decisions:
        found.append(f"decisions differ: {lines[len(THEOREMS):]}")
    return found


def diagnostics(text):
    """([file, line, severity, message lines] of each Lean diagnostic, the lines
    that belong to none and are no evidence). A diagnostic ends at the next one
    or at an evidence line of the obligations."""
    found, stray, current = [], [], None
    for line in text.splitlines():
        match = re.match(r"(.+?\.lean):(\d+):\d+: (error|warning)(?:\([\w.]+\))?: ?(.*)$", line)
        if match:
            current = [match[1], int(match[2]), match[3], [match[4]]]
            found.append(current)
        elif line.startswith(("'WebActions.", "decision ")):
            current = None
        elif re.match(r"(error|warning)\b|.*: (error|warning)[:(]", line):
            stray.append(line)
        elif current:
            current[3].append(line)
        elif line:
            stray.append(line)
    return found, stray


def refusal_problems(text, path, kind, theorem, named):
    """Lean refused the copy at path for the damage of this kind to theorem:
    "Missing" is the unknown name at its typed use, and maybe at its audit,
    "Weakened" the type mismatch at its typed use that the extra premise makes.
    named is the (typed, audit) lines of theorem in that copy."""
    typed, audit = named
    name = f"WebActions.{theorem}"
    found, stray = diagnostics(text)

    def intended(row, message):
        body = "\n".join(message).strip()
        if kind == "Missing":
            return body == {typed: f"Unknown identifier `{name}`", audit: f"Unknown constant `{name}`"}.get(row)
        given, separator, expected = body.partition("but is expected to have type")
        return bool(row == typed and body.startswith("Type mismatch") and separator and name in given
                    and "has type" in given and "generation < 1" in given and "generation < 1" not in expected)

    rows = [row for _, row, _, _ in found]
    if (not stray and typed in rows and len(rows) == len(set(rows))
            and all(where == str(path) and severity == "error" and intended(row, message)
                    for where, row, severity, message in found)):
        return []
    return [f"not only the {kind} refusal of {name} at line {typed}: {text[-2000:]!r}"]


def probe_problems(text):
    """Exactly the six private-access errors of the probe, each at its line, and
    no other diagnostic."""
    found = []
    for line in text.splitlines():
        match = re.match(r"(?:(.*)\((\d+):\d+\) )?((?:Syntax )?Error|Warning): (.*)$", line)
        if match:
            where, row, kind, message = match.groups()
            found.append((int(row or 0), kind, bool(where) and where.endswith(PROBE), message.rstrip()))
    wanted = [(row, "Error", True, f"'{name}' is not exported by '{package}'") for row, name, package in PRIVATE]
    return [] if sorted(found) == wanted else [f"private probe diagnostics differ: {found}"]


def releases(*names):
    """The record of these releases, then of an allocation tracker that saw
    nothing live and no bad free and was destroyed."""
    return "".join(f"release {name}\n" for name in names) + "outstanding 0 bad 0\ntracker destroyed\n"


# What a read of a finished run releases, in order.
READ_RELEASES = ("workspace", "workspace", "owner", "plan", "source", "directory", "name")


def held_report(reads, *failures):
    """The whole output of a faulted hold: one release of each handle, and each
    failure."""
    end = "".join(f"oracle: {failure}\n" for failure in failures)
    return f"held\nreads {reads}\n" + releases("lock", "directory", "name") + end


def private_difference(what, text, code, log):
    """What a differing oracle output is told as: its size and where it is, never
    its content. text is decoded with replacements, so the size is that of the
    completed private log when there is one."""
    size = os.path.getsize(log) if log else len(text.encode())
    return [f"{what}: exit {code}, output of {size} bytes differs, log {log}"]


def oracle_problems(label, text, wanted, code=0, log=None):
    return [] if text == wanted else private_difference(f"{label}, wanted {wanted!r}", text, code, log)


def sweep_problems(text, log=None):
    """Every row had exactly its one allocation refused, and ended with nothing
    outstanding, no bad free and no report that differs from the clean one."""
    lines = text.splitlines()
    head = re.fullmatch(r"allocations (\d+)", lines[0]) if lines else None
    if not head or len(lines) != int(head[1]) + 1:
        return private_difference("oracle-allocation", text, 0, log)
    rows = [re.fullmatch(rf"allocation {at} (refused|reported) hits 1 outstanding 0 bad 0", line)
            for at, line in enumerate(lines[1:], 1)]
    if not all(rows):
        return private_difference("oracle-allocation", text, 0, log)
    # The name, the definition and both workspaces cannot be done without.
    refused = [row[1] for row in rows].count("refused")
    if refused >= 4 and rows[0][1] == "refused":
        return []
    return private_difference(f"oracle-allocation: only {refused} allocations were refused", text, 0, log)


def direct_read_wanted(text):
    """The oracle's read of a run that kept the literal text, derived here: the
    size and digest of its UTF-8 bytes, under the given definition and policy."""
    data = text.encode("utf-8")
    return (f"cause=Succeeded\nsink_size={len(data)}\nsink={hashlib.sha256(data).hexdigest()}\n"
            "definition_matches=true\npolicy_matches=true\n")


def direct_read_problems(text, literal, log=None):
    return oracle_problems("oracle-read", text, direct_read_wanted(literal), 0, log)


def vector_problems(rows):
    wanted = [(str(generation), str(change), fits) for generation, change, fits in VECTORS]
    return [] if sorted(rows) == sorted(wanted) else [f"Lean decision vectors differ: {rows}"]


def vectors_report_problems(text):
    return [] if text == f"vectors {len(VECTORS)}\n" else [f"vector report differs: {text[-2000:]!r}"]


def completion_problems(text, modes):
    """Every case of every binary reports once, in order, and nothing else does."""
    wanted = "".join(f"ok {mode} {case}\n" for mode in modes for case in HTTP_CASES)
    return [] if text == wanted else [f"HTTP journey report differs: {text[-2000:]!r}"]


def require_clean(problems):
    if problems:
        sys.exit("\n".join(problems))


def self_test():
    """Each verdict accepts the honest report and refuses each damaged one."""
    def expect(label, honest, damaged):
        if honest:
            sys.exit(f"control {label}: the honest input was refused: {honest}")
        accepted = [name for name, problems in damaged.items() if not problems]
        if accepted:
            sys.exit(f"control {label}: accepted {accepted}")

    stage_controls()
    if sorted(SCENARIOS) != sorted(RUNS):
        sys.exit("control: the scenarios do not name the runs")
    names = ["a", "b", "c"]
    expect("tests", suite_problems(["c", "a", "b"], names),
           {"omission": suite_problems(["a", "b"], names), "substitution": suite_problems(["a", "b", "d"], names)})
    for count in (len(TESTS["webactions"]), 8, len(TESTS["webcli"])):
        done = f"Finished {count} tests in 1.5ms. All tests were successful.\n"
        for duration in ("850µs", "12.345s", "1m2.5s"):
            require_clean(finished_problems(done.replace("1.5ms", duration), count))
        require_clean(finished_problems("\x1b[32m" + done, count))
        partial = f"Finished {count} tests in 1."
        expect("summary", finished_problems(done, count),
               {"cut": finished_problems(done.split(" All")[0], count), "silence": finished_problems("", count),
                "other count": finished_problems(done.replace(f" {count} ", f" {count - 1} "), count),
                "cut before": finished_problems(partial + "\n" + done, count),
                "cut after": finished_problems(done + partial, count),
                "two verdicts": finished_problems(done + done, count),
                "contradiction": finished_problems(done + "1 test failed.\n", count),
                "junk duration": finished_problems(done.replace("1.5ms", "soon"), count),
                "unknown name": finished_problems('No test found for the name: "x"\n' + done, count)})
    traces = [("a.itf.json", 3), ("b.itf.json", 4)]
    first, second = "replayed 3 states a.itf.json\n", "replayed 4 states b.itf.json\n"
    expect("replay", replay_problems(first + second, traces),
           {"silence": replay_problems("", traces), "duplicate": replay_problems(first + first + second, traces),
            "missing": replay_problems(first, traces), "order": replay_problems(second + first, traces),
            "name": replay_problems(first + second.replace("b.", "c."), traces),
            "count": replay_problems(first.replace("3", "2") + second, traces)})
    expect("trace counts", count_problems(len(RUNS), SAMPLES),
           {"19 samples": count_problems(len(RUNS), 19), "11 witnesses": count_problems(11, SAMPLES)})
    line = "MISMATCH target state 9\n"
    expect("divergence", divergence_problems(line, "target", 9),
           {name: divergence_problems(text, "target", 9) for name, text in {
               "field": "MISMATCH effects state 9\n", "step": "MISMATCH target state 8\n",
               "extra": line + "more\n", "no newline": line[:-1], "silence": "",
               "crash": "Segmentation fault\n", "decode": "DECODE state x\n"}.items()})
    rows = [(str(generation), str(change), fits) for generation, change, fits in VECTORS]
    expect("vectors", vector_problems(rows),
           {"duplicate": vector_problems(rows[:4] + rows[:1]),
            "inverted": vector_problems(rows[:4] + [(*rows[4][:2], "true")])})
    expect("vector report", vectors_report_problems("vectors 5\n"),
           {"silence": vectors_report_problems(""), "four": vectors_report_problems("vectors 4\n")})
    errors = [f"/a checkout/{PROBE}({row}:6) Error: '{name}' is not exported by '{package}'\n"
              f"\t_ = {package}.{name}\n\t    ^\n" for row, name, package in PRIVATE]
    genuine = "".join(errors)
    expect("probe", probe_problems(genuine),
           {"unrelated": probe_problems(genuine + f"/a checkout/{PROBE}(5:1) Error: Undeclared name: x\n"),
            "unplaced": probe_problems(genuine + "Error: out of memory\n"),
            "duplicate": probe_problems(genuine + errors[0]),
            "omission": probe_problems("".join(errors[1:])),
            "substitution": probe_problems(genuine.replace("'take' is", "'commit' is")),
            "other file": probe_problems(genuine.replace("probe_private/", "consumer/")),
            "silence": probe_problems("")})
    active = "".join(f"#guard versionFits {generation} {change} == {fits}\n" for generation, change, fits in VECTORS)
    prefix, suffix = "/-- doc -/\n-- The `#guard` rows are run.\n\n", "\nend X\n"
    fixture = prefix + active + suffix
    hidden = commented_guards(fixture)
    if (len(guard_rows(fixture)) != len(VECTORS) or hidden != prefix + "/-\n" + active + "-/\n" + suffix
            or guard_rows(hidden)):
        sys.exit("control: the guard mutation does not comment exactly the active rows")
    expect("active guards", vector_problems(guard_rows("/-- doc -/\n" + active)),
           {"block": vector_problems(guard_rows("/- /- nested -/\n" + active + "-/\n")),
            "line": vector_problems(guard_rows("".join("-- " + row + "\n" for row in active.splitlines()))),
            "exit": vector_problems(guard_rows("#exit\n" + active))})
    audit = "".join(f"'WebActions.{name}' depends on axioms: [propext, Quot.sound]\n" for name, _ in THEOREMS)
    decided = "".join(f"decision {generation} {change} {fits}\n" for generation, change, fits in VECTORS)
    expect("proof evidence", proof_problems(audit + decided),
           {"missing audit": proof_problems(audit.split("\n", 1)[1] + decided),
            "missing decision": proof_problems(audit + decided.split("\n", 1)[1]),
            "warning": proof_problems("warning: unused variable\n" + audit + decided),
            "axiom": proof_problems(audit.replace("Quot.sound", "sorryAx", 1) + decided),
            "inverted": proof_problems(audit + decided.replace("false", "true"))})
    theorem, named = "unchanged_preserves", (7, 8)
    absent, weak = "/a b/Missing.lean", "/a b/Weakened.lean"
    evidence = "'WebActions.refused_preserves' depends on axioms: [propext]\ndecision 0 0 true\n"
    unknown = f"{absent}:7:57: error(lean.unknownIdentifier): Unknown identifier `WebActions.{theorem}`\n"
    audited = f"{absent}:8:14: error(lean.unknownIdentifier): Unknown constant `WebActions.{theorem}`\n"
    mismatch = (f"{weak}:7:57: error: Type mismatch\n  @WebActions.{theorem}\nhas type\n"
                "  forall (generation : Nat), generation < 1 -> WebActions.advance generation 0 = generation\n"
                "but is expected to have type\n"
                "  forall (generation : Nat), WebActions.advance generation 0 = generation\n")
    for label, kind, path, honest in (("missing", "Missing", absent, unknown + evidence),
                                      ("missing and audit", "Missing", absent, unknown + audited + evidence),
                                      ("weakened", "Weakened", weak, mismatch + evidence)):
        def refusal(text, path=path, kind=kind, theorem=theorem, named=named):
            return refusal_problems(text, path, kind, theorem, named)

        other = mismatch if kind == "Missing" else unknown
        first = honest.split("\n", 1)[0]
        expect("proof refusal " + label, refusal(honest), {
            "other kind": refusal(other.replace(weak if kind == "Missing" else absent, path) + evidence),
            "path": refusal(honest, path="/a b/Other.lean"),
            "theorem": refusal(honest, theorem="refused_preserves"),
            "position": refusal(honest, named=(9, 10)),
            "warning": refusal(f"{path}:2:0: warning: unused variable\n" + honest),
            "same line elsewhere": refusal(honest + f"/a b/Other.lean:7:0: error: unknown\n"),
            "generic": refusal(f"{path}:7:57: error: failed\n" + evidence),
            "unplaced": refusal(honest + "error: out of memory\n"),
            "repeated": refusal(first + "\n" + honest),
            "another error": refusal(honest + f"{path}:2:0: error: unknown\n"),
            "silence": refusal("")})
    row = "refused hits 1 outstanding 0 bad 0"
    sweep = "allocations 4\n" + "".join(f"allocation {at} {row}\n" for at in range(1, 5))
    fifth = sweep.replace("allocations 4", "allocations 5") + "allocation 5 reported hits 1 outstanding 0 bad 0\n"
    require_clean(sweep_problems(fifth))
    expect("allocations", sweep_problems(sweep),
           {"missed injection": sweep_problems(fifth.replace("5 reported hits 1", "5 reported hits 0")),
            "refused twice": sweep_problems(fifth.replace("5 reported hits 1", "5 reported hits 2")),
            "leak": sweep_problems(sweep.replace("3 " + row, "3 refused hits 1 outstanding 1 bad 0")),
            "bad free": sweep_problems(sweep.replace("3 " + row, "3 refused hits 1 outstanding 0 bad 1")),
            "partial": sweep_problems(sweep.replace(f"allocation 4 {row}\n", "")),
            "differs": sweep_problems(sweep.replace("2 refused", "2 differs")),
            "tolerated": sweep_problems(sweep.replace("refused", "reported")),
            "silence": sweep_problems("")})
    canary = "cause=synthetic-canary\n"
    for label, problems in (("oracle comparison", oracle_problems("oracle-missing", canary, "missing\n")),
                            ("sweep report", sweep_problems(canary)),
                            ("sweep row", sweep_problems("allocations 1\n" + canary))):
        if not problems or "synthetic-canary" in "".join(problems) or "bytes" not in problems[0]:
            sys.exit(f"control {label}: passed or told its input")
    # A size in characters, another size or one wrong digit is refused.
    literal = "synthetic-\u00e9\u6f22"
    direct = direct_read_wanted(literal)
    digit = direct.index("sink=") + len("sink=")
    wrong = direct[:digit] + ("0" if direct[digit] != "0" else "1") + direct[digit + 1:]
    expect("direct read", direct_read_problems(direct, literal),
           {"character count": direct_read_problems(direct.replace("sink_size=15", "sink_size=12"), literal),
            "other size": direct_read_problems(direct.replace("sink_size=15", "sink_size=16"), literal),
            "digit": direct_read_problems(wrong, literal),
            "definition": direct_read_problems(direct.replace("definition_matches=true", "definition_matches=false"),
                                               literal)})
    # The size told is that of the private log, not of its decoded text.
    with tempfile.TemporaryDirectory() as folder:
        report = Path(folder) / "report.log"
        report.write_bytes(b"\xff")
        said = oracle_problems("oracle-one-byte", "\ufffd", "missing\n", 1, report)
        few = ("allocations 4\nallocation 1 refused hits 1 outstanding 0 bad 0\n" +
               "".join(f"allocation {at} reported hits 1 outstanding 0 bad 0\n" for at in range(2, 5)))
        report_of_few = Path(folder) / "few.log"
        report_of_few.write_text(few)
        refusals = sweep_problems(few, report_of_few)
        for label, problems, parts in (
                ("one byte", said, ("oracle-one-byte", "exit 1", "output of 1 bytes", str(report))),
                ("few refusals", refusals, ("oracle-allocation", "only 1 allocations were refused", "exit 0",
                                            f"output of {len(few)} bytes", str(report_of_few)))):
            text = "".join(problems)
            if len(problems) != 1 or not all(part in text for part in parts) or "\ufffd" in text or "hits" in text:
                sys.exit(f"control private size, {label}: {len(problems)} problems")
    read = releases(*READ_RELEASES) + "oracle: result read\n"
    expect("oracle releases", oracle_problems("read", read, read),
           {name: oracle_problems("read", text, read) for name, text in {
               "missing release": read.replace("release owner\n", ""),
               "one workspace": read.replace("release workspace\n", "", 1),
               "repeated release": "release plan\n" + read,
               "leak": read.replace("outstanding 0", "outstanding 1"),
               "bad free": read.replace("bad 0", "bad 1"),
               "tracker left": read.replace("tracker destroyed\n", ""),
               "success": read + "cause=Succeeded\n"}.items()})
    report = "".join(f"ok debug {case}\n" for case in HTTP_CASES)
    expect("completions", completion_problems(report, ["debug"]),
           {"silence": completion_problems("", ["debug"]),
            "missing": completion_problems(report.replace("ok debug faults\n", ""), ["debug"])})


def proof_copies(run, work):
    """The checked copy of the proof and its damaged copies, through the pinned
    Lean itself, so that the whole evidence is in the log."""
    where = run("lean-where", ["mise", "where", "github:leanprover/lean4"], report=True).strip().splitlines()
    install = Path(where[-1] if where else "")
    binary = next((p for p in (install / ".mise-bins/lean", install / "bin/lean") if p.is_file()), None)
    if not install.is_absolute() or binary is None:
        sys.exit("missing prerequisite: the pinned lean")
    source = (ROOT / PROOF).read_text()

    def check(label, text, **expected):
        path = work / f"{label}.lean"
        path.write_text(text)
        return run(label, [binary, "-DwarningAsError=true", path], report=True, **expected)

    require_clean(vector_problems(guard_rows(source)))
    commented = commented_guards(source)
    if guard_rows(commented) or not vector_problems(guard_rows(commented)):
        sys.exit("control: commented guards were accepted")
    require_clean(proof_problems(check("Obligations", obligations(source)[0])))

    statement = "theorem unchanged_preserves (generation : Nat) :"
    if source.count(statement) != 1:
        sys.exit("control: the weakened theorem is not named once")
    first = source.index("/-- A step without a change")
    after = source.index("/-- A refused step")
    for label, damaged in (
            ("Missing", source[:first] + source[after:]),
            ("Weakened", source.replace(statement, statement[:-2] + " (_small : generation < 1) :"))):
        text, named = obligations(damaged)
        require_clean(refusal_problems(check(label, text, code=1), work / f"{label}.lean", label,
                                       "unchanged_preserves", named["unchanged_preserves"]))


def oracle_controls(run, oracle, work, fixtures):
    """The faults of the oracle, over a private directory and over the finished
    run that http.py named."""
    held = work / "oracle-hold"
    held.mkdir(mode=0o700)
    held.chmod(0o700)

    def output(label, arguments, code=0):
        return run(label, [oracle, *arguments], report=True, private=True, code=code)

    def expect(label, arguments, wanted, code=0):
        text = output(label, arguments, code)
        require_clean(oracle_problems(label, text, wanted, code, run.log))

    expect("oracle-hold", ["hold", held], "held\n")
    expect("oracle-hold-interrupted", ["fault", "read-interrupted", "hold", held], held_report(2))
    for label, fault, failure in (("oracle-hold-read", "read-failed", "read"),
                                  ("oracle-hold-lock", "lock-close", "lock close"),
                                  ("oracle-hold-directory", "directory-close", "directory close")):
        expect(label, ["fault", fault, "hold", held], held_report(1, failure), code=1)
    expect("oracle-hold-read-and-lock", ["fault", "read-failed+lock-close", "hold", held],
           held_report(1, "read", "lock close"), code=1)

    named = json.loads((fixtures / "oracle-run.json").read_text())
    read = ["read", named["directory"], named["id"], named["definition"]]
    absent = ["read", named["directory"], str(int(named["id"]) % (2 ** 63) + 1), named["definition"]]
    # The run http.py named is its first, of the literal synthetic-first.
    require_clean(direct_read_problems(output("oracle-read", read), "synthetic-first", run.log))
    expect("oracle-missing", absent, "missing\n")
    expect("oracle-missing-directory", ["fault", "directory-close", *absent],
           releases("directory", "name") + "oracle: directory close\n", code=1)
    released = releases(*READ_RELEASES)
    expect("oracle-running", ["fault", "running", *read], released + "running\n")
    expect("oracle-replay", ["fault", "replay", *read], released + "oracle: replay\n", code=1)
    expect("oracle-result-read", ["fault", "result-read", *read], released + "oracle: result read\n", code=1)
    expect("oracle-directory", ["fault", "directory-close", *read], released + "oracle: directory close\n", code=1)
    expect("oracle-replay-and-directory", ["fault", "replay+directory-close", *read],
           released + "oracle: replay\noracle: directory close\n", code=1)
    text = output("oracle-allocation", ["fault", "allocation", *read])
    require_clean(sweep_problems(text, run.log))


def terminated(number, _):
    """Ends the run between stages, with the exit a stage gives the same stop."""
    raise interruption(number)


def main():
    faults = fault_controls.wanted("verify:web-instance-actions", [
        (name, "odin/webactions/transition.odin", old) for name, (old, *_) in MUTANTS.items()
    ])
    for number in (signal.SIGTERM, signal.SIGHUP):
        if signal.getsignal(number) != signal.SIG_IGN:
            signal.signal(number, terminated)
    self_test()
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    for tool in ("odin", "quint", "python", "mise"):
        if not shutil.which(tool):
            sys.exit(f"missing prerequisite: {tool}")
    if not (ROOT / ".raven/raven").is_file():
        sys.exit("missing prerequisite: .raven/raven")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="actions.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="web-actions-logs.", dir=ROOT / ".raven"))
    print("logs", logs, flush=True)
    counter = [0]

    def run(label, command, **expected):
        counter[0] += 1
        # The log of the latest stage, for a verdict on its report.
        run.log = logs / f"{counter[0]:02d}-{label}.log"
        return run_stage(label, command, run.log, **expected)

    def deps(label, entry, require=(), forbid=()):
        command = ["python", "-B", DEPS, entry]
        for path in require:
            command += ["--require", path]
        for path in forbid:
            command += ["--forbid", path]
        run("deps-" + label, command)

    deps("webactions", "odin/webactions",
         forbid=["odin/webhost", "odin/webcli", "odin/localweb", "odin/instances", "odin/runstore", "vendor"])
    deps("webhost", "odin/webhost", require=["odin/webactions"],
         forbid=["odin/webcli", "odin/cmd", "odin/flowapi", "odin/runhost", "odin/runstore"])
    deps("webcli", "odin/webcli", require=["odin/webactions", "odin/webhost", "odin/runstore", "odin/runstate"],
         forbid=["odin/cmd", "odin/flowapi", "odin/runhost"])
    deps("consumer", "tests/web_actions/consumer", require=["odin/webactions"], forbid=["odin/webhost", "vendor"])
    deps("replay", REPLAY, require=["odin/webactions"], forbid=["odin/webhost", "vendor"])

    # Exit 1 is the compiler's refusal. A signal or another status is not.
    refused = run("private-probe", ["odin", "check", "tests/web_actions/probe_private", "-vet",
                                    "-max-error-count:20"], code=1, report=True)
    require_clean(probe_problems(refused))

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    proof = re.sub(r"--[^\n]*", "", (ROOT / PROOF).read_text())
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", proof):
            sys.exit(f"proof mentions {hole}")
    proof_copies(run, work)

    for package, names in TESTS.items():
        sources = "".join(p.read_text() for p in (ROOT / "odin" / package).glob("*_test.odin"))
        require_clean(suite_problems(re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M), names))
        qualified = ",".join(f"{package}.{name}" for name in names)
        for mode, option in MODES.items():
            binary = work / f"{package}-{mode}"
            run(f"test-build-{package}-{mode}",
                ["odin", "build", f"odin/{package}", "-build-mode:test", "-vet", *option,
                 "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{binary}"])
            text = run(f"test-{package}-{mode}", [binary, f"-tests:{qualified}"], report=True)
            require_clean(finished_problems(text, len(names)))

    for mode, option in MODES.items():
        run(f"consumer-build-{mode}", ["odin", "build", "tests/web_actions/consumer", "-vet", *option,
                                       f"-out:{work}/consumer-{mode}"])
        run(f"consumer-{mode}", [f"{work}/consumer-{mode}"])

    traces, seeded = work / "traces", work / "seeded"
    traces.mkdir()
    seeded.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=actions", "--match=_run$", "--backend", "rust",
                       f"--seed={SEED}", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-seeded", ["quint", "run", MODEL, "--main=actions", "--invariant=safe", "--max-samples=2000",
                         "--max-steps=40", f"--seed={SEED}", "--backend", "rust", "--n-traces=20",
                         "--out-itf", f"{seeded}/seeded{{seq}}.itf.json", "--verbosity=1"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")
    samples = sorted(seeded.glob("*.itf.json"))
    require_clean(count_problems(len(witnesses), len(samples)))

    replay = work / "replay"
    run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", f"-out:{replay}"])
    # Each trace is decoded once here; the witnesses are kept for their scenarios
    # and the damaged copies.
    documents, counts = {}, []
    for path in [*witnesses, *samples]:
        document = json.loads(path.read_text())
        counts.append((path.name, len(document["states"])))
        if path.parent == traces:
            documents[path.name.removesuffix("_run.itf.json")] = document
    require_clean(witness_controls(documents))
    require_clean(replay_problems(run("replay", [replay, *witnesses, *samples], report=True), counts))
    rows = guard_rows((ROOT / PROOF).read_text())
    require_clean(vector_problems(rows))
    require_clean(vectors_report_problems(
        run("replay-vectors", [replay, "vectors", *(",".join(r) for r in rows)], report=True)))
    # A row is three fields and a literal Boolean, compared with production.
    for label, given, line in (
            ("vector-word", f"{TOP_U64},1,typo", "DECODE vector"),
            ("vector-extra", f"{TOP_U64},1,false,extra", "DECODE vector"),
            ("vector-inverted", "0,0,false", "MISMATCH vector")):
        text = run(label, [replay, "vectors", given], code=1, report=True)
        require_clean(line_problems(text, f"{line} {given}\n"))

    # Each corrupted expectation must be reported as its own failure.
    def copied(label, name, change):
        trace = copy.deepcopy(documents[name])
        change(trace["states"])
        path = work / f"{label}.itf.json"
        path.write_text(json.dumps(trace))
        return path

    def corrupt(label, name, change, line):
        path = copied(label, name, change)
        require_clean(line_problems(run(label, [replay, path], code=1, report=True), line))

    def row(state, name, key="a:x"):
        return next(pair for pair in state[name]["#map"] if pair[0] == key)

    for field, change in (
            ("target", lambda s: row(s, "targets")[1].update(phase="stopped")),
            ("effects", lambda s: row(s, "launches").__setitem__(1, {"#bigint": "9"})),
            ("generation", lambda s: row(s, "targets")[1].update(gen={"#bigint": "9"}))):
        corrupt(f"corrupt-{field}", "launch", lambda states, change=change: change(states[LAUNCH_LAST]),
                f"MISMATCH {field} state {LAUNCH_LAST}\n")

    # `seen` of a row that is no request: init, a settlement and the seed.
    for label, name, at, change in (
            ("seen-effect", "launch", 0, lambda seen: seen.update(effect="launch")),
            ("seen-replayed", "launch", 8, lambda seen: seen.update(replayed=True)),
            ("seen-receipt", "exhausted", 2, lambda seen: seen["receipt"].update(gen={"#bigint": "1"}))):
        corrupt(label, name, lambda states, at=at, change=change: change(states[at]["seen"]),
                f"MISMATCH receipt state {at}\n")

    def pairs(state, name):
        return state[name]["#map"]

    for name in MAPS:
        def duplicate(states, name=name):
            again = copy.deepcopy(row(states[LAUNCH_LAST], name))
            again[1] = {"#bigint": "9"} if name != "targets" else {**again[1], "phase": "frozen"}
            pairs(states[LAUNCH_LAST], name).append(again)

        corrupt(f"map-repeated-{name}", "launch", duplicate, f"DECODE map repeated key {name}\n")
    corrupt("map-foreign", "launch",
            lambda states: pairs(states[LAUNCH_LAST], "signals").append(["c:z", {"#bigint": "0"}]),
            "DECODE map foreign key signals\n")
    corrupt("map-missing", "launch",
            lambda states: pairs(states[LAUNCH_LAST], "swaps").remove(row(states[LAUNCH_LAST], "swaps", "b:y")),
            "DECODE map missing key swaps\n")
    corrupt("map-row", "launch", lambda states: pairs(states[LAUNCH_LAST], "targets").append(["a:x"]),
            "DECODE map row targets\n")

    # `prior` is the state before the step, over all four keys.
    corrupt("prior-phase", "launch", lambda states: row(states[3], "prior")[1].update(phase="stopped"),
            "MISMATCH prior state 3\n")
    corrupt("prior-missing", "launch",
            lambda states: pairs(states[0], "prior").remove(row(states[0], "prior")),
            "DECODE map missing key prior\n")
    # An absent latest command is the model's NOLATEST in every field.
    for label, change in (
            ("sentinel-generation", lambda latest: latest.update(gen={"#bigint": "1"})),
            ("sentinel-receipt", lambda latest: latest["receipt"].update(out="accepted"))):
        corrupt(label, "launch", lambda states, change=change: change(row(states[0], "targets")[1]["latest"]),
                "MISMATCH latest state 0\n")
    # An input outside the model is refused before any transition takes it.
    for label, name, at, change, line in (
            ("init-authority", "launch", 0, lambda given: given.update(authority=True), "DECODE fixed authority\n"),
            ("settle-plan", "launch", 8, lambda given: given["command"].update(plan={"#bigint": "1"}),
             "DECODE fixed plan\n"),
            ("start-plan", "launch", 2, lambda given: given["command"].update(plan={"#bigint": "-1"}),
             "DECODE domain plan\n"),
            ("seed-absent", "exhausted", 2, lambda given: given.update(key="a:y"), "DECODE seed absent\n")):
        corrupt(label, name, lambda states, at=at, change=change: change(states[at]["input"]), line)

    def permute(states):
        for state in states:
            for name in (*MAPS, "prior"):
                pairs(state, name).reverse()

    permuted = copied("map-permuted", "launch", permute)
    require_clean(replay_problems(run("map-permuted", [replay, permuted], report=True),
                                  [(permuted.name, len(documents["launch"]["states"]))]))

    for label, name, at, gen in (("generation-negative", "exhausted", 2, "-1"),
                                 ("generation-above-top", "launch", 0, "1001")):
        corrupt(label, name,
                lambda states, at=at, gen=gen: row(states[at], "targets")[1].update(gen={"#bigint": gen}),
                "DECODE generation bounds\n")
    # Fields that no transition reads: a latest command that is absent, and the
    # command of init, of a settlement and of the seed.
    for label, name, at, find, gen in (
            ("latest-negative", "launch", 0, lambda s: row(s, "targets")[1]["latest"], "-1"),
            ("latest-receipt-above-top", "launch", 0, lambda s: row(s, "targets")[1]["latest"]["receipt"], "1001"),
            ("command-init", "launch", 0, lambda s: s["input"]["command"], "-1"),
            ("command-settle", "launch", 8, lambda s: s["input"]["command"], "1001"),
            ("command-seed", "exhausted", 2, lambda s: s["input"]["command"], "-1")):
        corrupt(label, name,
                lambda states, at=at, find=find, gen=gen: find(states[at]).update(gen={"#bigint": gen}),
                "DECODE generation bounds\n")

    for name, (old, new, witness, field, state) in MUTANTS.items() if faults else ():
        tree = work / f"mutant-{name}"
        package = tree / "odin/webactions"
        package.mkdir(parents=True)
        (tree / REPLAY).mkdir(parents=True)
        for path in (ROOT / "odin/webactions").glob("*.odin"):
            if not path.name.endswith("_test.odin"):
                shutil.copyfile(path, package / path.name)
        shutil.copyfile(ROOT / REPLAY / "main.odin", tree / REPLAY / "main.odin")
        source = (package / "transition.odin").read_text()
        if source.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        (package / "transition.odin").write_text(source.replace(old, new))
        binary = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", tree / REPLAY, *check_modes.plain(), f"-out:{binary}"])
        text = run(f"mutant-{name}", [binary, traces / f"{witness}_run.itf.json"], code=1, report=True)
        require_clean(divergence_problems(text, field, state))

    oracle = work / "oracle"
    run("oracle-build", ["odin", "build", "tests/web_actions/oracle", *check_modes.plain(), "-vet", f"-out:{oracle}"])
    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build",
                             "odin/cmd/noko", "-vet",
                             "-vet-packages:main,webcli,webhost,localweb,webactions", *option,
                             f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    fixtures = work / "http"
    fixtures.mkdir()
    # -I keeps this directory off the module path, where http.py would hide the standard http package.
    report = run("http", ["python", "-IB", "tests/web_actions/http.py", fixtures, oracle, *binaries], report=True)
    require_clean(completion_problems(report, list(MODES)))
    print(report, end="")
    oracle_controls(run, oracle, work, fixtures)
    print("web-instance-actions gate ok; logs", logs)


if __name__ == "__main__":
    main()
