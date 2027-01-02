"""Exact offline checks of `noko service discover` on built noko binaries.

Usage: check.py NOKO_BINARY [NOKO_BINARY ...]

The expectation is authored here, apart from odin/servicemanifest. Every binary
runs in an empty private working directory. The checks require identical output
across binaries, exact ordered rows, exact argv refusal codes, no files written
and agreement of the advertised argument bounds with the real documentcli parser.
"""
import json
import os
import subprocess
import sys
import tempfile

FAILS = []


def check(cond, what):
    if not cond:
        FAILS.append(what)
        print(f"FAIL: {what}", file=sys.stderr)


COMMON = ["authorize-read", "directory", "file", "policy", "max-input-kib"]
EXPECT = [
    ("noko.document.convert", "convert_request", "markdown", COMMON + ["max-output-kib", "output"]),
    ("noko.document.detect", "detect_request", "classification", COMMON + ["output"]),
]


def run(exe, work, *argv):
    p = subprocess.run([exe, *argv], cwd=work, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
    return p.returncode, p.stdout.decode(), p.stderr.decode()


def discover(exe, work, *argv):
    rc, out, err = run(exe, work, "service", "discover", *argv)
    return rc, (json.loads(out) if rc == 0 else None), err


def main():
    exes = [os.path.abspath(p) for p in sys.argv[1:]]
    check(len(exes) >= 1, "at least one binary")
    outputs = {}
    for exe in exes:
        with tempfile.TemporaryDirectory() as work:
            os.chmod(work, 0o700)
            rc, doc, err = discover(exe, work, "--profile", "reader")
            check(rc == 0, f"{exe}: reader discovery exit {rc} {err}")
            if doc is None:
                continue
            rows = doc["rows"]
            check([r["id"] for r in rows] == [e[0] for e in EXPECT], f"{exe}: ordered ids")
            check(doc["scopes"] == ["discover", "read"], f"{exe}: effective scopes")
            check(len(doc["revision"]) == 64, f"{exe}: revision digest")
            for r, (rid, inp, outp, args) in zip(rows, EXPECT):
                check(r["version"] == 1 and r["kind"] == "connector" and r["origin"] == "builtin", f"{rid}: identity")
                check(r["requiredScopes"] == ["read"], f"{rid}: required scopes")
                check(r["input"] == inp and r["output"] == outp, f"{rid}: contract pair")
                check([a["name"] for a in r["arguments"]] == args, f"{rid}: argument names")
                check(len(r["originDigest"]) == 64 and len(r["digest"]) == 64, f"{rid}: digests")
                if sys.platform == "darwin":
                    check(r["availability"] == "executable" and r["reason"] == "", f"{rid}: availability")
                else:
                    check(r["reason"] == "unsupported_platform", f"{rid}: unsupported platform")
                byname = {a["name"]: a for a in r["arguments"]}
                check(byname["file"]["repeatable"] and byname["file"]["required"], f"{rid}: file repeatable")
                check(byname["authorize-read"]["type"] == "flag" and byname["authorize-read"]["required"], f"{rid}: grant flag")
                check(byname["policy"]["choices"] == ["stop", "continue"], f"{rid}: policy choices")
                check(byname["output"]["choices"] == ["json"], f"{rid}: output choices")

            # Discovery alone sees no read rows.
            rc, doc2, _ = discover(exe, work, "--profile", "inspect")
            check(rc == 0 and doc2["rows"] == [] and doc2["scopes"] == ["discover"], f"{exe}: inspect is empty")
            # Narrowing to discover hides the read rows. Widening is refused.
            rc, doc2, _ = discover(exe, work, "--profile", "reader", "--scope", "discover")
            check(rc == 0 and doc2["rows"] == [], f"{exe}: narrowed")
            rc, _, _ = discover(exe, work, "--profile", "inspect", "--scope", "read")
            check(rc == 1, f"{exe}: widening refused with 1, got {rc}")
            # Exact id and executable only.
            rc, doc2, _ = discover(exe, work, "--profile", "reader", "--id", "noko.document.detect")
            check(rc == 0 and [r["id"] for r in doc2["rows"]] == ["noko.document.detect"], f"{exe}: exact id")
            rc, _, _ = discover(exe, work, "--profile", "inspect", "--id", "noko.document.detect")
            check(rc == 1, f"{exe}: denied direct selection")
            rc, _, _ = discover(exe, work, "--profile", "reader", "--id", "noko.document.nope")
            check(rc == 1, f"{exe}: unknown id")
            rc, doc2, _ = discover(exe, work, "--profile", "reader", "--executable-only")
            want = 2 if sys.platform == "darwin" else 0
            check(rc == 0 and len(doc2["rows"]) == want, f"{exe}: executable only")

            # Malformed argv exits 2 before any catalog work and never reaches the agent router.
            bad = [
                [],
                ["list"],
                ["discover"],
                ["discover", "--profile", "admin"],
                ["discover", "--profile", "reader", "--profile", "reader"],
                ["discover", "--profile", "reader", "--scope", "write"],
                ["discover", "--profile", "reader", "--scope", "read", "--scope", "read"],
                ["discover", "--profile", "reader", "--id"],
                ["discover", "--profile", "reader", "--executable-only", "--executable-only"],
                ["discover", "--profile", "reader", "--root", "x"],
            ]
            for argv in bad:
                rc, out, _ = run(exe, work, "service", *argv)
                check(rc == 2 and out == "", f"{exe}: usage {argv} exit {rc}")

            # Output is stable across runs and success keeps stderr empty.
            first = run(exe, work, "service", "discover", "--profile", "reader")
            again = run(exe, work, "service", "discover", "--profile", "reader")
            check(first == again and first[2] == "", f"{exe}: repeated output identical, stderr empty")
            # Exact id combined with executable-only keeps the exact row.
            rc, doc2, _ = discover(exe, work, "--profile", "reader", "--id", "noko.document.convert", "--executable-only")
            want_ids = ["noko.document.convert"] if sys.platform == "darwin" else []
            check(rc == 0 and [r["id"] for r in doc2["rows"]] == want_ids, f"{exe}: id with executable-only")
            # Refusals print no rows on stdout.
            rc, out, _ = run(exe, work, "service", "discover", "--profile", "inspect", "--id", "noko.document.detect")
            check(rc == 1 and out == "", f"{exe}: refusal prints nothing on stdout")

            # Reading writes nothing.
            check(os.listdir(work) == [], f"{exe}: working directory untouched")

            # Advertised bounds agree with the real document parser. At the bound the
            # parser accepts and the host fails later. One over, the parser refuses.
            target = os.path.join(work, "absent")
            for r in rows:
                verb = r["id"].rsplit(".", 1)[1]
                byname = {a["name"]: a for a in r["arguments"]}
                for opt in ("max-input-kib", "max-output-kib"):
                    if opt not in byname:
                        continue
                    hi = byname[opt]["max"]
                    base = ["document", verb, "--authorize-read", "--directory", target, "--file", "a.txt"]
                    rc_in, _, _ = run(exe, work, *base, f"--{opt}", str(hi))
                    rc_out, _, _ = run(exe, work, *base, f"--{opt}", str(hi + 1))
                    check(rc_in != rc_out, f"{verb} {opt}: bound {hi} accepted and {hi + 1} refused differently")
                    rc_zero, _, _ = run(exe, work, *base, f"--{opt}", "0")
                    check(rc_zero == rc_out, f"{verb} {opt}: zero refused like overflow")
            outputs[exe] = rc, json.dumps(doc, sort_keys=True)
    if len(outputs) > 1:
        values = {v[1] for v in outputs.values()}
        check(len(values) == 1, "debug and speed binaries print identical rows")
    if FAILS:
        print(f"{len(FAILS)} service manifest check(s) failed", file=sys.stderr)
        return 1
    print("service manifest CLI checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
