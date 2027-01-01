"""Coordinator-owned Darwin controls for the Threads fixture launch paths."""

import errno
import json
import os
from pathlib import Path
import pwd
from shlex import quote
import socket
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve(strict=True).parent))
import confinement
import listener
import peer

PROBE = """\
import errno
import os
from pathlib import Path
import socket
import ssl
import stat
import sys

trust, port, case = sys.argv[1:]
assert sys.flags.isolated and sys.flags.dont_write_bytecode and not sys.flags.optimize
assert Path.cwd() == Path(os.environ["HOME"]) == Path(os.environ["TMPDIR"])
assert not ({{"HTTPS_PROXY", "PYTHONPATH", "PYTHONOPTIMIZE"}} & os.environ.keys())
for fd in range(3, 256):
    try:
        mode = os.fstat(fd).st_mode
    except OSError as error:
        assert error.errno == errno.EBADF
    else:
        assert not (stat.S_ISFIFO(mode) or stat.S_ISSOCK(mode))

def deny_port(port):
    try:
        with socket.create_connection(("127.0.0.1", int(port)), timeout=3):
            raise AssertionError("ungranted connection")
    except PermissionError:
        pass

deny_port({other_port})
Path("inside").write_text("confined")
for path in ({outside}, trust):
    try:
        with open(path, "ab"):
            raise AssertionError("ungranted write")
    except PermissionError:
        pass
if case == "webhook":
    deny_port(port)
else:
    assert case == "application"
    tls = ssl.create_default_context(cafile=trust)
    with socket.create_connection(("127.0.0.1", int(port)), timeout=3) as conn:
        with tls.wrap_socket(conn, server_hostname="graph.threads.com") as secured:
            secured.sendall({request})
            assert secured.recv(8192).startswith(b"HTTP/1.1 200 OK\\r\\n")
print("provider case passed")
"""


class ListenerSocket(socket.socket):
    """Real socket with methods replaceable for option and accept fault injection."""


class FixtureControls(unittest.TestCase):
    def setUp(self):
        owned = TemporaryDirectory(prefix="threads-controls-")
        self.addCleanup(owned.cleanup)
        self.parent = Path(owned.name).resolve()
        self.root = self.parent / "work"
        self.root.mkdir(mode=0o700)
        self.pipes = confinement.Pipes()
        self.addCleanup(self.pipes.close_all)

    def run_owner(self, driver=Path("/usr/bin/true")):
        run = peer.Run(self.root, driver, Path("/usr/bin/openssl"))
        self.addCleanup(run.cleanup)
        return run

    def listener(self, run):
        rows = [(*run.pipes.pair(), *run.pipes.pair()) for _ in peer.CASES]
        peer.start_listener(self.root, tuple((ready_w, done_r) for _, ready_w, done_r, _ in rows), run)
        return rows

    def test_policy_denials_and_role_permissions(self):
        for options in ({}, {"port": 43123}, {"listener": True}):
            rules = confinement.profile(self.root, **options)
            self.assertIn("(deny network*)", rules)
            self.assertIn("(deny file-write*)", rules)
            self.assertIn(f"(allow file-write* (subpath {json.dumps(str(self.root))}))", rules)
            login = Path(pwd.getpwuid(os.geteuid()).pw_dir).resolve()
            for path in (login / ".noko", login / "Library/Keychains", Path("/Library/Keychains")):
                for spelling in (path, path.resolve()):
                    deny = f"(deny file-read* file-write* (subpath {json.dumps(str(spelling))}))"
                    self.assertIn(deny, rules)
            for name in ("com.apple.mDNSResponder", "com.apple.mDNSResponderHelper",
                         "com.apple.networkd", "com.apple.securityd",
                         "com.apple.securityd.xpc", "com.apple.secd"):
                self.assertIn(f"(deny mach-lookup (global-name {json.dumps(name)}))", rules)
            network = [line for line in rules.splitlines() if line.startswith("(allow network-")]
            expected = []
            if "port" in options:
                expected = ['(allow network-outbound (remote tcp "localhost:43123"))']
            if "listener" in options:
                expected = ['(allow network-bind (local tcp "localhost:*"))',
                            '(allow network-inbound (local tcp "localhost:*"))',
                            '(allow network-outbound (remote tcp "localhost:*"))']
            self.assertEqual(network, expected)
        for port in (0, -1, 65536, True, 1.5, "43123", "*"):
            with self.subTest(port=port), self.assertRaisesRegex(RuntimeError, "invalid fixture port"):
                peer.run_case(Path("/usr/bin/true"), self.root, port, peer.CASES[0], None, 0)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_nonprivate_roots_and_changed_inputs_refuse(self):
        link = self.parent / "symlink"
        link.symlink_to(self.root)
        with self.assertRaisesRegex(RuntimeError, "noncanonical"):
            confinement.private_directory(link)
        self.root.chmod(0o755)
        with self.assertRaisesRegex(RuntimeError, "mode 0700"):
            confinement.private_directory(self.root)
        self.root.chmod(0o700)
        driver = self.parent / "driver"
        driver.touch(mode=0o700)
        run = self.run_owner(driver)
        driver.write_bytes(b"substituted")
        with patch("peer.spawn") as spawn, self.assertRaisesRegex(RuntimeError, "input changed"):
            run.launch(driver, (), self.root)
        spawn.assert_not_called()

    def test_pipe_ends_and_readiness_frames(self):
        ready_read, ready_write = self.pipes.pair()
        done_read, done_write = self.pipes.pair()
        self.assertEqual(confinement.listener_ends([str(ready_write), str(done_read)], 1),
                         ((ready_write, done_read),))
        for args in (["0", str(done_read)], [str(ready_read), str(done_write)],
                     [str(ready_write)] * 2, [str(ready_write)], ["+4", str(done_read)]):
            with self.subTest(args=args), self.assertRaises(RuntimeError):
                confinement.listener_ends(args, 1)
        for data, first, error in ((b"X", False, "wrong"), (b"", False, "short"),
                                   (b"Rxx", False, "extra"), (b"R\x00\x00", True, "invalid"),
                                   (b"R", True, "short")):
            read, write = self.pipes.pair()
            os.write(write, data)
            self.pipes.close(write)
            with self.subTest(data=data), self.assertRaisesRegex(RuntimeError, error):
                peer.readiness(read, first=first, watch=None)
            self.pipes.close(read)
        with self.assertRaisesRegex(RuntimeError, "deadline"):
            confinement.read_exact(ready_read, 1, time.monotonic() + 0.02)
        for bad_done in (b"DD", b""):
            read, write = self.pipes.pair()
            os.write(write, bad_done)
            self.pipes.close(write)
            with self.assertRaisesRegex(RuntimeError, "extra|short"):
                confinement.read_exact(read, 1, time.monotonic() + 1)
            self.pipes.close(read)

    def test_spawn_refusal_closes_partial_setup_and_stops(self):
        run = self.run_owner()
        real_pair = run.pipes.pair
        with patch.object(run.pipes, "pair", side_effect=[real_pair(), OSError()]):
            with self.assertRaises(OSError):
                peer.exchange(Path("/usr/bin/true"), self.root, run)
        descriptors = tuple(run.pipes.open)
        self.assertEqual(len(descriptors), 2)
        run.cleanup()
        self.assertFalse(run.pipes.open)
        for fd in descriptors:
            with self.assertRaises(OSError):
                os.fstat(fd)

        with patch("peer.spawn", side_effect=PermissionError()) as spawn:
            with self.assertRaises(PermissionError):
                peer.certificates(Path("/usr/bin/openssl"), self.root, run)
            spawn.assert_called_once()
            spawn.reset_mock()
            with self.assertRaises(PermissionError):
                peer.exchange(Path("/usr/bin/true"), self.root, run)
            spawn.assert_called_once()
            self.assertTrue(spawn.call_args.kwargs["listener"])
            spawn.reset_mock()
            with self.assertRaises(PermissionError):
                peer.run_case(Path("/usr/bin/true"), self.root, 43123, peer.CASES[0],
                              run, time.monotonic() + 1)
            spawn.assert_called_once()
            self.assertEqual(spawn.call_args.kwargs["port"], 43123)

    @unittest.skipUnless(sys.platform == "darwin", "requires Darwin Seatbelt")
    def test_launcher_clean_environment_preflight(self):
        python = Path(sys.executable).resolve(strict=True)
        scratch = self.parent / "nonprivate"
        scratch.mkdir()
        scratch.chmod(0o755)
        # Reaching the deliberately invalid work root proves preflight passed.
        cmd = (python, "-IB", peer.FIXTURE / "peer.py", "/usr/bin/true", "--work-root", scratch)
        clean = confinement.clean_env(self.root, self.root)
        for extras, expected in (
            ({}, b"fixture directory must be owned and mode 0700\n"),
            ({"NOKO_UNEXPECTED": "synthetic"},
             b"Threads provider launcher requires a clean private environment\n"),
            ({"__CF_USER_TEXT_ENCODING_EXTRA": "synthetic"},
             b"Threads provider launcher requires a clean private environment\n"),
        ):
            with self.subTest(extras=extras):
                result = subprocess.run(cmd, cwd=self.root, env=clean | extras,
                                        stdin=subprocess.DEVNULL, capture_output=True, timeout=10)
                self.assertEqual((result.returncode, result.stdout, result.stderr), (1, b"", expected))
        self.assertEqual(list(scratch.iterdir()), [])

    def test_listener_supported_option_is_authoritative(self):
        with ListenerSocket() as sock:
            sock.bind(("127.0.0.1", 0))
            sock.listen()
            sock.settimeout(0.5)
            with patch.object(sock, "getsockopt", return_value=1) as option, \
                    patch.object(sock, "accept") as accept, \
                    patch.object(sock, "setblocking", wraps=sock.setblocking) as setblocking:
                self.assertEqual(listener.listening_port(sock), sock.getsockname()[1])
                option.assert_called_once_with(socket.SOL_SOCKET, socket.SO_ACCEPTCONN)
                option.return_value = 0
                with self.assertRaisesRegex(RuntimeError, "unexpected fixture listening socket"):
                    listener.listening_port(sock)
                option.side_effect = PermissionError(errno.EACCES, "option denied")
                with self.assertRaises(PermissionError) as failure:
                    listener.listening_port(sock)
                self.assertEqual(failure.exception.errno, errno.EACCES)
                accept.assert_not_called()
                setblocking.assert_not_called()
            self.assertEqual(sock.gettimeout(), 0.5)

    def test_listener_fallback_observes_native_socket_state_and_restores_mode(self):
        for listening in (False, True):
            for timeout in (None, 0.0, 0.5):
                with self.subTest(listening=listening, timeout=timeout), ListenerSocket() as sock:
                    sock.bind(("127.0.0.1", 0))
                    if listening:
                        sock.listen()
                    sock.settimeout(timeout)
                    native_accept = sock.accept

                    def accept_now():
                        self.assertEqual(sock.gettimeout(), 0.0)
                        self.assertFalse(os.get_blocking(sock.fileno()))
                        return native_accept()

                    with patch.object(sock, "getsockopt",
                                      side_effect=OSError(errno.ENOPROTOOPT, "option unavailable")), \
                            patch.object(sock, "accept", side_effect=accept_now) as accept:
                        if listening:
                            self.assertEqual(listener.listening_port(sock), sock.getsockname()[1])
                        else:
                            with self.assertRaises(OSError) as failure:
                                listener.listening_port(sock)
                            self.assertEqual(failure.exception.errno, errno.EINVAL)
                        accept.assert_called_once_with()
                    self.assertEqual(sock.gettimeout(), timeout)
                    self.assertEqual(sock.getblocking(), timeout != 0.0)
                    self.assertEqual(os.get_blocking(sock.fileno()), timeout is None)

    def test_listener_fallback_rejects_other_accept_errno_and_restores_mode(self):
        with ListenerSocket() as sock:
            sock.bind(("127.0.0.1", 0))
            sock.listen()
            with patch.object(sock, "getsockopt",
                              side_effect=OSError(errno.ENOPROTOOPT, "option unavailable")), \
                    patch.object(sock, "accept",
                                 side_effect=BlockingIOError(errno.EINPROGRESS, "in progress")) as accept:
                with self.assertRaises(BlockingIOError) as failure:
                    listener.listening_port(sock)
                self.assertEqual(failure.exception.errno, errno.EINPROGRESS)
                accept.assert_called_once_with()
            self.assertIsNone(sock.gettimeout())
            self.assertTrue(os.get_blocking(sock.fileno()))

    def test_listener_rejects_pending_connection_and_closes_owned_descriptors(self):
        with ListenerSocket() as sock, socket.socket() as client:
            sock.bind(("127.0.0.1", 0))
            sock.listen()
            sock.settimeout(0.5)
            client.settimeout(3)
            client.connect(sock.getsockname())
            ready_read, ready_write = self.pipes.pair()
            done_read, _ = self.pipes.pair()
            ends = ((ready_write, done_read),)
            native_accept = sock.accept
            accepted = []

            def accept_now():
                self.assertEqual(sock.gettimeout(), 0.0)
                conn, address = native_accept()
                accepted.append((conn, conn.fileno()))
                self.addCleanup(conn.close)
                return conn, address

            def close_server():
                self.assertEqual(len(accepted), 1)
                self.assertEqual(accepted[0][0].fileno(), -1)
                self.assertEqual(sock.gettimeout(), 0.5)
                self.assertTrue(sock.getblocking())
                sock.close()

            with patch.object(listener.ssl, "SSLContext"), patch.object(listener, "Peer") as server, \
                    patch.object(listener, "Thread") as worker, \
                    patch.object(sock, "getsockopt",
                                 side_effect=OSError(errno.ENOPROTOOPT, "option unavailable")), \
                    patch.object(sock, "accept", side_effect=accept_now):
                server.return_value.socket = sock
                server.return_value.server_close.side_effect = close_server
                # Transfer the listener ends. Retain the launcher ends for the EOF check.
                self.pipes.open.difference_update(ends[0])
                with self.assertRaisesRegex(RuntimeError, "unexpected connection before fixture readiness"):
                    listener.listen(self.root, ends)
                worker.assert_not_called()
                server.return_value.begin.assert_not_called()
                server.return_value.server_close.assert_called_once_with()
            self.assertEqual(len(accepted), 1)
            conn, accepted_fd = accepted[0]
            self.assertEqual((conn.fileno(), sock.fileno()), (-1, -1))
            for fd in (accepted_fd, ready_write, done_read):
                with self.assertRaises(OSError) as failure:
                    os.fstat(fd)
                self.assertEqual(failure.exception.errno, errno.EBADF)
            self.assertEqual(os.read(ready_read, 3), b"")

    @unittest.skipUnless(sys.platform == "darwin", "requires Darwin Seatbelt")
    def test_live_peer_fixed_port_offline_and_file_confinement(self):
        with socket.socket() as other:
            other.bind(("127.0.0.1", 0))
            other.listen()
            driver = self.parent / "driver"
            probe = self.parent / "driver probe.py"
            python = Path(sys.executable).resolve(strict=True)
            probe.write_text(PROBE.format(
                other_port=other.getsockname()[1], outside=repr(str(self.parent / "outside")),
                request=b"GET " + peer.DEBUG_APP + b" HTTP/1.1\r\nHost: graph.threads.com\r\n\r\n",
            ))
            # The interpreter path can contain spaces. Keep the same child PID and argv tail.
            driver.write_text(
                "#!/bin/sh\nunset __CF_USER_TEXT_ENCODING\n"
                f'exec {quote(str(python))} -IB {quote(str(probe))} "$@"\n'
            )
            driver.chmod(0o700)
            run = self.run_owner(driver)
            run.inputs[probe] = False, confinement.identity(probe)
            peer.certificates(Path("/usr/bin/openssl"), self.root, run)
            rows = self.listener(run)
            ready, _, _, done = rows[0]
            port = peer.readiness(ready, first=True, watch=run.watch)
            run.pipes.close(ready)
            deadline = time.monotonic() + 20
            peer.run_case(driver, self.root, port, peer.CASES[0], run, deadline)
            # Exercise the offline driver profile while the very same port is live.
            peer.run_case(driver, self.root, port, peer.CASES[4], run, deadline)
            confinement.write_exact(done, b"D", deadline, run.watch)
            run.pipes.close(done)
            self.assertIsNone(peer.readiness(rows[1][0], first=False, watch=run.watch))
            self.assertFalse((self.parent / "outside").exists())
            for name in ("application", "webhook"):
                self.assertEqual((self.root / name / "inside").read_text(), "confined")

            # The second row is armed for one valid TLS exchange. An unrelated
            # TCP connection must fail its observations and suppress row three.
            with socket.create_connection(("127.0.0.1", port), timeout=3):
                pass
            _, _, _, done = rows[1]
            confinement.write_exact(done, b"D", time.monotonic() + 3, run.watch)
            run.pipes.close(done)
            with self.assertRaises(RuntimeError):
                peer.readiness(rows[2][0], first=False, watch=run.watch)
            self.assertNotEqual(run.listener.wait(timeout=10), 0)

    @unittest.skipUnless(sys.platform == "darwin", "requires Darwin Seatbelt")
    def test_listener_policy_write_boundary_and_stalled_child_cleanup(self):
        run = self.run_owner()
        script = """from pathlib import Path
import sys
Path("inside").write_text("confined")
try:
    Path(sys.argv[1]).write_text("escaped")
except PermissionError:
    pass
else:
    raise AssertionError("listener wrote outside scratch")
"""
        outside = self.parent / "outside"
        run.listener = run.launch(run.python, ("-IB", "-c", script, outside), self.root, listener=True)
        result = confinement.capture(run.listener, time.monotonic() + 5, lambda: None, limit=0)
        self.assertEqual((run.listener.wait(), result), (0, (b"", b"")))
        confinement.close_output(run.listener)
        run.listener = None
        self.assertEqual((self.root / "inside").read_text(), "confined")
        self.assertFalse(outside.exists())

        with self.assertRaisesRegex(RuntimeError, "deadline"):
            run.child(run.python, ("-IB", "-c", "import time; time.sleep(30)"), self.root,
                      time.monotonic() + 0.3)
        stalled = run.active
        run.cleanup()
        self.assertIsNotNone(stalled.returncode)
        self.assertTrue(stalled.stdout.closed and stalled.stderr.closed)

    @unittest.skipUnless(sys.platform == "darwin", "requires Darwin Seatbelt")
    def test_child_receipts_overflow_secrets_and_early_listener_exit(self):
        run = self.run_owner()
        for script, expected in (
            ("print('provider case passed', end='')", "provider consumer failed"),
            ("print(" + repr(peer.SECRETS[0].decode()) + ")", "secret escaped diagnostics"),
            ("print('a' * 20000)", "output exceeded limit"),
        ):
            # Keep synthetic payloads in the isolated child; the production
            # receipt validator still sees the actual bytes from Seatbelt.
            with self.subTest(expected=expected):
                original = run.launch

                def synthetic(_binary, _args, cwd, **options):
                    return original(run.python, ("-IB", "-c", script), cwd, **options)

                with patch.object(run, "launch", side_effect=synthetic):
                    with self.assertRaisesRegex(RuntimeError, expected):
                        peer.run_case(Path("/usr/bin/true"), self.root, 43123, peer.CASES[0],
                                      run, time.monotonic() + 5)
                run.cleanup()
                (self.root / peer.CASES[0].name).rmdir()
        run = self.run_owner(Path("/usr/bin/false"))
        run.listener = run.launch(Path("/usr/bin/false"), (), self.root, listener=True)
        run.listener.wait(timeout=5)
        with self.assertRaisesRegex(RuntimeError, "listener exited"):
            run.child(Path("/usr/bin/true"), (), self.root, time.monotonic() + 5)
        self.assertIsNone(run.active)


if __name__ == "__main__":
    unittest.main()
