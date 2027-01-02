"""Exercise the X shell dispatch with the real Python coordinator and Seatbelt."""
from pathlib import Path
from shlex import quote
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[3]
SUPPORT = "tests/native_completion/social"
PROBE = "tests/socialnative/x/probe.py"
sys.path.insert(0, str((ROOT / PROBE).parent))
from probe import isolated_run

SEATBELT = "/usr/bin/sandbox-exec"
OFFLINE = "(version 1) (allow default) (deny network*)"
RECIPE = (
    "x-driver\tbuild\ttests/socialnative/x/driver\t-o:none\t-debug\t-vet"
    "\t-vet-nil-deref\t-vet-uninitialized\t-vet-atomic-access"
    "\t-custom-attribute:raven_checked,raven_wrap"
    "\t-define:NOKO_X_RACE_AUDIT=true\t-define:NOKO_X_ATTACHED_JOURNAL_FIXTURE=true\n"
)


class XSandbox(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="x dispatch ")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        (self.root / "cases").mkdir()
        (self.root / "logs").mkdir()
        self.outside = self.root / "outside-session"
        denied = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.addCleanup(denied.close)
        denied.bind(("127.0.0.1", 0))
        denied.listen()
        self.denied_port = denied.getsockname()[1]
        self.check_network = self.root / "check network.py"
        self.check_network.write_text("""import socket
import ssl
import sys

denied_port, *peer = sys.argv[1:]
if peer:
    certificate, peer_port = peer
    context = ssl.create_default_context(cafile=certificate)
    with socket.create_connection(("127.0.0.1", int(peer_port)), timeout=3) as conn:
        with context.wrap_socket(conn, server_hostname="api.x.com"):
            pass

# The second port has a live listener, so a refusal must come from Seatbelt.
try:
    with socket.create_connection(("127.0.0.1", int(denied_port)), timeout=3):
        raise AssertionError("Seatbelt admitted an ungranted loopback port")
except PermissionError:
    pass
""")
        self.driver = self.root / "canonical X driver"
        self.executable(self.driver, f"""#!/bin/sh
set -eu
[ "$#" -eq 4 ] && [ "$4" = setup ] && [ -s "$2" ] || exit 41
if (printf escaped >{quote(str(self.outside))}) 2>/dev/null; then exit 43; fi
{quote(sys.executable)} -IB {quote(str(self.check_network))} {self.denied_port} "$2" "$3" || exit 44
printf confined >"$1/inside-session"
exit 42
""")
        self.python = self.root / "pinned Python"
        work = self.root / "cases/x-probe"
        self.executable(self.python, f"""#!/bin/sh
set -eu
[ "$#" -eq 8 ] && [ "$1" = -B ] && [ "$2" = {quote(PROBE)} ] &&
    [ "$3" = --driver ] && [ "$4" = {quote(str(self.driver))} ] &&
    [ "$5" = --work-root ] && [ "$6" = {quote(str(work / 'tmp'))} ] &&
    [ "$7" = --race-report ] && [ "$8" = {quote(str(self.root / 'x-race.jsonl'))} ] || exit 51
[ "$HOME" = {quote(str(work / 'home'))} ] && [ "$TMPDIR" = {quote(str(work / 'tmp'))} ] &&
    [ "$TMP" = "$TMPDIR" ] && [ "$TEMP" = "$TMPDIR" ] &&
    [ "$XDG_CONFIG_HOME" = "$HOME/.config" ] &&
    [ "${{PYTHONOPTIMIZE+x}}${{PYTHONPATH+x}}${{HTTPS_PROXY+x}}" = '' ] || exit 52
exec {quote(sys.executable)} "$@"
""")

    @staticmethod
    def executable(path, script):
        path.write_text(script)
        path.chmod(0o700)

    def launch(self, phase, *, deny_sandbox_exec=False):
        command = ["/bin/sh", "-eu", "-s", "--", str(self.root), phase]
        if deny_sandbox_exec:
            # Simulate an unavailable child sandbox. The child tool cannot execute.
            profile = OFFLINE + f' (deny process-exec (literal "{SEATBELT}"))'
            command = [SEATBELT, "-p", profile, *command]
        # Use the actual runner, substituting only the build-plan tool's decision.
        return subprocess.run(
            command, cwd=ROOT, capture_output=True, text=True, timeout=45,
            env={"PATH": "/usr/bin:/bin", "LC_ALL": "C", "HOME": str(self.root),
                 "HTTPS_PROXY": "http://synthetic-invalid", "PYTHONOPTIMIZE": "2",
                 "PYTHONPATH": "/synthetic-import"},
            input=f"""
set -f
umask 077
run=$1
evidence=$run
phase=$2
support={SUPPORT}
suite=tests/socialnative
bin=$evidence/bin
python={quote(str(self.python))}
offline={quote(OFFLINE)}
loopback=$offline
requested=' x-probe'
registered=
verdict=0
. "$support/runner.sh"
build_plan() (
    action=$1
    shift
    {{
        printf '%s' "$1"
        shift
        printf '\\t%s' "$@"
        printf '\\n'
    }} >"$evidence/recipe.$action" || return
    if [ "$action" = use ]; then printf '%s\\n' {quote(str(self.driver))}; fi
)
. "$support/x.sh"
exit "$verdict"
""",
        )

    def receipt(self):
        log = self.root / "logs/x-probe.log"
        self.assertEqual((self.root / "cases.tsv").read_text(), "x-probe\t1\n")
        self.assertEqual((self.root / "commands.tsv").read_text(), f"x-probe\t1\t{log}\n")
        self.assertFalse(self.outside.exists())
        self.assertFalse((self.root / "x-race.jsonl").exists())
        return log.read_text()

    def test_fixed_dispatch_applies_seatbelt_to_the_driver(self):
        plan = self.launch("plan")
        self.assertEqual(plan.returncode, 0, plan.stdout + plan.stderr)
        self.assertEqual((self.root / "planned-cases").read_text(), "x-probe\n")
        self.assertEqual((self.root / "dispatch.tsv").read_text(), "x-probe\tx-probe\n")
        self.assertEqual((self.root / "recipe.register").read_text(), RECIPE)
        self.assertEqual(list((self.root / "logs").iterdir()), [])

        run = self.launch("execute")
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertEqual((self.root / "recipe.use").read_text(), RECIPE)
        log = self.receipt()
        # Status 42 requires the assigned TLS peer, denial of the other port, and file confinement.
        self.assertIn("AssertionError: ('driver process', 'setup', 42)", log)
        self.assertTrue(log.endswith("\nExit status: 1\n"), log)

    def test_refuses_when_seatbelt_cannot_launch(self):
        run = self.launch("execute", deny_sandbox_exec=True)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        log = self.receipt()
        self.assertRegex(log, r"PermissionError: [^\n]*'/usr/bin/sandbox-exec'|"
                              r"AssertionError: fixture TLS certificate generation failed")
        self.assertNotIn("driver process", log)
        self.assertTrue(log.endswith("\nExit status: 1\n"), log)

    def test_missing_peer_port_keeps_network_denied(self):
        result = isolated_run(
            sys.executable, ("-IB", self.check_network, self.denied_port), self.root, None,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_invalid_peer_ports_are_rejected(self):
        with patch("probe.subprocess.run") as launch:
            for port in (0, -1, 65536, True, 1.5, str(self.denied_port), "*"):
                with self.subTest(port=port):
                    with self.assertRaisesRegex(ValueError, "X sandbox port"):
                        isolated_run("/usr/bin/true", (), self.root, port)
            launch.assert_not_called()


if __name__ == "__main__":
    unittest.main()
