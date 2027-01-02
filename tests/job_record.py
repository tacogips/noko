"""The measured record of one runner invocation: jobs, commands and the peak.

A job is work that holds a worker: a build, a case or a control with its setup
and teardown. A command is one child process. A command inside a job is listed
under it and not counted again; a command outside every job is a job of its own.
Only fixed names are kept: no arguments, input, environment or output.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
from pathlib import Path
import re
import subprocess
import threading

LIMIT = 2
TOOLS = ("odin", "raven", "quint")
WORD = re.compile(r"[a-z][a-z0-9-]{0,23}")


def identity(argv):
    """The program name and the subcommand words that follow it."""
    name = Path(str(argv[0])).name
    words = [name]
    wanted = 2 if name == "raven" else 1 if name in TOOLS else 2
    for argument in argv[1:1 + wanted]:
        if not WORD.fullmatch(str(argument)):
            break
        words.append(str(argument))
    return " ".join(words)


def configuration(argv):
    """The build mode and defines of a compiler command."""
    if Path(str(argv[0])).name != "odin":
        return []
    return [str(a) for a in argv[1:] if str(a).startswith(("-o:", "-define:"))]


def category(error):
    if isinstance(error, subprocess.TimeoutExpired):
        return "timeout"
    if isinstance(error, OSError):
        return "launch"
    if isinstance(error, SystemExit):
        return "exit"
    return "error"


class Record:
    def __init__(self, phase):
        self.phase = phase
        self.jobs, self.commands = [], []
        self.active = self.peak = 0
        self._lock = threading.Lock()
        self._local = threading.local()

    @contextmanager
    def job(self, name, label="clean", tests=(), slots=1):
        """Holds `slots` of the workers until the block ends."""
        entry = {"phase": self.phase, "job": name, "label": label, "tests": list(tests), "slots": slots}
        outer = getattr(self._local, "job", None)
        with self._lock:
            self.jobs.append(entry)
            self.active += slots
            self.peak = max(self.peak, self.active)
        self._local.job = entry
        try:
            yield entry
        except BaseException as error:
            entry["failure"] = category(error)
            raise
        finally:
            self._local.job = outer
            with self._lock:
                self.active -= slots

    @contextmanager
    def command(self, argv, tests=()):
        """One child process. The caller sets entry["exit"] when it ends."""
        if getattr(self._local, "job", None) is None:
            with self.job(identity(argv), tests=tests):
                with self.command(argv, tests) as entry:
                    yield entry
            return
        job = self._local.job
        entry = {"phase": self.phase, "job": job["job"], "label": job["label"], "command": identity(argv),
                 "configuration": configuration(argv), "tests": list(tests)}
        with self._lock:
            self.commands.append(entry)
        try:
            yield entry
        except BaseException as error:
            entry["failure"] = category(error)
            raise

    def write(self, path):
        with self._lock:
            text = json.dumps({"peak": self.peak, "active": self.active, "jobs": self.jobs,
                               "commands": self.commands}, indent=1)
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        Path(path).write_text(text + "\n")

    def check(self):
        if self.peak > LIMIT or self.active != 0:
            raise SystemExit(f"job record: peak {self.peak} (limit {LIMIT}), {self.active} still active")


@contextmanager
def recording(phase, path):
    """Writes the record however the block ends; checks it only after a block
    that did not fail, so that the first failure stays the one reported."""
    record = Record(phase)
    try:
        yield record
    finally:
        record.write(path)
    record.check()


def require(condition, message):
    if not condition:
        raise SystemExit(f"job record control: {message}")


def self_test(directory):
    """Doubles only: nothing is built or launched."""
    canary = "canary-job-record-51"
    record = Record("self-test")
    both = threading.Barrier(LIMIT)

    def overlap(number):
        with record.job(f"overlap-{number}"):
            both.wait(60)

    with ThreadPoolExecutor(LIMIT) as pool:
        list(pool.map(overlap, range(LIMIT)))
    require((record.peak, record.active) == (LIMIT, 0), "two overlapping jobs")
    record.check()

    failures = ((FileNotFoundError(canary), "launch"), (subprocess.TimeoutExpired([canary], 1, canary), "timeout"),
                (SystemExit(canary), "exit"), (RuntimeError(canary), "error"))
    path = Path(directory) / "job-record-self-test.json"
    for failure, want in failures:
        caught = None
        try:
            with recording("self-test", path) as failing:
                with failing.command(["/x/odin", "build", canary, "-o:none"], ["pkg.test"]):
                    raise failure
        except BaseException as error:
            caught = error
        require(caught is failure, f"{want}: the failure did not propagate")
        text = path.read_text()
        saved = json.loads(text)
        require(canary not in text, f"{want}: an argument or message was recorded")
        require((saved["peak"], saved["active"]) == (1, 0), f"{want}: peak {saved['peak']}, active {saved['active']}")
        require(saved["commands"] == [{"phase": "self-test", "job": "odin build", "label": "clean",
                                       "command": "odin build", "configuration": ["-o:none"],
                                       "tests": ["pkg.test"], "failure": want}], f"{want}: {saved['commands']}")
        require(saved["jobs"][0]["failure"] == want, f"{want}: the job lacks its failure")

    # A refused compile is an exit status, and its job is not counted twice.
    refused = Record("self-test")
    with refused.job("control", label="edited"):
        with refused.command(["/x/odin", "build", "x"]) as entry:
            entry["exit"] = 1
    require((refused.peak, refused.commands[0]["exit"], refused.commands[0]["label"]) == (1, 1, "edited"),
            "a refused compile")
    over = Record("self-test")
    with over.job("wide", slots=LIMIT):
        with over.job("extra"):
            pass
    try:
        over.check()
    except SystemExit:
        return
    require(False, "a third slot was accepted")
