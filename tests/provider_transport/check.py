"""Static boundary and presence check of the provider transport gate.

Checks import boundaries of the package, that no unchanged host imports it, and
that every artifact the gate runs exists. A missing artifact fails the gate, it
is never skipped. This is only the first step. gate/run.py runs the proofs,
replay, native tests, fixtures and CLI checks.
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "providertransport"
FORBIDDEN = ("httpturns", "adapter", "cliargs", "aicli", "cmd", "miko")

# Evidence the design requires. Each entry must exist before Gate A can pass.
REQUIRED = [
    "odin/providertransport/fd_darwin.odin",
    "odin/providertransport/resolve_darwin.odin",
    "odin/providertransport/tls_darwin.odin",
    "odin/providertransport/dialer.odin",
    "odin/providertransport/trace_adapter.odin",
    "tests/provider_transport/Session.lean",
    "tests/provider_transport/Session.qnt",
    "tests/provider_transport/replay.py",
    "tests/provider_transport/consumer/main.odin",
    "tests/provider_transport/cli_check.py",
    "tests/provider_transport/launch/check.py",
    "tests/provider_transport/launch/host/main.odin",
    "tests/provider_transport/loopback_tls/selfcheck.py",
    "tests/provider_transport/loopback_tls/check.py",
    "tests/provider_transport/gate/run.py",
    "tests/provider_transport/gate/public_probe/main.odin",
]


# Fixtures name synthetic segments only. A product identifier of a model ties a
# check to a vendor's catalog and fails it.
PRODUCT = re.compile(r"(?i)\b(?:gemini-\d|gemini-(?:pro|flash|ultra|nano)|gpt-\d|claude-(?:\d|opus|sonnet|haiku|fable)"
                     r"|o[134]-(?:mini|preview|pro)|llama-?\d|(?:mistral|mixtral)-\w|grok-\d|deepseek-\w|qwen-?\d)")
SCANNED = (".odin", ".json", ".md", ".py", ".qnt", ".lean")


def product_identifiers(text):
    return PRODUCT.findall(text)


def fixture_problems():
    """The scan of the package and its fixtures, after its own control."""
    bad = []
    for name in ("gemini-" + "2.5-pro", "gemini-" + "pro", "gpt-" + "5", "claude-" + "opus-1", "o3-" + "mini"):
        if not product_identifiers(f'model := "{name}"'):
            bad.append(f"fixture scan control: {name!r} was accepted")
    for clean in ("synthetic-segment-1", "generativelanguage.googleapis.com", "anthropic"):
        if product_identifiers(clean):
            bad.append(f"fixture scan control: {clean!r} was refused")
    for base in (PKG, ROOT / "tests" / "provider_transport"):
        for f in sorted(base.rglob("*")):
            if f.is_file() and f.suffix in SCANNED:
                found = product_identifiers(f.read_text())
                if found:
                    bad.append(f"{f.relative_to(ROOT)} names a model: {sorted(set(found))}")
    return bad


def fail(msg):
    print("provider-transport gate: " + msg)
    return 1


def main():
    problems = fixture_problems()
    imports = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
    for f in sorted(PKG.glob("*.odin")):
        for imp in imports.findall(f.read_text()):
            if imp.startswith("../") and imp.split("/")[1] in FORBIDDEN:
                problems.append(f"{f.name} imports forbidden {imp}")
            if "odin-http-client" in imp or imp.startswith(("core:", "base:", "vendor:")):
                continue
            if imp.startswith("../") and "vendor" not in imp:
                problems.append(f"{f.name} imports unexpected sibling {imp}")
    if not any("odin-http-client" in i for f in PKG.glob("*.odin") for i in imports.findall(f.read_text())):
        problems.append("package does not import the pinned HTTP client")
    for d in (ROOT / "odin").iterdir():
        # odin/publicturns is the one production package that imports the transport.
        if d.name in ("providertransport", "publicturns") or not d.is_dir():
            continue
        for f in d.rglob("*.odin"):
            if "providertransport" in f.read_text():
                problems.append(f"{f.relative_to(ROOT)} imports providertransport")
    cmd = ROOT / "odin" / "cmd"
    for f in cmd.rglob("*.odin") if cmd.is_dir() else []:
        if "providertransport" in f.read_text():
            problems.append(f"{f.relative_to(ROOT)} imports providertransport")
    ready = (ROOT / "odin/httpturns/policy.odin").read_text()
    if "PUBLIC_TRANSPORT_READY :: false" not in ready:
        problems.append("PUBLIC_TRANSPORT_READY must stay false")
    if problems:
        for p in problems:
            print("provider-transport boundary: " + p)
        return fail("boundary checks failed")
    print("provider-transport boundary checks passed")
    missing = [r for r in REQUIRED if not (ROOT / r).exists()]
    if missing:
        for m in missing:
            print("provider-transport missing evidence: " + m)
        return fail(f"Gate A open, {len(missing)} required artifacts missing")
    return 0


sys.exit(main())
