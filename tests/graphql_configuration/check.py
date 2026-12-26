#!/usr/bin/env python3
"""Acceptance for `noko workflow serve --configuration`.

    .raven/raven builds run -- python -B tests/graphql_configuration/check.py BINARY [BINARY ...]

Each BINARY is a freshly built `noko` (the gate passes a checked and an
optimized build). Everything runs against the real executables over fresh
synthetic private stores in RAVEN_RUN_DIR and real ephemeral loopback sockets.
No network, provider, credential, user data or UI. Standard library only.

A diagnostic never repeats what may hold a marker or a bearer: an unusable
announcement is named only, and a reply or command output that echoes one is
recorded as a failure and withheld from every later report.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests"))
sys.path.append(str(ROOT / "tests" / "graphql_configuration"))
from noko_simulation import run_dir  # noqa: E402
import appearance_race  # noqa: E402
import one_shot  # noqa: E402
import owned  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
if len(sys.argv) < 2 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO [...]")
RUN = Path(os.path.realpath(tempfile.mkdtemp(prefix="graphql-config.", dir=run_dir(ROOT))))
HOME = RUN / "home-marker"
HOME.mkdir(mode=0o700)
SECRET = "sk-SENTINEL-configuration-secret-1234567890"
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN),
       "NOKO_PROFILE": "ambient-marker", "ANTHROPIC_API_KEY": SECRET}
USAGE = ("usage: noko workflow serve --configuration --profile-dir ROOT --profile NAME "
         "--allow read|update-appearance --once\n")
LEGACY = b"artifact_root=beta\nrevision=1\nrun_store=alpha\nformat=1\n"
VIEW = "profile revision profiles appearance { colorScheme }"
READ = "query { configuration { " + VIEW + " } }"
# Stands for text that must not be repeated.
WITHHELD = "<withheld: it echoed a secret>"
# A launch token is 64 hex digits. Runs are of lowercased text.
HEX_TOKEN = re.compile(r"[0-9a-f]{64}")
HEX_RUN = re.compile(r"[0-9a-f]{64,}")
# Requests that no client library would send. Without bytes the client connects
# and leaves at once.
RAW_PROBES = (("disconnect", b""), ("bad framing", b"POST /graphql HTTP/1.1\r\nContent-Length: -1\r\n\r\n"))
FAILURES = []
CHECKED = [0]
CASES = [0]


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


def change(color, revision, name="dev", selection=VIEW):
    return ("mutation { updateAppearanceConfiguration(input: {expectedProfile: %s, expectedRevision: %s, "
            "colorScheme: %s}) { %s } }" % (json.dumps(name), json.dumps(str(revision)), json.dumps(color), selection))


def tree(root):
    """Names, types, modes and content digests under root, links not followed."""
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            rel = os.path.relpath(path, root)
            mode = os.lstat(path).st_mode
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isdir(path):
                seen[rel] = ("dir", mode)
            else:
                seen[rel] = ("file", mode, hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


class TokenIndex:
    """The launch tokens of the hosts of an append-only list, each indexed once.
    found() takes expected time linear in the text, whatever the number of
    hosts: every 64 digit window of a hex run is one lookup."""

    def __init__(self, hosts):
        self.hosts, self.indexed, self.lookups = hosts, 0, 0
        self.tokens = set()
        # A token of another shape can only be searched for on its own.
        self.others = []

    def found(self, lowered):
        for host in self.hosts[self.indexed:]:
            token = host.token.lower()
            if HEX_TOKEN.fullmatch(token):
                self.tokens.add(token)
            else:
                self.others.append(token)
        self.indexed = len(self.hosts)
        if any(token in lowered for token in self.others):
            return True
        for run in HEX_RUN.finditer(lowered):
            for at in range(run.start(), run.end() - 63):
                self.lookups += 1
                if lowered[at:at + 64] in self.tokens:
                    return True
        return False


TOKENS = TokenIndex(one_shot.HOSTS)


def private_markers():
    """What a setter has no reason to write: the private root and the markers."""
    return (str(RUN), "store marker", "sibling", "home-marker", "ambient-marker")


def cli(binary, *args, stdin=b"", bearers=()):
    p = subprocess.run([binary, *map(str, args)], input=stdin, capture_output=True, env=ENV, cwd=RUN, timeout=60)
    out, err = p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")
    # Paths may be printed by an offline command; the key and a bearer may not.
    written = (out + err).lower()
    echoed = any(secret.lower() in written for secret in (SECRET, *bearers)) or TOKENS.found(written)
    if not check(not echoed, "a command echoed a secret"):
        out = err = WITHHELD
    elif tuple(map(str, args[:2])) == ("config", "set"):
        clean = not any(marker.lower() in written for marker in private_markers())
        if not check(clean, "a setter echoed a private marker"):
            out = err = WITHHELD
    return p.returncode, out, err


def private_dir(path):
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


class Store:
    """A fresh private root. `image` seeds dev by hand and `init` uses the CLI."""

    def __init__(self, binary, image=None, init=()):
        CASES[0] += 1
        self.binary = binary
        self.root = private_dir(RUN / f"store marker {CASES[0]}")
        if image is not None:
            self.seed("dev", image)
        for name in init:
            code, _, err = cli(binary, "config", "init", "--profile-dir", self.root, "--profile", name)
            check(code == 0, f"case{CASES[0]}: init {name}: {err!r}")

    def seed(self, name, image, mode=0o600):
        d = self.root / name
        if not d.exists():
            private_dir(d)
        f = d / "settings"
        f.write_bytes(image)
        f.chmod(mode)

    def bytes(self, name="dev"):
        return (self.root / name / "settings").read_bytes()

    def serve(self, allow, name="dev", root=None):
        return Host(self.binary, ["workflow", "serve", "--configuration", "--profile-dir", root or self.root,
                                  "--profile", name, "--allow", allow, "--once"], root or self.root)


class Host(one_shot.Host):
    """One `--configuration` process with its announced URL."""

    def __init__(self, binary, tail, root):
        super().__init__([str(binary), *map(str, tail)], ENV, RUN)
        self.root = str(root)
        self.failed = None
        # The line and the failure quote the child, so neither is printed.
        check(self.port is not None, "no announced URL")

    def request(self, raw, timeout=60, read=True):
        if self.port is None:
            return b""
        reply, self.failed = super().request(raw, timeout, read)
        return reply

    def post(self, body, token=None, hosts=None, auth=True, copies=1):
        body = body.encode()
        lines = [b"POST /graphql HTTP/1.1"]
        for host in (hosts if hosts is not None else [f"127.0.0.1:{self.port}"]):
            lines.append(f"Host: {host}".encode())
        lines += [b"Content-Type: application/json", f"Content-Length: {len(body)}".encode()]
        if auth:
            lines += [f"Authorization: Bearer {token or self.token}".encode()] * copies
        return self.request(b"\r\n".join(lines) + b"\r\n\r\n" + body)

    def finish(self, timeout=30):
        code, rest, err = super().finish(timeout)
        check(not self.echoed, "output leaked the launch bearer")
        self.leaks(rest + err)
        return code

    def leaks(self, text):
        # The marker is named by its position: a diagnostic must not repeat it.
        markers = (self.token, self.root, "store marker", "sibling", "home-marker", "ambient-marker", SECRET)
        clean = [check(marker not in text, f"output leaked marker {index}") for index, marker in enumerate(markers)]
        return not all(clean)


def reply_of(raw):
    head, _, body = (raw or b"").partition(b"\r\n\r\n")
    m = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
    text = body.decode("utf-8", "replace")
    try:
        doc = json.loads(text)
    except ValueError:
        doc = None
    return (int(m.group(1)) if m else None), text, doc


def ask(host, query=None, body=None, **kw):
    """One request, then reap the host and prove the listener is gone."""
    status, text, doc = reply_of(host.post(body if body is not None else json.dumps({"query": query}), **kw))
    check(host.failed is None, f"the exchange failed: {host.failed}")
    # Also the parsed strings, where an escaped echo is plain again.
    if host.leaks(text if doc is None else text + json.dumps(doc, ensure_ascii=False)):
        text, doc = WITHHELD, None
    check(host.finish() is not None, "the one-shot host never exited")
    if host.port is not None:
        try:
            socket.create_connection(("127.0.0.1", host.port), timeout=2).close()
            check(False, "the listener is still open after exit")
        except OSError:
            check(True, "listener closed")
    return status, text, doc


def succeeded(doc):
    return isinstance(doc, dict) and isinstance(doc.get("data"), dict) and "errors" not in doc


def view_of(doc):
    return next(iter(doc["data"].values())) if succeeded(doc) else None


def view(revision, color, name="dev"):
    return {"profile": name, "revision": str(revision), "profiles": [name], "appearance": {"colorScheme": color}}


def refused(store, allow, label, query=None, body=None, name="dev", root=None, cut=False):
    """One refused request. `cut` allows a reset that discards the reply to a body the server never reads."""
    before = tree(store.root)
    _, text, doc = ask(store.serve(allow, name, root), query, body)
    check(not succeeded(doc) and ("errors" in text or (cut and text == "")), f"{label}: not refused: {text!r}")
    check(tree(store.root) == before, f"{label}: the store changed")
    return text


def arguments(binary):
    code, out, err = cli(binary, "workflow", "serve", "--configuration", "--help")
    check(code == 0 and err == "" and out.startswith("usage: noko workflow serve --configuration ")
          and "--allow update-appearance --once\n" in out and "Bearer <secret>" in out and "8 KiB" in out,
          f"help: {code} {out!r}")
    ghost = RUN / "never created"
    base = ["workflow", "serve", "--configuration", "--profile-dir", ghost, "--profile", "dev"]
    bad = [
        base + ["--once"],
        base + ["--allow", "read"],
        base + ["--allow", "write", "--once"],
        base + ["--allow", "read", "--allow", "update-appearance", "--once"],
        base + ["--once", "--allow", "read"],
        base + ["--allow", "read", "--once", "--control"],
        ["workflow", "serve", "--configuration", "--profile", "dev", "--profile-dir", ghost, "--allow", "read", "--once"],
        ["workflow", "serve", "--configuration", "--profile-dir", "relative", "--profile", "dev", "--allow", "read", "--once"],
        ["workflow", "serve", "--configuration", "--profile-dir", ghost, "--profile", "BAD", "--allow", "read", "--once"],
        ["workflow", "serve", "--configuration"],
    ]
    for argv in bad:
        code, out, err = cli(binary, *argv)
        check(code == 2 and out == "" and err == USAGE, f"usage {argv[3:]}: {code} {out!r} {err!r}")
    good = "0123456789abcdef" * 4
    for stdin in (b"", good.encode(), good.upper().encode() + b"\n", good[:-1].encode() + b"\n",
                  good.encode() + b"\nx"):
        code, out, err = cli(binary, *base, "--allow", "read", "--once", stdin=stdin, bearers=(good[:-1],))
        check(code == 1 and out == "" and good not in err, f"stdin {stdin[:8]!r}: {code} {out!r} {err!r}")
    check(not ghost.exists(), "argument and stdin cases touched the root")


OFFLINE = [["config", "show"], ["config", "show", "--effective"], ["config", "validate"], ["doctor"],
           ["environment", "status"], ["environment", "reload"]]


def offline(store):
    outputs = []
    for command in OFFLINE:
        for fmt in ("text", "json"):
            outputs.append(cli(store.binary, *command, "--profile-dir", store.root, "--profile", "dev",
                               "--output", fmt))
    return outputs


def set_gamma(binary, root, expected):
    """The one setter of the suite, as the lifecycle, the race and its retry
    run it."""
    return cli(binary, "config", "set", "run_store", "gamma", "--profile-dir", root, "--profile", "dev",
               "--expected-revision", expected)


def lifecycle(binary):
    store = Store(binary, image=LEGACY, init=("sibling",))
    other = Store(binary, image=LEGACY)
    private_dir(store.root / "dev" / "alpha")
    sibling, second = tree(store.root / "sibling"), tree(other.root)
    before_tree, before_outputs = tree(store.root), offline(store)

    _, text, doc = ask(store.serve("read"), READ)
    check(view_of(doc) == view(1, "system"), f"legacy read: {text!r}")
    check(tree(store.root) == before_tree, "a read changed the store")
    refused(store, "update-appearance", "stale", change("dark", 2))
    refused(store, "read", "read grant mutation", change("dark", 1))
    refused(store, "update-appearance", "write grant query", READ)

    _, text, doc = ask(store.serve("update-appearance"), change("DARK", 1))
    check(view_of(doc) == view(2, "dark"), f"change: {text!r}")
    check(store.bytes() == b"format=1\nrevision=2\nrun_store=alpha\nartifact_root=beta\ncolor_scheme=dark\n",
          f"changed image {store.bytes()!r}")
    check(sorted(os.listdir(store.root / "dev")) == ["alpha", "settings"], "staging debris was left")
    _, text, doc = ask(store.serve("update-appearance"), change("dark", 2, selection="revision"))
    check(doc == {"data": {"updateAppearanceConfiguration": {"revision": "3"}}}, f"same color advance: {text!r}")
    _, text, doc = ask(store.serve("read"), READ)
    check(view_of(doc) == view(3, "dark"), f"reopen: {text!r}")
    check(tree(store.root / "sibling") == sibling and tree(other.root) == second, "another profile changed")

    expected = [(c, o.replace("revision: 1\n", "revision: 3\n").replace('"revision":"1"', '"revision":"3"'), e)
                for c, o, e in before_outputs]
    check(offline(store) == expected, "an offline command output changed beyond the revision")
    loc = ["--profile-dir", store.root, "--profile", "dev"]
    code, out, err = set_gamma(binary, store.root, "3")
    check(code == 0 and out == "updated run_store; revision 4\n", f"set after change: exit {code}")
    check(store.bytes() == b"format=1\nrevision=4\nrun_store=gamma\nartifact_root=beta\ncolor_scheme=dark\n",
          f"set did not keep the color {store.bytes()!r}")
    code, _, _ = cli(binary, "config", "init", *loc)
    check(code == 3, "repeat init")
    _, text, doc = ask(store.serve("update-appearance"), change("SyStEm", 4))
    check(view_of(doc) == view(5, "system") and store.bytes().endswith(b"color_scheme=system\n"),
          f"explicit system: {text!r}")

    fresh = Store(binary, init=("dev",))
    check(fresh.bytes() == b"format=1\nrevision=1\n", "init image changed")


def documents(binary):
    store = Store(binary, init=("dev", "sibling"))
    good = change("dark", 1)
    root_field = good[len("mutation { "):-len(" }")]
    deep = "{a:" * 40 + "1" + "}" * 40
    cases = {
        "unknown child": change("dark", 1, selection="revision server"),
        "hidden invalid selection": change("dark", 1, selection="revision nope @skip(if: true)"),
        "unsupported mutation": 'mutation { updateAssistantConfiguration(input: {expectedProfile: "dev"}) { revision } }',
        "alias": "mutation { a: " + root_field + " }",
        "duplicate root": "mutation { " + root_field + " " + root_field + " }",
        "skipped root": good.replace("}) {", "}) @skip(if: true) {"),
        "duplicate spread": "mutation { ...F ...F } fragment F on Mutation { " + root_field + " }",
        "two operations": "mutation A { " + root_field + " } query B { configurationUnavailable }",
        "extra input": good.replace("colorScheme:", 'vendor: "x", colorScheme:'),
        "deep literal": good.replace('colorScheme: "dark"', "colorScheme: " + deep),
        "long document": good + " " * 9000,
        "wrong name": change("dark", 1, name="sibling"),
        "zero": change("dark", 0),
        "leading zero": change("dark", "01"),
        "maximum": change("dark", 18446744073709551615),
        "overflow": change("dark", 18446744073709551616),
        "stale": change("dark", 9),
    }
    for color in ("", " dark", "dark ", "blue", "d\u00e1rk"):
        cases[f"color {color!r}"] = change(color, 1)
    for label, query in cases.items():
        refused(store, "update-appearance", label, query)
    variables = "mutation($i: UpdateAppearanceConfigurationInput!) { updateAppearanceConfiguration(input: $i) { revision } }"
    value = {"expectedProfile": "dev", "expectedRevision": "1", "colorScheme": "dark"}
    nested = 1
    for _ in range(40):
        nested = {"a": nested}
    for label, i in (("number revision", {**value, "expectedRevision": 1}), ("null color", {**value, "colorScheme": None}),
                     ("extra variable field", {**value, "server": "x"}), ("missing variable field", {"expectedProfile": "dev"}),
                     ("deep variable", {**value, "colorScheme": nested}),
                     ("wide variable", {**value, "colorScheme": list(range(600))}),
                     ("large body", {**value, "colorScheme": "x" * 40000})):
        refused(store, "update-appearance", label, body=json.dumps({"query": variables, "variables": {"i": i}}),
                cut=label == "large body")
    refused(store, "read", "unknown root", "query { server { port } }")
    refused(store, "read", "unknown read child", "query { configuration { assistant { model } } }")
    refused(store, "read", "read argument", 'query { configuration(profile: "sibling") { profile } }')
    _, text, doc = ask(store.serve("update-appearance"),
                       body=json.dumps({"query": variables, "variables": {"i": value}}))
    check(doc == {"data": {"updateAppearanceConfiguration": {"revision": "2"}}}, f"variables: {text!r}")


def raw_probe(store, label, raw, before):
    """One of RAW_PROBES against its own host. It must be connected to: a host
    that refused and was killed for it says nothing about a second connection."""
    host = store.serve("update-appearance")
    if check(host.port is not None, f"{label}: no usable announcement"):
        host.request(raw, timeout=15, read=bool(raw))
        check(host.failed is None, f"{label}: the exchange failed: {host.failed}")
    code = host.finish()
    check(code is not None and code >= 0, f"{label}: the host did not exit by itself: {code}")
    if host.port is not None:
        try:
            socket.create_connection(("127.0.0.1", host.port), timeout=2).close()
            check(False, f"{label}: a second connection was accepted")
        except OSError:
            check(True, "refused reuse")
    check(tree(store.root) == before, f"{label}: the store changed")


def transport(binary):
    store = Store(binary, init=("dev",))
    before = tree(store.root)
    body = json.dumps({"query": change("dark", 1)})
    for label, make in (
            ("wrong bearer", lambda h: {"token": "0" * 64}),
            ("no bearer", lambda h: {"auth": False}),
            ("duplicate bearer", lambda h: {"copies": 2}),
            ("wrong host", lambda h: {"hosts": [f"localhost:{h.port}"]}),
            ("duplicate host", lambda h: {"hosts": [f"127.0.0.1:{h.port}"] * 2})):
        host = store.serve("update-appearance")
        status, text, doc = ask(host, body=body, **make(host))
        check(status in (400, 401) and not succeeded(doc), f"{label}: {status} {text!r}")
        if label in ("wrong bearer", "no bearer"):
            check(status == 401, f"{label}: status {status}")
        check(tree(store.root) == before, f"{label}: the store changed")
    for label, raw in RAW_PROBES:
        raw_probe(store, label, raw, before)


def busy(store):
    """A writer is refused while another holds the profile lock, which is
    released on every path."""
    held = os.open(store.root / "dev", os.O_RDONLY)
    try:
        fcntl.flock(held, fcntl.LOCK_EX)
        text = refused(store, "update-appearance", "busy", change("dark", 1))
        check("RESOLVER" in text, f"busy: {text!r}")
    finally:
        os.close(held)


def together(hosts, *actions):
    """The result of every action. One that raises or does not return fails the
    race after all of them were joined."""
    return owned.race_threads(list(actions), limit=150, unblock=[host.proc.kill for host in hosts])


def two_hosts(binary):
    store = Store(binary, init=("dev",))
    colors = ("light", "dark")
    hosts = []
    try:
        for _ in colors:
            hosts.append(store.serve("update-appearance"))
        results = together(hosts, *[lambda h=h, c=c: ask(h, change(c, 1)) for h, c in zip(hosts, colors)])
    finally:
        for host in hosts:
            host.close()
    winner = appearance_race.two_hosts(results, [view(2, color) for color in colors])
    if check(winner is not None, f"two writers: {results}"):
        loser = 1 - winner
        check(store.bytes() == f"format=1\nrevision=2\ncolor_scheme={colors[winner]}\n".encode(),
              f"race image {store.bytes()!r}")
        _, text, doc = ask(store.serve("update-appearance"), change(colors[loser], 2))
        check(view_of(doc) == view(3, colors[loser]), f"loser retry: {text!r}")


def host_and_cli(binary, attempt):
    store = Store(binary, init=("dev",))
    hosts = []
    try:
        hosts.append(store.serve("update-appearance"))
        served, command = together(hosts, lambda: ask(hosts[0], change("dark", 1)),
                                   lambda: set_gamma(binary, store.root, "1"))
    finally:
        for host in hosts:
            host.close()
    winner = appearance_race.host_and_cli(served, command, view(2, "dark"))
    if not check(winner is not None, f"writer against set {attempt}: graphql={served} set exit {command[0]}"):
        return
    if winner == "graphql":
        check(store.bytes() == b"format=1\nrevision=2\ncolor_scheme=dark\n", f"graphql winner {store.bytes()!r}")
        code, _, _ = set_gamma(binary, store.root, "2")
        check(code == 0, f"set retry: exit {code}")
    else:
        check(store.bytes() == b"format=1\nrevision=2\nrun_store=gamma\n", f"set winner {store.bytes()!r}")
        _, text, doc = ask(store.serve("update-appearance"), change("dark", 2))
        check(view_of(doc) == view(3, "dark"), f"graphql retry: {text!r}")
    check(store.bytes() == b"format=1\nrevision=3\nrun_store=gamma\ncolor_scheme=dark\n",
          f"both increments {store.bytes()!r}")


def races(binary):
    busy(Store(binary, init=("dev",)))
    two_hosts(binary)
    for attempt in range(3):
        host_and_cli(binary, attempt)


def files(binary):
    padding = b"format=1\nrevision=1\n"
    bad = {
        "empty": b"",
        "truncated": b"format=1\nrevision=1",
        "duplicate color": padding + b"color_scheme=dark\ncolor_scheme=dark\n",
        "unknown key": padding + b"theme=dark\n",
        "upper color": padding + b"color_scheme=DARK\n",
        "unknown color": padding + b"color_scheme=blue\n",
        "malformed": padding + b"color_scheme\n",
        "4096 bytes": padding + b"x" * (4096 - len(padding) - 1) + b"\n",
        "4097 bytes": padding + b"x" * (4097 - len(padding) - 1) + b"\n",
    }
    for label, image in bad.items():
        store = Store(binary, image=image)
        for allow, query in (("read", READ), ("update-appearance", change("dark", 1))):
            text = refused(store, allow, f"{label} {allow}", query)
            check('"data":null' in text, f"{label}: no null data: {text!r}")

    def both(store, label, name="dev", root=None):
        for allow, query in (("read", READ), ("update-appearance", change("dark", 1, name=name))):
            refused(store, allow, f"{label} {allow}", query, name=name, root=root)

    store = Store(binary, init=("dev",))
    both(store, "missing profile", name="ghost")
    missing = store.root / "no root"
    both(store, "missing root", root=missing)
    check(not missing.exists() and not (store.root / "ghost").exists(), "a refusal created a path")
    link = RUN / f"linked {CASES[0]}"
    link.symlink_to(store.root)
    both(store, "linked root", root=link)
    (store.root / "alias").symlink_to(store.root / "dev")
    both(store, "linked profile", name="alias")
    os.link(store.root / "dev" / "settings", store.root / "dev" / "second")
    both(store, "hardlinked settings")
    (store.root / "dev" / "second").unlink()
    (store.root / "dev" / "settings").chmod(0o644)
    both(store, "open settings")
    (store.root / "dev" / "settings").chmod(0o600)
    store.root.chmod(0o755)
    both(store, "open root")
    store.root.chmod(0o700)


def main():
    idle = []
    try:
        for binary in sys.argv[1:]:
            store = Store(binary, init=("dev",))
            # Never contacted. Each must stop by itself at the launch deadline.
            idle.append((store, tree(store.root), store.serve("update-appearance")))
        for binary in sys.argv[1:]:
            arguments(binary)
            lifecycle(binary)
            documents(binary)
            transport(binary)
            races(binary)
            files(binary)
        for store, before, host in idle:
            code = host.finish(timeout=90)
            check(code == 124, f"timeout exit {code}")
            check(tree(store.root) == before, "a timed out launch changed the store")
    finally:
        one_shot.close_all()
    print(f"checked={CHECKED[0]} failures={len(FAILURES)}")
    sys.exit(1 if FAILURES else 0)


if __name__ == "__main__":
    main()
