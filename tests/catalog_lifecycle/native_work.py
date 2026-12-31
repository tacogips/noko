#!/usr/bin/env python3
"""Run the Local Work journey against a real hub, private SQLite store and offscreen Desk.

Usage: python3 -B tests/catalog_lifecycle/native_work.py CLI CLI_PROBE DRIVER EVIDENCE
DRIVER is built from tests/catalog_lifecycle/native_work with the existing
NOKO_CATALOG_DURABILITY_PROBE enabled. The flag provides interruption points
only. Every decision is a click on the rendered one-use owner prompt.
"""
from contextlib import ExitStack, contextmanager
import fcntl
import json
import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time

from check import Server, seeded

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "task_command"))
import process as work
from native_repeat import independent_repeat


class Desk:
    def __init__(self, proc, log):
        self.proc = proc
        self.log = log
        self.transcript = bytearray()
        self.unread = bytearray()

    def send(self, line):
        self.proc.stdin.write(line.encode() + b"\n")
        self.proc.stdin.flush()

    def see(self, predicate, seconds=45):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            while b"\n" in self.unread:
                line, _, rest = self.unread.partition(b"\n")
                self.unread = bytearray(rest)
                if predicate(line):
                    return line.decode()
            if not select.select([self.proc.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
                break
            more = os.read(self.proc.stdout.fileno(), 16384)
            if not more:
                break
            self.transcript.extend(more)
            self.unread.extend(more)
        raise AssertionError(f"Missing Desk event in {self.log}")

    def run(self, *commands):
        for command in commands:
            self.send(command)
            self.see(lambda line: line == f"ok {command}".encode())

    def capture_prompt(self):
        self.send("prompt")
        fields = self.see(lambda line: line.startswith(b"proposal ")).split()
        self.see(lambda line: line == b"ok prompt")
        return fields[1:]

    def finish(self, code=0, kill=False):
        if self.proc.poll() is None:
            if kill:
                self.proc.kill()
            else:
                self.send("quit")
        self.wait()
        assert self.proc.returncode == code, self.log
        if not kill:
            assert b"joined\n" in self.transcript, self.log

    def wait(self):
        if self.proc.stdin:
            self.proc.stdin.close()
            self.proc.stdin = None
        try:
            tail, _ = self.proc.communicate(timeout=24)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            tail, _ = self.proc.communicate(timeout=10)
            self.transcript.extend(tail)
            raise
        else:
            self.transcript.extend(tail)
        finally:
            self.log.write_bytes(self.transcript + f"\nexit status: {self.proc.returncode}\n".encode())


class Cut:
    def __init__(self, point, stack):
        self.point = point
        self.event, self.control = None, None
        if not point:
            return
        self.event, write = os.pipe()
        read, self.control = os.pipe()
        for fd in (self.event, write, read, self.control):
            stack.callback(os.close, fd)
        self.inherited = tuple(fcntl.fcntl(fd, fcntl.F_DUPFD, 20) for fd in (write, read))
        for fd in self.inherited:
            stack.callback(os.close, fd)
            os.set_inheritable(fd, True)

    def descriptors(self):
        os.dup2(self.inherited[0], 3)
        os.dup2(self.inherited[1], 4)

    def wait(self):
        assert select.select([self.event], [], [], 15)[0], self.point
        assert os.read(self.event, 2) == b"D\n", self.point

    def release(self):
        os.write(self.control, b"R")


@contextmanager
def launch(driver, home, evidence, name, mode="normal", point=None):
    with ExitStack() as stack:
        cut = Cut(point, stack)
        options = {}
        env = dict(home.env, ASAN_OPTIONS="detect_stack_use_after_return=1")
        if point:
            env["NOKO_CATALOG_DURABILITY_TEST"] = point
            options = dict(close_fds=False, preexec_fn=cut.descriptors)
        proc = subprocess.Popen([driver, str(home.path.parent), mode], env=env,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **options)
        desk = Desk(proc, evidence / f"{name}.log")
        try:
            if point:
                os.write(cut.control, b"NOKODUR1")
            desk.see(lambda line: line == b"ready", 15)
            yield desk, cut
        finally:
            if proc.poll() is None:
                proc.kill()
            if proc.stdout and not proc.stdout.closed:
                desk.wait()


def open_work(desk):
    desk.run("open", "wait open")


def entries(desk):
    return [line.decode().split()[1:] for line in desk.transcript.splitlines() if line.startswith(b"entry ")]


def count_sink(desk, marker=b"local-work-result task-1"):
    return desk.transcript.splitlines().count(marker)


def refusal_cases(driver, home, store, evidence):
    baseline = work.run_rows(store)
    with launch(driver, home, evidence, "denial-stale-and-timeout") as (desk, _):
        open_work(desk)
        desk.run("request")
        first = desk.capture_prompt()
        assert work.run_rows(store) == baseline, "the proposal granted a start"
        desk.run("cancel", "wait refused", "request")
        second = desk.capture_prompt()
        assert first[0] != second[0] and first[1] == second[1] and first[2] != second[2]
        desk.run("stale")
        assert work.run_rows(store) == baseline
        desk.run("wait refused", "absent allow")
        desk.finish()
        assert not entries(desk) and count_sink(desk) == 0
    assert work.run_rows(store) == baseline

    with launch(driver, home, evidence, "close-prompt") as (desk, _):
        open_work(desk)
        desk.run("request", "prompt", "back", "wait closed", "absent allow")
        open_work(desk)
        desk.run("request", "prompt")
        desk.finish()
        assert not entries(desk) and count_sink(desk) == 0
    assert work.run_rows(store) == baseline

    with launch(driver, home, evidence, "permission-loss") as (desk, _):
        open_work(desk)
        desk.run("request", "prompt")
        mode = store.path.stat().st_mode & 0o777
        try:
            store.path.chmod(0o666)
            desk.run("refresh", "wait disabled", "absent allow")
        finally:
            store.path.chmod(mode)
        desk.run("refresh")
        open_work(desk)
        desk.run("absent allow")
        desk.finish()
        assert not entries(desk) and count_sink(desk) == 0
    assert work.run_rows(store) == baseline

    with launch(driver, home, evidence, "manifest-drift") as (desk, _):
        open_work(desk)
        desk.run("request")
        desk.capture_prompt()
        original, = store.sql("SELECT definition_json FROM workflows WHERE id='custody'")
        changed = work.work_suspension_flow()
        changed["nodes"][-1]["config"]["payload"]["effect"] = 8
        store.sql("UPDATE workflows SET definition_json=? WHERE id='custody'", (work.compact(changed),))
        after_drift = work.run_rows(store)
        desk.run("allow", "wait refused")
        desk.finish()
        assert not entries(desk) and count_sink(desk) == 0
        assert work.run_rows(store) == after_drift
        store.sql("UPDATE workflows SET definition_json=? WHERE id='custody'", original)
    assert work.run_rows(store) == baseline

    foreign = work.Home(home.binary, work.BASE / "foreign")
    foreign_store = foreign.store()
    # A byte-for-byte copy has the evidence but a different file identity.
    shutil.copyfile(store.path, foreign_store.path)
    foreign_before = work.run_rows(foreign_store)
    with launch(driver, foreign, evidence, "foreign-store") as (desk, _):
        open_work(desk)
        desk.run("absent request")
        desk.finish()
        assert not entries(desk) and count_sink(desk) == 0
    assert work.run_rows(foreign_store) == foreign_before


def approval_race(driver, home, store, evidence, source):
    baseline = work.run_rows(store)
    saved_source = work.session_rows(store, source)
    with launch(driver, home, evidence, "winner", "held", "work-successor-transfer-before") as (first, cut):
        with launch(driver, home, evidence, "contender") as (second, _):
            for desk in (first, second):
                open_work(desk)
                desk.run("request")
            a, b = first.capture_prompt(), second.capture_prompt()
            assert a[1] == b[1] and a[2] != b[2]
            first.run("allow")
            cut.wait()
            second.run("allow")
            second.see(lambda line: line == b"writer-busy task-1", 10)
            assert work.run_rows(store) == baseline
            cut.release()
            entered = first.see(lambda line: line.startswith(b"entry next "), 10).split()
            assert entered[2] == a[2] and entered[-1] == "0"
            assert work.task_row(store) == ("running", 5, 3)
            second.run("wait refused")
            second.finish()
            assert not entries(second) and count_sink(second) == 0
            first.run("release", "wait complete")
            first.finish()
            assert len(entries(first)) == 1 and count_sink(first) == 1
    assert work.session_rows(store, source) == saved_source
    work.check_work_successor_settlement(store, source)


def work_journey(cli, driver, evidence):
    home, store = work.run_store("topics", cli, [work.work_suspension_flow()])
    fresh = work.run_rows(store)
    with launch(driver, home, evidence, "absent-owner", "disabled") as (desk, _):
        desk.run("wait disabled", "absent work")
        desk.finish()
    assert work.run_rows(store) == fresh

    with launch(driver, home, evidence, "interrupt-report", point="work-report-before") as (desk, cut):
        open_work(desk)
        desk.run("start")
        cut.wait()
        source, = store.sql("SELECT session_id FROM work_attempts")[0]
        work.check_signed_suspension(store, source, packet_expected=False)
        desk.finish(-signal.SIGKILL, kill=True)
        assert [row[0] for row in entries(desk)] == ["prefix", "ask"]
        assert count_sink(desk, b"local-work-waiting task-1") == 0

    with launch(driver, home, evidence, "recover-report") as (desk, _):
        open_work(desk)
        desk.run("recover", "wait waiting")
        desk.finish()
        assert not entries(desk) and count_sink(desk, b"local-work-waiting task-1") == 1
    work.check_signed_suspension(store, source)

    work.ok(home, ("answer", "task-1", "--question", "q", "--answer-json", "{}"),
            '{"state":"scheduled","taskId":"task-1"}\n')
    assert work.task_row(store) == ("scheduled", 4, 2)
    work.refused(home, store, ("run", "task-1"), "task reservation is pending")
    refusal_cases(driver, home, store, evidence)
    approval_race(driver, home, store, evidence, source)

    settled = work.run_rows(store)
    with launch(driver, home, evidence, "reopen-settled") as (desk, _):
        open_work(desk)
        desk.run("absent request", "absent start")
        desk.finish()
        assert not entries(desk) and count_sink(desk) == 0
    assert work.run_rows(store) == settled


def expired_executor(cli, driver, evidence):
    home, store = work.run_store("expired", cli, [work.work_suspension_flow()])
    with launch(driver, home, evidence, "expired-start") as (desk, _):
        open_work(desk)
        desk.run("start", "wait waiting")
        desk.finish()
    work.ok(home, ("answer", "task-1", "--question", "q", "--answer-json", "{}"),
            '{"state":"scheduled","taskId":"task-1"}\n')
    with launch(driver, home, evidence, "expired-held", point="work-successor-result") as (desk, cut):
        open_work(desk)
        desk.run("request", "prompt", "allow")
        _, _, _, session, _ = desk.see(lambda line: line.startswith(b"entry next ")).split()
        cut.wait()
        # Inject elapsed lease time while the actual executor still holds an
        # unreturned step. No fake stop, credential or successful result.
        store.sql("UPDATE work_leases SET expires_at='2000-01-01T00:00:00Z' WHERE session_id=?", (session,))
        before = work.run_rows(store)
        with launch(driver, home, evidence, "expired-other-owner") as (other, _):
            open_work(other)
            other.run("absent request", "absent start")
            other.finish()
            assert not entries(other) and count_sink(other) == 0
        code, out, err = home.run("reconcile", "--expired-leases")
        assert code == 1 and not out and "custody could not be verified" in err, (code, out, err)
        assert work.run_rows(store) == before
        cut.release()
        desk.run("wait refused")
        desk.finish()
        assert count_sink(desk) == 0
        assert work.session_rows(store, session)[1] == []
        assert work.run_rows(store) == before


def late_predecessor(cli, driver, evidence):
    home, store = work.run_store("late", cli, [work.work_suspension_flow()])
    fresh = work.run_rows(store)
    with launch(driver, home, evidence, "credentials", "credentials") as (desk, _):
        desk.see(lambda line: line == b"credentials refused")
        desk.wait()
        assert desk.proc.returncode == 0 and not entries(desk)
    assert work.run_rows(store) == fresh

    with launch(driver, home, evidence, "late-predecessor", "late-owner") as (host, _):
        source = host.see(lambda line: line.startswith(b"source ")).split()[1]
        work.check_signed_suspension(store, source)
        _, saved = work.session_rows(store, source)
        prefix = bytes(saved[0][2]).decode()
        work.ok(home, ("answer", "task-1", "--question", "q", "--answer-json", "{}"),
                '{"state":"scheduled","taskId":"task-1"}\n')
        store.sql("UPDATE work_leases SET expires_at='2000-01-01T00:00:00Z' WHERE session_id=?", (source,))
        with launch(driver, home, evidence, "late-successor", "held") as (desk, _):
            open_work(desk)
            desk.run("request", "prompt", "allow")
            desk.see(lambda line: line.startswith(b"entry next "))
            assert work.task_row(store) == ("running", 5, 3)
            in_flight = work.run_rows(store)
            host.send(prefix)
            host.see(lambda line: line == b"late predecessor refused")
            host.wait()
            assert host.proc.returncode == 0
            assert work.run_rows(store) == in_flight
            assert count_sink(host) == count_sink(desk) == 0
            desk.run("release", "wait complete")
            desk.finish()
            assert len(entries(desk)) == count_sink(desk) == 1
        work.check_work_successor_settlement(store, source)


def main():
    cli, probe, driver, evidence = [Path(x).resolve() for x in sys.argv[1:]]
    evidence.mkdir(mode=0o700, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="noko-native-work-", dir=os.environ["TMPDIR"]) as scratch:
        work.BASE = Path(scratch).resolve()
        work_journey(cli, driver, evidence)
        expired_executor(cli, driver, evidence)
        late_predecessor(cli, driver, evidence)
        independent_repeat(cli, probe, driver, evidence, Server=Server, seeded=seeded,
                           launch=launch, open_work=open_work, entries=entries)
    print(f"Native Work journey passed. Logs: {evidence}")


if __name__ == "__main__":
    main()
