"""Adapters for existing offline runners that require private fixture roots."""
import json
import os
from pathlib import Path
import re
import runpy
import shlex
import shutil
import subprocess
import sys
import tempfile
from itertools import count

REPO = Path(__file__).resolve().parents[3]
PRODUCTIVITY = REPO / "tests/productivitynative"
sys.path.insert(0, str(REPO / "tests"))

import native_tests


def units(cwd, binary, expected, names):
    os.chdir(cwd)
    return native_tests.main([binary, expected, names])


def journey(logs, test, script, cli, tester, driver, scratch):
    """Check the Odin runner independently of the workflow's own exit code."""
    logs = Path(logs)
    logs.mkdir()
    serial = count(1)
    popen = subprocess.Popen
    selected = "-tests:" + test
    started = re.compile(r"\bTest #\d+ (\S+) changed state to Running\.")
    successes = set()

    class RecordedTest(popen):
        def __init__(self, argv, *args, **kwargs):
            self.test_log = None
            if isinstance(argv, (list, tuple)) and str(argv[0]) == tester:
                assert argv[1:] == [selected], argv
                self.test_log = logs / f"{next(serial):04}.log"
            super().__init__(argv, *args, **kwargs)

        def communicate(self, *args, **kwargs):
            try:
                out, err = super().communicate(*args, **kwargs)
            except subprocess.TimeoutExpired as error:
                self.record(error.stdout, error.stderr, "timeout")
                raise
            self.record(out, err, self.returncode)
            return out, err

        def record(self, out, err, status):
            if self.test_log is None:
                return
            stdout, stderr = out or b"", err or b""
            self.test_log.write_bytes(stdout + b"\n--- stderr ---\n" + stderr + f"\nexit={status}\n".encode())
            output = (stdout + b"\n" + stderr).decode(errors="replace")
            if status == 0:
                native_tests.exact([test], status, output)
                successes.add(self.test_log)
            elif status in (42, -9):
                # These journeys independently assert the cut or kill and its
                # journal and peer evidence. The runner cannot finish on a cut.
                if started.findall(output) != [test] or native_tests.results(output) != ([], []):
                    raise native_tests.Rejected(f"{test} did not reach its interruption alone: {self.test_log}")

    subprocess.Popen = RecordedTest
    try:
        sys.argv = [script, cli, tester, driver, scratch]
        runpy.run_path(script, run_name="__main__")
        if not successes:
            raise native_tests.Rejected(f"no completed execution of {test}")
    finally:
        subprocess.Popen = popen


FROZEN = {
    ("--help",), ("gdocs", "--help"), ("gmail", "--help"), ("calendar", "--help"),
    ("connector", "gmail", "--help"), ("connector", "gmail", "draft_create", "--help"),
    ("connector", "gmail", "send", "--help"), ("connector", "google-service", "--help"),
    ("plugin", "search", "gmail"), ("plugin", "search", "google-documents"),
    ("plugin", "search", "calendar"), ("plugin", "search", "gmail-gateway"),
    *(("connector", family, "--help", "--operations")
      for family in ("wrike", "resend", "google-document-ocr")),
}


def transcript(path):
    frozen = json.loads(Path(path).read_bytes())
    revision = frozen["revision"]
    if revision != "3a96b6001b09d79012a96ab8ca4cfdd8b79e7f0a":
        raise ValueError("the discovery transcript must name its pre-change commit")
    responses = {}
    for entry in frozen["responses"]:
        argv = tuple(entry["argv"])
        status, stdout, stderr = (entry[k] for k in ("exit", "stdout", "stderr"))
        empty_match = argv in {("plugin", "search", "calendar"), ("plugin", "search", "gmail-gateway")}
        if (argv not in FROZEN or argv in responses or type(status) is not int
                or not 0 <= status <= 255 or not isinstance(stdout, str) or not isinstance(stderr, str)
                or empty_match != (not stdout and not stderr) or (empty_match and status != 0)):
            raise ValueError(f"invalid discovery transcript entry: {argv!r}")
        responses[argv] = status, stdout.encode("utf-8"), stderr.encode("utf-8")
    if responses.keys() != FROZEN:
        raise ValueError(f"missing discovery transcript responses: {FROZEN - responses.keys()}")
    return revision, responses


def baseline(path, *argv):
    _, responses = transcript(path)
    status, stdout, stderr = responses[argv]
    sys.stdout.buffer.write(stdout)
    sys.stderr.buffer.write(stderr)
    return status


def discovery(cli, recording, scratch, out):
    recording = Path(recording)
    parent = Path(scratch).parent
    approved = parent / "approved-discovery.json"
    shutil.copyfile(recording, approved)
    revision, _ = transcript(approved)
    shutil.copyfile(approved, Path(out) / "discovery-baseline.json")
    print(f"Comparing 15 recorded discovery responses from {revision}", flush=True)
    adapter = parent / "recorded-discovery"
    command = [sys.executable, "-B", str(Path(__file__).resolve()), "baseline", str(approved)]
    adapter.write_text("#!/bin/sh\nexec " + shlex.join(command) + ' "$@"\n')
    adapter.chmod(0o700)
    sys.path.insert(0, str(PRODUCTIVITY / "consumer"))
    import discovery as driver

    sys.argv = [driver.__file__, cli, str(adapter), scratch]
    driver.main()


def retain_logs(scratch, out):
    """Keep the existing per-command evidence and leave fixture data private."""
    for path in sorted(scratch.rglob("*")):
        if path.is_symlink() or not path.is_file() or path.suffix not in {".log", ".stdout", ".stderr", ".exit"}:
            continue
        copied = out / path.relative_to(scratch)
        copied.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, copied)


def consumer(binary, scratch, logs):
    sys.path.insert(0, str(PRODUCTIVITY / "consumer"))
    import journeys

    sys.argv = [journeys.__file__, binary, scratch]
    try:
        journeys.main()
    finally:
        retain_logs(Path(scratch), Path(logs))


def collection_fixture():
    sys.path.insert(0, str(REPO / "tests/catalogparity"))
    import gmail_collection

    return gmail_collection


def action_fixture():
    import importlib.util

    spec = importlib.util.spec_from_file_location("gmail_action_journey", PRODUCTIVITY / "gmail_action/journey.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def gmail_build(scratch, out):
    fixture = collection_fixture()
    action = action_fixture()
    scratch, out = Path(scratch), Path(out)
    env = dict(os.environ)
    fixture.compile_fixture(scratch / "collection-stage", out / "noko-gmail-fixture",
                            out / "collection-build.log", env)
    fixture.compile_fixture(scratch / "collection-mutant-stage", out / "noko-gmail-mutant",
                            out / "collection-mutant-build.log", env, mutant=True)
    action.compile_fixture(scratch / "action-stage", out / "noko-gmail-action-fixture",
                           out / "action-build.log", env)


def gmail_peers(fixture, root):
    def pki(host):
        target = root / host
        target.mkdir()
        return fixture.Pki.generate(target, domain=host)

    return pki(fixture.GMAIL), pki(fixture.GOOGLE)


def gmail_env(scratch):
    return {
        "PATH": "/usr/bin:/bin", "HOME": os.environ["HOME"],
        "TMPDIR": str(scratch), "TMP": str(scratch), "TEMP": str(scratch),
        "LC_ALL": "C", "OTEL_SDK_DISABLED": "true",
    }


def collection(scratch, out):
    fixture = collection_fixture()
    scratch, out = Path(scratch), Path(out)
    scratch.mkdir()
    binary = out / "noko-gmail-fixture"
    env = gmail_env(scratch)
    try:
        mail_pki, oauth_pki = gmail_peers(fixture, scratch)
        with fixture.Server(*mail_pki.leaves["good"]) as mail, fixture.Server(*oauth_pki.leaves["good"]) as oauth:
            help_case = fixture.Journey(scratch / "help", binary, fixture.endpoints(env, mail, oauth, mail_pki, oauth_pki))
            run_help = help_case.call("catalog-run-help", "workflow", "run", "--store", "--catalog-snapshot", "--help")
            assert b"gmail.collect@ACCOUNT or gmail.resume@ACCOUNT" in run_help
            assert b"fresh run" in help_case.call("resume-help", "workflow", "resume", "--help")
            assert b"gmail collect | resume" in help_case.call("direct-gmail-help", "gmail", "--help")
            assert not help_case.checkpoints() and not mail.requests and not oauth.requests
        for name, case in (
            ("collection", fixture.partial_and_complete), ("receipt-cuts", fixture.recovery_cuts),
            ("uncertain-start", fixture.uncertain_start), ("replaced-in-flight", fixture.replaced_during_page),
            ("refusals", fixture.refusal_and_renewal),
        ):
            target = scratch / name
            if name == "refusals":
                target.mkdir()
            case(target, binary, env, mail_pki, oauth_pki)
        fixture.partial_and_complete(scratch / "cross-login-control", out / "noko-gmail-mutant",
                                     env, mail_pki, oauth_pki, mutant=True)
    finally:
        retain_logs(scratch, out / "collection-commands")


def digest(scratch, out):
    scratch, out = Path(scratch), Path(out)
    scratch.mkdir()
    sys.path.insert(0, str(PRODUCTIVITY))
    import host_digest

    try:
        with tempfile.TemporaryDirectory(prefix="fixture.", dir=scratch) as work:
            host_digest.journey(Path(work), scratch, out / "noko-gmail-fixture")
    finally:
        retain_logs(scratch, out / "digest-commands")


def actions(scratch, out):
    action = action_fixture()
    scratch, out = Path(scratch), Path(out)
    scratch.mkdir()
    env = gmail_env(scratch)
    try:
        mail_pki, oauth_pki = gmail_peers(action.fixture, scratch)
        suite = action.Suite(scratch, out / "noko-gmail-action-fixture", env, mail_pki, oauth_pki)
        for case in (action.denials, action.reads, action.mailbox, action.mail_writes,
                     action.ingest, action.mime_upload, action.recovery):
            case(suite)
    finally:
        retain_logs(scratch, out / "action-commands")


if __name__ == "__main__":
    handlers = {
        "units": units, "journey": journey, "discovery": discovery, "baseline": baseline,
        "consumer": consumer, "gmail-build": gmail_build, "collection": collection,
        "digest": digest, "actions": actions,
    }
    sys.exit(handlers[sys.argv[1]](*sys.argv[2:]))
