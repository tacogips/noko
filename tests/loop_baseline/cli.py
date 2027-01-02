"""Real `noko loop` processes over committed review runs of the production writer.

Runs are made offline by `workflow review-run --store` with the synthetic
controller of odin/planhost/tests. Every child gets an isolated HOME and XDG
directories below the caller's private directory.
"""
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "odin/planhost/tests"))
from review_persist_fixture import plan  # noqa: E402
from review_persist_prod import FINDING, Prod  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

DB = "loop-baseline.sqlite"
PLAN_LIMIT = 60
# Literal of the plan's origin node. It is part of the stored definition source.
ORIGIN_TEXT = "seed"
OTHER_ORIGIN_TEXT = "other-seed"
# The stored tuple of the FINDING reply line as id, severity, filePath, message.
APPROVED = ("approved", "high", "src/a.txt", "rejection-text-says-approved")
NOTE = 'keep "this"\n\tso \\ é'


class Fixture:
    def __init__(self, noko, work):
        self.noko = noko
        self.case = Prod(work, "case")
        self.store = self.case.store
        self.db = self.store / DB
        self.revision = {}
        home = work / "home"
        home.mkdir()
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "XDG_CONFIG_HOME": str(home),
                    "XDG_DATA_HOME": str(home), "XDG_STATE_HOME": str(home)}
        self.outputs = []

    def review(self, run_id, reviews, *, tail="exit 0", origin=ORIGIN_TEXT, accepted=True, stop="none"):
        """One production review run whose report must show exactly this outcome."""
        case = self.case
        case.script({"reviews": reviews})
        case.write_check(tail)
        definition = plan(PLAN_LIMIT)
        definition["nodes"][0]["text"] = origin
        case.plan_file.write_text(json.dumps(definition))
        env = {"PATH": "/usr/bin:/bin", "HOME": str(case.home)}
        done = subprocess.run([str(a) for a in case.argv(self.noko, run_id)], env=env, capture_output=True, timeout=90)
        report = json.loads(done.stdout)
        assert report["runId"] == run_id, report
        assert report["pending"] is None and report["stop"] == stop, report
        assert report["accepted"] is accepted and (report["cause"] == "succeeded") is accepted, report
        assert done.returncode == (0 if accepted else 1) and done.stderr == b"", (done.returncode, done.stderr, report)
        if tail != "exit 0":
            assert not report["verified"] and not report["approved"], report
        self.revision[run_id] = report["revision"]
        return report

    def definition(self, run_id):
        return hashlib.sha256((self.store / ("h-%016x" % run_id) / "source").read_bytes()).hexdigest()

    def argv(self, words, grants=(), definition=None, root=None):
        argv = [str(self.noko), "loop", *words, "--root", str(root or self.store),
                "--definition", definition or self.definition(701)]
        for grant in grants:
            run_id, revision = grant if isinstance(grant, tuple) else (grant, self.revision[grant])
            argv += ["--grant", f"{run_id}@{revision}"]
        return argv

    def raw(self, argv):
        done = subprocess.run(argv, env=self.env, capture_output=True, timeout=60)
        return done.returncode, done.stdout, done.stderr

    def expect(self, words, grants=(), *, code=0, out=b"", err=None, **scope):
        got = self.raw(self.argv(words, grants, **scope))
        assert got[0] == code and got[1] == out, (words, grants, got)
        if code in (0, 3):
            assert got[2] == b"", (words, got)
        else:
            assert got[2].startswith(b"noko loop: error: "), (words, got)
        if err is not None:
            assert err.encode() in got[2], (words, err, got)
        self.outputs.append(got)

    def evidence(self):
        """Every run file and its bytes. The baseline files are separate."""
        files = {}
        for folder, _, names in os.walk(self.store):
            for name in names:
                if not name.startswith(DB):
                    path = Path(folder) / name
                    files[str(path.relative_to(self.store))] = path.read_bytes()
        return files

    def rows(self):
        con = sqlite3.connect(f"{self.db.as_uri()}?mode=ro", uri=True)
        try:
            return con.execute("SELECT definition,generation,present,payload,digest FROM baselines ORDER BY definition").fetchall()
        finally:
            con.close()

    def sql(self, statement):
        con = sqlite3.connect(self.db, isolation_level=None)
        try:
            con.execute(statement)
        finally:
            con.close()


def shown(session, note):
    return (json.dumps({"note": note, "session": str(session)}, separators=(",", ":"), ensure_ascii=False) + "\n").encode()


def compared(baseline, count, regressed, session):
    value = {"baseline": str(baseline), "compared": count, "regressed": regressed, "session": str(session)}
    return (json.dumps(value, separators=(",", ":")) + "\n").encode()


def grammar(f):
    base = [str(f.noko), "loop"]
    scope = ["--root", str(f.store), "--definition", "0" * 64]
    bad = [
        ["baseline", "set", "--session", "701"],
        ["baseline", "bogus"],
        ["baseline", "show", "--force", *scope],
        ["baseline", "show", "--note", "x", *scope],
        ["baseline", "set", "--session", "701", "--force=true", *scope],
        ["baseline", "set", "--session", "701", "--force", "--force", *scope],
        ["baseline", "set", "--session", "701", "--note=", *scope],
        ["baseline", "set", "--session", "701", "--note", *scope],
        ["baseline", "set", "--session=", *scope],
        ["baseline", "set", "--session", "", *scope],
        ["baseline", "show", *scope, "--root", str(f.store)],
        ["baseline", "show", *scope, "--grant", "07@1"],
        ["baseline", "show", *scope, "--grant", "7@0"],
        ["baseline", "show", *scope, "--grant", "7@4097"],
        ["baseline", "show", "--root", "relative", "--definition", "0" * 64],
        ["baseline", "show", "--root", str(f.store), "--definition", "A" * 64],
        ["findings", "abc", *scope],
        ["regress", "701", *scope],
        ["baseline", "show", *scope, "--grant"],
        ["baseline", "show", *scope, "--latest"],
        ["baseline", "set", "--session", "701", "--note", "x" * 4097, *scope],
        ["findings", "7", "--gate", "verify", *scope],
        ["findings", "7", "--gate", "review", "--gate", "accept", *scope],
        ["findings", "7", "--gate=", *scope],
        ["findings", "7", *scope, "--gate"],
        ["findings", "7", "--severity", "High", *scope],
        ["findings", "7", "--severity", "low", "--severity", "low", *scope],
        ["findings", "7", *scope, "--severity"],
        ["findings", "7", "--filter", "high", *scope],
        ["regress", "--gate", "review", *scope],
        ["baseline", "show", "--severity", "low", *scope],
    ]
    for words in bad:
        code, out, err = f.raw(base + words)
        assert code == 2 and out == b"" and b"usage" in err, (words, code, out, err)
    for words in (["baseline"], ["baseline", "--help"], ["regress", "--help"], ["findings", "-h"]):
        code, out, err = f.raw(base + words)
        assert code == 0 and out.startswith(b"usage: noko loop") and err == b"", (words, code, out, err)
    for words, text in ((["findings"], b"missing session id"), (["baseline", "set"], b"missing --session"),
                        (["baseline", "show", *scope, "--grant", "7@1", "--grant", "7@2"], b"conflicting"),
                        (["baseline", "show", *scope, *[w for n in range(1, 10) for w in ("--grant", f"{n}@1")]],
                         b"too many grants")):
        code, out, err = f.raw(base + words)
        assert code == 1 and out == b"" and text in err, (words, code, out, err)


def absent(f):
    f.expect(["baseline", "show"], code=1, err="no loop baseline set")
    f.expect(["baseline", "clear"])
    f.expect(["regress"], code=4, err="no loop baseline recorded")
    f.expect(["baseline", "show"], [701], code=1, err="does not use")
    f.expect(["regress"], [701], code=1, err="does not use")
    f.expect(["baseline", "set", "--session", "704"], [704], code=1, err="no recorded gate decisions")
    f.expect(["baseline", "set", "--session", "701"], code=1, err="has no grant")
    f.expect(["baseline", "set", "--session", "701"], [(701, f.revision[701] + 1)], code=1, err="granted revision")
    f.expect(["baseline", "set", "--session", "701"], [701], code=1, err="granted definition",
             definition=f.definition(703))
    f.expect(["baseline", "set", "--session", "999"], [(999, 1)], code=1, err="unavailable")
    assert not f.db.exists(), "a refused command must not create the baseline store"


def lifecycle(f):
    before = f.evidence()
    f.expect(["baseline", "set", "--session", "701", "--note", NOTE], [701])
    assert f.db.stat().st_mode & 0o7777 == 0o600
    f.expect(["baseline", "show"], [701], out=shown(701, NOTE))
    stored = f.rows()
    f.expect(["baseline", "set", "--session", "701"], [701], code=1, err="already exists")
    f.expect(["baseline", "set", "--session", "702"], [701, 702], code=1, err="already exists")
    f.expect(["baseline", "set", "--session", "702", "--force"], [702], code=1, err="has no grant")
    f.expect(["baseline", "set", "--session", "702", "--force"], [(701, f.revision[701] + 1), 702], code=1,
             err="granted revision")
    f.expect(["baseline", "show"], code=1, err="has no grant")
    f.expect(["baseline", "show"], [701, 702], code=1, err="does not use")
    f.expect(["baseline", "clear"], code=1, err="has no grant")
    assert f.rows() == stored
    f.expect(["baseline", "set", "--session", "702", "--force"], [701, 702])
    f.expect(["baseline", "show"], [702], out=shown(702, None))
    f.expect(["baseline", "set", "--session", "701", "--force", "--note", ""], [701, 702])
    f.expect(["baseline", "show"], [701], out=shown(701, ""))
    # The note limit, control bytes and an attached leading dash survive a reopen.
    for words, note in ((["--note", "x" * 4096], "x" * 4096),
                        (["--note", "\x01\b\f\r\x1f\x7f"], "\x01\b\f\r\x1f\x7f"),
                        (["--note=--force"], "--force")):
        f.expect(["baseline", "set", "--session", "701", "--force", *words], [701])
        f.expect(["baseline", "show"], [701], out=shown(701, note))
    f.expect(["baseline", "clear"], [701])
    f.expect(["baseline", "clear"])
    f.expect(["baseline", "show"], code=1, err="no loop baseline set")
    assert f.evidence() == before, "baseline commands must not change run evidence"


def findings(*rows):
    """Independent byte oracle of one findings report."""
    value = {"findings": [dict(zip(("id", "severity", "filePath", "message"), row, strict=True)) for row in rows]}
    return (json.dumps(value, separators=(",", ":"), ensure_ascii=False) + "\n").encode()


def missing_evidence(f):
    """A required set that is gone has no result, never an empty list."""
    host = f.store / ("h-%016x" % 702)
    sets = [p for p in host.glob("r-*") if APPROVED[3].encode() in p.read_bytes()]
    assert len(sets) == 1, sets
    original = sets[0].read_bytes()
    aside = f.case.dir / "aside-set"
    sets[0].rename(aside)
    for tail in ([], ["--severity", "low"], ["--gate", "accept"]):
        f.expect(["findings", "702", *tail], [702], code=1, err="review evidence is missing")
    aside.rename(sets[0])
    assert sets[0].read_bytes() == original
    f.expect(["findings", "702"], [702], out=findings(APPROVED))


def comparisons(f):
    evidence = f.evidence()
    f.expect(["findings", "704"], [704], out=b'{"findings":[]}\n')
    f.expect(["findings", "704"], code=1, err="has no grant")
    f.expect(["findings", "704"], [(704, f.revision[704] + 1)], code=1, err="granted revision")
    f.expect(["findings", "999"], [(999, 1)], code=1, err="unavailable")
    f.expect(["findings", "703"], [703], code=1, err="granted definition")
    f.expect(["findings", "701"], [701], out=findings())
    f.expect(["findings", "701"], [701, 702], code=1, err="does not use")
    f.expect(["findings", "702"], [702], out=findings(APPROVED))
    f.expect(["findings", "705"], [705], out=findings(APPROVED, APPROVED))
    f.expect(["findings", "705", "--severity=high", "--gate", "review"], [705], out=findings(APPROVED, APPROVED))
    f.expect(["findings", "705", "--severity", "low"], [705], out=findings())
    f.expect(["findings", "705", "--gate", "accept"], [705], out=findings())
    missing_evidence(f)

    def baseline(run_id, old=()):
        f.expect(["baseline", "set", "--session", str(run_id), "--force"], sorted({run_id, *old}))

    baseline(701)
    f.expect(["regress"], [701, 702], code=3, out=compared(701, 3, True, 702))
    f.expect(["regress"], [702, 701], code=3, out=compared(701, 3, True, 702))
    f.expect(["regress"], [701, 706], out=compared(701, 2, False, 706))
    f.expect(["regress"], [701, 705], code=3, out=compared(701, 2, True, 705))
    f.expect(["regress"], [701], code=4, err="no candidate")
    f.expect(["regress"], [701, 704], code=4, err="no candidate")
    f.expect(["regress"], [701, 702, 706], code=1, err="multiple candidate")
    f.expect(["regress"], code=1, err="has no grant")
    f.expect(["regress"], [702], code=1, err="has no grant")
    f.expect(["regress"], [701, (999, 1)], code=1, err="unavailable")
    f.expect(["regress"], [701, 703], code=1, err="granted definition")
    baseline(702, [701])
    f.expect(["regress"], [701, 702], out=compared(702, 2, False, 701))
    baseline(705, [702])
    f.expect(["regress"], [705, 701], out=compared(705, 1, False, 701))
    # A second definition in the same root keeps its own row.
    other = f.definition(703)
    f.expect(["baseline", "set", "--session", "703"], [703], definition=other)
    f.expect(["baseline", "show"], [703], out=shown(703, None), definition=other)
    f.expect(["baseline", "show"], [705], out=shown(705, None))
    assert f.evidence() == evidence, "read and comparison commands must not change run evidence"


def replaced_evidence(f):
    """The stored run ID now names different committed evidence. Nothing may accept it."""
    def move(names, source, target):
        for name in names:
            (source / name).rename(target / name)

    before = set(os.listdir(f.store))
    f.review(708, [])
    added = sorted(set(os.listdir(f.store)) - before)
    assert "h-%016x" % 708 in added, added
    old = f.revision[708]
    f.expect(["baseline", "set", "--session", "708", "--force"], [705, 708])
    stored = f.rows()

    original, replacement = f.case.dir / "aside-original", f.case.dir / "aside-replacement"
    original.mkdir(mode=0o700)
    replacement.mkdir(mode=0o700)
    move(added, f.store, original)
    f.expect(["baseline", "show"], [(708, old)], code=1, err="unavailable")
    f.review(708, [FINDING])
    new = f.revision[708]
    assert new != old, (old, new)

    changed = "does not match the granted session revision"
    f.expect(["baseline", "show"], [(708, old)], code=1, err="not at the granted revision")
    f.expect(["baseline", "show"], [708], code=1, err=changed)
    f.expect(["baseline", "set", "--session", "705", "--force"], [705, 708], code=1, err=changed)
    f.expect(["baseline", "clear"], [708], code=1, err=changed)
    f.expect(["regress"], [705, 708], code=1, err=changed)
    assert f.rows() == stored

    move(sorted(set(os.listdir(f.store)) - before), f.store, replacement)
    move(added, original, f.store)
    f.revision[708] = old
    f.expect(["baseline", "show"], [708], out=shown(708, None))
    f.expect(["baseline", "set", "--session", "705", "--force"], [705, 708])


def copied_store(f, work):
    """A baseline file is bound to its root and is refused under another one."""
    folder = work / "other-root"
    folder.mkdir(mode=0o700)
    g = Fixture(f.noko, folder)
    g.review(701, [])
    with open(g.db, "xb") as out:
        out.write(f.db.read_bytes())
    g.db.chmod(0o600)
    copied = g.db.read_bytes()
    g.expect(["baseline", "show"], [701], code=1, err="another root")
    g.expect(["baseline", "set", "--session", "701", "--force"], [701], code=1, err="another root")
    g.expect(["baseline", "clear"], [701], code=1, err="another root")
    assert g.db.read_bytes() == copied
    g.db.unlink()
    g.expect(["baseline", "show"], code=1, err="no loop baseline set")


def refusals_and_restoration(f):
    """Inject one fault, check the refusal, restore only that fault and repeat."""
    stored, evidence = f.rows(), f.evidence()
    good = shown(705, None)
    force = ["baseline", "set", "--session", "701", "--force"]

    # A foreign reader makes COMMIT fail after the change was staged.
    reader = sqlite3.connect(f.db, isolation_level=None)
    reader.execute("BEGIN")
    reader.execute("SELECT count(*) FROM baselines").fetchall()
    f.expect(force, [701, 705], code=1, err="busy")
    f.expect(["baseline", "clear"], [705], code=1, err="busy")
    reader.execute("ROLLBACK")
    reader.close()
    writer = sqlite3.connect(f.db, isolation_level=None)
    writer.execute("BEGIN IMMEDIATE")
    f.expect(force, [701, 705], code=1, err="busy")
    writer.execute("ROLLBACK")
    writer.close()
    assert f.rows() == stored

    journal = f.store / (DB + "-journal")
    with open(journal, "xb"):
        pass
    journal.chmod(0o600)
    f.expect(["baseline", "show"], [705], code=1, err="busy")
    journal.unlink()

    staging = f.store / ("h-%016x" % 705) / "t-injected"
    with open(staging, "xb"):
        pass
    f.expect(["baseline", "show"], [705], code=1, err="granted revision")
    f.expect(force, [701, 705], code=1, err="granted revision")
    staging.unlink()

    f.sql("UPDATE baselines SET generation=generation+1")
    f.expect(["baseline", "show"], [705], code=1, err="corrupt")
    f.expect(force, [701, 705], code=1, err="corrupt")
    f.expect(["baseline", "clear"], [705], code=1, err="corrupt")
    f.expect(["regress"], [705, 701], code=1, err="corrupt")
    f.sql("UPDATE baselines SET generation=generation-1")

    f.db.chmod(0o640)
    f.expect(["baseline", "show"], [705], code=1, err="unsafe")
    f.db.chmod(0o600)

    assert f.rows() == stored and f.evidence() == evidence
    f.expect(["baseline", "show"], [705], out=good)


def competing_processes(f):
    f.expect(["baseline", "clear"], [705])
    argv = f.argv(["baseline", "set", "--session", "701"], [701])
    children = [subprocess.Popen(argv, env=f.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) for _ in range(6)]
    results = []
    for child in children:
        out, err = child.communicate(timeout=60)
        results.append((child.returncode, out, err))
    winners = [r for r in results if r[0] == 0]
    assert len(winners) <= 1, results
    for code, out, err in results:
        if code:
            assert code == 1 and not out and any(t in err for t in (b"busy", b"already exists", b"concurrently", b"granted", b"has no grant")), results
    if not winners:
        # Every loser may see the other's lock. Nothing was published then.
        f.expect(["baseline", "set", "--session", "701"], [701])
    f.expect(["baseline", "show"], [701], out=shown(701, None))


def matrix(noko, work):
    f = Fixture(noko, work)
    f.review(701, [])
    f.review(702, [FINDING])
    f.review(703, [], origin=OTHER_ORIGIN_TEXT)
    f.review(704, [], tail="exit 1", accepted=False)
    # The same blocking set twice stops the run as a repeat.
    f.review(705, [FINDING, FINDING], accepted=False, stop="repeat")
    f.review(706, [])
    assert len({f.definition(run_id) for run_id in (701, 702, 704, 705, 706)}) == 1
    assert f.definition(701) != f.definition(703)
    grammar(f)
    absent(f)
    lifecycle(f)
    comparisons(f)
    replaced_evidence(f)
    copied_store(f, work)
    refusals_and_restoration(f)
    competing_processes(f)
    # The extra private file must not disturb the run store writer or reader.
    f.review(707, [])
    f.expect(["regress"], [701, 707], out=compared(701, 2, False, 707))
    return [(code, out, err) for code, out, err in f.outputs]


def run(noko_debug, noko_speed, work):
    results = []
    for name, noko in check_modes.given((("debug", noko_debug), ("speed", noko_speed))):
        folder = work / f"cli-{name}"
        folder.mkdir(mode=0o700)
        results.append(matrix(noko, folder))
        print(f"loop baseline CLI: {name} {len(results[-1])} checked invocations", flush=True)
    if len(results) > 1:
        assert results[0] == results[1], "debug and speed must print identical results"
