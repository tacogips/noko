"""The catalog fixture that the definition gates and the convert gate share.

Importing this module creates nothing and starts nothing. Each gate passes its
own run directory, scratch directory and launcher, so no gate runs another one.
"""
from contextlib import ExitStack
from pathlib import Path
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "odin" / "catalog"))
from fixture_fds import fixture_fds, fd_env  # noqa: E402
from workflow_process import ANY, Checkout, ScriptedChild  # noqa: E402

DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MEMORY = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]


class Fixture:
    """One private job: a HOME and a working folder of its own, and catalog
    folders that reach the product only as descriptors. `checkout` is the
    Checkout that logs every child. `stack` closes the descriptors."""

    def __init__(self, binary, consumer, stack, scratch, checkout, require, sentinel):
        self.binary, self.consumer = binary, consumer
        self.checkout, self.require, self.sentinel = checkout, require, sentinel
        self.job = Path(tempfile.mkdtemp(prefix="job.", dir=scratch)).resolve()
        for name in ("config", "store", "project", "cwd", "home"):
            (self.job / name).mkdir(mode=0o700)
        self.fds = stack.enter_context(fixture_fds(self.job))
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.job / "home"), "TMPDIR": str(scratch)}
        fd_env(self.env, self.fds)

    def launch(self, label, cmd, **options):
        """One foreground child with both streams apart. The caller judges its exit."""
        options.setdefault("cwd", self.job / "cwd")
        options.setdefault("env", self.env)
        options.setdefault("pass_fds", self.fds)
        done = self.checkout(label, cmd, expect=ANY, split=True, quiet=True, **options)
        self.require(done.ok, f"{label}: {done.status}, log {done.log}")
        return done

    def call(self, *args, expect=0, binary=None):
        done = self.launch("call", [binary or self.binary, "workflow", *args])
        self.require(done.returncode == expect,
                     f"{args[:3]} exit {done.returncode} want {expect}: {done.stderr[:600]!r}")
        if expect:
            self.require(self.sentinel.encode() not in done.stdout + done.stderr, f"{args[:3]} echoed prompt text")
        return done.stdout


def check_calls(make, run, logs, require):
    """Proves a gate's fixture calls and its mutant runs on scripted children:
    separate logs, exact bytes, the expected exit and one terminal status.
    `make(stack, checkout)` builds the gate's fixture and `run` is the gate's own
    launcher. Nothing is started."""
    logs.mkdir()
    replies = iter((((0,), b"first\n", b""), ((1,), b"", b"no\n"), ((1,), b"", b""), ((None, -9), b"late\n", b""),
                    ((None, 1), b"step=2 field=version\n", b"")))

    def popen(cmd, stdout, stderr, **options):
        waits, out, err = next(replies)
        child = ScriptedChild(out, waits, b"")(cmd, stdout=stdout)
        if err:
            stderr.write(err)
        return child

    checkout = Checkout(logs, logs, popen=popen)

    def refused(action, what):
        try:
            action()
        except SystemExit:
            return
        require(False, f"control: {what} was accepted")

    with ExitStack() as stack:
        fixture = make(stack, checkout)
        require(fixture.call("list") == b"first\n", "control: the output changed")
        require(fixture.call("list", expect=1) == b"", "control: a refusal has output")
        refused(lambda: fixture.call("list"), "an unexpected exit")
        refused(lambda: fixture.call("list"), "a timed out call")
    refused(lambda: run("control-mutant", ["scripted", "mutant"], expect=(1,), checkout=checkout),
            "a timed out mutant")
    found = sorted(logs.glob("*.log"))
    require([p.name for p in found] == ["01-call.log", "02-call.log", "03-call.log", "04-call.log",
                                        "05-control-mutant.log"], f"control: logs {found}")
    statuses = [p.read_bytes().rsplit(b"\n[", 1)[1] for p in found]
    require(statuses == [b"exit 0]\n", b"exit 1]\n", b"exit 1]\n", b"exit -9, timeout after 1800 s]\n",
                         b"exit 1, timeout after 1800 s]\n"], f"control: statuses {statuses}")
    require((logs / "01-call.out").read_bytes() == b"first\n" and (logs / "01-call.err").read_bytes() == b""
            and (logs / "02-call.err").read_bytes() == b"no\n", "control: the streams were mixed")
