#!/usr/bin/env python3
"""Drive the shipped broker and installer as two real fixture UIDs."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, ExitStack
from hashlib import sha256
import json
import os
from pathlib import Path
import socket
import stat
import subprocess
import sys
from tempfile import TemporaryDirectory
import time


PAUSED = '{"status":"PAUSED"}'


def number(value):
    return value.to_bytes(8, "little")


def frame(*fields):
    return b"".join(number(len(field)) + field for field in fields)


def digest(data):
    return sha256(data).digest()


def put(path, data):
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as output:
        assert output.write(data) == len(data)
        output.flush()
        os.fsync(output.fileno())
    fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def sign(root, key, message):
    with TemporaryDirectory(prefix="sign-", dir=root) as directory:
        source = Path(directory) / "tuple"
        put(source, message)
        result = subprocess.run(
            ["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", key, "-in", source],
            cwd=root, capture_output=True, check=True, timeout=10,
        )
        assert len(result.stdout) == 64
        return message + result.stdout


def make_key(root, leaf):
    key = root / leaf
    subprocess.run(["openssl", "genpkey", "-algorithm", "ED25519", "-out", key],
                   cwd=root, capture_output=True, check=True, timeout=10)
    key.chmod(0o600)
    result = subprocess.run(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER"],
                            cwd=root, capture_output=True, check=True, timeout=10)
    assert result.stdout[:12] == bytes.fromhex("302a300506032b6570032100")
    assert len(result.stdout) == 44
    return key, result.stdout[12:]


def exchange(socket_path, frame_bytes):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as wire:
        wire.settimeout(6)
        wire.connect(str(socket_path))
        try:
            wire.sendall(frame_bytes)
            wire.shutdown(socket.SHUT_WR)
        except (BrokenPipeError, ConnectionResetError):
            return b""
        with wire.makefile("rb") as source:
            try:
                prefix = source.read(4)
            except ConnectionResetError:
                return b""
            if not prefix:
                return b""
            assert len(prefix) == 4
            length = int.from_bytes(prefix, "big")
            assert 1 <= length <= 8192
            data = source.read(length)
            assert len(data) == length and not source.read(1)
            return data


def exported_attempt(raw, intent, body):
    widths = (len(b"noko.social.attempt.v1"), 8, 8, 32, 32, 16, 8, 32, 32, 32, 32)
    parts = []
    remaining = raw
    for width in widths:
        assert len(remaining) >= 8 + width and remaining[:8] == number(width)
        parts.append(remaining[8:8 + width])
        remaining = remaining[8 + width:]
    assert not remaining
    assert parts[:3] == [b"noko.social.attempt.v1", number(8), number(24)]
    assert parts[5:8] == [bytes.fromhex(intent), number(1), bytes(32)]
    assert all(any(parts[index]) for index in (3, 4, 8, 9, 10))
    n = number
    expected_wire = frame(
        b"noko.social.wire.v1", n(3), b"graph.facebook.com", b"/v25.0/act_123/campaigns",
        n(0), b"", n(1), b"Content-Type", b"application/json", n(1), b"Authorization",
        b"Bearer ", n(0), n(0), n(1), n(4 * 1024 * 1024), n(64 * 1024), n(10_000_000_000),
        n(30_000_000_000), n(30_000_000_000), n(120_000_000_000), n(0), body,
    )
    assert parts[9] == digest(expected_wire)
    result = frame(*parts)
    assert result == raw
    return result


def exercise(args, root, native_verdict=None):
    broker = args.broker_uid
    writer = args.writer_uid
    gid = args.socket_gid
    assert os.geteuid() == 0 and broker > 0 and writer > 0 and broker != writer
    # Children traverse the run root. The independently held signing keys
    # and broker state remain in separate 0700 directories.
    root.chmod(0o711)
    state, endpoint, audit_root, writer_home = (root / x for x in ("state", "sock", "audit", "writer"))
    for path in (state, endpoint, audit_root, writer_home):
        path.mkdir(mode=0o700)
    for name in ("audits", "decisions", "conflicts"):
        (state / name).mkdir(mode=0o700)
        os.chown(state / name, broker, gid)
    os.chown(state, broker, gid)
    os.chown(endpoint, broker, gid)
    # The product pins the parent to 0750, so give the broker this primary group.
    endpoint.chmod(0o750)
    os.chown(writer_home, writer, gid)
    sock = endpoint / "n"
    assert len(os.fsencode(sock)) < 104
    key, public = make_key(audit_root, "signer.pem")
    wrong_key, _ = make_key(audit_root, "wrong.pem")
    policy = frame(b"noko.meta.adjudicator.v1", number(broker), number(writer), b"plan.apply", public)
    put(state / "adjudicator.v1", policy)
    os.chown(state / "adjudicator.v1", broker, gid)
    cli = [args.noko, "connector", "meta-marketing"]
    actor = dict(group=gid, extra_groups=[])
    env = {"HOME": str(writer_home), "PATH": os.defpath, "LC_ALL": "C",
           "TMPDIR": str(writer_home), "TMP": str(writer_home), "TEMP": str(writer_home)}
    worker_source = root / "rpc.py"
    put(worker_source, Path(__file__).read_bytes())
    worker_source.chmod(0o644)

    def rpc(message, *, uid=writer, raw=False):
        data = message if raw else json.dumps(message, separators=(",", ":")).encode()
        packet = data if raw else len(data).to_bytes(4, "big") + data
        result = subprocess.run(
            [sys.executable, "-B", worker_source, "--exchange", sock, packet.hex()],
            env=env, cwd=writer_home, user=uid, **actor,
            stdin=subprocess.DEVNULL, capture_output=True, check=True, timeout=10,
        )
        return json.loads(result.stdout) if result.stdout else None

    @contextmanager
    def listener():
        with TemporaryDirectory(prefix="broker-home-", dir=root) as directory:
            home = Path(directory)
            os.chown(home, broker, gid)
            server = subprocess.Popen(
                [*cli, "broker", "--state-dir", state, "--socket", sock, "--writer-uid", str(writer)],
                cwd=home, env={**env, "HOME": str(home)}, user=broker, **actor,
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )
            try:
                until = time.monotonic() + 10
                while server.poll() is None and time.monotonic() < until:
                    if sock.exists() and stat.S_IMODE(sock.stat().st_mode) == 0o660:
                        try:
                            result = rpc({"schema": 1, "operation": "readHead"})
                        except subprocess.CalledProcessError as error:
                            if b"ConnectionRefusedError" not in error.stderr:
                                raise
                        else:
                            assert result is not None and result["ok"] is True
                            break
                    time.sleep(0.02)
                else:
                    raise AssertionError("broker failed to become ready")
                yield
            finally:
                if server.poll() is None:
                    server.terminate()
                try:
                    stdout, stderr = server.communicate(timeout=10)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.communicate()
                    raise
                assert server.returncode == 0 and not stdout and not stderr, server.returncode
                assert not sock.exists()

    def install(message, *, uid=broker, accepted=False, writer_pin=writer):
        result = subprocess.run(
            [*cli, "broker-install-decision", "--state-dir", state, "--writer-uid", str(writer_pin)],
            cwd=writer_home, env=env, user=uid, **actor,
            input=message, capture_output=True, timeout=10,
        )
        assert (result.returncode == 0) == accepted, (uid, result.returncode)
        assert b"noko.social.attempt.v1" not in result.stdout + result.stderr

    def attempt(seed, launch):
        # Export projection fields and widths come from the approved wire table.
        return [b"noko.social.attempt.v1", number(8), number(24), b"o" * 32, b"g" * 32,
                bytes([seed]) * 16, number(1), launch, b"p" * 32, b"w" * 32, b"t" * 32]

    def audit(data):
        u = digest(data)
        location = state / "audits" / u.hex()
        put(location, data)
        os.chown(location, broker, gid)
        return u, location

    def decision(a, status, u, issued, expires, signer=key, binding=digest(policy)):
        return sign(audit_root, signer, frame(b"noko.meta.decision.v1", binding, a, status,
                                              u, number(issued), number(expires)))

    def lookup(d, status, u=None):
        result = rpc({"schema": 1, "operation": "lookupDecision", "claimDigest": d.hex()})
        e = digest(frame(b"noko.meta.evidence.v1", d, status.encode(), u)).hex() if u else None
        assert result == {"ok": True, "status": status, "attemptDigest": d.hex(),
                          "evidenceDigest": e, "auditDigest": u.hex() if u else None}, result

    def review_unclaimed():
        app = writer_home
        for name in (".noko", "nokoapp", "metamarketing"):
            app = app / name
            app.mkdir(mode=0o700)
            os.chown(app, writer, gid)
        for name in ("anchor", "effects", "files"):
            directory = app / name
            directory.mkdir(mode=0o700)
            os.chown(directory, writer, gid)
        for name, contents in (("effect-key", digest(b"synthetic cross-uid writer effect key")),
                               ("broker.json", json.dumps({"socket": str(sock), "uid": broker}).encode())):
            path = app / name
            put(path, contents)
            os.chown(path, writer, gid)

        def writer_run(executable, *flags, code=0):
            result = subprocess.run([executable, *flags], cwd=writer_home, env=env,
                                    user=writer, **actor, stdin=subprocess.DEVNULL,
                                    capture_output=True, timeout=20)
            expected = (code,) if isinstance(code, int) else code
            assert result.returncode in expected, (flags[:3], result.returncode)
            assert b"synthetic-token" not in result.stdout + result.stderr
            return result.stdout

        writer_run(args.driver, "seed-shipping", app.parent)
        family = ("connector", "meta-marketing")
        writer_run(args.noko, *family, "graph.post", "--account", "offline", "--grant", "graph.post",
                   "--target-account", "act_123", "--path", "act_123/campaigns", "--body", PAUSED,
                   "--plan-out", "pause.json", "--create-grant", "pause.json")
        coordinate = ("--target-account", "act_123", "--api-version", "v25.0",
                      "--input", "pause.json", "--read-grant", "pause.json")
        preview = writer_run(args.noko, *family, "plan.apply", "--account", "fw",
                             "--grant", "plan.apply", *coordinate, "--plan")
        permit = json.loads(preview.splitlines()[-1])
        attempt_id = permit["intent"]
        assert len(bytes.fromhex(attempt_id)) == 16
        review = (*family, "plan.reconcile", "--account", "fw", "--grant", "plan.reconcile",
                  "--related-grant", "plan.apply@fw", *coordinate, "--intent", attempt_id,
                  "--reader-account", "fr", "--reader-grant", "graph.get")
        def review_line(category, resolution, phase, confirmed, durable):
            result = {"intent": attempt_id, "phase": phase, "category": category, "confirmed": confirmed,
                      "durable": durable, "resolution": resolution}
            return json.dumps(result, separators=(",", ":")).encode() + b"\n"

        before = {path.name: path.read_bytes() for path in (app / "effects").iterdir()}
        head = state / ".head"
        original = head.read_bytes() if head.exists() else None
        for _ in range(2):
            answer = writer_run(args.noko, *review, code=1)
            assert answer == review_line("Unsent", "none", 0, 0, False)
        assert not writer_run(args.noko, *review, "--verdict", "verifiedNoEffect", code=2)
        assert (head.read_bytes() if head.exists() else None) == original
        # Lock leaves can be created on inspection. Contents of prior records
        # and the absence of attempt or resolution records must survive.
        after = {path.name: path.read_bytes() for path in (app / "effects").iterdir()}
        assert {leaf: after[leaf] for leaf in before} == before
        assert all(not after[leaf] for leaf in after.keys() - before.keys())
        assert not (app / "effects" / f"meta-attempt-v1-{attempt_id}").exists()

        return app, family, coordinate, review, review_line, writer_run, permit

    def actual_review(restart_broker):
        from settled_fixture import settled_peer

        app, family, coordinate, review, line, run, permit = review_unclaimed()
        apply_options = ("--account", "fw", "--grant", "plan.apply", *coordinate)
        apply_echo = ("--confirm-account", "act_123", "--confirm-path", "act_123/campaigns",
                      "--confirm-status", "PAUSED")
        body = PAUSED.encode()
        with settled_peer(root, audit_root, native_verdict, body, digest, put) as (cert, server):
            def apply(approval, *extra, fault="none"):
                reply = run(args.driver, app, cert, str(server.server_port), fault,
                            "dispatch-shipping", sock, str(broker), "plan.apply", *apply_options,
                            *apply_echo, "--apply", approval["intent"], "--confirm", approval["confirm"], *extra)
                return reply.splitlines()[0]

            if native_verdict in ("direct", "unsent"):
                unsent = native_verdict == "unsent"
                assert apply(permit, fault="exchange-refused" if unsent else "none") == (
                    b"Unsent" if unsent else b"Complete")
                expected = line("Unsent", "none", 1, 0, True) if unsent else line("Complete", "none", 1, 1, True)
                code = 1 if unsent else 0
                anchored = (state / ".head").read_bytes()
                for _ in range(2):
                    assert run(args.noko, *review, code=code) == expected
                    assert (state / ".head").read_bytes() == anchored
                if unsent:
                    linked = ("--previous", permit["intent"])
                    # Whether admission refuses preview or apply, it cannot
                    # turn an ordinary Unsent receipt into a retry permit.
                    retry = run(args.noko, *family, "plan.apply", *apply_options, *linked,
                                "--plan", code=(0, 1, 3, 4))
                    if retry:
                        fresh = json.loads(retry.splitlines()[-1])
                        assert apply(fresh, *linked) != b"Complete"
                assert server.sends == ([] if unsent else [body])
                return run, review, expected, code

            assert apply(permit, fault="accepted") == b"Unknown"
            assert server.sends == [body]
            restart_broker()
            intent = permit["intent"]
            a = exported_attempt((app / "effects" / f"meta-attempt-v1-{intent}").read_bytes(), intent, body)
            d = digest(a)
            lookup(d, "pending")
            pending = run(args.noko, *review, code=4)
            assert pending == line("Unknown", "none", 1, 0, False)
            settled = (audit_root / "settled-audit").read_bytes()
            record = json.loads(settled)
            assert record["bodyDigest"] == digest(body).hex()
            assert record["delivery"] == ("committed" if native_verdict == "effect" else "settledRefusal")
            assert (audit_root / "affected-resource").exists() == (native_verdict == "effect")
            u, _ = audit(settled)
            now = int(time.time())
            different_claim = a[:-1] + bytes([a[-1] ^ 1])
            install(decision(different_claim, native_verdict.encode(), u, now - 1, now + 240), accepted=True)
            assert run(args.noko, *review, code=4) == pending
            assert server.sends == [body]
            install(decision(a, native_verdict.encode(), u, now - 1, now + 240), accepted=True)
            lookup(d, native_verdict, u)
            head_before = (state / ".head").read_bytes()
            expected = (line("Complete", "verifiedEffect", 1, 1, True) if native_verdict == "effect"
                        else line("Unsent", "verifiedNoEffect", 1, 0, True))
            with ThreadPoolExecutor(max_workers=2) as contenders:
                results = list(contenders.map(lambda _: run(args.noko, *review), range(2)))
            assert results == [expected, expected]
            anchored = (state / ".head").read_bytes()
            assert anchored != head_before
            for _ in range(2):
                assert run(args.noko, *review) == expected
                assert (state / ".head").read_bytes() == anchored
            assert server.sends == [body]
            if native_verdict == "noEffect":
                linked = ("--previous", intent)
                approvals = [json.loads(run(args.noko, *family, "plan.apply", *apply_options, *linked,
                                            "--plan").splitlines()[-1]) for _ in range(2)]
                assert approvals[0]["intent"] != approvals[1]["intent"]
                with ThreadPoolExecutor(max_workers=2) as contenders:
                    results = list(contenders.map(lambda approval: apply(approval, *linked), approvals))
                assert results.count(b"Complete") == 1, results
                assert server.sends == [body] * 2
        return run, review, expected, 0

    if native_verdict:
        with ExitStack() as lifecycle:
            def restart_broker():
                lifecycle.close()
                lifecycle.enter_context(listener())

            restart_broker()
            run, review, expected, code = actual_review(restart_broker)
        with listener():
            assert run(args.noko, *review, code=code) == expected
            if native_verdict in ("effect", "noEffect"):
                run(args.noko, "connector", "meta-marketing", "auth", "logout",
                    "--role", "reader", "--account", "fr")
                assert not run(args.noko, *review, code=3)
        return

    accepted_claims = []
    old_head = "1" * 64
    with listener():
        review_unclaimed()
        current = rpc({"schema": 1, "operation": "readHead"})["head"]
        cas = {"schema": 1, "operation": "compareAndSetHead", "expected": current, "next": old_head}
        assert rpc(cas) == {"ok": True, "head": old_head}
        assert rpc({**cas, "next": "2" * 64}) == {"ok": False, "head": old_head}
        before = (state / ".head").read_bytes()
        assert rpc({"schema": 1, "operation": "readHead"}, uid=broker) is None
        for length in (0, 8193):
            assert rpc(length.to_bytes(4, "big"), raw=True) is None

        for seed, launch, status in ((17, bytes(32), b"effect"), (18, b"l" * 32, b"noEffect")):
            a = frame(*attempt(seed, launch))
            d = digest(a)
            lookup(d, "pending")
            assert rpc({"schema": 1, "operation": "lookupDecision", "claimDigest": d.hex(),
                        "verdict": status.decode()}) is None
            u, _ = audit(b"synthetic settled broker codec fixture: " + status)
            now = int(time.time())
            valid = decision(a, status, u, now - 1, now + 240)
            install(valid, uid=writer)
            install(valid, writer_pin=broker)
            install(decision(a, status, u, now - 1, now + 240, signer=wrong_key))
            install(decision(a, status, u, now - 1, now + 240, binding=b"b" * 32))
            install(valid[:-1] + bytes([valid[-1] ^ 1]))
            install(valid + b"x")
            install(b"")
            install(b"x" * 8193)
            install(decision(a, status, digest(b"unstaged audit"), now - 1, now + 240))
            install(decision(a, status, u, now - 10, now - 1))
            install(decision(a, status, u, now + 30, now + 60))
            install(decision(a, status, u, now - 1, now + 301))
            for index, invalid in ((0, b"other.domain"), (1, number(4)), (2, number(25)),
                                   (3, b"o" * 31), (4, b"g" * 33), (5, bytes(16)),
                                   (6, number(2)), (7, b"l" * 31), (8, b"p" * 31),
                                   (9, b"w" * 31), (10, b"t" * 31),
                                   (2, (24).to_bytes(8, "big"))):
                changed = attempt(seed, launch)
                changed[index] = invalid
                install(decision(frame(*changed), status, u, now - 1, now + 240))
            lookup(d, "pending")
            install(valid, accepted=True)
            stored = state / "decisions" / d.hex()
            assert stored.read_bytes() == valid
            info = stored.stat()
            install(valid, accepted=True)
            assert stored.stat().st_ino == info.st_ino and stored.stat().st_mtime_ns == info.st_mtime_ns
            lookup(d, status.decode(), u)
            accepted_claims.append((d, status.decode(), u, a))
        assert (state / ".head").read_bytes() == before

    with listener():
        assert rpc({"schema": 1, "operation": "readHead"}) == {"ok": True, "head": old_head}
        for d, status, u, _ in accepted_claims:
            lookup(d, status, u)
        # After restart the saved reference still needs its exact staged audit.
        d, _, u, _ = accepted_claims[0]
        location = state / "audits" / u.hex()
        location.rename(location.with_name("removed"))
        lookup(d, "unavailable")
        d, _, u, a = accepted_claims[1]
        now = int(time.time())
        conflicting, _ = audit(b"synthetic conflicting positive broker codec fixture")
        assert conflicting != u
        install(decision(a, b"effect", conflicting, now - 1, now + 200))
        assert (state / "conflicts" / d.hex()).is_file()
        lookup(d, "unavailable")
        assert (state / ".head").read_bytes() == before

    print("Meta broker framing, owner installation, head custody and restart comparisons completed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("noko", type=lambda path: Path(path).resolve(strict=True))
    parser.add_argument("--driver", required=True, type=lambda path: Path(path).resolve(strict=True))
    parser.add_argument("--work-root", required=True, type=Path)
    parser.add_argument("--broker-uid", required=True, type=int)
    parser.add_argument("--writer-uid", required=True, type=int)
    parser.add_argument("--socket-gid", required=True, type=int)
    args = parser.parse_args()
    with TemporaryDirectory(prefix="mb-", dir=args.work_root) as root:
        exercise(args, Path(root).resolve())
    for verdict in ("effect", "noEffect", "direct", "unsent"):
        with TemporaryDirectory(prefix="mb-", dir=args.work_root) as root:
            exercise(args, Path(root).resolve(), verdict)


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "--exchange":
        sys.stdout.buffer.write(exchange(Path(sys.argv[2]), bytes.fromhex(sys.argv[3])))
    else:
        main()
