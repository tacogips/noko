"""Focused native checks for the X race bridge against the instrumented driver."""
from argparse import ArgumentParser
from contextlib import ExitStack
from io import StringIO
import json
import os
from pathlib import Path
import ssl
from tempfile import TemporaryDirectory
from threading import Lock, Thread
from unittest.mock import patch

from journeys import Journey
from probe import TLS_Server, driver_call, isolated_run
from race_bridge_controls import flipped, rejected
from race_harness import COMPLETE, DENIED, RaceCoordinator
from race_harness_io import ATTACH1_DRIVER, SAFE4_DRIVER, JourneyImage, RaceError, require
from writer_vectors import VECTORS


def rows(output):
    return {(row["sample"], row["stage"]): row for row in map(json.loads, output.getvalue().splitlines())}


def check_rejections(output, sample, *names):
    rejected = {row["mutation"] for row in map(json.loads, output.getvalue().splitlines())
                if row["sample"] == sample and row["stage"] == "sensitivity" and row["rejected"] is True}
    require(set(names) <= rejected, "missing native journey binding rejections")


def check_image_selection(root, image):
    alternate = root / "driver-alias"
    alternate.symlink_to(image.path)
    rejected(lambda: image.check(alternate), error=RaceError, detail="executed driver path changed")
    with ExitStack() as stack, patch.dict(os.environ):
        os.environ["NOKO_X_DRIVER_BUILD_PLAN"] = str(root / "other-build-plan.json")
        rejected(lambda: JourneyImage(stack, image.path, image.digest.hex()), error=RaceError,
                 detail="exactly one candidate journey build digest source")
        del os.environ["NOKO_X_DRIVER_BUILD_PLAN"]
        rejected(lambda: JourneyImage(stack, image.path), error=RaceError,
                 detail="exactly one candidate journey build digest source")
        for historical in (SAFE4_DRIVER, ATTACH1_DRIVER):
            rejected(lambda: JourneyImage(stack, image.path, historical), error=RaceError,
                     detail="unknown or historical candidate journey digest")
        rejected(lambda: JourneyImage(stack, image.path, flipped(image.digest).hex()), error=RaceError,
                 detail="driver differs from candidate journey build digest")


def check_isolated_faults(root, image, cert, peer, case):
    report = StringIO()
    diagnostics = StringIO()
    coordinator = RaceCoordinator(report, image, diagnostics=diagnostics)
    for name in ("current-right", "unused-expiry"):
        coordinator.control_fixture(Journey, name, image.path, root, cert, peer, driver_call, case,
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
        check_rejections(diagnostics, name, "downgraded-grammar", "missing-grammar", "historical-producer",
                         "wrong-role", "wrong-header-digest", "wrong-header-root", "wrong-magic", "wrong-version")


def check_settled_readers(root, image, cert, peer, case):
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
    coordinator = RaceCoordinator(report, image, diagnostics=diagnostics)
    journey = Journey(image.path, root / "settled-pair", cert, peer, call)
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
        check_rejections(diagnostics, sample, *(f"settlement-{name}-{mutation}" for mutation in (
            "downgraded-grammar", "missing-grammar", "historical-producer", "wrong-role", "wrong-invocation",
            "wrong-header-digest", "wrong-header-root", "wrong-magic", "wrong-version")))
    check_rejections(diagnostics, sample, "swapped-bindings", "joint-downgrade", "missing-binding",
                     "downgraded-grammar", "historical-producer", "wrong-directory-fd",
                     "reapply-evidence-swapped-reader", "reapply-evidence-downgraded-grammar",
                     "reapply-evidence-missing-grammar")


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--driver", required=True, type=os.path.abspath)
    parser.add_argument("--driver-sha256", help="candidate journey digest from the coordinator's build record")
    for name in ("openssl", "work-root"):
        parser.add_argument(f"--{name}", required=True, type=lambda path: Path(path).resolve(strict=True))
    args = parser.parse_args()
    require(__debug__, "X race bridge test requires enabled assertions")
    case = next(case for case in VECTORS if case.id == 18)
    with ExitStack() as stack:
        image = JourneyImage(stack, args.driver, args.driver_sha256)
        temporary = stack.enter_context(TemporaryDirectory(prefix="noko-x-race-test-", dir=args.work_root))
        root = Path(temporary).resolve()
        check_image_selection(root, image)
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
                check_isolated_faults(root, image, cert, peer, case)
                print("X native current-right and unused-expiry bridge checks complete")
                check_settled_readers(root, image, cert, peer, case)
                print("X native pinned status and reapply bridge checks complete")
            finally:
                peer.shutdown()
                worker.join()


if __name__ == "__main__":
    main()
