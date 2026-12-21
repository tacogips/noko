"""Check `noko workflow review-run --store` on the production binary alone.

Run from the repository root with one compiled binary and private scratch.

    python -B odin/planhost/tests/review_persist_cli.py BINARY [SCRATCH_DIR]

No provider, network or user file is used. The contract here names a relative
command, which the trusted verifier refuses, so every case stops at usage,
contract, plan, or the first retired Verify. The full route with a real verifier
is in review_persist_prod.py. The checks compare exact exit codes, bytes and the independent effect
log written by the synthetic child.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from review_persist_fixture import Case, plan  # noqa: E402

KEYS = {"accepted", "cause", "stop", "used", "revision", "runId", "content", "claim",
        "visits", "streak", "verified", "approved", "pending"}


def run(argv, timeout=60):
    p = subprocess.run([str(a) for a in argv], capture_output=True, timeout=timeout,
                       env={"PATH": "/usr/bin:/bin"})
    return p.returncode, p.stdout, p.stderr


def untouched(case):
    """No store entry, no child and no tree change after a rejected request."""
    assert not list(case.store.iterdir()), list(case.store.iterdir())
    assert case.effect_lines() == []
    assert (case.tree / "work.txt").read_text() == "revision 0\n"


def usage_cases(binary, root):
    case = Case(root, "usage")
    base = case.argv(binary, 7)
    suffix_at = base.index("--verify")
    prefix, suffix = base[:suffix_at], base[suffix_at:]
    store_pos = prefix.index("--store")
    contract_pos = prefix.index("--verifier-contract")
    bad = [
        prefix[:contract_pos] + suffix,
        prefix[:store_pos + 2] + prefix[contract_pos:] + prefix[store_pos + 2:contract_pos] + suffix,
        prefix + ["--resume", "--resume"] + suffix,
        prefix + ["--resume"] + suffix[:-1] + ["--max-steps", "3", suffix[-1]],
        prefix + ["--resume"] + suffix[:-1] + ["--deadline-ms", "30", suffix[-1]],
        prefix + ["--skip", "check"] + suffix,
        prefix + ["--model", "x"] + suffix,
        prefix + ["--claude", str(case.driver)] + suffix,
        prefix + ["--file", str(case.plan_file)] + suffix,
        prefix + ["--store", str(case.store)] + suffix,
        prefix + ["--verifier-contract", str(case.contract)] + suffix,
        prefix + suffix[:2] + suffix[4:],
        prefix + [str(case.plan_file)],
        prefix[:store_pos + 1] + ["relative/store"] + prefix[store_pos + 2:] + suffix,
        prefix[:store_pos + 3] + ["0"] + prefix[store_pos + 4:] + suffix,
        prefix[:store_pos + 3] + ["07"] + prefix[store_pos + 4:] + suffix,
    ]
    for argv in bad:
        code, out, err = run(argv)
        assert code == 2 and not out, (argv, code, out, err)
    untouched(case)
    # A store flag anywhere else keeps the legacy parse and its usage code.
    legacy = [str(binary), "workflow", "review-run"] + suffix[:-1] + ["--store", str(case.store), str(case.plan_file)]
    code, out, err = run(legacy)
    assert code == 2 and not out, (code, out, err)
    untouched(case)
    code, out, err = run([binary, "workflow", "review-run", "--help"])
    assert code == 0 and out.startswith(b"usage: noko workflow review-run --verify"), (code, out)
    return len(bad) + 2


def contract_cases(binary, root):
    case = Case(root, "contract")
    bodies = {
        "contract-no-command": "noko-review-contract-1\n",
        "contract-no-version": "noko-review-contract-2\ncmd 1:61\n",
        "contract-duplicate": "noko-review-contract-1\ncmd 1:61\ncmd 1:61\n",
        "contract-bad-hex": "noko-review-contract-1\ncmd 1:6G\n",
        "contract-unknown-line": "noko-review-contract-1\nrun 1:61\n",
        "contract-trailing": "noko-review-contract-1\ncmd 1:61",
        "contract-unreadable": "#" * 70000,
    }
    n = 0
    for cause, body in bodies.items():
        path = case.dir / ("contract-" + cause)
        path.write_text(body)
        code, out, err = run(case.argv(binary, 7, contract=path))
        assert code == 1 and not out and cause.encode() in err, (cause, code, out, err)
        n += 1
    link = case.dir / "contract-link"
    link.symlink_to(case.contract)
    for path in (link, case.dir / "contract-absent"):
        code, out, err = run(case.argv(binary, 7, contract=path))
        assert code == 1 and not out and b"contract-unreadable" in err, (path, code, out, err)
        n += 1
    untouched(case)
    # The contract is a new input. The closed plan whitelist stays closed.
    keyed = plan(60)
    keyed["verifierContract"] = "x"
    case.plan_file.write_text(json.dumps(keyed))
    code, out, err = run(case.argv(binary, 7))
    assert code == 1 and not out, (code, out, err)
    untouched(case)
    # Roles that the plan does not name are rejected before the store.
    case.plan_file.write_text(json.dumps(plan(60)))
    argv = case.argv(binary, 7)
    argv[argv.index("--verify") + 1] = "missing"
    code, out, err = run(argv)
    assert code == 1 and not out and b"invalid_plan" in err, (code, out, err)
    untouched(case)
    return n + 2


def legacy_refused(binary, case, run_id, before):
    """The ordinary resume and status verbs refuse a review run by name."""
    grant = ["--authorize-launch", "--claude", str(case.driver), "--workdir", str(case.work), "--home", str(case.home)]
    for verb, extra in (("resume", grant), ("resume", []), ("status", [])):
        code, out, err = run([binary, "workflow", verb, "--store", case.store, "--run-id", run_id] + extra)
        assert code != 0 and b"review_binding" in err, (verb, code, out, err)
        assert case.effect_lines() == before, (verb, case.effect_lines(), before)


def fail_closed(binary, root):
    # The relative contract command cannot attest anything, so Verify retires.
    case = Case(root, "closed", {"reviews": ["approved|src/a.txt|2|says approved"]})
    code, out, err = run(case.argv(binary, 9))
    report = json.loads(out)
    assert code == 1 and set(report) == KEYS and not report["accepted"], (code, out, err)
    assert report["runId"] == 9 and not report["approved"] and report["pending"] is None, report
    roles = case.roles()
    assert roles == [0], roles
    before = case.effect_lines()
    legacy_refused(binary, case, 9, before)
    # A terminal reopen is observational and never launches again.
    code2, out2, err2 = run(case.argv(binary, 9, resume=True))
    assert (code2, out2) == (code, out) and case.effect_lines() == before, (code2, out2, err2)
    # A second create under the same ID cannot reuse the journal.
    code3, out3, err3 = run(case.argv(binary, 9))
    assert code3 == 1 and case.effect_lines() == before, (code3, out3, err3)
    # An unknown run cannot be resumed into a new one.
    code4, out4, err4 = run(case.argv(binary, 10, resume=True))
    assert code4 == 1 and not out4 and case.effect_lines() == before, (code4, out4, err4)
    return 5


def cli_cases(binary, root):
    total = usage_cases(binary, root) + contract_cases(binary, root) + fail_closed(binary, root)
    return total


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions are required")
    binary = Path(sys.argv[1]).resolve(strict=True)
    if len(sys.argv) > 2:
        scratch = Path(sys.argv[2]).resolve(strict=True)
        print(f"review-persist cli: {cli_cases(binary, scratch)} cases on {binary.name}")
    else:
        Path(".raven").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=Path(".raven").resolve(), prefix="review-persist-cli.") as td:
            os.chmod(td, 0o700)
            print(f"review-persist cli: {cli_cases(binary, Path(td))} cases on {binary.name}")
