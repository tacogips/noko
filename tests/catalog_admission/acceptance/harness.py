"""A private catalog fixture driven through the real noko CLI and loopback server.

Every child is a foreground process with a timeout. Provider names resolve to
shims that record a launch, so a launch during registration, reads or a denied
run shows up as a nonempty launch log. Nothing leaves the host.
"""
import json
import os
import secrets
import subprocess
import sys
import tempfile
from contextlib import ExitStack
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "odin" / "catalog"))
import check_server  # noqa: E402  (the existing catalog server fixture)
from fixture_fds import fd_env, fixture_fds  # noqa: E402

PROVIDERS = ("codex", "claude", "agy", "antigravity", "gemini", "cursor-agent")
b64, lit, key, result_bytes = check_server.b64, check_server.lit, check_server.key, check_server.result_bytes


def scratch_root():
    """A fresh private run directory under the checkout-hashed build root."""
    done = subprocess.run([sys.executable, "-B", str(ROOT / "scripts" / "odin_paths.py")], cwd=ROOT,
                          capture_output=True, timeout=30, check=True)
    base = Path(done.stdout.decode().strip())
    run = Path(tempfile.mkdtemp(prefix="run.", dir=base))
    run.chmod(0o700)
    return run


def flags(params=(), deps=(), prefix=""):
    """CLI input flags. prefix is empty, left- or right- for compare."""
    out = []
    for name, value in params:
        out += [f"--{prefix}param", f"{name}={value}"]
    for dep in deps:
        out += [f"--{prefix}allow-dependency", dep]
    return out


def pairs(params):
    return "[" + ",".join("{name: %s, value: %s}" % (lit(n), lit(v)) for n, v in params) + "]"


def ids(deps):
    return "[" + ",".join(lit(d) for d in deps) + "]"


def inline(params=None, deps=None, prefix=""):
    """GraphQL inline argument text for the given inputs. None omits the field."""
    text = ""
    if params is not None:
        text += f", {prefix + 'Params' if prefix else 'params'}: {pairs(params)}"
    if deps is not None:
        text += f", {prefix + 'Dependencies' if prefix else 'dependencies'}: {ids(deps)}"
    return text


def read_query(field, extra="", **args):
    text = ", ".join(f"{name}: {lit(value)}" for name, value in args.items())
    return f"{{ {field}({text}{extra}) {{ bytes }} }}"


def write_query(field, extra="", **args):
    return "mutation " + read_query(field, extra, **args)


class Fixture:
    def __init__(self, binary, job):
        self.binary, self.job, self.counter = binary, job, 0
        self.stack = ExitStack()
        job.chmod(0o700)
        for name in ("config", "store", "project", "cwd", "home", "logs", "shims", "tmp"):
            (job / name).mkdir(mode=0o700)
        self.fds = self.stack.enter_context(fixture_fds(job))
        self.launch_log = job / "launches"
        self.launch_log.write_text("")
        for name in PROVIDERS:
            shim = job / "shims" / name
            shim.write_text(f"#!/bin/sh\necho {name} >> '{self.launch_log}'\nexit 97\n")
            shim.chmod(0o700)
        self.env = {"PATH": f"{job / 'shims'}:/usr/bin:/bin", "HOME": str(job / "home"), "TMPDIR": str(job / "tmp"),
                    "TMP": str(job / "tmp"), "TEMP": str(job / "tmp"), "XDG_CONFIG_HOME": str(job / "home" / ".config")}
        fd_env(self.env, self.fds)
        self.token = secrets.token_hex(32)
        self.secrets = [self.token.encode()]
        self.project, self.store, self.cwd = job / "project", job / "store", job / "cwd"

    def close(self):
        self.stack.close()

    # ---- bookkeeping -------------------------------------------------------
    def next_key(self):
        self.counter += 1
        return key(self.counter)

    def state(self):
        return check_server.database_state(self.store)

    def launches(self):
        return len(self.launch_log.read_text().split())

    def no_launch(self, where):
        assert self.launches() == 0, ("a provider was started", where)

    def secret(self, *values):
        self.secrets += [v.encode() if isinstance(v, str) else v for v in values]

    def clean(self, data, where):
        for secret in self.secrets:
            assert secret not in data, ("output carries supplied data", where, len(secret))

    def write(self, name, data):
        path = self.project / name
        path.write_bytes(data)
        path.chmod(0o600)
        return name

    # ---- CLI ---------------------------------------------------------------
    def run(self, *args, timeout=60):
        argv = [self.binary, "workflow", *args]
        return subprocess.run(argv, cwd=self.cwd, env=self.env, pass_fds=self.fds, capture_output=True, timeout=timeout)

    def cli(self, *args, timeout=60):
        done = self.run("catalog", *args, timeout=timeout)
        assert done.returncode == 0, (args[:1], done.returncode, len(done.stdout), done.stderr[:200])
        return done.stdout

    def json(self, *args):
        return json.loads(self.cli(*args))

    def refused(self, *args, code=None, same=True):
        """The CLI fails with no output, no catalog change, no launch and no echoed input."""
        before = self.state()
        done = self.run("catalog", *args)
        assert done.returncode != 0 and (code is None or done.returncode == code), (args[:1], done.returncode)
        assert done.stdout == b"", (args[:1], len(done.stdout))
        self.clean(done.stderr, args[:1])
        if same:
            assert self.state() == before, ("refusal changed the catalog", args[:1])
        self.no_launch(args[:1])
        return done

    def change(self, verb, *args, inputs=(), reason="accept", request=None):
        return self.json(verb, *args, *inputs, "--request", request or self.next_key(), "--reason", reason)

    def read_only(self, *args):
        """A read leaves the catalog exactly as it was."""
        before = self.state()
        out = self.cli(*args)
        assert self.state() == before, ("read changed the catalog", args[:1])
        return out

    # ---- server ------------------------------------------------------------
    def server(self, name, *serve_flags):
        return check_server.Server(self.binary, self.env, self.fds, self.cwd, self.job / "logs", name, serve_flags, self.token)

    def post(self, srv, query, variables=None, **kw):
        document = {"query": query}
        if variables is not None:
            document["variables"] = variables
        return srv.request(json.dumps(document).encode(), **kw)

    def ok(self, srv, query, field, variables=None):
        return result_bytes(self.post(srv, query, variables), field)

    def denied(self, srv, query, variables=None, same=True):
        """A typed failure with no data, no catalog change and no echoed input."""
        before = self.state()
        status, body = self.post(srv, query, variables)
        check_server.denied((status, body))
        document = json.loads(body) if status == 200 else {}
        assert not any((document.get("data") or {}).values()), body[:200]
        self.clean(body, query[:40])
        if same:
            assert self.state() == before, ("refusal changed the catalog", query[:60])
        self.no_launch(query[:40])
