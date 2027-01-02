"""Explicit case and action contract. Dispatch and the verifier read it separately.

Each action names one real operation and its required outcome. An integer is a
CLI exit status or an HTTP status. "refused" is a GraphQL error reply with no data.
These IDs name current native journeys. They do not claim legacy equivalence.
"""
import sys
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

MODES = check_modes.select(("debug", "speed"))
REFUSED = "refused"

CONTRACT = {
    "Cli.workflow.run": ("Cli", [
        ("run valid fanout", 0),
        ("enforce step limit", 1),
        ("reject malformed JSON", 1),
        ("reject missing entry", 1),
    ]),
    "Cli.workflow.validate": ("Cli", [
        ("validate fixture", 0),
        ("reject malformed JSON", 1),
        ("reject missing file flag", 2),
        ("reject missing entry", 1),
    ]),
    "Cli.session.status": ("Cli", [
        ("live head", 0),
        ("valid nonidentity header mismatch", 1),
        ("valid alternate binding accepted", 0),
        ("alternate binding against committed header", 1),
        ("stale policy on committed header", 1),
        ("original live head restored", 0),
        ("live driver completes", 0),
        ("stale receipt", 1),
        ("seed", 0),
        ("matching head", 0),
        ("unknown session", 1),
        ("text", 0),
        ("missing sources", 0),
        ("locked owner", 0),
        ("workflow busy", 1),
        ("bad usage", 2),
        ("missing receipt", 1),
        ("malformed receipt", 1),
        ("valid receipt with wrong head", 1),
        ("missing journal", 1),
        ("binding mismatch", 1),
        ("stale policy", 1),
        ("valid alternate binding header", 1),
        ("header mismatch", 1),
        ("chain corruption", 1),
    ]),
    "Cli.workflow.inspect": ("Cli", [
        ("inspect fanout", 0),
        ("inspect strict fanout", 0),
        ("reject strict syntax", 1),
        ("reject strict missing entry", 1),
        ("reject bad flag", 2),
        ("reject missing operand", 2),
    ]),
    "Cli.session.logs": ("Cli", [
        ("default page", 0),
        ("multirow page", 0),
        ("limit one walk", 0),
        ("empty head page", 0),
        ("reject limit zero", 2),
        ("reject limit 65", 2),
        ("reject after 4097", 2),
        ("absent run", 1),
        ("corrupt journal", 1),
    ]),
    "Cli.session.export": ("Cli", [
        ("export root result", 0),
        ("missing run", 1),
        ("damaged result evidence", 1),
        ("bad arguments", 2),
    ]),
    "Cli.memory.save": ("Cli", [
        ("put first", 0),
        ("update second", 0),
        ("read head", 0),
        ("read first version", 0),
        ("history newest first", 0),
        ("bounded history", 0),
        ("history before", 0),
        ("replay delivery", 0),
        ("reject stale write", 1),
        ("head and history unchanged", 0),
        ("reject usage", 2),
    ]),
    "Cli.serve.graphql": ("Cli", [
        ("metadata query", 200),
        ("reject unknown field", REFUSED),
        ("reject missing bearer", 401),
        ("reject wrong bearer", 401),
        ("reject wrong host", 401),
    ]),
    "GraphQl.session.status": ("GraphQl", [
        ("session status query", 200),
        ("reject mutation", REFUSED),
        ("reject multiple aliases", REFUSED),
        ("reject missing bearer", 401),
        ("reject wrong bearer", 401),
        ("reject wrong host", 401),
        ("missing receipt", 200),
        ("damaged receipt", 200),
    ]),
    "GraphQl.session.stop": ("GraphQl", [
        ("park question run", 0),
        ("reject usage before token", 2),
        ("reject stale launch revision", REFUSED),
        ("reject stale request revision", REFUSED),
        ("reject unmounted resume", REFUSED),
        ("reject missing bearer", 401),
        ("reject wrong bearer", 401),
        ("reject wrong host", 401),
        ("cancel parked run", 200),
        ("reject stale replay", REFUSED),
    ]),
    "GraphQl.workflow.list": ("GraphQl", [
        ("seed catalog", 0),
        ("list catalog", 200),
        ("reject missing bearer", 401),
        ("reject wrong bearer", 401),
        ("reject wrong host", 401),
        ("deny source export", REFUSED),
    ]),
}
