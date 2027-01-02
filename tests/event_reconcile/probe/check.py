#!/usr/bin/env python3
"""Targeted negative import probe of the public odin/eventstore API.

Run it through `.raven/raven builds run -- python -B tests/event_reconcile/probe/check.py`
so RAVEN_RUN_DIR names private scratch. Every probe is a tiny synthetic package
under the run directory, compiled with `odin check` in the foreground.

* One probe imports every public name of the version 2 ledger and must compile.
* One probe per private helper of the new files, and of the earlier ones, must
  fail with exit 1 AND name the helper in the compiler output. A different
  compile error, a crash or a missing compiler never counts as a refusal.
* The same pairs run against odin/eventstore/policy: its public decisions
  compile from outside and its private helpers stay refused.
* A scan keeps the new probe list in step with the private procedures declared
  in the store sources, so a new private helper cannot go unprobed.

Standard library only. No network, no account, no user data.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
PKG = ROOT / "odin" / "eventstore"
POLICY = PKG / "policy"
if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)

TMP = Path(tempfile.mkdtemp(prefix="reconcile-probe.", dir=os.environ["RAVEN_RUN_DIR"])).resolve()
os.chmod(TMP, 0o700)
CHILD_ENV = dict(os.environ, TMPDIR=str(TMP), TMP=str(TMP), TEMP=str(TMP))
FAILURES = []
COUNTER = [0]

PUBLIC_STORE = ["receive", "replay", "deliver", "ack", "store_init", "store_init_bound", "deliver_bound", "ack_bound",
                "reconcile", "parse_binding", "parse_action", "parse_cursor", "snapshot_destroy"]
PRIVATE_STORE = ["sql_open", "open_handle", "Handle", "derive_token", "cancel_flag", "fault", "publish", "ALLOWED_ENTRIES",
                 "snapshot_build", "reconcile_bound", "issue_bound", "confirm_bound", "load_bound_row", "fill_bound",
                 "receive_bound", "bound_frame", "open_bound_sink", "init_schema_bound", "bound_request_ok",
                 "sql_validate_bound", "derive_store_id", "verify_sink", "issue_and_publish", "confirm", "root_bound",
                 "open_handle_inner", "init_schema", "load_row", "check_authority", "fill_keep", "retire_journal"]
PUBLIC_POLICY = ["receive_decide", "deliver_decide", "ack_decide", "reconcile_decide", "bound_receive_decide",
                 "bound_gate", "zero_effects", "parse_binding", "bindings_valid", "next_cursor"]
PRIVATE_POLICY = ["read_line", "field", "put", "put_dec"]


def check(label, source, expect_ok, must_name=None, package_dir=None):
    COUNTER[0] += 1
    d = TMP / f"{COUNTER[0]:03d}-{label}"
    d.mkdir(mode=0o700)
    (d / "main.odin").write_text(source.replace("@PKG@", os.path.relpath(package_dir, d)))
    cmd = ["odin", "check", str(d), "-vet", "-no-entry-point"]
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=600, env=CHILD_ENV)
        code, out = p.returncode, p.stdout.decode("utf-8", "replace")
    except (OSError, subprocess.TimeoutExpired) as exc:
        code, out = -9, str(exc)
    if expect_ok:
        ok = code == 0
    else:
        ok = code == 1 and must_name in out
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code}", flush=True)
    if not ok:
        FAILURES.append(f"{label}: exit {code}\n{out[:600]}")


def probe(package_dir, alias, public, private, tag):
    head = f'package main\nimport {alias} "@PKG@"\n'
    body = "main :: proc() {\n" + "".join(f"\t_ = {alias}.{n}\n" for n in public) + "}\n"
    check(f"{tag}-public", head + body, True, package_dir=package_dir)
    for name in private:
        check(f"{tag}-private-{name}", head + f"main :: proc() {{\n\t_ = {alias}.{name}\n}}\n", False,
              must_name=f"'{name}' is not exported by '{alias}'",
              package_dir=package_dir)


# The scan: every private procedure of the store sources is probed.
IMPORT_PRIVATE = re.compile(r"@\(private\)\s*\n([A-Za-z_0-9]+) ::", re.M)
declared = set()
for source in sorted(PKG.glob("*.odin")):
    if source.name.endswith("_test.odin"):
        continue
    declared.update(IMPORT_PRIVATE.findall(source.read_text()))
needed = {n for n in declared if n.startswith(("reconcile_", "issue_", "confirm_", "load_bound", "fill_", "receive_",
                                             "bound_", "open_bound", "init_schema_bound", "sql_validate_bound"))}
for name in sorted(needed - set(PRIVATE_STORE)):
    FAILURES.append(f"private helper {name} is not probed")

probe(PKG, "es", PUBLIC_STORE, PRIVATE_STORE, "store")
probe(POLICY, "pol", PUBLIC_POLICY, PRIVATE_POLICY, "policy")

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("event reconcile negative probes ok")
