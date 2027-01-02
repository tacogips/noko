"""Check inherited directory numbers in the native X driver's audit stream."""
import argparse
from contextlib import ExitStack
import fcntl
import os
from pathlib import Path
import tempfile

from journeys import approval, outcome
from probe import isolated_run
from race_harness_io import OPEN_FLAGS, JourneyImage, RaceFiles
from race_oracle_events import decode_events


def run(image, openssl, root):
    session = root / "private"
    session.mkdir(mode=0o700)
    ca = root / "ca.pem"
    generated = isolated_run(
        openssl,
        ("req", "-x509", "-nodes", "-newkey", "rsa:2048", "-subj", "/CN=api.x.com",
         "-days", "1", "-keyout", root / "tls-key.pem", "-out", ca),
        root, None,
    )
    assert generated.returncode == 0, "fixture TLS certificate generation failed"

    def invoke(args, flags=None, fds=()):
        image.check(image.path)
        try:
            return isolated_run(image.path, (session, ca, 1, *args), session, None, flags=flags, fds=fds)
        finally:
            image.check(image.path)

    def output(result):
        assert (result.returncode, result.stderr) == (0, b""), (result.returncode, result.stderr)
        return result.stdout.decode().splitlines()

    assert output(invoke(("provision", "xw", "writer", "", "", "18:create_post"))) == []
    base = ("create_post", "--account", "xw", "--grant", "create_post")
    operands = (*base, "--arguments", '{"text":"Hi"}', "--select", "id", "--correlation", "concurrent")
    pair = approval(output(invoke((*operands, "--plan"))))
    apply = (*operands, *pair)
    status = (*base, "--status", pair[1])

    other = root / "other"
    other.mkdir(mode=0o700)
    with ExitStack() as stack:
        wrong = os.open(other, os.O_RDONLY | os.O_DIRECTORY | OPEN_FLAGS)
        stack.callback(os.close, wrong)
        for name, args in (("apply", apply), ("status", status)):
            files = RaceFiles(stack, root / name, session, image, count=1)
            # A high inherited number leaves lower slots for the driver's independent
            # path open. The live inherited pin cannot be allocated by that open.
            pin = fcntl.fcntl(files.directory, fcntl.F_DUPFD_CLOEXEC, 32)
            stack.callback(os.close, pin)
            files.directory = pin
            flags, fds = files.capability(1)
            expected_fd = int(flags["NOKO_X_RACE_DIR_FD"])
            if name == "apply":
                flags["NOKO_X_DRIVER_CUT"] = "Before_Wire@1"
                before = sorted(session.iterdir())
                evidence = files.read()
                without_pin = tuple(fd for fd in fds if fd != pin)
                rejected = invoke(args, flags, without_pin)
                assert (rejected.returncode, rejected.stdout, rejected.stderr) == (
                    1, b"", b"fixture race capability\n")
                rejected = invoke(args, {**flags, "NOKO_X_RACE_DIR_FD": str(wrong)}, (*without_pin, wrong))
                assert (rejected.returncode, rejected.stdout, rejected.stderr) == (
                    1, b"", b"fixture race directory pin\n")
                assert sorted(session.iterdir()) == before and files.read() == evidence

            outcome(output(invoke(args, flags, fds)), 1, "Unknown", phases=0, durable=False)
            (raw,), _ = files.read()
            stream = decode_events(raw, files.bindings[0])
            assert stream.directory_fd == expected_fd, (name, expected_fd, stream.directory_fd)
            # Require native directory validation, openat and directory fsync.
            # The decoder also verifies the close for every opened leaf lifetime.
            for code in (6, 8, 19):
                operations = stream.all(code)
                assert operations and all(op.args[0] == expected_fd for op in operations), (name, code)


def main():
    if not __debug__:
        raise RuntimeError("X directory descriptor regression requires enabled assertions")
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--driver", required=True, type=Path)
    cli.add_argument("--driver-sha256", help="candidate journey digest from the coordinator's build record")
    cli.add_argument("--openssl", default=Path("/usr/bin/openssl"), type=Path)
    cli.add_argument("--work-root", required=True, type=Path)
    args = cli.parse_args()
    with ExitStack() as stack:
        image = JourneyImage(stack, args.driver, args.driver_sha256)
        temp = stack.enter_context(tempfile.TemporaryDirectory(prefix="noko-x-actor-fd-", dir=args.work_root))
        run(image, args.openssl.resolve(strict=True), Path(temp).resolve())
    print("X driver inherited directory descriptor assertions complete")


if __name__ == "__main__":
    main()
