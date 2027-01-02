"""Exercise OfflineRun controls with a real Darwin peer and a receipt fixture."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import select
import shlex
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "odin/cmd/noko-desktop-delivery"))
import offline_launcher as launcher
from launcher_session import bundle_roles

REVIEW = "ab" * 32
LEGACY_LOCK = ".noko/nokoapp/app.lock"
PROFILE_LOCK = ".noko/nokoapp/run/app.lock"


def exact(sock, length):
    data = b""
    while len(data) < length:
        block = sock.recv(length - len(data))
        if not block:
            raise ValueError("truncated fixture ticket")
        data += block
    return data


def response(root, sequence, current, previous, transaction, verb="status"):
    state = b"\0\0\0\x15noko.desktop.state.v1" + root + struct.pack(">Q", sequence)
    for pin in (current, previous):
        state += b"\x01" + bytes.fromhex(pin.replace(":", "")) if pin else b"\0"
    return {
        "state": state.hex(), "sequence": sequence, "current": current, "previous": previous,
        "transaction": transaction, "verb": verb, "phase": "Committed" if transaction else "Unchanged",
        "status": "ok", "primary": "None", "cleanup": "None", "decision": "Allow",
        "remaining": [slot for slot, pin in (("Current", current), ("Previous", previous)) if pin],
        "changes": None, "provisioning": "unprovisioned", "review": "", "passkeys_available": False,
        "recovery_required": False,
    }


def fixture_delivery(args):
    # The fake delivery command never maps a product. It speaks the actual
    # delivery grant/consume transport and reports controlled observations.
    with socket.socket(fileno=5) as channel:
        ticket = exact(channel, 474)
        assert ticket.startswith(b"NOKODLV1")
        root, nonce, tx = ticket[40:56], ticket[88:104], ticket[104:120].hex()
        scratch = Path(os.environ["TMPDIR"])
        retained, pending = scratch / "receipt", scratch / "pending"
        current = json.loads(retained.read_text()) if retained.exists() else response(root, 0, "", "", "")
        result = current
        verb = args[0]
        options = dict(zip(args[1::2], args[2::2]))
        mode_path = scratch / "delivery-mode"
        mode = mode_path.read_text() if mode_path.exists() else ""
        code = 0
        if verb == "status":
            if pending.exists():
                result = dict(current, status="failed", phase="Recovery_Required",
                              recovery_required=True, primary="Recovery_Required")
                code = 1
            if mode == "duplicate":
                print(json.dumps(result)[:-1] + ',"state":"forged"}')
                return code
            if mode == "oversize":
                print(" " * (256 * 1024) + json.dumps(result))
                return code
            if mode == "cleanup":
                result = dict(result, cleanup="IO")
            if mode == "wrong-receipt":
                result = dict(result, transaction="de" * 16)
        elif verb in ("install", "rollback", "uninstall", "recover"):
            if options["--expect"] != current["state"]:
                return 1
            if "--apply" in options:
                assert options["--apply"] == REVIEW
                channel.sendall(nonce)
                assert channel.recv(1) == b"\x01"
            if verb == "recover":
                assert pending.exists() or current["transaction"] == tx or not any(nonce)
                result = dict(current, verb=verb, transaction=options["--transaction"])
                result["phase"] = "Committed" if current["transaction"] == result["transaction"] else "Unchanged"
                if pending.exists():
                    pending.unlink()
            else:
                if verb == "install":
                    new, previous = options["--bundle"], current["current"]
                elif verb == "rollback":
                    new, previous = current["previous"], current["current"]
                else:
                    new, previous = "", ""
                after = response(root, current["sequence"] + 1, new, previous, tx)
                if mode.startswith("interrupt"):
                    pending.write_text(tx)
                    if mode == "interrupt-after":
                        retained.write_text(json.dumps(after))
                        current = after
                    result = dict(current, verb=verb, transaction=tx, status="failed",
                                  phase="Recovery_Required", recovery_required=True, primary="IO")
                    code = 1
                else:
                    retained.write_text(json.dumps(after))
                    result = dict(after, verb=verb)
        else:
            return 2
    print(json.dumps(result))
    return code


def request(run, args, **options):
    return launcher.control(run, {"args": args, **options})


def output(reply, code=0):
    assert reply["exit"] == code, reply
    return json.loads(reply["output"])


def selection(receipt):
    return {"expect": receipt["state"], "transaction": receipt["transaction"],
            "current": receipt["current"]}


def launch(run, receipt):
    return launcher.control(run, {"launch": selection(receipt)})


def reconcile(run, receipt, released=True):
    return launcher.control(run, {"reconcile": {**selection(receipt), "incumbent_released": released}})


def refused(operation, *args):
    try:
        operation(*args)
    except (ValueError, OSError):
        return
    raise AssertionError("operation unexpectedly reached authority")


def field(raw):
    return struct.pack(">I", len(raw)) + raw


def digest(raw):
    return hashlib.sha256(raw).digest()


def fixture_members(app, generation):
    return (
        (b"Contents", 1, 0, 0o755, b""),
        (b"Contents/Info.plist", 3, 0, 0o644, b"fixture plist"),
        (b"Contents/MacOS", 1, 0, 0o755, b""),
        (b"Contents/MacOS/noko", 2, 1, 0o755, b"fixture sibling bytes " + bytes([generation])),
        (b"Contents/MacOS/noko-app", 2, 0, 0o755, app),
        (b"Contents/MacOS/noko-storage", 2, 2, 0o755, b"fixture storage"),
        (b"Contents/Resources", 1, 0, 0o755, b""),
        (b"Contents/Resources/NokoAppIcon.icns", 4, 0, 0o644, b"fixture icon"),
    )


def member_record(name, kind, role, mode, data, *, facts=">IIIQ"):
    return field(name) + struct.pack(facts, kind, role, mode, len(data)) + (
        digest(data) if data else bytes(32))


def tree_record(tree):
    return tree + digest(field(b"noko-desktop-tree/v1") + tree)


def write_record(run, generation, source):
    members = fixture_members(source.read_bytes(), generation)
    gen = bytes([generation]) * 16
    tree = struct.pack(">I", len(members)) + b"".join(member_record(*member) for member in members)
    record = (field(b"noko-desktop-bundle/v1") + gen + digest(b"build") + field(b"1.0.0") +
              struct.pack(">Q", generation) + tree_record(tree))
    stage = run.path / "workspace" / ("stage-" + gen.hex())
    stage.mkdir(mode=0o700)
    sidecar = stage / "bundle.record"
    sidecar.write_bytes(record)
    sidecar.chmod(0o600)
    bundle = stage / "Noko.app"
    bundle.mkdir(mode=0o755)
    for name, kind, _, mode, data in members:
        path = bundle / os.fsdecode(name)
        if kind == 1:
            path.mkdir(mode=mode)
        else:
            path.write_bytes(data)
        path.chmod(mode)
    bundle.chmod(0o755)
    return gen.hex() + ":" + digest(record).hex(), bundle


def legacy_tree(members):
    return struct.pack(">I", len(members)) + b"".join(
        member_record(*member, facts=">BBHQ") for member in members)


def legacy_record(members):
    tree = legacy_tree(members)
    return (field(b"noko.desktop.bundle.v1") + digest(b"build") + field(b"1.0.0") +
            struct.pack(">Q", 1) + tree + digest(field(b"noko.desktop.tree.v1") + tree))


def bundle_record_controls(run, peer):
    pin, bundle = write_record(run, 1, peer)
    record = (bundle.parent / "bundle.record").read_bytes()
    gen = bytes.fromhex(pin.split(":")[0])
    members = fixture_members(peer.read_bytes(), 1)
    expected_roles = {
        role: (len(data), digest(data)) for _, kind, role, _, data in members if kind == 2
    }
    assert bundle_roles(record, pin) == expected_roles
    header = field(b"noko-desktop-bundle/v1") + gen
    version_start = len(header) + 32
    version_end = version_start + len(field(b"1.0.0"))
    tree_start = version_end + 8
    tree = record[tree_start:-32]
    member_bytes = [member_record(*member) for member in members]

    def change_member(index, offset, value):
        entries = member_bytes.copy()
        entry = entries[index]
        at = len(field(members[index][0])) + offset
        entries[index] = entry[:at] + value + entry[at + len(value):]
        return record[:tree_start] + tree_record(tree[:4] + b"".join(entries))

    valid_version = field(b"1.2.3-rc.0+001")
    qualified = record[:version_start] + valid_version + record[version_end:]
    assert bundle_roles(qualified, gen.hex() + ":" + digest(qualified).hex()) == expected_roles
    variants = {
        "legacy format": legacy_record(members),
        "missing generation": record[:len(header) - 16] + record[len(header):],
        "wrong generation": record[:len(header) - 16] + bytes([2]) * 16 + record[len(header):],
        "zero generation": record[:len(header) - 16] + bytes(16) + record[len(header):],
        "compact member fields": record[:tree_start] + tree_record(legacy_tree(members)),
        "zero build digest": header + bytes(32) + record[version_start:],
        "zero build number": record[:version_end] + bytes(8) + record[tree_start:],
        "wrong member count": record[:tree_start] + tree_record(struct.pack(">I", 7) + tree[4:]),
        "reordered members": record[:tree_start] + tree_record(
            tree[:4] + member_bytes[1] + member_bytes[0] + b"".join(member_bytes[2:])),
        "wrong kind": change_member(3, 0, struct.pack(">I", 3)),
        "wrong role": change_member(3, 4, struct.pack(">I", 0)),
        "mode with extra bits": change_member(3, 8, struct.pack(">I", 0o4755)),
        "directory length": change_member(0, 12, struct.pack(">Q", 1)),
        "directory digest": change_member(0, 20, digest(b"directory")),
        "empty app length": change_member(4, 12, bytes(8)),
        "oversized storage length": change_member(5, 12, struct.pack(">Q", 512 * 1024 * 1024 + 1)),
        "oversized plist length": change_member(1, 12, struct.pack(">Q", 256 * 1024 + 1)),
        "oversized icon length": change_member(7, 12, struct.pack(">Q", 16 * 1024 * 1024 + 1)),
        "zero file digest": change_member(7, 20, bytes(32)),
        "wrong tree digest": record[:-32] + digest(field(b"noko.desktop.tree.v1") + tree),
        "zero tree digest": record[:-32] + bytes(32),
        "truncated digest": record[:-1],
        "trailing byte": record + b"\0",
        "oversized record": record.ljust(256 * 1024 + 1, b"\0"),
    }
    for version in (b"", b"1.00.0", b"1.2.3-00", b"1.2.3+bad\0", b"1.2.3+" + b"x" * 123):
        variants[f"invalid version {version!r}"] = record[:version_start] + field(version) + record[version_end:]
    for label, changed in variants.items():
        # Re-pin each malformed record so the outer digest alone cannot reject it.
        try:
            bundle_roles(changed, gen.hex() + ":" + digest(changed).hex())
        except ValueError:
            continue
        raise AssertionError("accepted " + label)
    refused(bundle_roles, qualified, pin)
    print(f"Passed {len(variants) + 1} bundle record refusal controls", flush=True)


def install(run, old, pin, *, code=0):
    return output(request(run, ["install", "--bundle", pin, "--expect", old["state"], "--apply", REVIEW],
                          authorize=True), code)


def setup(run, peer):
    pin, tree = write_record(run, 1, peer)
    receipt = install(run, output(request(run, ["status"])), pin)
    shutil.copytree(tree, run.path / "install/Noko.app")
    return receipt


def wait_marker(path, timeout=10):
    deadline = time.monotonic() + timeout
    while not path.exists():
        if time.monotonic() >= deadline:
            raise AssertionError("missing fixture event " + path.name)
        time.sleep(0.01)


def set_peer(run, mode):
    scratch = run.path / "scratch"
    for leaf in ("peer-exec", "peer-ack", "peer-partial", "peer-go"):
        (scratch / leaf).unlink(missing_ok=True)
    (scratch / "peer-mode").write_text(mode)
    return scratch


def joined_and_stop(run, receipt):
    scratch = set_peer(run, "clean")
    with open("/dev/null", "rb") as null:
        extra = fcntl.fcntl(null.fileno(), fcntl.F_DUPFD, 40)
        try:
            assert launch(run, receipt) == {"status": "joined", "exit": 0}
        finally:
            os.close(extra)
    assert (scratch / "peer-ack").is_file()
    refused(reconcile, run, receipt)

    set_peer(run, "stop")
    with ThreadPoolExecutor(max_workers=1) as tasks:
        future = tasks.submit(launch, run, receipt)
        try:
            wait_marker(scratch / "peer-ack")
            refused(request, run, ["status"])
            refused(run.put_input, "input", b"blocked")
            refused(launch, run, receipt)
        finally:
            run.request_stop()
        assert future.result(timeout=15) == {"status": "joined", "exit": 0}


def protocol_fault(run, receipt, mode):
    scratch = set_peer(run, mode)
    result = launch(run, receipt)
    assert result["status"] == ("attached" if mode == "attach" else "fenced"), result
    assert (scratch / "peer-ack").exists() == (mode in ("loss", "attach", "abnormal", "trailing"))
    refused(launch, run, receipt)
    refused(run.put_input, "input", b"blocked")
    if mode == "attach":
        home = run.path / "home"
        (home / ".noko").mkdir(mode=0o700)
        app = home / ".noko/nokoapp"
        app.mkdir(mode=0o700)
        lock = os.open(app / "app.lock", os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            refused(reconcile, run, receipt)
        finally:
            os.close(lock)
    assert reconcile(run, receipt) == {"status": "reconciled"}
    set_peer(run, "clean")
    assert launch(run, receipt)["status"] == "joined"


def private_lock(path):
    return os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)


def fixture_incumbent(paths):
    with ExitStack() as stack:
        for path in paths:
            fd = private_lock(path)
            stack.callback(os.close, fd)
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        print("ready", flush=True)
        assert sys.stdin.buffer.read(1) == b""


@contextmanager
def incumbent(run, *paths):
    home = run.path / "home"
    with subprocess.Popen([sys.executable, "-I", "-B", str(Path(__file__).resolve()),
                           "--fixture-incumbent", *(str(home / path) for path in paths)],
                          cwd=home, env={"HOME": str(home), "TMPDIR": str(run.path / "scratch")},
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        try:
            assert select.select([child.stdout], [], [], 10)[0], "incumbent never obtained its locks"
            assert child.stdout.read(6) == b"ready\n"
            parent, _, birth = launcher.darwin.process(child.pid)
            assert parent == os.getpid() and birth > 0 and child.poll() is None
            yield child
        finally:
            child.stdin.close()
            try:
                assert child.wait(timeout=10) == 0
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
                raise


def profile_paths(run):
    app = run.path / "home/.noko/nokoapp"
    app.parent.mkdir(mode=0o700)
    app.mkdir(mode=0o700)
    return app, app / "run"


def blocked_release(run, receipt):
    refused(launch, run, receipt)
    refused(install, run, receipt, receipt["current"])
    refused(run.put_input, "locked-input", b"blocked")
    assert not (run.path / "workspace/locked-input").exists()


def exact_release(run, receipt):
    for confirmation in (False, 1):
        try:
            reconcile(run, receipt, confirmation)
        except ValueError as exc:
            assert str(exc) == "an independent incumbent observation is required"
        else:
            raise AssertionError("missing literal independent confirmation")
        blocked_release(run, receipt)
    refused(reconcile, run, dict(receipt, transaction="de" * 16))
    blocked_release(run, receipt)
    delivery_mode = run.path / "scratch/delivery-mode"
    for mode in ("wrong-receipt", "cleanup"):
        delivery_mode.write_text(mode)
        try:
            refused(reconcile, run, receipt)
            blocked_release(run, receipt)
        finally:
            delivery_mode.unlink()
    assert reconcile(run, receipt) == {"status": "reconciled"}
    run.put_input("locked-input", b"released")
    set_peer(run, "clean")
    assert launch(run, receipt) == {"status": "joined", "exit": 0}


def incumbent_contention(run, receipt, mode, held, other_free):
    _, profile = profile_paths(run)
    if held == PROFILE_LOCK or other_free:
        profile.mkdir(mode=0o700)
    if other_free:
        free = PROFILE_LOCK if held == LEGACY_LOCK else LEGACY_LOCK
        os.close(private_lock(run.path / "home" / free))
    scratch = set_peer(run, mode)
    with incumbent(run, held) as child:
        status = "attached" if mode == "attach" else "fenced"
        assert launch(run, receipt) == {"status": status, "exit": 0}
        assert (scratch / "peer-ack").is_file() and child.poll() is None
        blocked_release(run, receipt)
        try:
            reconcile(run, receipt)
        except BlockingIOError as exc:
            assert exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK)
            assert exc.strerror == f"profile lock is held: {held}"
        else:
            raise AssertionError("a joined product released a live incumbent's lock")
        blocked_release(run, receipt)
    exact_release(run, receipt)


@contextmanager
def profile_fault(profile, fault):
    leaf = profile / "app.lock"
    if fault == "unsafe-run":
        profile.symlink_to(profile.parent, target_is_directory=True)
        try:
            yield "unsafe named object"
        finally:
            profile.unlink()
        return
    if fault == "unsafe-leaf":
        other = profile / "other.lock"
        leaf.hardlink_to(other)
        try:
            yield "unsafe named object"
        finally:
            leaf.unlink()
        return

    target = profile if fault == "replaced-run" else leaf
    original = target.with_name(target.name + ".original")
    lock_identity = leaf.stat().st_ino
    flock = fcntl.flock

    def replace_after_lock(fd, flags):
        result = flock(fd, flags)
        if os.fstat(fd).st_ino == lock_identity:
            target.rename(original)
            if target == profile:
                target.mkdir(mode=0o700)
            else:
                os.close(private_lock(target))
        return result

    with patch.object(fcntl, "flock", replace_after_lock):
        try:
            yield "private directory changed" if target == profile else "named object lost continuity"
        finally:
            if original.exists():
                if target == profile:
                    target.rmdir()
                else:
                    target.unlink()
                original.rename(target)


def incumbent_unsafe(run, receipt, fault):
    _, profile = profile_paths(run)
    if fault != "unsafe-run":
        profile.mkdir(mode=0o700)
        os.close(private_lock(profile / ("other.lock" if fault == "unsafe-leaf" else "app.lock")))
    set_peer(run, "clean")
    with profile_fault(profile, fault):
        assert launch(run, receipt) == {"status": "fenced", "exit": 0}
    blocked_release(run, receipt)
    with profile_fault(profile, fault) as diagnostic:
        try:
            reconcile(run, receipt)
        except ValueError as exc:
            assert str(exc) == diagnostic
        else:
            raise AssertionError("unsafe profile custody was reconciled")
    blocked_release(run, receipt)
    exact_release(run, receipt)


def incumbent_cleanup(run, receipt):
    pin = launcher.Product.pin

    def failed_close():
        raise OSError(errno.EIO, "fixture product close failed")

    def pin_with_failed_close(product):
        pin(product)
        product.pins.callback(failed_close)

    set_peer(run, "clean")
    with patch.object(launcher.Product, "pin", pin_with_failed_close):
        assert launch(run, receipt) == {"status": "fenced", "exit": 0}
    blocked_release(run, receipt)
    exact_release(run, receipt)


def unjoined_descendant(run, receipt):
    scratch = set_peer(run, "hold")
    try:
        assert launch(run, receipt) == {"status": "not-stopped"}
        assert reconcile(run, receipt) == {"status": "not-stopped"}
        refused(request, run, ["status"])
        refused(install, run, receipt, receipt["current"])
        refused(launch, run, receipt)
    finally:
        (scratch / "peer-go").touch()
    deadline = time.monotonic() + 10
    while (result := reconcile(run, receipt)) == {"status": "not-stopped"}:
        assert time.monotonic() < deadline
        time.sleep(0.02)
    assert result == {"status": "reconciled"}


def drift_before_ack(run, receipt, leaf):
    scratch = set_peer(run, "partial")
    with ThreadPoolExecutor(max_workers=1) as tasks:
        future = tasks.submit(launch, run, receipt)
        image = run.path / ("install/Noko.app/Contents/MacOS/" + leaf)
        original = image.with_suffix(".original")
        try:
            wait_marker(scratch / "peer-partial")
            original.write_bytes(image.read_bytes())
            original.chmod(0o755)
            original.replace(image)
        finally:
            (scratch / "peer-go").touch()
        assert future.result(timeout=15)["status"] == "fenced"
        assert not (scratch / "peer-ack").exists()


def clock_during_ack(run, receipt, expires):
    scratch = set_peer(run, "partial")
    real = launcher.clock_ns
    def clock():
        now = real()
        if not (scratch / "clock-fault").exists():
            return now
        return now + 6_000_000_000 if expires else 1

    with patch.object(launcher, "clock_ns", clock):
        with ThreadPoolExecutor(max_workers=1) as tasks:
            future = tasks.submit(launch, run, receipt)
            try:
                wait_marker(scratch / "peer-partial")
                (scratch / "clock-fault").touch()
            finally:
                (scratch / "peer-go").touch()
            assert future.result(timeout=15)["status"] in ("fenced", "not-stopped")
    assert not (scratch / "peer-ack").exists()


def unsolicited_status(run, peer):
    pin, tree = write_record(run, 1, peer)
    shutil.copytree(tree, run.path / "install/Noko.app")
    scratch = set_peer(run, "clean")
    root = output(request(run, ["status"]))["state"][50:82]
    offered = response(bytes.fromhex(root), 1, pin, "", "cd" * 16)
    (scratch / "receipt").write_text(json.dumps(offered))
    assert selection(output(request(run, ["status"]))) == selection(offered)
    refused(launch, run, offered)
    refused(reconcile, run, offered)
    assert not (scratch / "peer-exec").exists()


def idle_fault(run, receipt, mode):
    scratch = set_peer(run, "clean")
    original = None
    if mode in ("duplicate", "oversize", "cleanup", "wrong-receipt"):
        (scratch / "delivery-mode").write_text(mode)
    elif mode == "lease":
        fcntl.flock(run.run_fd, fcntl.LOCK_UN)
    elif mode == "home":
        home = run.path / "home"
        original = home.with_name("prior home")
        home.rename(original)
        home.mkdir(mode=0o700)
    elif mode in ("sidecar", "sidecar-mode", "sidecar-flags"):
        path = run.path / "workspace" / ("stage-" + receipt["current"][:32]) / "bundle.record"
        if mode == "sidecar":
            path.unlink()
        elif mode == "sidecar-mode":
            path.chmod(0o644)
        else:
            os.chflags(path, stat.UF_NODUMP)
    elif mode == "mixed":
        cli = run.path / "install/Noko.app/Contents/MacOS/noko"
        cli.write_bytes(b"same role name, different generation")
    else:
        raise AssertionError(mode)
    try:
        assert launch(run, receipt) == {"status": "refused"}
        assert not (scratch / "peer-exec").exists()
        refused(launch, run, receipt)
    finally:
        if mode == "lease":
            fcntl.flock(run.run_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if original is not None:
            home.rmdir()
            original.rename(home)


def legacy_sidecar_refused(run, peer):
    pin, bundle = write_record(run, 1, peer)
    record = legacy_record(fixture_members(peer.read_bytes(), 1))
    (bundle.parent / "bundle.record").write_bytes(record)
    legacy_pin = pin.split(":")[0] + ":" + digest(record).hex()
    receipt = install(run, output(request(run, ["status"])), legacy_pin)
    shutil.copytree(bundle, run.path / "install/Noko.app")
    scratch = set_peer(run, "clean")
    assert launch(run, receipt) == {"status": "refused"}
    assert not (scratch / "peer-exec").exists()
    refused(launch, run, receipt)


def supersession_and_recovery(run, first, peer, stage):
    second_pin, tree = write_record(run, 2, peer)
    scratch = set_peer(run, "clean")
    mode = scratch / "delivery-mode"
    mode.write_text("interrupt-" + stage)
    failure = install(run, first, second_pin, code=1)
    refused(launch, run, first)
    refused(install, run, first, second_pin)
    mode.unlink()
    recovery = ["recover", "--transaction", failure["transaction"], "--expect", failure["state"]]
    restored = output(request(run, [*recovery, "--apply", REVIEW], authorize=True))
    assert restored["transaction"] == failure["transaction"]
    clean = output(request(run, ["status"]))
    if stage == "after":
        shutil.copytree(tree, run.path / "install/Noko.app", dirs_exist_ok=True)
        assert clean["current"] == second_pin and clean["transaction"] == restored["transaction"]
        refused(launch, run, first)
    else:
        assert selection(clean) == selection(first) and clean["transaction"] != restored["transaction"]
    assert launch(run, clean)["status"] == "joined"
    if stage == "after":
        rollback = output(request(run, ["rollback", "--previous", first["current"],
                                       "--expect", clean["state"], "--apply", REVIEW], authorize=True))
        old_tree = run.path / "workspace" / ("stage-" + first["current"][:32]) / "Noko.app"
        shutil.copytree(old_tree, run.path / "install/Noko.app", dirs_exist_ok=True)
        refused(launch, run, first)
        set_peer(run, "clean")
        assert launch(run, rollback)["status"] == "joined"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--peer", type=Path, required=True)
    parser.add_argument("--build-root", type=Path, required=True)
    options = parser.parse_args()
    cases = [
        joined_and_stop, unjoined_descendant,
        *(lambda run, receipt, value=value: clock_during_ack(run, receipt, value)
          for value in (True, False)),
        *(lambda run, receipt, value=value: protocol_fault(run, receipt, value)
          for value in ("replay", "oversize", "loss", "abnormal", "trailing", "attach")),
        *(lambda run, receipt, value=value: drift_before_ack(run, receipt, value)
          for value in ("noko-app", "noko")),
        *(lambda run, receipt, value=value: idle_fault(run, receipt, value)
          for value in ("duplicate", "oversize", "cleanup", "wrong-receipt", "lease",
                        "home", "sidecar", "mixed")),
        *(lambda run, receipt, value=value: supersession_and_recovery(run, receipt, options.peer, value)
          for value in ("before", "after")),
    ]
    with tempfile.TemporaryDirectory(prefix="managed launcher ", dir=options.build_root) as directory:
        base = Path(directory)
        fixture = base / "receipt fixture"
        invocation = shlex.join([sys.executable, "-B", str(Path(__file__).resolve()), "--fixture-delivery"])
        fixture.write_text('#!/bin/sh\nexec ' + invocation + ' "$@"\n')
        fixture.chmod(0o700)
        with launcher.OfflineRun(fixture, base) as run:
            unsolicited_status(run, options.peer)
        for case in cases:
            with launcher.OfflineRun(fixture, base) as run:
                receipt = setup(run, options.peer)
                case(run, receipt)
        print(f"Passed {len(cases) + 1} managed launcher cases", flush=True)
        with launcher.OfflineRun(fixture, base) as run:
            bundle_record_controls(run, options.peer)
        with launcher.OfflineRun(fixture, base) as run:
            legacy_sidecar_refused(run, options.peer)
        for mode in ("sidecar-mode", "sidecar-flags"):
            with launcher.OfflineRun(fixture, base) as run:
                idle_fault(run, setup(run, options.peer), mode)
        print("Passed legacy sidecar, file mode and file flags launch refusals", flush=True)
        for mode in ("clean", "attach"):
            for held in (LEGACY_LOCK, PROFILE_LOCK):
                for other_free in (False, True):
                    with launcher.OfflineRun(fixture, base) as run:
                        incumbent_contention(run, setup(run, options.peer), mode, held, other_free)
        for fault in ("unsafe-run", "unsafe-leaf", "replaced-run", "replaced-leaf"):
            with launcher.OfflineRun(fixture, base) as run:
                incumbent_unsafe(run, setup(run, options.peer), fault)
        with launcher.OfflineRun(fixture, base) as run:
            incumbent_cleanup(run, setup(run, options.peer))
        print("Passed 13 managed incumbent custody cases", flush=True)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--fixture-delivery"]:
        sys.exit(fixture_delivery(sys.argv[2:]))
    if sys.argv[1:2] == ["--fixture-incumbent"]:
        sys.exit(fixture_incumbent(sys.argv[2:]))
    main()
