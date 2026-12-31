"""Exercise the real driver's writer journal setup with networking denied."""
import argparse
from pathlib import Path
import stat
import tempfile

from journeys import APPLY
from probe import isolated_run
from writer_vectors import VECTORS


def writer_workspace(driver, openssl, root):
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

    def invoke(*args):
        # The driver requires a port coordinate, but no network is allowed here.
        result = isolated_run(driver, (session, ca, 1, *args), session, None)
        return result.returncode, result.stdout, result.stderr

    assert invoke("provision", "xw", "writer", "", "", "18:create_post") == (0, b"", b"")
    case = next(case for case in VECTORS if case.id == 18)
    apply = (*case.argv(), *APPLY)
    status = (*case.argv()[:5], "--status", APPLY[1])
    before = set(session.rglob("*"))
    key = session / "x-journal-key"
    assert key not in before
    for args in (apply, status):
        assert invoke(*args) == (1, b"", b"fixture journal key\n")
        assert set(session.rglob("*")) == before

    assert invoke("init-writer-journal") == (0, b"", b"")
    assert set(session.rglob("*")) == before | {key}
    installed = key.lstat()
    assert stat.S_ISREG(installed.st_mode) and stat.S_IMODE(installed.st_mode) == 0o600
    assert installed.st_size == 32 and installed.st_nlink == 1
    assert invoke(*apply) == (0, b"2 Denied 0 false\n", b"")
    assert set(session.rglob("*")) == before | {key}


def main():
    if not __debug__:
        raise RuntimeError("X writer workspace regression requires enabled assertions")
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--driver", required=True, type=Path)
    cli.add_argument("--openssl", required=True, type=Path)
    cli.add_argument("--work-root", required=True, type=Path)
    args = cli.parse_args()
    with tempfile.TemporaryDirectory(prefix="noko-x-writer-workspace-", dir=args.work_root) as temp:
        writer_workspace(args.driver.resolve(strict=True), args.openssl.resolve(strict=True),
                         Path(temp).resolve())
    print("X writer workspace assertions complete")


if __name__ == "__main__":
    main()
