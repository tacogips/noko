"""Focused native checks for the X race bridge against the instrumented driver."""
from argparse import ArgumentParser
from io import StringIO
import json
from pathlib import Path
import ssl
from tempfile import TemporaryDirectory
from threading import Lock, Thread

from journeys import Journey
from probe import TLS_Server, driver_call, isolated_run
from race_harness import COMPLETE, DENIED, RaceCoordinator
from race_harness_io import require
from writer_vectors import VECTORS


def rows(output):
    return {(row["sample"], row["stage"]): row for row in map(json.loads, output.getvalue().splitlines())}


def check_isolated_faults(root, driver, cert, peer, case):
    report = StringIO()
    coordinator = RaceCoordinator(report, diagnostics=StringIO())
    for name in ("current-right", "unused-expiry"):
        coordinator.control_fixture(Journey, name, driver, root, cert, peer, driver_call, case,
                                    lambda journey, work: coordinator.fault(name, journey, case, work))
    require(not coordinator.failed, f"native isolated fault audit failed: {coordinator.failed}")
    result = rows(report)
    for name, cause, absent, frame in (("current-right", "missing-grant", True, False),
                                       ("unused-expiry", "unused-expiry", False, True)):
        prediction = result[name, "prediction"]
        require(prediction["grant_absent"] is absent and prediction["value"]["cause"] == cause
                and prediction["value"]["frame"] is frame and prediction["value"]["header"] == DENIED,
                "isolated native refusal differed from its independent inputs")
        require(result[name, "terminal"]["value"]["header"] == DENIED,
                "isolated native refusal terminal changed")
        stages = list(result)
        require(stages.index((name, "prediction")) < stages.index((name, "terminal")),
                "fault terminal was read before the prediction")


def check_settled_readers(root, driver, cert, peer, case):
    calls = []

    def call(binary, session, ca, provider, *args, **options):
        if options.get("capability") is not None:
            env, fds = options["capability"]
            if "NOKO_X_RACE_EVENT_FD" in env:
                directory = int(env["NOKO_X_RACE_DIR_FD"])
                require(directory in fds, "native invocation did not inherit its directory pin")
                calls.append((directory, options["now"], "--status" in args))
        return driver_call(binary, session, ca, provider, *args, **options)

    report, diagnostics = StringIO(), StringIO()
    coordinator = RaceCoordinator(report, diagnostics=diagnostics)
    journey = Journey(driver, root / "settled-pair", cert, peer, call)
    journey.provision("xw", "writer", [(case.id, case.name)])
    coordinator.run_sample("settled-1", journey, lambda: coordinator.pair(
        "settled", journey, case, root / "settled-evidence"))
    require(not coordinator.failed, f"native settled audit failed: {coordinator.failed}")
    require(len(calls) == 4, "expected two apply actors followed by two isolated readers")
    # These are the parent-owned descriptors passed to subprocess, not
    # descriptors inferred from separate child traces.
    directory = calls[0][0]
    require(calls == [(directory, journey.clock, False)] * 2 + [
        (directory, journey.clock + 301, True), (directory, journey.clock + 301, False)],
        "settled status or reapply changed the original inherited pin, clock or order")
    sample = "settled-1"
    evidence = rows(report)[sample, "settlement-terminals"]
    status, reapply = evidence["predictions"]
    require((status["cause"], reapply["cause"]) == ("status-verified-receipt", "verified-receipt")
            and status["header"] == reapply["header"] == COMPLETE
            and evidence["status"]["header"] == evidence["reapply"]["header"] == COMPLETE,
            "native status and reapply were not independently predicted from the settled receipt")
    flushed = rows(diagnostics)
    for name, row in (("status", status), ("apply", reapply)):
        require(flushed[sample, f"settlement-{name}-prediction"]["cause"] == row["cause"],
                "individual native reader prediction was not persisted")


def main():
    parser = ArgumentParser(description=__doc__)
    for name in ("driver", "openssl", "work-root"):
        parser.add_argument(f"--{name}", required=True, type=lambda path: Path(path).resolve(strict=True))
    args = parser.parse_args()
    require(__debug__, "X race bridge test requires enabled assertions")
    case = next(case for case in VECTORS if case.id == 18)
    with TemporaryDirectory(prefix="noko-x-race-test-", dir=args.work_root) as temporary:
        root = Path(temporary).resolve()
        cert, key = root / "ca.pem", root / "key.pem"
        made = isolated_run(
            args.openssl, ("req", "-x509", "-nodes", "-newkey", "rsa:2048", "-subj", "/CN=api.x.com",
                           "-addext", "subjectAltName=DNS:api.x.com", "-days", "1",
                           "-keyout", key, "-out", cert), root, None)
        require(made.returncode == 0, "fixture TLS certificate generation failed")
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(certfile=cert, keyfile=key)
        with TLS_Server(tls) as peer:
            peer.lock, peer.requests, peer.reply, peer.pages = Lock(), [], {}, None
            peer.script, peer.unexpected, peer.content_types = None, 0, []
            worker = Thread(target=peer.serve_forever)
            worker.start()
            try:
                check_isolated_faults(root, str(args.driver), cert, peer, case)
                print("X native current-right and unused-expiry bridge checks complete")
                check_settled_readers(root, str(args.driver), cert, peer, case)
                print("X native pinned status and reapply bridge checks complete")
            finally:
                peer.shutdown()
                worker.join()


if __name__ == "__main__":
    main()
