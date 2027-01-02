"""Stage the eight refresh probes from the reviewed Darwin provider fixture."""

import argparse
from hashlib import sha256
import os
from pathlib import Path
import stat
import sys


FROZEN = Path(__file__).resolve().parent.parent / "provider"
DIGESTS = {
    "confinement.py": "2b27bcadf48642a9ecbed4be3b029fe0a5eb1e9fe8be5af6b828f569ef89cc7c",
    "listener.py": "38d7983e482e392adee56f045c1c7221295197644d003d9bcc9bd331e2772e8e",
    "peer.py": "728660c6a64bd9b90016e2146f17dcfd1939941d2e99d08310325c30da48dca2",
    "main_darwin.odin": "2c2a337887c30a7d7b3421275bbd916864756583439d5a7a967500fa7f84bc9a",
}

CASES = '''CASES = (
    Case("completed-401", REFRESH, b"opaque refusal", 401),
    Case("completed-204", REFRESH, b"", 204),
    Case("completed-302", REFRESH, b"{}", 302),
    Case("completed-400", REFRESH, b"{}", 400),
    Case("completed-403", REFRESH, b"{}", 403),
    Case("completed-429", REFRESH, b"{}", 429),
    Case("completed-503", REFRESH, b'{"error":"unavailable"}', 503),
    Case("truncated-503", REFRESH, b'{"error":"unavailable"}', 503),
)
'''

RESPONSE = '''        reason = {
            204: "No Content", 302: "Found", 400: "Bad Request", 401: "Unauthorized",
            403: "Forbidden", 429: "Too Many Requests", 503: "Service Unavailable",
        }[case.status]
        head = f"HTTP/1.1 {case.status} {reason}\\r\\nConnection: close\\r\\n"
        if case.status != 204:
            head += f"Content-Length: {len(case.body)}\\r\\nContent-Type: application/json\\r\\n"
        if case.status == 302:
            head += "Location: /fixture-redirect\\r\\n"
        if case.status in (429, 503):
            head += "Retry-After: 0\\r\\n"
        body = case.body[:-1] if case.name == "truncated-503" else case.body
        conn.sendall((head + "\\r\\n").encode("ascii") + body)
'''

CASE_RECEIPT = '''    if status == 0 and stdout == b"provider case passed\\n" and not stderr:
        return "passed"
    # A semantic failure still acknowledges the reaped driver so the listener
    # checks the wire counts and completion before any row receipt is emitted.
    if status == 1 and not stdout:
        result = b"refresh result mismatch\\n"
        sentinel = b"refresh output sentinel mismatch\\n"
        trailer = b"provider result or publication mismatch\\nThreads provider fixture failed\\n"
        for diagnostics, label in (
            (result, "result mismatch"),
            (sentinel, "output sentinel mismatch"),
            (result + sentinel, "result and output sentinel mismatch"),
        ):
            if stderr == diagnostics + trailer:
                return label
    raise RuntimeError(f"provider consumer failed (exit {status})")
'''

ODIN_CASES = '''\tcase "completed-401", "truncated-503":
\t\treturn check_status(status, .Rejected, result)
\tcase "completed-204", "completed-302", "completed-400", "completed-403", "completed-429", "completed-503":
\t\treturn check_status(status, .Failed, result)
'''

ODIN_RECEIPT = '''check_status :: proc(status, expected: auth.Refresh_Result, result: auth.Refreshed) -> bool {
\tunchanged := result == (auth.Refreshed{expires_at = 23})
\tif status != expected {fmt.eprintln("refresh result mismatch")}
\tif !unchanged {fmt.eprintln("refresh output sentinel mismatch")}
\treturn status == expected && unchanged
}

'''


def replace(source, before, after):
    if source.count(before) != 1:
        raise ValueError("expected exactly one frozen fixture anchor")
    return source.replace(before, after, 1)


def replace_block(source, first, next_block, replacement):
    start = source.index(first)
    end = source.index(next_block, start)
    return replace(source, source[start:end], replacement)


def adapt_peer(source):
    source = replace_block(source, "CASES = (", "\n\nclass Peer", CASES)
    source = replace_block(source, '        response = (f"HTTP/1.1', "\n    def process_request",
                           RESPONSE)
    source = replace(source, "case: Case, run: Run, deadline: float) -> None:",
                     "case: Case, run: Run, deadline: float) -> str:")
    source = replace_block(source, "    require(status == 0 and stdout ==",
                           "\n\ndef readiness", CASE_RECEIPT)
    source = replace(source, "    for index, (case, ready, done)",
                     "    receipts = []\n    for index, (case, ready, done)")
    source = replace(source, "        run_case(driver, root, port, case, run, deadline)",
                     "        receipts.append(run_case(driver, root, port, case, run, deadline))")
    source = replace(source, 'f"listener failed (exit {status})")\n',
                     'f"listener failed (exit {status})")\n    return receipts\n')
    source = replace(source, "def exercise(driver: Path, root: Path, openssl: Path) -> None:",
                     "def exercise(driver: Path, root: Path, openssl: Path) -> list[str]:")
    source = replace(source, "            exchange(driver, root, run)",
                     "            receipts = exchange(driver, root, run)")
    source = replace(source, '        require(not run.cancelled, "fixture cancelled")\n    finally:',
                     '        require(not run.cancelled, "fixture cancelled")\n'
                     "        return receipts\n    finally:")
    source = replace(source, 'prefix="threads-provider-"', 'prefix="threads-refresh-status-"')
    return replace_block(source, "        exercise(args.driver", "\n\nif __name__",
                         '''        receipts = exercise(args.driver, Path(work), args.openssl)
    for case, outcome in zip(CASES, receipts, strict=True):
        print(f"{case.name}: wire passed; {outcome}", flush=True)
    require(all(outcome == "passed" for outcome in receipts), "Threads refresh status probes failed")
    print(f"Threads refresh status peer observed {len(CASES)} cases")
''')


def adapt_driver(source):
    # The generated command may live outside the checkout. Only its imports
    # change to collection paths. The coordinator points them at staged Noko.
    import_prefix = '"../../../../odin/connectors/'
    if source.count(import_prefix) != 6:
        raise ValueError("unexpected frozen driver imports")
    source = source.replace(import_prefix, '"refresh_probe:connectors/')
    source = replace(source, '\tcase "rejected", "malformed", "dropped":\n',
                     ODIN_CASES + '\tcase "rejected", "malformed", "dropped":\n')
    source = replace(source, "Observed :: struct", ODIN_RECEIPT + "Observed :: struct")
    source = replace(source, '\tcase "refresh", "rejected", "malformed", "dropped":',
                     '\tcase "refresh", "rejected", "malformed", "dropped",\n'
                     '\t     "completed-401", "completed-204", "completed-302", "completed-400",\n'
                     '\t     "completed-403", "completed-429", "completed-503", "truncated-503":')
    # Give count and authority failures their own receipt even if the semantic
    # expectation also failed. The launcher only acknowledges semantic failures.
    failed = '''\tif !ok {
\t\tfmt.eprintln("provider result or publication mismatch")
\t\treturn false
\t}
'''
    source = replace(source, failed, "")
    return replace(source, "\treturn true\n}\n\nmain :: proc", failed +
                   "\treturn true\n}\n\nmain :: proc")


def stage(destination):
    if not destination.is_absolute() or destination.resolve(strict=True) != destination:
        raise ValueError("stage must be absolute and canonical")
    info = destination.stat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or
            stat.S_IMODE(info.st_mode) != 0o700 or destination.is_relative_to(FROZEN) or
            any(destination.iterdir())):
        raise ValueError("stage must be a fresh owned mode-0700 directory outside the sealed fixture")

    sources = {}
    for name, expected in DIGESTS.items():
        sources[name] = (FROZEN / name).read_bytes()
        if sha256(sources[name]).hexdigest() != expected:
            raise ValueError("frozen input changed: " + name)

    # Reuse the listener, pipe protocol and Seatbelt policy byte for byte.
    for name, adapt in (("peer.py", adapt_peer), ("main_darwin.odin", adapt_driver)):
        sources[name] = adapt(sources[name].decode("utf-8")).encode("utf-8")
    for name, source in sources.items():
        with (destination / name).open("xb") as output:
            output.write(source)
        print(sha256(source).hexdigest(), name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        stage(args.stage)
    except ValueError as error:
        sys.exit(str(error))
    except OSError as error:
        sys.exit(f"refresh probe staging failed ({type(error).__name__})")


if __name__ == "__main__":
    main()
