#!/usr/bin/env python3
"""Acceptance for `noko workflow serve --launch N --store ROOT --once ... FILE`.

    .raven/raven builds run -- python -B tests/graphql_launch/check.py BINARY [BINARY ...]

Each BINARY is a freshly built `noko` (the gate passes the checked and the
optimized build). Everything runs against the real executables over private
stores and workflow files in RAVEN_RUN_DIR, a local scripted agent fixture and
real ephemeral loopback sockets. No provider, account, network, user folder or
desktop is used. The checks:

* discovery of the mode: the help equals an oracle written here, invalid, mixed
  and repeated forms exit 2 before stdin is read, old serve routes are intact;
* parity: a pure run and one granted local agent run launched over HTTP equal an
  independent `noko workflow run` of the same file in a second store, compared
  through fresh `noko session status --output json` reads;
* refusals before any endpoint: a denied agent, an unused grant, an existing
  entry and a missing source exit 1 with no URL and leave the store unchanged;
* requests: a wrong id, the sentinel query alone or inside a mutation, a missing
  bearer and a changed source after the announcement never create a run;
* races: a second host and the CLI creating the id after the announcement leave
  exactly one recorded run;
* every raw stream is scanned for the token and the synthetic sentinels.

The resolver, create and right counts are asserted by the Odin tests in
odin/cmd/noko and odin/launchgate. Standard library only.
"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
sys.path.append(str(ROOT / "tests"))
import one_shot  # noqa: E402
import catalog_cases  # noqa: E402

USAGE = "usage: noko workflow serve --launch N --store ROOT --once [--max-steps K] [--deadline-ms D] [GRANT] FILE\n"
# Independent byte oracle of `noko workflow serve --launch --help`.
HELP_ORACLE = "".join([
    "usage: noko workflow serve --launch N --store ROOT --once [--max-steps K] [--deadline-ms D] [GRANT] FILE\n",
    "Serve one authenticated launch of the saved workflow FILE on 127.0.0.1 over\n",
    "GraphQL. This writes a new durable run N under the private store ROOT and, with\n",
    "a grant, may run a local agent. N is a positive decimal that was never used.\n",
    "ROOT and FILE are absolute private paths. A grant is a durable run grant exactly\n",
    "as noko workflow run accepts it and is the launcher's consent. Nothing else\n",
    "selects a path, budget, route, model or identity. stdin carries exactly 64\n",
    "lowercase hex characters and one LF, then EOF. The request sends it as\n",
    '"Authorization: Bearer <secret>". On success stdout receives one line,\n',
    "http://127.0.0.1:PORT/graphql. Exactly one request is served, the server stops\n",
    "after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.\n",
    'Mutation: mutation { launchWorkflow(runId: "N") { sessionId revision waiting cause } }\n',
    "runId must equal N. The reply holds decimal strings, a waiting flag and the CLI\n",
    "cause when the run ended. A failed launch answers with the RESOLVER error and\n",
    "null data. After any doubt do not retry. Inspect with noko workflow status and\n",
    "noko session status --output json.\n",
])
SENTINEL = "SYNTHETIC-LAUNCH-SECRET-9c2e"
PROMPT = "ask"

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
RUN = Path(tempfile.mkdtemp(prefix="graphql-launch.", dir=run_dir(ROOT)))
HOME = RUN / "no-home"
HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(RUN), "TMP": str(RUN), "TEMP": str(RUN)}
FAILURES = []
CHECKED = [0]
LEAKS = []
COUNTER = [0]


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return bool(cond)


def cli(binary, args, stdin=b"", timeout=90):
    p = subprocess.run([str(binary), *map(str, args)], input=stdin, capture_output=True, env=ENV, cwd=RUN, timeout=timeout)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def tree(root):
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            rel = os.path.relpath(path, root)
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isdir(path):
                seen[rel] = ("dir",)
            else:
                seen[rel] = ("file", hashlib.sha256(Path(path).read_bytes()).hexdigest())
    return seen


def lit(i, text):
    return {"id": i, "kind": "literal", "text": text}


def node(i, kind):
    return {"id": i, "kind": kind}


def step(i, n):
    return {"id": i, "nodeId": n}


def local(src, dst):
    return {"fromStepId": src, "target": {"kind": "local", "toStepId": dst}}


def wf(nodes, steps, transitions):
    return {"format": "noko-local-v1", "id": "t", "entryStepId": "start", "nodes": nodes, "steps": steps,
            "transitions": transitions}


PURE = wf([lit("seed", f"go {SENTINEL}"), node("copy", "pass")], [step("start", "seed"), step("end", "copy")],
          [local("start", "end")])
AGENT = wf([lit("askn", PROMPT), node("ag", "agent"), node("cp", "pass")],
           [step("start", "askn"), step("a", "ag"), step("end", "cp")], [local("start", "a"), local("a", "end")])


class Case:
    """One private store, one private source directory and the offline scripted agent."""

    def __init__(self, suite):
        COUNTER[0] += 1
        self.dir = suite / f"case{COUNTER[0]}"
        self.dir.mkdir(parents=True)
        os.chmod(self.dir, 0o700)
        self.store = self.dir / "store"
        self.store.mkdir(mode=0o700)
        os.chmod(self.store, 0o700)
        self.src = self.dir / "src"
        self.src.mkdir(mode=0o700)
        os.chmod(self.src, 0o700)
        self.home = self.dir / "home"
        self.home.mkdir()
        self.wd = self.dir / "wd"
        self.wd.mkdir()
        claude = self.dir / "claude"
        claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        claude.chmod(0o755)
        self.claude = claude
        (self.home / "script.json").write_text(json.dumps({"rules": [{"prompt": PROMPT, "action": "reply", "text": "ok"}]}))

    def file(self, obj, name="wf.json"):
        p = self.src / name
        p.write_text(json.dumps(obj))
        p.chmod(0o600)
        return p

    def grant(self):
        return ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(self.wd), "--home", str(self.home)]

    def hosts(self):
        return sorted(p.name for p in self.store.iterdir() if p.name.startswith("h-"))


def stable(state):
    """The saved state without the per-run boot and start-time policy and its digest."""
    return None if state is None else {k: v for k, v in state.items() if k not in ("policy", "digest")}


def status(binary, store, rid):
    code, out, err = cli(binary, ["session", "status", rid, "--store", store, "--output", "json"])
    return code, (json.loads(out)["session"] if code == 0 else None)


class Host(one_shot.Host):
    """One `--launch` process, owned from its launch."""

    def __init__(self, binary, args, tok, refusable=False):
        super().__init__([str(binary), *map(str, args)], ENV, RUN, token=tok, refusable=refusable)

    def post(self, body, auth=True, token=None, headers=()):
        """One request. Returns the reply. A failed transport is a failed check."""
        raw = one_shot.request_bytes(self.port, body, (token or self.token) if auth else None, extra=headers)
        reply, failure = self.request(raw, 60.0)
        check(failure is None, f"the exchange failed: {failure}")
        return reply

    def finish(self, seconds=60.0):
        code, out, err = super().finish(seconds)
        check(not self.echoed, one_shot.ECHOED)
        LEAKS.append((self.token, self.line + out + err))
        return code, out, err


def parse(response):
    code, body = one_shot.parse(response)
    try:
        data = json.loads(body) if body else {}
    except ValueError:
        data = {}
    return code, body, data


def tok():
    return hashlib.sha256(os.urandom(32)).hexdigest()


def launch_args(rid, store, file, *extra):
    return ["workflow", "serve", "--launch", rid, "--store", store, "--once", *extra, file]


def mutation(rid):
    return json.dumps({"query": f'mutation {{ launchWorkflow(runId: "{rid}") {{ sessionId revision waiting cause }} }}'})


def resolver_failure(data):
    errs = data.get("errors") or [{}]
    return data.get("data") is None and errs[0].get("extensions", {}).get("code") == "RESOLVER"


def refused_before_endpoint(binary, args):
    """A preflight refusal: exit 1, not one byte of stdout and no endpoint."""
    with Host(binary, args, tok(), refusable=True) as host:
        code, out, err = host.finish(20)
    return host.port is None and host.line == "" and out == "" and code == 1


def launch(binary, case, rid, file, *extra, send=None, exits=(0,)):
    with Host(binary, launch_args(rid, case.store, file, *extra), tok()) as host:
        if not check(host.port is not None, f"no announced URL for run {rid}: {host.failure}"):
            host.finish(5)
            return (None, "", {}), None
        reply = send(host) if send else host.post(mutation(rid))
        code, out, err = host.finish()
    check(code in exits, f"run {rid}: host exit {code} {err!r}")
    check(code != 0 or err == "", f"run {rid}: host wrote to stderr {err!r}")
    check(SENTINEL not in err, f"run {rid}: host stderr leaked the source")
    return parse(reply), (code, out, err)


def contenders(binary, args, rid, count=2):
    """Launches every contender before any is sent to and posts to each in turn.
    All are owned until collected, also if a later launch or a post raises.
    Returns (parsed reply or None without an endpoint, exit status) of each."""
    hosts = []
    outcomes = []
    try:
        for _ in range(count):
            hosts.append(Host(binary, args, tok()))
        for host in hosts:
            reply = parse(host.post(mutation(rid))) if check(host.port is not None, "contender without a URL") else None
            outcomes.append((reply, host.finish()[0]))
    finally:
        for host in hosts:
            host.close()
    return outcomes


def one_launch_one_refusal(outcomes, rid):
    """Whether two clean contenders gave one typed launch and one resolver
    refusal. A dead peer is neither."""
    if len(outcomes) != 2 or any(reply is None or reply[0] != 200 or code != 0 for reply, code in outcomes):
        return False

    def typed(data):
        got = (data.get("data") or {}).get("launchWorkflow")
        return ("errors" not in data and isinstance(got, dict) and set(got) == {"sessionId", "revision", "waiting", "cause"}
                and got["sessionId"] == rid and isinstance(got["revision"], str) and isinstance(got["waiting"], bool)
                and (got["cause"] is None or isinstance(got["cause"], str)))

    datas = [reply[2] for reply, _ in outcomes]
    return sum(map(typed, datas)) == 1 and sum(map(resolver_failure, datas)) == 1


def main(binary, suite):
    name = Path(binary).parent.name
    pre = f"{name}"
    # ------------------------------------------------------------ discovery
    code, out, err = cli(binary, ["workflow", "serve", "--launch", "--help"])
    check(code == 0 and out == HELP_ORACLE and err == "", f"{pre}: help differs from the oracle")
    case = Case(suite)
    pure = case.file(PURE)
    before = tree(case.store)
    bad = [
        ["workflow", "serve", "--launch"],
        ["workflow", "serve", "--launch", "0", "--store", case.store, "--once", pure],
        ["workflow", "serve", "--launch", "01", "--store", case.store, "--once", pure],
        ["workflow", "serve", "--launch", "1", "--store", "relative", "--once", pure],
        ["workflow", "serve", "--launch", "1", "--store", case.store, pure],
        ["workflow", "serve", "--launch", "1", "--store", case.store, "--once"],
        ["workflow", "serve", "--launch", "1", "--store", case.store, "--once", "--once", pure],
        ["workflow", "serve", "--launch", "1", "--store", case.store, "--once", "--max-steps", "0", pure],
        ["workflow", "serve", "--launch", "1", "--store", case.store, "--once", pure, pure],
        ["workflow", "serve", "--launch", "1", "--store", case.store, "--once", "--allow-model", "m", pure],
        ["workflow", "serve", "--launch", "1", "--runtime", "1", "--store", case.store, "--once", pure],
        ["workflow", "serve", "--runtime", "1", "--launch", "1", "--store", case.store, "--once"],
    ]
    for argv in bad:
        code, out, err = cli(binary, argv)
        check(code == 2 and out == "", f"{pre}: {argv[2:]} did not exit 2: {code} {err!r}")
    check(tree(case.store) == before, f"{pre}: invalid forms changed the store")
    code, out, err = cli(binary, ["workflow", "serve", "--runtime", "--help"])
    check(code == 0 and out.startswith("usage: noko workflow serve --runtime N"), f"{pre}: the runtime route changed")

    # ------------------------------------------------------------ pure parity
    case = Case(suite)
    pure = case.file(PURE)
    ref = Case(suite)
    code, out, err = cli(binary, ["workflow", "run", "--store", ref.store, "--run-id", "1", ref.file(PURE)])
    check(code == 0, f"{pre}: reference run exit {code} {err!r}")
    want_code, want = status(binary, ref.store, "1")
    (code, body, data), _ = launch(binary, case, "1", pure)
    got = (data.get("data") or {}).get("launchWorkflow") or {}
    check(code == 200 and want_code == 0 and want is not None, f"{pre}: pure launch status {code} {body}")
    if want:
        check(got == {"sessionId": want["sessionId"], "revision": want["revision"], "waiting": False,
                      "cause": (want["terminal"] or {}).get("cause")}, f"{pre}: pure reply differs from the CLI: {body}")
    code, saved = status(binary, case.store, "1")
    check(code == 0 and stable(saved) == stable(want), f"{pre}: saved state differs from the CLI run: {saved} {want}")
    check(len(case.hosts()) == 1, f"{pre}: pure launch did not leave exactly one run")
    check(SENTINEL not in body and str(case.store) not in body and str(pure) not in body, f"{pre}: the reply leaked detail")

    # ------------------------------------------------------------ granted local agent
    case = Case(suite)
    agent = case.file(AGENT)
    ref = Case(suite)
    code, out, err = cli(binary, ["workflow", "run", "--store", ref.store, "--run-id", "1", *ref.grant(), ref.file(AGENT)])
    check(code == 0, f"{pre}: agent reference exit {code} {err!r}")
    want_code, want = status(binary, ref.store, "1")
    (code, body, data), _ = launch(binary, case, "1", agent, *case.grant())
    got = (data.get("data") or {}).get("launchWorkflow") or {}
    check(code == 200 and want is not None and got.get("revision") == want["revision"]
          and got.get("cause") == (want["terminal"] or {}).get("cause") and got.get("waiting") is False,
          f"{pre}: granted agent reply differs from the CLI: {body}")

    # ------------------------------------------------------------ refusals before an endpoint
    case = Case(suite)
    agent, pure = case.file(AGENT, "a.json"), case.file(PURE, "p.json")
    before = tree(case.store)
    refusals = {
        "denied agent": launch_args("1", case.store, agent),
        "unused grant": launch_args("1", case.store, pure, *case.grant()),
        "missing source": launch_args("1", case.store, case.src / "absent.json"),
    }
    for label, argv in refusals.items():
        check(refused_before_endpoint(binary, argv), f"{pre}: {label}: not a preflight refusal")
        check(tree(case.store) == before, f"{pre}: {label}: the store changed")
    loose = case.file(PURE, "loose.json")
    loose.chmod(0o644)
    check(refused_before_endpoint(binary, launch_args("1", case.store, loose)),
          f"{pre}: a group-readable source was accepted")
    code, out, err = cli(binary, ["workflow", "run", "--store", case.store, "--run-id", "5", pure])
    before = tree(case.store)
    check(refused_before_endpoint(binary, launch_args("5", case.store, pure)), f"{pre}: an existing entry was accepted")
    check(tree(case.store) == before, f"{pre}: an existing entry changed")

    # ------------------------------------------------------------ requests that must not create
    def reject(label, body, expect_code=200, exits=(0,), **kw):
        case = Case(suite)
        pure = case.file(PURE)
        before = tree(case.store)
        (code, text, data), _ = launch(binary, case, "1", pure, send=lambda h: h.post(body, **kw), exits=exits)
        check(code == expect_code and (expect_code != 200 or resolver_failure(data) or data.get("data") is None),
              f"{pre}: {label}: {code} {text}")
        check(tree(case.store) == before and case.hosts() == [], f"{pre}: {label}: a run or entry was created")
        check(SENTINEL not in text and str(case.store) not in text, f"{pre}: {label}: leaked detail")

    reject("wrong id", mutation("2"))
    reject("stale id", mutation("0001"))
    reject("sentinel alone", json.dumps({"query": "{ launchUnavailable }"}))
    reject("sentinel in mutation", json.dumps({"query": 'mutation { launchWorkflow(runId: "1") { sessionId } launchUnavailable }'}))
    reject("sentinel by alias", json.dumps({"query": "{ a: launchUnavailable }"}))
    reject("sentinel by fragment", json.dumps({"query": "query { ...F } fragment F on Query { launchUnavailable }"}))
    reject("extra argument", json.dumps({"query": 'mutation { launchWorkflow(runId: "1", path: "/x") { sessionId } }'}))
    reject("alias", json.dumps({"query": 'mutation { a: launchWorkflow(runId: "1") { sessionId } }'}))
    reject("malformed json", b"{not json", expect_code=400, exits=(0, 1))
    reject("no bearer", mutation("1"), expect_code=401, exits=(0, 1), auth=False)
    reject("wrong bearer", mutation("1"), expect_code=401, exits=(0, 1), token="0" * 64)
    reject("origin header", mutation("1"), expect_code=401, exits=(0, 1), headers=("Origin: http://example.invalid",))
    reject("duplicate authorization", mutation("1"), expect_code=401, exits=(0, 1),
           headers=("Authorization: Bearer " + "0" * 64,))
    reject("lowercase origin", mutation("1"), expect_code=401, exits=(0, 1), headers=("origin: null",))

    # ------------------------------------------------------------ grants that are not ready or drift
    case = Case(suite)
    agent = case.file(AGENT)
    before = tree(case.store)
    missing = ["--authorize-launch", "--claude", str(case.dir / "absent-claude"), "--workdir", str(case.wd),
               "--home", str(case.home)]
    check(refused_before_endpoint(binary, launch_args("1", case.store, agent, *missing)) and tree(case.store) == before,
          f"{pre}: an unready grant was accepted or changed the store")

    case = Case(suite)
    agent = case.file(AGENT)

    def drift_then_post(host):
        case.claude.write_text(case.claude.read_text() + "\n# drift\n")
        return host.post(mutation("1"))

    (code, text, data), _ = launch(binary, case, "1", agent, *case.grant(), send=drift_then_post)
    check(code == 200 and resolver_failure(data), f"{pre}: a drifted executable was launched: {text}")
    check(case.hosts() == [], f"{pre}: a drifted executable left an entry")

    # ------------------------------------------------------------ source changed after the announcement
    case = Case(suite)
    pure = case.file(PURE)
    before = tree(case.store)

    def edit_then_post(host):
        pure.write_text(json.dumps(PURE) + " ")
        return host.post(mutation("1"))

    (code, text, data), _ = launch(binary, case, "1", pure, send=edit_then_post)
    check(code == 200 and resolver_failure(data), f"{pre}: a changed source was launched: {text}")
    check(tree(case.store) == before and case.hosts() == [], f"{pre}: a changed source left an entry")

    # ------------------------------------------------------------ races
    case = Case(suite)
    pure = case.file(PURE)

    def cli_first(host):
        code, out, err = cli(binary, ["workflow", "run", "--store", case.store, "--run-id", "1", pure])
        check(code == 0, f"{pre}: race: the CLI run failed: {code} {err!r}")
        return host.post(mutation("1"))

    (code, text, data), _ = launch(binary, case, "1", pure, send=cli_first)
    check(code == 200 and resolver_failure(data), f"{pre}: race: HTTP launched over a CLI run: {text}")
    check(len(case.hosts()) == 1, f"{pre}: race: more than one run recorded")

    case = Case(suite)
    pure = case.file(PURE)
    outcomes = contenders(binary, launch_args("1", case.store, pure), "1")
    check(one_launch_one_refusal(outcomes, "1") and len(case.hosts()) == 1,
          f"{pre}: two contenders did not produce exactly one run: {outcomes}")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("usage: check.py BINARY [BINARY ...]")
    suite = RUN
    try:
        for index, binary in enumerate(sys.argv[1:]):
            sub = suite / f"binary{index}"
            sub.mkdir()
            main(binary, sub)
            catalog_cases.run(sys.modules[__name__], sub, binary)
        catalog_cases.native_tests(sys.modules[__name__])
        catalog_cases.controls(sys.modules[__name__], sys.argv[1])
    finally:
        one_shot.close_all()
    for secret, text in LEAKS:
        check(secret not in text, "a token appeared on a host stream")
    if FAILURES:
        print(f"\n{len(FAILURES)} of {CHECKED[0]} checks failed", flush=True)
        sys.exit(1)
    print(f"graphql launch acceptance ok: {CHECKED[0]} checks", flush=True)
