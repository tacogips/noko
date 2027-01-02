"""Run the D59 transcript: replace.py WORK_DIR NOKO REPLACE_STORE.

Requires the shipped CLI and the external store probe built with
PROVIDERS_FAULTS=true. All child calls use a synthetic HOME and bounded waits.
The only listener is the real one-shot provider service on ephemeral loopback.
"""

from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import http.client
import json
import os
from pathlib import Path
import re
import select
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time


KEY = "NOKO_FIXTURE_KEY"
SECRET = "noko-test-value-never-read"
TOKEN = "0123456789abcdef" * 4
PROFILE = "private"
USAGE = "noko: error: usage (see noko provider --help)\n"
TABLES = ("heads", "registrations", "models", "observations")


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def guard(revision):
    return ("--expected-revision", str(revision))


def declarations(*models):
    return tuple(arg for model in models for arg in ("--custom-model", model))


class Fixture:
    def __init__(self, base, binary, probe):
        self.base = base
        self.binary = binary
        self.probe = probe
        self.home = base / "home"
        self.home.mkdir(mode=0o700)
        self.root = base / "profiles"
        self.root.mkdir(mode=0o700)
        self.loc = ("--profile-dir", str(self.root), "--profile", PROFILE)
        self.profile = self.root / PROFILE
        self.db = self.profile / "providers.db"
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", KEY: SECRET}

    def redacted(self, *channels):
        require(all(value not in channel for channel in channels
                    for value in (KEY, SECRET, TOKEN, str(self.root))), "private data in reply")

    def run(self, binary, *args):
        result = subprocess.run((binary, *args), cwd=self.base, env=self.env,
                                capture_output=True, text=True, timeout=15)
        self.redacted(result.stdout, result.stderr)
        return result

    def raw(self, *args):
        return self.run(self.binary, "provider", *args)

    def call(self, *args, actor="local"):
        return self.raw(*args, *self.loc, "--actor", actor)

    def outcome(self, result, code=0, stderr="", stdout=""):
        require((result.returncode, result.stderr, result.stdout) == (code, stderr, stdout),
                f"expected exit {code} and exact channels, got exit {result.returncode}")

    def ok(self, *args, actor="local"):
        self.outcome(self.call(*args, actor=actor))

    def refresh(self, ident, revision, actor="local"):
        result = self.call("refresh", ident, *guard(revision), actor=actor)
        require(result.returncode == 0 and not result.stderr, "native refresh failed")

    def read(self, *args, actor="local"):
        result = self.call(*args, "--output", "json", actor=actor)
        require(result.returncode == 0 and not result.stderr, f"fresh {' '.join(args)} failed")
        return json.loads(result.stdout)

    def state(self):
        with closing(sqlite3.connect(self.db.as_uri() + "?mode=ro", uri=True)) as db:
            return {table: sorted(db.execute(f"SELECT * FROM {table}").fetchall()) for table in TABLES}

    def typed(self, operation, query, revision=None, variables=None):
        argv = (self.binary, "provider", "serve", "--once", "--operation", operation, *self.loc)
        if revision is not None:
            argv += guard(revision)
        with subprocess.Popen(argv, env=self.env, cwd=self.base, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                proc.stdin.write((TOKEN + "\n").encode())
                proc.stdin.close()
                proc.stdin = None
                deadline = time.monotonic() + 10
                announcement = b""
                while not announcement.endswith(b"\n"):
                    left = deadline - time.monotonic()
                    require(left > 0 and select.select([proc.stdout], [], [], left)[0],
                            "one-shot provider listener did not announce")
                    chunk = os.read(proc.stdout.fileno(), 128)
                    require(chunk and len(announcement) + len(chunk) <= 128, "invalid listener announcement")
                    announcement += chunk
                self.redacted(announcement.decode())
                match = re.fullmatch(rb"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", announcement)
                require(match is not None, "listener must be on IPv4 loopback")
                body = {"query": query}
                if variables is not None:
                    body["variables"] = variables
                with closing(http.client.HTTPConnection("127.0.0.1", int(match[1]), timeout=10)) as connection:
                    connection.request("POST", "/graphql", body=json.dumps(body),
                                       headers={"Content-Type": "application/json", "Authorization": f"Bearer {TOKEN}"})
                    response = connection.getresponse()
                    payload = response.read(65537)
                    require(response.status == 200 and len(payload) <= 65536, "invalid typed reply")
                rest, stderr = proc.communicate(timeout=10)
                self.redacted(payload.decode(), rest.decode(), stderr.decode())
                require(proc.returncode == 0 and not rest and not stderr, "one-shot provider did not finish cleanly")
                return json.loads(payload)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=10)


def other_rows(state):
    return {table: [row for row in state[table]
                    if (row[0] != "local" if table == "heads" else row[:2] != ("local", "typed"))]
            for table in TABLES}


def target_rows(state, table):
    return [row[2:] for row in state[table] if row[:2] == ("local", "typed")]


def reopen(f, revision, driver, models, others, *, label="", env="", observed=False):
    state = f.state()
    require(other_rows(state) == others, "sibling or foreign private rows changed")
    require(target_rows(state, "registrations") == [(driver, env, label)], "wrong private registration")
    require(target_rows(state, "models") == list(enumerate(models)), "wrong private declarations")
    obs = target_rows(state, "observations")
    require((len(obs) == 1 and obs[0][:2] == (driver, 2) and obs[0][2] > 0) if observed else not obs,
            "wrong private observation")
    require(SECRET.encode() not in f.db.read_bytes(), "fixture key material reached disk")
    show = f.read("show", "typed")
    listing = f.read("list")
    selected = [row for row in listing["providers"] if row["id"] == "typed"]
    require(show["revision"] == listing["revision"] == str(revision), "wrong reopened revision")
    row = show["provider"]
    require(selected == [row] and row["driver"] == driver and row["built_in"] is False, "list and show disagree")
    require(row["custom_models"] == [{"id": model} for model in models], "wrong redacted declarations")
    require(row["availability"] == ("configured" if observed else None)
            and row["probed_at"] == (str(obs[0][2]) if observed else None) and row["failures"] == [],
            "wrong redacted observation")
    print(json.dumps({"entry": "provider list/show", "revision": revision, "row": row,
                      "private": {"driver": driver, "label": label, "symbolic_env_present": bool(env),
                                  "declarations": models, "observation": obs},
                      "other_rows_match": True, "exit": 0}), flush=True)
    return state, row


TYPED_SAVE = ("mutation Save($input: SaveProviderInstanceInput!) { saveProviderInstance(input: $input) "
              "{ revision provider { instanceId driver label } } }")
TYPED_READ = ('{ modelCatalog(providerInstanceId:"typed") '
              '{ providers { instanceId driver label availability authentication models { id } } } }')


def replace_args(revision, driver="anthropic", ident="typed"):
    return ("replace", ident, "--driver", driver, *guard(revision))


def round_trip(f):
    help_reply = f.raw("--help")
    require(help_reply.returncode == 0 and not help_reply.stderr
            and "replace ID --driver DRIVER --expected-revision N" in help_reply.stdout,
            "shipped provider help is missing replace")
    f.outcome(f.raw(*replace_args(0)), 1, "noko: error: provider: missing\n")
    f.outcome(f.raw(*replace_args(1)), 3, "noko: error: provider: stale_revision\n")
    require(not list(f.home.iterdir()), "replacement initialized an absent default profile")
    f.outcome(f.run(f.binary, "config", "init", *f.loc), stdout="initialized profile at revision 1\n")
    f.outcome(f.call(*replace_args(0)), 1, "noko: error: provider: missing\n")
    require(not f.db.exists(), "missing replacement created a database")

    source = f.profile / "provider-observations"
    source.write_text("local typed openai configured\nlocal typed anthropic configured\n"
                      "local sibling codex failed\nother typed codex unavailable\n")
    source.chmod(0o600)
    for actor, ident in (("local", "sibling"), ("other", "typed")):
        f.ok("add", "--id", ident, "--driver", "codex", *declarations("control"), *guard(0), actor=actor)
        f.refresh(ident, 1, actor=actor)
    foreign = f.read("list", actor="other")
    others = other_rows(f.state())
    values = {"instanceId": "typed", "driver": "openai", "label": "Fixture label",
              "apiKeyEnvironment": KEY, "customModels": ["decl-a", "decl-b"]}
    reply = f.typed("add", TYPED_SAVE, 2, {"input": values})
    require(reply == {"data": {"saveProviderInstance": {"revision": "3", "provider": {
        "instanceId": "typed", "driver": "openai", "label": "Fixture label"}}}}, "typed fixture registration failed")
    reopen(f, 3, "openai", ["decl-a", "decl-b"], others, label="Fixture label", env=KEY)
    f.refresh("typed", 3)
    reopen(f, 4, "openai", ["decl-a", "decl-b"], others, label="Fixture label", env=KEY, observed=True)

    f.ok("update", "typed", *declarations("decl-a"), *guard(4))
    reopen(f, 5, "openai", ["decl-a"], others, label="Fixture label", env=KEY)
    f.refresh("typed", 5)
    reopen(f, 6, "openai", ["decl-a"], others, label="Fixture label", env=KEY, observed=True)
    before = f.db.read_bytes()
    typed_reply = f.typed("update", TYPED_SAVE, 6, {"input": {"instanceId": "typed", "driver": "anthropic"}})
    require("errors" in typed_reply and f.db.read_bytes() == before, "typed update changed the driver")

    f.ok(*replace_args(6))
    reopen(f, 7, "anthropic", [], others)
    typed_reply = f.typed("list", TYPED_READ)
    require(typed_reply == {"data": {"modelCatalog": {"providers": [{
        "instanceId": "typed", "driver": "anthropic", "label": None, "availability": None,
        "authentication": None, "models": []}]}}}, "typed read did not reopen the replacement")

    print(json.dumps({"entry": "provider serve --operation list", "reply": typed_reply, "exit": 0}), flush=True)
    models = ["decl-b", "decl-a"]
    supplied = declarations(*models, "decl-b") + ("--api-key-env", KEY)
    f.ok(*replace_args(7), *supplied)
    reopen(f, 8, "anthropic", models, others, env=KEY)
    f.refresh("typed", 8)
    previous, _ = reopen(f, 9, "anthropic", models, others, env=KEY, observed=True)
    before = f.db.read_bytes()
    f.outcome(f.call(*replace_args(9), *declarations("valid", "\u3000")),
              2, "noko: error: provider: bad_value\n")
    require(f.db.read_bytes() == before, "mixed replacement changed private DB bytes")
    after, _ = reopen(f, 9, "anthropic", models, others, env=KEY, observed=True)
    require(after == previous, "mixed replacement changed the observed row")
    f.ok(*replace_args(9), *supplied)
    equal, _ = reopen(f, 10, "anthropic", models, others, env=KEY, observed=True)
    require(equal["observations"] == previous["observations"], "equal replacement changed observation")

    ready = threading.Barrier(2)

    def writer(model):
        ready.wait(timeout=5)
        return f.call(*replace_args(10), *declarations(model))

    with ThreadPoolExecutor(max_workers=2) as pool:
        race = [pool.submit(writer, model) for model in ("race-a", "race-b")]
        outcomes = [writer.result(timeout=20) for writer in race]
    require(sorted(result.returncode for result in outcomes) == [0, 3], "shared head must have one winner")
    winner = next(i for i, result in enumerate(outcomes) if result.returncode == 0)
    f.outcome(outcomes[winner])
    f.outcome(outcomes[1 - winner], 3, "noko: error: provider: stale_revision\n")
    reopen(f, 11, "anthropic", [("race-a", "race-b")[winner]], others)
    require(f.read("list", actor="other") == foreign, "foreign public view changed")
    print("D59 round trip: revisions 3–11, patch preservation, typed reopen, ordered declarations and one race winner",
          flush=True)
    return others


def refusals(f):
    base = replace_args(11)
    before = f.db.read_bytes()
    require(f.read("list")["revision"] == "11", "wrong refusal baseline")
    state = f.state()
    listed = f.read("list")
    shown = f.read("show", "typed")
    foreign = f.read("list", actor="other")
    for blank in ("\u3000", "\u00a0", " \u1680\u3000"):
        f.outcome(f.call(*base, *declarations(blank)), 2, "noko: error: provider: bad_value\n")
        require(f.db.read_bytes() == before and f.state() == state, "blank replacement changed the store")
        require(f.read("list") == listed and f.read("show", "typed") == shown
                and f.read("list", actor="other") == foreign, "blank replacement changed the reopened views")
    for flag in ("--id", "--model", "--label", "--kind", "--base-url", "--executable",
                 "--proxy", "--account", "--clear", "--api-key", "--password", "--output",
                 "--operation", "--unknown"):
        f.outcome(f.call(*base, flag, "unused"), 2, USAGE)
    for args in (("replace",), ("replace", "typed", *guard(11)), ("replace", "typed", "--driver", "anthropic"),
                 ("replace", "typed", "second", "--driver", "anthropic", *guard(11)),
                 (*base, "--once"), (*base, "--driver", "anthropic"), (*base, *guard(11)),
                 (*base, "--api-key-env", KEY, "--api-key-env", KEY), (*base, "--profile", PROFILE),
                 (*base, "--profile-dir", str(f.root)), (*base, "--actor", "local"),
                 (*base, *declarations(*(f"bound-{i}" for i in range(33)))),
                 ("save", "typed", "--driver", "anthropic", *guard(11)),
                 ("serve", "--once", "--operation", "replace", *guard(11))):
        f.outcome(f.call(*args), 2, USAGE)
    for args, reason in (
        (replace_args("011"), "bad_revision"), (replace_args(""), "bad_revision"),
        (replace_args("9223372036854775808"), "bad_revision"),
        (replace_args(11, ""), "bad_value"), (replace_args(11, "unknown"), "bad_value"),
        (replace_args(11, ident="X"), "bad_value"), ((*base, "--api-key-env", ""), "bad_value"),
        ((*base, *declarations("")), "bad_value"), ((*base, *declarations("z" * 257)), "bad_value"),
        ((*replace_args(11, "codex"), "--api-key-env", KEY), "bad_value"),
    ):
        f.outcome(f.call(*args), 2, f"noko: error: provider: {reason}\n")
    for args, code, reason in (
        (replace_args(11, ident="missing"), 1, "missing"),
        (replace_args(11, ident="codex"), 1, "reserved"),
        (replace_args(10), 3, "stale_revision"),
        (("add", "--id", "typed", "--driver", "anthropic", *guard(11)), 3, "exists"),
    ):
        f.outcome(f.call(*args), code, f"noko: error: provider: {reason}\n")
    require(f.db.read_bytes() == before, "refused CLI commands changed private DB bytes")
    print("D59 CLI refusals: grammar/value exit 2, missing/reserved exit 1, duplicate/stale exit 3; DB unchanged",
          flush=True)


def grant_and_faults(f, others):
    def native(mode, revision, reply):
        result = f.run(f.probe, mode, str(f.root), PROFILE, str(revision))
        f.outcome(result, stdout=reply + "\n")
        print(json.dumps({"entry": "store.replace fixture", "case": mode, "expected_revision": revision,
                          "reason": reply, "fixture_exit": result.returncode}), flush=True)

    before = f.state()
    before_bytes = f.db.read_bytes()
    for mode in ("no-grant", "add-only", "remove-only", "update-only", "wrong-id", "wrong-actor"):
        native(mode, 11, "forbidden")
        require(f.db.read_bytes() == before_bytes and f.state() == before, "wrong grant changed state")
    native("before", 11, "io_error")
    require(f.state() == before and f.read("list")["revision"] == "11", "precommit fault published a row")
    native("after", 11, "uncertain_durability")
    commit, _ = reopen(f, 12, "openrouter", ["fault-b", "fault-a"], others, env=KEY)
    f.outcome(f.call(*replace_args(11)), 3, "noko: error: provider: stale_revision\n")
    require(f.state() == commit, "an old revision changed the inspected commit")


def capacity_and_admission(f):
    # 2 existing local registrations plus 30 real adds fill the current bound.
    for i in range(30):
        f.ok("add", "--id", f"capacity-{i:02}", "--driver", "codex", *guard(12 + i))
    f.outcome(f.call("add", "--id", "overflow", "--driver", "codex", *guard(42)),
              1, "noko: error: provider: full\n")
    others = other_rows(f.state())
    f.ok(*replace_args(42))
    reopen(f, 43, "anthropic", [], others)
    require(len(f.state()["registrations"]) == 33, "replacement changed registry occupancy")

    # An earlier owned schema remains writable without upgrading its format.
    with closing(sqlite3.connect(f.db)) as db, db:
        db.execute("ALTER TABLE registrations RENAME TO v2")
        db.execute("CREATE TABLE registrations (namespace TEXT NOT NULL, id TEXT NOT NULL, driver TEXT NOT NULL, "
                   "env TEXT NOT NULL, PRIMARY KEY(namespace,id)) STRICT")
        db.execute("INSERT INTO registrations SELECT namespace,id,driver,env FROM v2")
        db.execute("DROP TABLE v2")
        db.execute("PRAGMA user_version=1")
    f.ok(*replace_args(43, "openai"), "--api-key-env", KEY)
    with closing(sqlite3.connect(f.db)) as db, db:
        require(db.execute("PRAGMA user_version").fetchone() == (1,), "legacy schema was upgraded")
        row = db.execute("SELECT driver,env FROM registrations WHERE namespace='local' AND id='typed'").fetchone()
        require(row == ("openai", KEY), "legacy row did not reopen")
        db.execute("UPDATE heads SET revision=9223372036854775807 WHERE namespace='local'")
    require(f.read("show", "typed")["revision"] == "9223372036854775807", "head fixture failed")
    exhausted = f.db.read_bytes()
    f.outcome(f.call(*replace_args("9223372036854775807")), 1, "noko: error: provider: revision_exhausted\n")
    require(f.db.read_bytes() == exhausted, "exhaustion changed the database")

    with closing(sqlite3.connect(f.db)) as db, db:
        db.execute("CREATE TABLE unmanaged (data TEXT)")
        db.execute("INSERT INTO unmanaged VALUES ('keep')")
    unmanaged = f.db.read_bytes()
    f.outcome(f.call(*replace_args("9223372036854775807")), 1, "noko: error: provider: invalid\n")
    require(f.db.read_bytes() == unmanaged, "an unmanaged database was overwritten")
    print("D59 capacity/admission: full registry replacement, legacy schema preserved, exhaustion and unmanaged refusal",
          flush=True)


def default_profile(f):
    f.outcome(f.raw("add", "--id", "typed", "--driver", "openai", *guard(0), *declarations("old")))
    models_file = f.home / ".noko" / "nokoapp" / "models.conf"
    models_file.write_text("format=noko-models-1\nrevision=1\nroute=codex\nuser=configured-default\n")
    models_file.chmod(0o600)
    f.outcome(f.raw(*replace_args(1, "codex")))
    reply = f.raw("show", "typed", "--output", "json")
    require(reply.returncode == 0 and not reply.stderr, "default profile show failed")
    parsed = json.loads(reply.stdout)
    require(parsed["revision"] == "2" and parsed["provider"]["driver"] == "codex"
            and parsed["provider"]["custom_models"] == []
            and [model["id"] for model in parsed["provider"]["models"]] == ["configured-default"],
            "runtime default was lost or stored as a declaration")
    print(json.dumps({"entry": "provider show (default profile)", "reply": parsed, "exit": reply.returncode}),
          flush=True)


def main():
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    work, binary, probe = map(lambda p: Path(p).resolve(strict=True), sys.argv[1:])
    with tempfile.TemporaryDirectory(dir=work, prefix="d59-") as temp:
        fixture = Fixture(Path(temp), str(binary), str(probe))
        others = round_trip(fixture)
        refusals(fixture)
        grant_and_faults(fixture, others)
        capacity_and_admission(fixture)
        default_profile(fixture)
    print("D59 transcript passed", flush=True)


if __name__ == "__main__":
    main()
