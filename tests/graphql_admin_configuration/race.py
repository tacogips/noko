"""Verdict of one race of the HTTP mutation against `noko config set`.

Exactly one of the two publishes. The other one is refused for the revision or
the profile lock, and says so. controls() shows that anything else is rejected,
also over a correct final image. Stdlib and owned only.
"""
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import owned  # noqa: E402

FIELD = "updateHTTPServerConfiguration"
# The fixed refusals of a stale revision and of a failed publication. A profile
# lock that another writer holds reads as the second.
HTTP_REFUSALS = (("configuration revision or profile changed", "CONFIGURATION_CONFLICT"),
                 ("configuration operation failed", "CONFIGURATION_IO_FAILURE"))
# (exit status, reason) of `config set`.
CLI_REFUSALS = ((3, "stale_revision"), (1, "busy"))


def same(got, want):
    """Equal in value, shape and type: true is not 1, and 1 is not "1"."""
    if type(got) is not type(want):
        return False
    if isinstance(want, dict):
        return got.keys() == want.keys() and all(same(got[key], want[key]) for key in want)
    if isinstance(want, list):
        return len(got) == len(want) and all(map(same, got, want))
    return got == want


def decoded(text):
    try:
        return json.loads(text)
    except (ValueError, TypeError):
        return None


def http_published(revision):
    return {"data": {FIELD: {"revision": revision + 1}}}


def http_refusal(message, code):
    return {"data": None, "errors": [{"message": message, "extensions": {"code": code}}]}


def cli_envelope(ok, reason, data):
    return {"schema": 1, "operation": "config.set", "ok": ok, "reason": reason, "data": data}


def cli_published(revision):
    return cli_envelope(True, "ok", {"key": "run_store", "revision": str(revision + 1)})


def http_outcome(revision, answer):
    """"won", "refused" or None for anything else. answer is (status, text)."""
    if not answer or not same(answer[0], 200):
        return None
    body = decoded(answer[1])
    if same(body, http_published(revision)):
        return "won"
    return "refused" if any(same(body, http_refusal(*known)) for known in HTTP_REFUSALS) else None


def cli_outcome(revision, answer):
    """The same for `config set --output json`. answer is (exit status, stdout)."""
    if not answer:
        return None
    body = decoded(answer[1])
    if same(answer[0], 0) and same(body, cli_published(revision)):
        return "won"
    for status, reason in CLI_REFUSALS:
        if same(answer[0], status) and same(body, cli_envelope(False, reason, None)):
            return "refused"
    return None


def collect(http_call, cli_call, unblock=()):
    """Both answers. An exception of either call fails the race, after both
    writers were joined."""
    return owned.race_threads([http_call, cli_call], limit=200.0, unblock=unblock)


def judge(revision, port, store, http, cli, image):
    """What is wrong with one round. image is (revision, lines, record) read back
    from the profile."""
    outcomes = (http_outcome(revision, http), cli_outcome(revision, cli))
    problems = []
    if None in outcomes:
        problems.append(f"an answer is neither a success nor a documented refusal: http {http!r} cli {cli!r}")
    elif sorted(outcomes) != ["refused", "won"]:
        problems.append(f"not exactly one winner: http {outcomes[0]}, cli {outcomes[1]}")
    final, lines, record = image
    if final != revision + 1:
        problems.append(f"not exactly one increment: {revision} to {final}")
    published_port = record is not None and record.get("port") == str(port)
    published_store = lines.get("run_store") == store
    if outcomes == ("won", "refused") and (not published_port or published_store):
        problems.append(f"the HTTP winner is not what is stored: {lines} {record}")
    if outcomes == ("refused", "won") and (not published_store or published_port):
        problems.append(f"the command's write is not what is stored: {lines} {record}")
    return problems


def controls():
    """Returns the names of the controls that did not behave."""
    revision, port, store = 7, 1000, "r0"
    # Written out as the two programs print them, apart from the verdict's own.
    won_body = '{"data":{"updateHTTPServerConfiguration":{"revision":8}}}'
    stale_body = ('{"data":null,"errors":[{"message":"configuration revision or profile changed",'
                  '"extensions":{"code":"CONFIGURATION_CONFLICT"}}]}')
    failed_body = ('{"data":null,"errors":[{"message":"configuration operation failed",'
                   '"extensions":{"code":"CONFIGURATION_IO_FAILURE"}}]}')
    won_line = ('{"schema":1,"operation":"config.set","ok":true,"reason":"ok",'
                '"data":{"key":"run_store","revision":"8"}}\n')
    stale_line = '{"schema":1,"operation":"config.set","ok":false,"reason":"stale_revision","data":null}\n'
    busy_line = '{"schema":1,"operation":"config.set","ok":false,"reason":"busy","data":null}\n'
    http_won, http_refused = (200, won_body), (200, stale_body)
    cli_won, cli_refused = (0, won_line), (3, stale_line)
    http_image = (8, {"run_store": "before"}, {"port": "1000"})
    cli_image = (8, {"run_store": "r0"}, {"port": "900"})
    failed = []

    def expect(name, http, cli, image, accepted):
        if (not judge(revision, port, store, http, cli, image)) != accepted:
            failed.append(name)

    for label, loser in (("stale", cli_refused), ("held lock", (1, busy_line))):
        expect(f"HTTP wins, {label}", http_won, loser, http_image, True)
    for label, loser in (("stale", http_refused), ("held lock", (200, failed_body))):
        expect(f"the command wins, {label}", loser, cli_won, cli_image, True)

    def edited(line, old, new):
        if line.count(old) != 1:
            failed.append(f"control edit {old}")
        return line.replace(old, new)

    for name, loser in (
            ("absent", None), ("no reply", (None, "")), ("malformed", (200, "{")), ("bad status", (500, stale_body)),
            ("no data member", (200, edited(stale_body, '"data":null,', ""))),
            ("refusal with data", (200, edited(stale_body, '"data":null', '"data":{}'))),
            ("no message", (200, edited(stale_body, '"message":"configuration revision or profile changed",', ""))),
            ("other message", (200, edited(stale_body, "CONFIGURATION_CONFLICT", "CONFIGURATION_IO_FAILURE"))),
            ("no code", (200, edited(stale_body, '"code":"CONFIGURATION_CONFLICT"', ""))),
            ("unrelated", (200, edited(stale_body, "CONFIGURATION_CONFLICT", "CONFIGURATION_UNAVAILABLE")))):
        expect(f"HTTP loser: {name}", loser, cli_won, cli_image, False)
    for name, winner in (("other operation", edited(won_body, "updateHTTPServerConfiguration", "updateOther")),
                         ("revision as text", edited(won_body, ":8", ':"8"')),
                         ("errors beside data", edited(won_body, '{"data"', '{"errors":[],"data"'))):
        expect(f"HTTP winner: {name}", (200, winner), cli_refused, http_image, False)
    for name, loser in (
            ("absent", None), ("malformed", (3, "noko: error")), ("mismatched exit", (1, stale_line)),
            ("no operation", (3, edited(stale_line, '"operation":"config.set",', ""))),
            ("other operation", (3, edited(stale_line, "config.set", "config.init"))),
            ("no data member", (3, edited(stale_line, ',"data":null', ""))),
            ("refusal with data", (3, edited(stale_line, '"data":null', '"data":{}'))),
            ("schema as boolean", (3, edited(stale_line, '"schema":1', '"schema":true'))),
            ("ok as number", (3, edited(stale_line, "false", "0"))),
            ("unrelated", (1, edited(busy_line, '"busy"', '"io_error"')))):
        expect(f"command loser: {name}", http_won, loser, http_image, False)
    for name, winner in (("no operation", edited(won_line, '"operation":"config.set",', "")),
                         ("no key", edited(won_line, '"key":"run_store",', "")),
                         ("other key", edited(won_line, "run_store", "artifact_root")),
                         ("revision as number", edited(won_line, '"8"', "8"))):
        expect(f"command winner: {name}", http_refused, (0, winner), cli_image, False)
    expect("two winners", http_won, cli_won, http_image, False)
    expect("two losers", http_refused, cli_refused, http_image, False)
    expect("no increment", http_won, cli_refused, (7,) + http_image[1:], False)
    expect("wrong bytes", http_won, cli_refused, cli_image, False)
    expect("wrong bytes of the command", http_refused, cli_won, http_image, False)

    def raises():
        raise OSError("synthetic writer failure")

    for name, calls in (("raised command", (lambda: http_won, raises)), ("raised request", (raises, lambda: cli_won))):
        try:
            collect(*calls)
        except owned.RaceFailed:
            continue
        failed.append(name)
    return failed
