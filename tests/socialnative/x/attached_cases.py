"""Run the attached X cuts independently through the native fixture driver."""

from hashlib import sha256
import json
import os
import stat
import time

from attached_journal import (
    CHUNK, COMPLETE, GRANTS, INIT_BODY, PENDING, PUBLISH_BODY, READER, TOTAL, WRITER,
    Recipe, append_envelope, check_journal, inspect, journal_leaves, leaf,
)
from journeys import Journey, approval, compact, compact_sorted, multipart, outcome, unique_object

# Preserve the bytes produced by the original peer's JSON encoder.
INIT = json.dumps({"data": {"id": "123"}}).encode()
WAIT = json.dumps({"data": {"id": "123", "processing_info": {"state": "pending",
                                                            "check_after_secs": 1}}}).encode()
READY = json.dumps({"data": {"id": "123", "processing_info": {"state": "succeeded"}}}).encode()
POST = json.dumps({"data": {"id": "81", "text": "hello"}}).encode()
POLL = "/2/media/upload?media_id=123"
DATA = (bytes(range(251)) * (TOTAL // 251 + 1))[:TOTAL]

# The four native header fields and JSON ordinal are separate observations.
DONE = (0, "Complete", 5, True, 5)
WAITING = (1, "Pending", 3, True, 4)
MISSING = (1, "Partial", 4, False, 5)
AFTER_FINALIZE_RECEIPT = (1, "Unknown", 3, False, 4)
AFTER_POST_RECEIPT = (1, "Unknown", 4, False, 5)


def receipt(raw, expected, *, selected=False):
    assert raw.endswith(b"\n") and b"\r" not in raw, raw
    lines = raw.decode().split("\n")[:-1]
    code, category, confirmed, durable, ordinal = expected
    assert lines[0] == f"{code} {category} {confirmed} {str(durable).lower()}", (lines, expected)
    frames = [json.loads(line, object_pairs_hook=unique_object) for line in lines[1:]]
    expected_frame = {"category": category, "phase": ordinal, "confirmed": confirmed,
                      "acknowledged": TOTAL, "durable": durable}
    expected_frames = [expected_frame] + ([{"id": "81"}] if selected else [])
    assert compact_sorted(frames) == compact_sorted(expected_frames), frames


def check_wire(requests, boundary, *, polled, published):
    assert len(requests) == 4 + polled + published
    init, first, tail, finalize = requests[:4]
    assert init == ("POST", "/2/media/upload/initialize", INIT_BODY, "application/json")
    for index, segment in enumerate((first, tail)):
        data = DATA[index * CHUNK:(index + 1) * CHUNK]
        multipart(segment, "/2/media/upload/123/append", [("segment_index", str(index))], data, "media")
        prefix, suffix = append_envelope(boundary, index)
        assert segment[2] == prefix + data + suffix and segment[3] == f"multipart/form-data; boundary={boundary}"
    assert finalize == ("POST", "/2/media/upload/123/finalize", b"", "")
    if polled:
        assert requests[4] == ("GET", POLL, b"", "")
    if published:
        assert requests[-1] == ("POST", "/2/tweets", PUBLISH_BODY, "application/json")


def prepare(j):
    path = j.session / "fixture.png"
    path.touch(mode=0o600, exist_ok=False)
    path.write_bytes(DATA)
    j.provision("xr", "reader", READER, ("", "123"))
    j.provision("xw", "writer", WRITER, ("", "123"), ("", str(j.session)))
    args = ("create_post", "--account", "xw", "--grant", "create_post", "--select", "id",
            "--arguments", compact({"text": "hello", "attachments": [
                {"kind": "image", "filePath": str(path)}]}), "--read-grant", str(path))
    for right in GRANTS:
        args += ("--related-grant", f"{right}@xw")
    outcome(j.invoke(*args, "--plan"), 2, "Invalid")
    j.empty()
    outcome(j.invoke(*args, "--related-grant", "media.status@xr", "--plan"), 2, "Invalid")
    j.empty()
    return path, (*args, "--reader-account", "xr", "--reader-grant", "media.status")


def check_preview(lines, recipe):
    pair = approval(lines)
    approval_row, metadata = map(json.loads, lines[1:])
    assert metadata == {
        "operation": "create_post", "phases": 5, "resourceSha256": recipe.resource.hex(),
        "requestSha256": recipe.init_wire.hex(), "rights": ["create_post", *GRANTS, "media.status"],
        "limits": {"requestBytes": 262144, "responseBytes": 1024**2,
                   "fileBytes": 512 * 1024**2, "seconds": 30},
        "files": [{"sha256": sha256(DATA).hexdigest(), "bytes": TOTAL}],
        "ordered": [{"right": right, "count": count} for right, count in (
            ("media.initialize", 1), ("append_media_upload", 2), ("finalize_media_upload", 1),
            ("create_post", 1),
        )],
    }
    return pair, approval_row


def assert_unchanged(j, fd, intent, before, calls, expected, raw_expected):
    leaves = journal_leaves(fd)
    for args in calls:
        raw = j.invoke(*args, raw=True)
        receipt(raw, expected)
        assert raw == raw_expected
        j.empty()
        assert inspect(j, fd, intent) == before and journal_leaves(fd) == leaves, args[0]


def negative_journal(j, fd, intent, status, apply, before, status_frame):
    # A separately authenticated Claim 4 in the Claim 5 slot is present but
    # cannot advance the chain. An unreadable leaf also cannot count as ENOENT.
    successor = j.session / leaf(intent, 4, 5)
    source = j.session / leaf(intent, 4, 4)
    successor.touch(mode=0o600, exist_ok=False)
    try:
        successor.write_bytes(source.read_bytes())
        rows, _ = inspect(j, fd, intent)
        assert rows["Claim", 5, 0].ordinal == 4
        for args in (status, apply):
            receipt(j.invoke(*args, raw=True), AFTER_POST_RECEIPT)
            j.empty()
        with successor.open("wb") as replacement:
            replacement.write(b"damaged")
        rows, _ = inspect(j, fd, intent)
        assert rows["Claim", 5, 0] == "Invalid"
        for args in (status, apply):
            receipt(j.invoke(*args, raw=True), AFTER_POST_RECEIPT)
            j.empty()
    finally:
        successor.unlink()
    resolution = j.session / leaf(intent, 6, 4)
    intact = resolution.read_bytes()
    try:
        # Keep record size and kind. A flipped authentication tag must not
        # promote Pending or be treated as a missing Resolution.
        resolution.write_bytes(intact[:-1] + bytes((intact[-1] ^ 1,)))
        rows, _ = inspect(j, fd, intent)
        assert rows["Resolution", 4, 0] == "Invalid"
        for args in (status, apply):
            receipt(j.invoke(*args, raw=True), AFTER_FINALIZE_RECEIPT)
            j.empty()
    finally:
        resolution.write_bytes(intact)
    assert_unchanged(j, fd, intent, before, (status, apply), MISSING, status_frame)


def negative_duplicate(j, fd, intent, status, apply, before, status_frame):
    source = j.session / leaf(intent, 6, 4)
    duplicate = j.session / leaf(intent, 6, 5)
    duplicate.touch(mode=0o600, exist_ok=False)
    try:
        duplicate.write_bytes(source.read_bytes())
        rows, _ = inspect(j, fd, intent)
        assert rows["Resolution", 5, 0] == before[0]["Resolution", 4, 0]
        for args in (status, apply):
            receipt(j.invoke(*args, raw=True), AFTER_POST_RECEIPT)
            j.empty()
    finally:
        duplicate.unlink()
    assert_unchanged(j, fd, intent, before, (status, apply), DONE, status_frame)


def journal_case(j, reply, correlation, *, cut=None, live=DONE, reopened=DONE,
                 pending=False, polls=0, published=True, resolved=False, recover=False, negative=False):
    path, args = prepare(j)
    if correlation:
        args += ("--correlation", correlation)
    fd = os.open(j.session, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        login = j.invoke("observe-attached-logins")
        recipe = Recipe.fixture(path, DATA, correlation, login, os.fstat(fd))
        pair, approval_row = check_preview(j.invoke(*args, "--plan"), recipe)
        j.empty()
        assert approval_row["issued"] == j.clock
        intent = pair[1]
        check_journal(fd, inspect(j, fd, intent), recipe, approval_row)
        j.empty()
        status = (*args[:5], "--status", intent)
        reconcile = (*args, "--reconcile", intent)
        apply = (*args, *pair)
        outcome(j.invoke(*args, "--status", intent), 2, "Invalid", phases=0, durable=False)
        j.empty()

        j.peer.attached_poll = (fd, intent, [])
        try:
            finalize = WAIT if pending else INIT
            j.script(reply(200, INIT), reply(204, None), reply(204, None), reply(200, finalize),
                     *((reply(200, READY),) if polls else ()),
                     *((reply(200, POST),) if published else ()))
            actual = ("record-attached-cut", *apply) if cut else apply
            live_frame = j.invoke(*actual, cut=cut, raw=True)
            requests = j.take()
            # Capture the independently written event before any verification
            # read or later status invocation can sync the journal.
            try:
                marker_fd = os.open(".x-attached-cut", os.O_RDONLY | os.O_NOFOLLOW, dir_fd=fd)
            except FileNotFoundError:
                event, marker_info = None, None
            else:
                with os.fdopen(marker_fd, "rb") as marker:
                    marker_info = os.fstat(marker.fileno())
                    event = marker.read(65)
            observed = inspect(j, fd, intent)
            status_frame = j.invoke(*status, raw=True)
            j.empty()
            print(f"X attached {correlation or 'immediate'} apply={live_frame!r} status={status_frame!r} "
                  f"wire={[(method, target, len(body)) for method, target, body, _ in requests]!r} "
                  f"cut={event!r}", flush=True)
            assert event == (f"{cut}\n".encode() if cut else None)
            if event is not None:
                assert (marker_info.st_mode, marker_info.st_uid, marker_info.st_nlink) == (
                    stat.S_IFREG | 0o600, os.geteuid(), 1,
                )
            check_wire(requests, recipe.boundary, polled=bool(polls), published=published)
            check_poll_events(j, polls)
            receipt(live_frame, live, selected=cut is None and published)
            receipt(status_frame, reopened)
            replies = [(COMPLETE, INIT), (COMPLETE, b""), (COMPLETE, b""),
                       (PENDING if pending else COMPLETE, finalize)]
            if published:
                replies.append((COMPLETE, POST))
            check_journal(fd, observed, recipe, approval_row, replies,
                          resolution=READY if resolved else None, polls=polls)
            assert_unchanged(j, fd, intent, observed, (status, apply), reopened, status_frame)
            if recover:
                j.script(reply(200, READY))
                started = time.monotonic_ns()
                recovery = j.invoke(*reconcile, raw=True)
                assert j.take() == [("GET", POLL, b"", "")]
                check_poll_events(j, 2, recovery_started=started)
                receipt(recovery, MISSING)
                recovered = inspect(j, fd, intent)
                check_journal(fd, recovered, recipe, approval_row, replies, resolution=READY, polls=2)
                for coordinate, row in observed[0].items():
                    if coordinate not in (("Processing_Poll", 4, 2), ("Resolution", 4, 0)):
                        assert recovered[0][coordinate] == row, coordinate
                assert_unchanged(j, fd, intent, recovered, (status, reconcile, apply), MISSING, recovery)
            if negative:
                negative_journal(j, fd, intent, status, apply, observed, status_frame)
            if cut == "After_Receipt@5":
                negative_duplicate(j, fd, intent, status, apply, observed, status_frame)
        finally:
            j.peer.attached_poll = None
    finally:
        os.close(fd)


def check_poll_events(j, count, *, recovery_started=None):
    _, _, events = j.peer.attached_poll
    finalize, *polls = events
    assert finalize[0] == "finalize" and len(polls) == count
    for attempt, (kind, arrived, charged) in enumerate(polls, 1):
        assert kind == "poll" and charged == tuple(range(1, attempt + 1))
        start = finalize[1] if attempt == 1 else recovery_started
        assert start is not None and arrived - start >= 1_000_000_000


def attachment_peer(base):
    class AttachedPeer(base):
        def end_headers(self):
            active = self.server.attached_poll
            if active is not None and self.command == "POST" and self.path == "/2/media/upload/123/finalize":
                active[2].append(("finalize", time.monotonic_ns(), ()))
            super().end_headers()

        def do_GET(self):
            active = self.server.attached_poll
            if active is not None and self.path == POLL:
                arrived = time.monotonic_ns()
                directory, intent, events = active
                prefix = leaf(intent, 8, 4)
                charged = []
                for i in range(1, 11):
                    try:
                        info = os.stat(f"{prefix}-{i - 1}", dir_fd=directory, follow_symlinks=False)
                    except FileNotFoundError:
                        continue
                    if stat.S_ISREG(info.st_mode):
                        charged.append(i)
                events.append(("poll", arrived, tuple(charged)))
            super().do_GET()

    return AttachedPeer


def run_attached(j, reply):
    cases = (
        ("immediate", "", {}),
        ("before-resolution", "Before_Resolution-4",
         dict(cut="Before_Resolution@4", live=WAITING, reopened=WAITING, pending=True,
              polls=1, published=False)),
        ("after-resolution", "After_Resolution-4",
         dict(cut="After_Resolution@4", live=WAITING, reopened=MISSING, pending=True,
              polls=1, published=False, resolved=True, negative=True)),
        ("after-final-receipt", "After_Receipt-5",
         dict(cut="After_Receipt@5", live=AFTER_POST_RECEIPT, pending=True, polls=1, resolved=True)),
        ("pending-recovery", "Before_Resolution-4",
         dict(cut="Before_Resolution@4", live=WAITING, reopened=WAITING, pending=True,
              polls=1, published=False, recover=True)),
        ("pending-before-poll", "After_Receipt-4",
         dict(cut="After_Receipt@4", live=AFTER_FINALIZE_RECEIPT, reopened=WAITING,
              pending=True, published=False)),
        ("inline-resolution", "Inline-Resolution-4", dict(pending=True, polls=1, resolved=True)),
    )
    failures = []
    base = j.peer.RequestHandlerClass
    j.peer.attached_poll = None
    j.peer.RequestHandlerClass = attachment_peer(base)
    try:
        for name, correlation, flags in cases:
            try:
                case = Journey(j.driver, j.session / name, j.cert, j.peer, j.call, clock=j.clock)
                journal_case(case, reply, correlation, **flags)
            except Exception as error:
                error.add_note(f"X attached fixture {name}")
                failures.append(error)
                # The next case has its own journal and script. Keep the
                # failed case in the group verdict and report leftover traffic.
                with j.peer.lock:
                    error.add_note(f"peer saw {len(j.peer.requests)} undrained requests, "
                                   f"{len(j.peer.script or ())} unused replies, "
                                   f"{j.peer.unexpected} unexpected requests")
                    j.peer.requests.clear()
                    j.peer.content_types.clear()
                    j.peer.script = None
                    j.peer.unexpected = 0
    finally:
        j.peer.RequestHandlerClass = base
    if failures:
        raise ExceptionGroup("X attached journal cases failed", failures)


def main():
    # Isolated entry: an earlier unrelated journey failure cannot hide a cut.
    from argparse import ArgumentParser
    from pathlib import Path
    import ssl
    from tempfile import TemporaryDirectory
    from threading import Lock, Thread

    from probe import Reply, TLS_Server, driver_call, isolated_run

    if not __debug__:
        raise RuntimeError("X attached evidence requires enabled assertions")
    parser = ArgumentParser(description=__doc__)
    for name in ("driver", "openssl", "work-root"):
        parser.add_argument(f"--{name}", required=True, type=lambda path: Path(path).resolve(strict=True))
    args = parser.parse_args()
    with TemporaryDirectory(prefix="noko-x-attached-", dir=args.work_root) as temporary:
        root = Path(temporary).resolve()
        cert, key = root / "ca.pem", root / "key.pem"
        created = isolated_run(
            args.openssl, ("req", "-x509", "-nodes", "-newkey", "rsa:2048", "-subj", "/CN=api.x.com",
                           "-addext", "subjectAltName=DNS:api.x.com", "-days", "1",
                           "-keyout", key, "-out", cert),
            root, None,
        )
        assert created.returncode == 0, "fixture TLS certificate generation failed"
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(certfile=cert, keyfile=key)
        with TLS_Server(tls) as peer:
            peer.lock, peer.requests, peer.reply, peer.pages = Lock(), [], {}, None
            peer.script, peer.unexpected, peer.content_types = None, 0, []
            worker = Thread(target=peer.serve_forever)
            worker.start()
            try:
                run_attached(Journey(str(args.driver), root / "attached", cert, peer, driver_call), Reply)
                print("X attached journal assertions complete")
            finally:
                peer.shutdown()
                worker.join()


if __name__ == "__main__":
    main()
