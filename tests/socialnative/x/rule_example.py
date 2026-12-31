"""Run the shipped X stream-rule examples through the native parser and a TLS fixture."""
import argparse
import json
from pathlib import Path
import shlex
import ssl
from tempfile import TemporaryDirectory
from threading import Lock, Thread


OP = "update_stream_rules"
PREFIX = ["noko", "connector", "x", OP]
GRANTS = (OP, "rules.validate")
RULES = [{"value": "synthetic"}]
MALFORMED = '{"addJSON":"[{"value":"synthetic"}]","dryRun":true}'


def unique_keys(pairs):
    obj = dict(pairs)
    assert len(obj) == len(pairs), pairs
    return obj


def flag_value(argv, flag):
    assert argv.count(flag) == 1, (flag, argv)
    return argv[argv.index(flag) + 1]


def with_value(argv, flag, value):
    args = argv.copy()
    args[args.index(flag) + 1] = value
    return args


def check_rule_examples(block, examples):
    assert len(examples) == 2, examples
    assert [line for line in block.splitlines() if line.startswith(b"    grant:")] == [
        b"    grant:   update_stream_rules",
    ]
    for index, (argv, grant, select) in enumerate(zip(examples, GRANTS, ("rules", "summary"), strict=True)):
        assert argv[:4] == PREFIX, argv
        assert flag_value(argv, "--account") == "xw"
        assert flag_value(argv, "--grant") == grant
        assert flag_value(argv, "--select") == select
        raw = flag_value(argv, "--arguments")
        arguments = json.loads(raw, object_pairs_hook=unique_keys)
        assert json.loads(arguments["addJSON"], object_pairs_hook=unique_keys) == RULES
        assert not {"--apply", "--confirm", "--status"}.intersection(argv)
        if index == 0:
            assert argv.count("--plan") == 1 and set(arguments) == {"addJSON"}
        else:
            assert "--plan" not in argv and set(arguments) == {"addJSON", "dryRun"}
            assert arguments["dryRun"] is True
            assert raw == r'{"addJSON":"[{\"value\":\"synthetic\"}]","dryRun":true}'


def rule_denials(examples):
    live, validate = examples
    yield with_value(live, "--grant", GRANTS[1])
    yield with_value(validate, "--grant", GRANTS[0])
    yield with_value(validate, "--arguments", MALFORMED)
    for arguments in ({"addJSON": '[{"value":"synthetic"}]'},
                      {"addJSON": '[{"value":"synthetic"}]', "dryRun": False}):
        yield with_value(validate, "--arguments", json.dumps(arguments))
    yield [*validate, "--plan"]
    yield [*validate, "--apply", "11" * 16, "--confirm", "22" * 32]


def exercise(noko, driver, openssl, root):
    from journeys import Journey, approval, outcome
    from probe import TLS_Server, driver_call, isolated_run

    block = isolated_run(noko, (*PREFIX[1:], "--help", "--operation"), root, None)
    assert block.returncode == 0 and not block.stderr, block
    examples = [shlex.split(line.removeprefix("    example: ")) for line in block.stdout.decode().splitlines()
                if line.startswith("    example: ")]
    check_rule_examples(block.stdout, examples)
    live, validate = examples

    cert, key = root / "ca.pem", root / "key.pem"
    generated = isolated_run(
        openssl, ("req", "-x509", "-nodes", "-newkey", "rsa:2048", "-subj", "/CN=api.x.com",
                  "-addext", "subjectAltName=DNS:api.x.com", "-days", "1", "-keyout", key, "-out", cert),
        root, None,
    )
    assert generated.returncode == 0, "fixture TLS certificate generation failed"
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(cert, key)
    with TLS_Server(tls) as peer:
        peer.lock = Lock()
        peer.requests, peer.content_types, peer.script = [], [], []
        peer.unexpected, peer.reply = 0, None
        worker = Thread(target=peer.serve_forever)
        worker.start()
        try:
            journey = Journey(driver, root / "rules", cert, peer, driver_call)
            journey.provision("xw", "writer", [(41, OP), (76, GRANTS[1])])
            approval(journey.invoke(*live[3:]))
            journey.empty()
            journey.script({"meta": {"summary": {"created": 1, "not_created": 0,
                                                 "deleted": 0, "not_deleted": 0}}})
            selected, = outcome(journey.invoke(*validate[3:]), 0, "Complete", phases=0, durable=False)
            assert selected == {"summary": {"created": 1, "notCreated": 0, "deleted": 0, "notDeleted": 0}}
            (method, path, body, content_type), = journey.take()
            assert (method, path, content_type) == (
                "POST", "/2/tweets/search/stream/rules?dry_run=true", "application/json",
            )
            assert json.loads(body, object_pairs_hook=unique_keys) == {"add": RULES}

            for rejected in rule_denials(examples):
                outcome(journey.invoke(*rejected[3:]), 2, "Invalid", phases=0, durable=False)
                journey.empty()
            for argv in examples:
                index = argv.index("--grant")
                outcome(journey.invoke(*argv[3:index], *argv[index + 2:]),
                        2, "Invalid", phases=0, durable=False)
                journey.empty()
        finally:
            peer.shutdown()
            worker.join()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ("noko", "driver", "openssl", "work-root"):
        parser.add_argument(f"--{flag}", required=True, type=lambda path: Path(path).resolve(strict=True))
    args = parser.parse_args()
    with TemporaryDirectory(prefix="x-rule-example-", dir=args.work_root) as temp:
        exercise(args.noko, args.driver, args.openssl, Path(temp))


if __name__ == "__main__":
    main()
