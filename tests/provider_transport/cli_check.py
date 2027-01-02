#!/usr/bin/env python3
"""CLI refusal check of the public HTTP routes, offline.

usage: cli_check.py --binary NOKO --work DIR [--binary NOKO ...]

Runs the real compiled `noko ai run` offline and asserts that public HTTP
routes end before any connection:

* help documents the HTTP route and the older routes,
* each of the five public destinations with a valid binding gets a key pipe
  whose write end is closed without any byte, and ends with exit 2, empty
  stdout and no dial. A key is never written for a valid public row, because
  the installed transport would open the network with it,
* every grant mismatch and malformed public endpoint is refused with exit 2
  before the credential pipe is read, with empty stdout,
* the existing explicit --test-loopback regressions of tests/http_turns/check.py
  still pass unchanged (that file is imported, never edited).

Credentials are a synthetic token on a private pipe. Nothing here uses a real
provider, a real credential, DNS, the public network, a user workspace or HOME.
The check proves refusals only. It does not exercise the public dialer, TLS,
DNS or any provider, and says nothing about live compatibility
(tests/http_models covers the transport over loopback).
Missing binaries, a work directory outside .raven, or any failed assertion
fails the check. Nothing is skipped.
"""
import argparse
import importlib.util
import os
import subprocess
import sys
from pathlib import Path

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[2]
EXISTING_GATE = ROOT / "tests" / "http_turns" / "check.py"
POLICY = ROOT / "odin" / "httpturns" / "policy.odin"

SYNTHETIC_CREDENTIAL = b"synthetic-not-a-credential-0123456789"
MODEL = "m-1"
TIMEOUT_SECONDS = 30
EXIT_USAGE = 2
MAX_STDERR_BYTES = 4096
MIN_CREDENTIAL_FD = 3

# provider -> exact approved public base (design table, odin/httpturns policy).
PUBLIC_BASES = {
    "openai": "https://api.openai.com/v1",
    "anthropic": "https://api.anthropic.com/v1",
    "gemini": "https://generativelanguage.googleapis.com/v1beta",
    "openrouter": "https://openrouter.ai/api/v1",
    "cursor-api": "https://api.cursor.com/v0",
}
EXPECTED_ROWS = 5
OLD_ROUTE_HELP = ("--claude PATH", "--codex PATH", "--protocol PROFILE")

FAILURES = []


def fail(message):
    FAILURES.append(message)
    print("FAIL:", message, file=sys.stderr, flush=True)


def expect(cond, message):
    if not cond:
        fail(message)
    return cond


def prepare_work(raw):
    """A new or existing directory strictly inside the checkout's .raven."""
    raven = (ROOT / ".raven").resolve()
    work = Path(raw).resolve()
    if work == raven or raven not in work.parents:
        raise SystemExit(f"--work must be a subdirectory of {raven}, got {work}")
    work.mkdir(parents=True, exist_ok=True)
    for name in ("home", "tmp", "cwd"):
        (work / name).mkdir(exist_ok=True)
    return work


def scratch_env(work):
    """Only a scratch HOME and temp dirs. No user config, credentials or PATH tools."""
    tmp = str(work / "tmp")
    return {"HOME": str(work / "home"), "TMPDIR": tmp, "TMP": tmp, "TEMP": tmp, "PATH": "/usr/bin:/bin"}


def run_noko(binary, args, env, cwd, pass_fds=()):
    return subprocess.run(
        [str(binary)] + args,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=TIMEOUT_SECONDS,
        env=env,
        cwd=cwd,
        pass_fds=pass_fds,
    )


def http_args(provider, *, grant_provider=None, model=MODEL, grant_model=None, endpoint=None, grant_endpoint=None, fd):
    endpoint = PUBLIC_BASES[provider] if endpoint is None else endpoint
    return [
        "ai", "run", "--authorize-launch", "--http", provider,
        "--grant-provider", grant_provider or provider,
        "--model", model, "--grant-model", grant_model or model,
        "--endpoint", endpoint, "--grant-endpoint", endpoint if grant_endpoint is None else grant_endpoint,
        "--credential-fd", str(fd), "--", "synthetic prompt",
    ]


def refused(binary, env, cwd, tag, args_for_fd, want_exit):
    """Runs one refusal with a fresh credential pipe and checks nothing consumed it."""
    rd, wr = os.pipe()
    try:
        if rd < MIN_CREDENTIAL_FD:
            raise SystemExit("credential pipe descriptor below the host minimum")
        os.write(wr, SYNTHETIC_CREDENTIAL)
        os.close(wr)
        wr = -1
        os.set_inheritable(rd, True)
        done = run_noko(binary, args_for_fd(rd), env, cwd, pass_fds=(rd,))
        left = os.read(rd, len(SYNTHETIC_CREDENTIAL) + 1)
    finally:
        os.close(rd)
        if wr >= 0:
            os.close(wr)
    expect(done.returncode == want_exit, f"{tag}: exit {done.returncode}, want {want_exit}, stderr {done.stderr[-200:]!r}")
    expect(done.stdout == b"", f"{tag}: stdout {done.stdout!r}")
    expect(left == SYNTHETIC_CREDENTIAL, f"{tag}: credential pipe was consumed before the refusal ({left!r})")
    expect(len(done.stderr) <= MAX_STDERR_BYTES, f"{tag}: stderr unbounded ({len(done.stderr)} bytes)")
    expect(SYNTHETIC_CREDENTIAL not in done.stderr, f"{tag}: credential echoed")
    return done


def empty_key(binary, env, cwd, tag, args_for_fd):
    """A valid public row with a key pipe that closes without one byte."""
    rd, wr = os.pipe()
    try:
        os.close(wr)
        os.set_inheritable(rd, True)
        done = run_noko(binary, args_for_fd(rd), env, cwd, pass_fds=(rd,))
    finally:
        os.close(rd)
    expect(done.returncode == EXIT_USAGE, f"{tag}: exit {done.returncode}, want {EXIT_USAGE}, stderr {done.stderr[-200:]!r}")
    expect(done.stdout == b"", f"{tag}: stdout {done.stdout!r}")
    expect(len(done.stderr) <= MAX_STDERR_BYTES, f"{tag}: stderr unbounded ({len(done.stderr)} bytes)")
    expect(b"noko http status" not in done.stderr or b"sends=0 dials=0 writes=0 " in done.stderr, f"{tag}: a turn was sent")


def help_cases(binary, label, env, cwd):
    done = run_noko(binary, ["ai", "run", "--help"], env, cwd)
    text = done.stdout.decode(errors="replace")
    expect(done.returncode == 0, f"{label} help: exit {done.returncode}")
    expect("--http PROVIDER" in text and "--credential-fd FD" in text, f"{label} help lacks the HTTP route")
    for old in OLD_ROUTE_HELP:
        expect(old in text, f"{label} help lost {old}")


def public_cases(binary, label, env, cwd):
    expect(len(PUBLIC_BASES) == EXPECTED_ROWS, "provider table is not the five reviewed rows")
    policy = POLICY.read_text()
    expect("PUBLIC_TRANSPORT_READY :: false" in policy, "PUBLIC_TRANSPORT_READY must stay false for this check")
    for provider, base in PUBLIC_BASES.items():
        expect(f'"{base}"' in policy, f"{provider}: public base {base} not in policy.odin")

    # Valid public binding for every row, without a key: nothing can be sent.
    for provider in PUBLIC_BASES:
        empty_key(binary, env, cwd, f"{label} {provider} valid public", lambda fd, p=provider: http_args(p, fd=fd))

    # Grant mismatches and malformed public endpoints: usage refusal, nothing consumed.
    for provider, base in PUBLIC_BASES.items():
        other = next(p for p in PUBLIC_BASES if p != provider)
        scheme, rest = base.split("://", 1)
        host, path = rest.split("/", 1)
        cases = {
            "grant provider": dict(grant_provider=other),
            "grant model": dict(grant_model="other-model"),
            "grant endpoint": dict(grant_endpoint=PUBLIC_BASES[other]),
            "cross-row endpoint": dict(endpoint=PUBLIC_BASES[other]),
            "explicit 443": dict(endpoint=f"{scheme}://{host}:443/{path}"),
            "alternate 8443": dict(endpoint=f"{scheme}://{host}:8443/{path}"),
            "uppercase host": dict(endpoint=f"{scheme}://{host.upper()}/{path}"),
            "trailing dot": dict(endpoint=f"{scheme}://{host}./{path}"),
            "userinfo": dict(endpoint=f"{scheme}://user@{host}/{path}"),
            "empty userinfo": dict(endpoint=f"{scheme}://@{host}/{path}"),
            "extra query": dict(endpoint=base + "?x=1"),
            "plaintext": dict(endpoint=f"http://{host}/{path}"),
            "trailing slash": dict(endpoint=base + "/"),
            "encoded nul": dict(endpoint=base + "%00"),
            "metadata address": dict(endpoint=f"{scheme}://169.254.169.254/{path}"),
            "mapped loopback": dict(endpoint=f"{scheme}://[::ffff:127.0.0.1]/{path}"),
        }
        for name, change in cases.items():
            change = dict(change)
            if "endpoint" in change:
                change["grant_endpoint"] = change["endpoint"]
            # a mismatched or malformed binding is never the policy block
            refused(binary, env, cwd, f"{label} {provider} {name}",
                    lambda fd, p=provider, c=change: http_args(p, fd=fd, **c), EXIT_USAGE)

    # An HTTP route without exactly one credential source is a usage refusal.
    for tag, extra in (("no credential source", []), ("both sources", ["--credential-fd", "3", "--test-loopback"])):
        args = ["ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai",
                "--model", MODEL, "--grant-model", MODEL, "--endpoint", PUBLIC_BASES["openai"],
                "--grant-endpoint", PUBLIC_BASES["openai"]] + extra + ["--", "x"]
        done = run_noko(binary, args, env, cwd)
        expect(done.returncode == EXIT_USAGE and done.stdout == b"", f"{label} {tag}: exit {done.returncode}")


def load_existing_gate():
    """The unchanged loopback gate, imported read-only. Its sources must keep the pinned cases."""
    text = EXISTING_GATE.read_text()
    for marker in ("def success_cases", "def refusal_cases", "def help_cases", "def tool_cases", "--test-loopback",
                   "redirect", "revoke", "denied endpoints are never contacted"):
        if marker not in text:
            raise SystemExit(f"existing HTTP turn gate no longer contains {marker!r}; the pinned regressions moved")
    spec = importlib.util.spec_from_file_location("noko_http_turns_check", EXISTING_GATE)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def loopback_regressions(gate, binary):
    """Existing explicit local offline regressions, run with the scratch HOME in os.environ."""
    label = Path(binary).parent.name + "/loopback"
    before = len(gate.FAILURES)
    gate.help_cases(binary, label)
    gate.success_cases(binary, label)
    gate.tool_cases(binary, label)
    gate.refusal_cases(binary, label)
    for message in gate.FAILURES[before:]:
        fail(f"existing loopback regression: {message}")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--binary", action="append", required=True, help="compiled noko binary (repeatable)")
    parser.add_argument("--work", required=True, help="private owned subdirectory of .raven")
    opts = parser.parse_args()

    binaries = [Path(b).resolve() for b in opts.binary]
    for b in binaries:
        if not (b.is_file() and os.access(b, os.X_OK)):
            raise SystemExit(f"missing or non-executable noko binary: {b}")
    work = prepare_work(opts.work)
    env = scratch_env(work)
    cwd = str(work / "cwd")
    gate = load_existing_gate()

    saved = dict(os.environ)
    os.environ.clear()
    os.environ.update(env)
    try:
        for binary in binaries:
            label = binary.parent.name
            help_cases(binary, label, env, cwd)
            public_cases(binary, label, env, cwd)
            loopback_regressions(gate, binary)
    finally:
        os.environ.clear()
        os.environ.update(saved)

    if FAILURES:
        raise SystemExit(f"{len(FAILURES)} provider transport CLI checks failed")
    print(f"provider transport CLI refusal checks passed for {len(binaries)} builds")


if __name__ == "__main__":
    main()
