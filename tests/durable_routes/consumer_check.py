#!/usr/bin/env python3
"""Run the external durable-route consumer in both build modes and probe the public boundary.

usage: consumer_check.py WORK_DIR CONSUMER_BINARY [CONSUMER_BINARY ...]   (from the repository root)

Every binary must print the same lines. Probe programs outside the packages then
compile against the public API, and each private helper must be rejected by the
compiler. All files live under WORK_DIR.
"""
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXPECTED = [
    "pi-rpc true true Pi_Rpc false true openai/model-one true",
    "cursor-acp true true Cursor_Acp false true model-one true",
    "kiro-acp true true Kiro_Acp false true model-one true",
    "opencode-acp true true OpenCode_Acp false true model-one true",
    "muse-acp true true Muse_Acp false true model-one true",
    # A fixed profile takes a supplied model and has none of its own.
    "Claude false true false",
    "Codex false true false",
    "Agy false true false",
    "manifest true true true true true NOKOPRF2",
    "authorizes true",
    "other default false",
    "other model false",
    "other executable false",
    "short set false",
    "tampered magic false",
    "tampered digest false",
    "start true",
    "reuse false",
    "no grant false",
    "parse Ok true 1 model-one",
    "parse no model Usage",
]
PUBLIC = ["profile_fingerprint", "profile_adapter_route", "profile_model_resolve", "consume_start"]
PRIVATE = ["route_paths_ok", "store_separate_ok", "paths_overlap", "hash_executable", "grant_for", "frame",
           "dir_owned_ok", "canonical_path_ok"]
FAILURES = []


def need(cond, what):
    if not cond:
        FAILURES.append(what)
        print("FAIL:", what, file=sys.stderr, flush=True)


def probe(work, name, body):
    d = work / f"probe-{name}"
    d.mkdir()
    (d / "main.odin").write_text(
        'package main\nimport runhost "noko:odin/runhost"\n\nmain :: proc() {\n' + body + "\n}\n", encoding="utf-8")
    done = subprocess.run(["odin", "check", str(d), "-collection:noko=" + str(ROOT), "-no-entry-point"],
                          cwd=ROOT, capture_output=True, text=True, timeout=300)
    (work / f"probe-{name}.log").write_text(done.stdout + done.stderr + f"\nexit status: {done.returncode}\n")
    return done.returncode, done.stdout + done.stderr


def main():
    work = Path(sys.argv[1]).resolve()
    work.mkdir(parents=True, exist_ok=True)
    seen = []
    for binary in sys.argv[2:]:
        done = subprocess.run([binary], capture_output=True, text=True, timeout=60, env={})
        lines = done.stdout.splitlines()
        need(done.returncode == 0, f"{binary}: exit {done.returncode} {done.stderr[-300:]!r}")
        head = lines[: len(EXPECTED)]
        need(head == EXPECTED, f"{binary}: output differs: {[(a, b) for a, b in zip(head, EXPECTED) if a != b]} {len(lines)}")
        need(len(lines) == len(EXPECTED) + 1 and lines[-1].startswith("parse no authority ") and not lines[-1].endswith(" Ok"),
             f"{binary}: a grant without authority must not parse: {lines[-1:]}")
        seen.append(lines)
    need(all(lines == seen[0] for lines in seen), "build modes print different lines")
    # The probe harness itself works: a public name compiles.
    for name in PUBLIC:
        code, text = probe(work, "public-" + name, f"\t_ = runhost.{name}")
        need(code == 0, f"public {name} must compile: {text[-300:]!r}")
    for name in PRIVATE:
        code, text = probe(work, "private-" + name, f"\t_ = runhost.{name}")
        need(code != 0 and name in text, f"private {name} must be rejected: exit {code} {text[-300:]!r}")
    if FAILURES:
        sys.exit(1)
    print(f"Durable route consumer passed ({len(sys.argv) - 2} builds, {len(PRIVATE)} private probes)")


main()
