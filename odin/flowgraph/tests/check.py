"""Offline executable tests for `noko workflow` (design.md, "Evidence").

Usage: python check.py ABSOLUTE_PATH_TO_NOKO

The real binary runs against fixtures written here. Every case asserts the exact
exit status, stdout and stderr. There is no network, provider, credential or
package install. Fixtures and the child's temporary directory live under this
run's private directories; the canary environment must never matter. Standard
library only.
"""
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile

if len(sys.argv) != 2 or not os.path.isabs(sys.argv[1]) or not os.access(sys.argv[1], os.X_OK):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO")
BIN = sys.argv[1]
ROOT = Path(__file__).resolve().parents[3]
# Seconds before a child is given up. A child that times out still fails the check.
CHILD_ALLOWANCE = 1800
sys.path.insert(0, str(ROOT / "scripts"))
from odin_paths import build_dir

MARKER = "SYNTHETIC-FLOWGRAPH-MARKER"
BASE = ROOT / ".raven" / "noko-flowgraph"
BASE.mkdir(parents=True, exist_ok=True)
WORK = Path(tempfile.mkdtemp(prefix="check-", dir=BASE))
RUN_TMP = tempfile.TemporaryDirectory(prefix="flowgraph-check-", dir=build_dir(ROOT))
RUN_DIR = Path(RUN_TMP.name).resolve()
FX = WORK / "fx"
CWD = WORK / "cwd"
FX.mkdir()
CWD.mkdir()
ENV = {
    "PATH": "/usr/bin:/bin",
    "ANTHROPIC_API_KEY": "CANARY-API-KEY-VALUE",
    "HOME": str(RUN_DIR / "no-such-home"),
    "TMPDIR": str(RUN_DIR),
    "TMP": str(RUN_DIR),
    "TEMP": str(RUN_DIR),
}
HELP_HEAD = "usage: noko workflow ACTION [ARGUMENTS]\n"
# Authored here: every action of the command.
ACTIONS = ["list", "show", "register", "import", "export", "update", "delete", "activate", "deactivate",
           "checkout", "create", "consolidate", "self-improve", "catalog", "versions", "version", "restore",
           "definition", "inspect", "usage", "validate", "convert", "manifest", "package", "run", "review-run",
           "status", "cancel", "resume", "continue", "reconcile", "rerun", "run-child", "resume-child",
           "cancel-child", "model", "manager", "git-finalize", "serve"]
failures = []
checked = 0


def cleanup():
    RUN_TMP.cleanup()
    shutil.rmtree(WORK, ignore_errors=True)


def run(args, **kw):
    kw.setdefault("stdin", subprocess.DEVNULL)
    return subprocess.run([BIN, *args], capture_output=True, env=ENV, cwd=CWD, timeout=CHILD_ALLOWANCE, **kw)


def expect(name, result, code, out, err):
    global checked
    checked += 1
    got = (result.returncode, result.stdout.decode("latin-1"), result.stderr.decode("latin-1"))
    if got != (code, out, err):
        failures.append(f"{name}: expected {(code, out, err)!r}, got {got!r}")


def tree(root):
    entries = {}

    def visit(path):
        kind = stat.S_IFMT(path.lstat().st_mode)
        contents = None
        if kind == stat.S_IFREG:
            contents = path.read_bytes()
        elif kind == stat.S_IFLNK:
            contents = os.readlink(path)
        entries[path.relative_to(root)] = (kind, contents)
        if kind == stat.S_IFDIR:
            for child in path.iterdir():
                visit(child)

    visit(root)
    return entries


def validate_without_writes(name, tail, code, err):
    roots = (RUN_DIR, CWD)
    before = [tree(root) for root in roots]
    if os.path.lexists(ENV["HOME"]):
        failures.append(f"{name}: private HOME existed before validation")
    expect(name, run(["workflow", *tail]), code, "", err)
    if os.path.lexists(ENV["HOME"]):
        failures.append(f"{name}: validation left a private HOME entry")
    for root, snapshot in zip(roots, before):
        if not os.path.lexists(root) or tree(root) != snapshot:
            failures.append(f"{name}: validation changed {root.name} tree")


def write(name, text):
    path = FX / name
    path.write_bytes(text if isinstance(text, bytes) else text.encode())
    return str(path)


def line(entry, steps, transitions, unreachable=(), cyclic=()):
    def lst(x):
        return "[" + ",".join(f'"{i}"' for i in x) + "]"
    return (f'{{"entry":"{entry}","steps":{steps},"transitions":{transitions},'
            f'"unreachable":{lst(unreachable)},"cyclic":{lst(cyclic)}}}\n')


def inspect(name, path, code, out, err):
    expect(name, run(["workflow", "inspect", path]), code, out, err)


def fail_line(name, path, text):
    inspect(name, path, 1, "", f"noko: workflow: {text}\n")


def node(i):
    return f'{{"id":"{i}"}}'


def edge(a, b):
    return f'{{"fromStepId":"{a}","target":{{"kind":"local","toStepId":"{b}"}}}}'


try:
    # Help and usage.
    result = run(["workflow", "--help"])
    help_text = result.stdout.decode("latin-1")
    # Exact bytes of odin/flowgraph/tests/workflow_help.golden.
    golden = (ROOT / "odin/flowgraph/tests/workflow_help.golden").read_bytes().decode("latin-1")
    expect("help", result, 0, golden, "")
    expect("help-short", run(["workflow", "-h"]), 0, golden, "")
    checked += 1
    missing = [n for n in ACTIONS if f"\n  {n} " not in help_text]
    convert = "\n  convert      PATH... [--base PATH]... [--dir DIR] [--output text|json]\n"
    if not help_text.startswith(HELP_HEAD) or missing or help_text.count(convert) != 1:
        failures.append(f"help text: missing {missing!r}, convert lines {help_text.count(convert)}")
    for i, tail in enumerate([[], ["-h", "x"], ["--help", "x"], ["inspect"], ["inspect", ""], ["inspect", "-x"],
                              ["inspect", "--", "x"], ["inspect", "a", "b"], ["validate", "a..b"],
                              ["inspect", MARKER, "--bogus"], [MARKER]]):
        if tail[:1] == ["validate"]:
            validate_without_writes(f"usage{i}", tail, 2, "noko: workflow: usage\n")
        else:
            expect(f"usage{i}", run(["workflow", *tail]), 2, "", "noko: workflow: usage\n")
    validate_without_writes("validate-without-catalog", ["validate", "a"], 1,
                            "noko: workflow description: catalog unavailable\n")

    # The three real Rust sample shapes.
    linear = ('{"id":"simple","nodes":[{"id":"one","kind":"agent"},{"id":"two","kind":"agent"},'
              '{"id":"compose","kind":"plugin","pluginId":"p","config":{"payload":{"value":"{{input.value}}"}}}],'
              '"steps":[{"id":"one","nodeId":"one"},{"id":"two","nodeId":"two"},{"id":"compose","nodeId":"compose"}],'
              f'"transitions":[{edge("one", "two")},{edge("two", "compose")}]}}')
    inspect("linear", write("linear.json", linear), 0, line("one", 3, 2), "")
    branch = ('{"id":"branch","nodes":[{"id":"start","kind":"agent"},{"id":"approved","kind":"agent"},{"id":"other","kind":"agent"}],'
              '"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"approved","condition":"payload.decision == \\"approved\\""}},'
              '{"fromStepId":"start","target":{"kind":"local","toStepId":"other","condition":"payload.decision == \\"rejected\\""}}]}')
    inspect("branch", write("branch.json", branch), 0, line("start", 3, 2), "")
    conv = ('{"id":"review-loop","nodes":[{"id":"work","kind":"agent"},{"id":"review","kind":"agent"},{"id":"done","kind":"agent"}],'
            f'"transitions":[{edge("work", "review")},{edge("review", "work")},{edge("review", "done")}],'
            '"loop":{"gates":[{"id":"gate","stepId":"review"}],"convergence":{"enabled":true,"maxGateVisits":4}}}')
    inspect("convergence", write("conv.json", conv), 0, line("work", 3, 3, (), ("work", "review")), "")

    # Tails are not cycle members; a disconnected cycle is cyclic and unreachable.
    ids = "abcdef"
    tails = ('{"id":"w","nodes":[' + ",".join(node(i) for i in ids) + '],"transitions":['
             + ",".join([edge("a", "b"), edge("b", "c"), edge("c", "b"), edge("c", "d"), edge("e", "f"), edge("f", "e")]) + "]}")
    inspect("tails", write("tails.json", tails), 0, line("a", 6, 6, "ef", "bcef"), "")

    # Maximum output: 128 steps with distinct 128-byte IDs, eight self-loops each
    # (1024 transitions), only the entry reachable: 127 unreachable, 128 cyclic.
    big_ids = [("n%03d" % i) + "x" * 124 for i in range(128)]
    assert all(len(i) == 128 for i in big_ids)
    big = ('{"id":"w","nodes":[' + ",".join(node(i) for i in big_ids) + '],"transitions":['
           + ",".join(edge(i, i) for _ in range(8) for i in big_ids) + "]}")
    big_out = line(big_ids[0], 128, 1024, big_ids[1:], big_ids)
    assert len(big_out) == 33604
    inspect("max-output", write("max.json", big), 0, big_out, "")

    # Maximal chain: 128 steps, 127 transitions, nothing cyclic.
    chain = ('{"id":"w","nodes":[' + ",".join(node(f"n{i}") for i in range(128)) + '],"transitions":['
             + ",".join(edge(f"n{i}", f"n{i + 1}") for i in range(127)) + "]}")
    inspect("chain-128", write("chain.json", chain), 0, line("n0", 128, 127), "")

    # Step cap: 128 explicit steps pass, 129 is limit.
    for count, ok in ((128, True), (129, False)):
        steps = ",".join(f'{{"id":"s{i}","nodeId":"a"}}' for i in range(count))
        text = '{"id":"w","nodes":[{"id":"a"}],"steps":[' + steps + "]}"
        if ok:
            inspect("steps-128", write("s128.json", text), 0, line("s0", 128, 0, [f"s{i}" for i in range(1, 128)]), "")
        else:
            fail_line("steps-129", write("s129.json", text), "limit")

    # Escaped keys at every level.
    esc = ('{"\\u0069d":"w","\\u006eodes":[{"\\u0069d":"a"},{"id":"b"}],"\\u0074ransitions":'
           '[{"from\\u0053tepId":"a","t\\u0061rget":{"k\\u0069nd":"loc\\u0061l","toSt\\u0065pId":"b"}}]}')
    inspect("escaped-keys", write("esc.json", esc), 0, line("a", 2, 1), "")
    fail_line("escaped-extends", write("escx.json", '{"id":"w","nodes":[{"id":"a"}],"\\u0065xtends":1}'), "unsupported")
    fail_line("escaped-dup-node", write("escd.json", '{"id":"w","nodes":[{"id":"a","\\u0069d":"b"}]}'), "duplicate_key")

    # Escapes at every level, including Step. Templates use '@' where JSON needs a
    # backslash; esc() swaps in chr(92) at run time and proves the swap happened
    # (a decoding tool can never turn this into a silent false green).
    def esc(tmpl):
        text = tmpl.replace("@", chr(92))
        n = tmpl.count("@")
        assert n > 0 and "@" not in text and text.count(chr(92)) == n, tmpl
        at = 0
        for _ in range(n):
            at = text.index(chr(92), at)
            seq = text[at:at + 6]
            assert seq[1] == "u" and len(seq) == 6 and all(c in "0123456789abcdefABCDEF" for c in seq[2:]), seq
            assert text.encode()[at] == 92 and text.encode()[at + 1] == 117
            at += 6
        return text

    def esc_ok(name, tmpl, out):
        inspect(name, write(name + ".json", esc(tmpl).encode()), 0, out, "")

    def esc_fail(name, tmpl, code):
        fail_line(name, write(name + ".json", esc(tmpl).encode()), code)

    N2 = '"@u006eodes":[{"@u0069d":"a"},{"@u0069d":"b"}]'
    TR = ('"@u0074ransitions":[{"from@u0053tepId":"s1","t@u0061rget":{"k@u0069nd":"loc@u0061l",'
          '"toSt@u0065pId":"s2","@u0063ondition":"c","@u006cabel":"l"}}]')
    STEPS = '"@u0073teps":[{"@u0069d":"s1","@u006eodeId":"a"},{"@u0069d":"s2","@u006eodeId":"b"}]'
    # Explicit steps + entryStepId, entry value escaped, non-first entry.
    esc_ok("esc-steps-entry", '{"@u0069d":"w",' + N2 + "," + STEPS + "," + TR + ',"@u0065ntryStepId":"s@u0032"}',
           line("s2", 2, 1, ["s1"]))
    esc_ok("esc-steps-default-entry", '{"@u0069d":"w",' + N2 + "," + STEPS + "," + TR + "}", line("s1", 2, 1))
    esc_ok("esc-implicit", '{"@u0069d":"w",' + N2 + ',"@u0074ransitions":[{"from@u0053tepId":"a",'
           '"t@u0061rget":{"k@u0069nd":"local","toSt@u0065pId":"b"}}],"@u0065ntryStepId":"@u0061"}', line("a", 2, 1))
    # Rejected shapes under escaped keys.
    esc_fail("esc-step-inline-transitions",
             '{"id":"w",' + N2 + ',"@u0073teps":[{"@u0069d":"s1","@u006eodeId":"a","@u0074ransitions":[]}]}', "unsupported")
    esc_fail("esc-step-inline-transitions-live",
             '{"id":"w",' + N2 + ',"@u0073teps":[{"id":"s1","nodeId":"a","@u0074ransitions":[{"x":1}]}]}', "unsupported")
    esc_fail("esc-extends", '{"@u0069d":"w",' + N2 + ',"@u0065xtends":null}', "unsupported")
    esc_fail("esc-fanout", '{"id":"w",' + N2 + ',"transitions":[{"fromStepId":"a","target":{"kind":"fan@u006fut","toStepId":"b"}}]}', "unsupported")
    esc_fail("esc-null-condition", '{"id":"w",' + N2 + ',"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","@u0063ondition":null}}]}', "schema")
    esc_fail("esc-null-label", '{"id":"w",' + N2 + ',"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","@u006cabel":null}}]}', "schema")
    esc_fail("esc-bad-entry", '{"id":"w",' + N2 + ',"@u0065ntryStepId":"z@u007a"}', "invalid_entry")
    # Duplicates where one or both spellings are escaped, at every level.
    esc_fail("esc-dup-root", '{"@u0069d":"w","id":"v",' + N2 + "}", "duplicate_key")
    esc_fail("esc-dup-root-both", '{"@u0069d":"w","@u0069d":"v",' + N2 + "}", "duplicate_key")
    esc_fail("esc-dup-steps", '{"id":"w",' + N2 + ',"steps":[{"id":"s1","nodeId":"a"}],"@u0073teps":[]}', "duplicate_key")
    esc_fail("esc-dup-node", '{"id":"w","nodes":[{"@u0069d":"a","id":"b"}]}', "duplicate_key")
    esc_fail("esc-dup-step-id", '{"id":"w",' + N2 + ',"steps":[{"@u0069d":"s1","id":"s2","nodeId":"a"}]}', "duplicate_key")
    esc_fail("esc-dup-step-nodeid", '{"id":"w",' + N2 + ',"steps":[{"id":"s1","@u006eodeId":"a","nodeId":"b"}]}', "duplicate_key")
    # Error precedence: the first inline Step transitions is already unsupported, so the duplicate is never seen.
    esc_fail("esc-dup-step-transitions", '{"id":"w",' + N2 + ',"steps":[{"id":"s1","nodeId":"a","transitions":[],"@u0074ransitions":[]}]}', "unsupported")
    esc_fail("esc-dup-transition", '{"id":"w",' + N2 + ',"transitions":[{"from@u0053tepId":"a","fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}', "duplicate_key")
    esc_fail("esc-dup-target", '{"id":"w",' + N2 + ',"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","toSt@u0065pId":"b"}}]}', "duplicate_key")
    esc_fail("esc-dup-target-cond", '{"id":"w",' + N2 + ',"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b","condition":"c","@u0063ondition":"d"}}]}', "duplicate_key")
    esc_fail("esc-dup-entry", '{"id":"w",' + N2 + ',"@u0065ntryStepId":"a","entryStepId":"a"}', "duplicate_key")
    # Lookalike keys (longer by one byte) are ignored extras, not the real keys.
    esc_ok("esc-lookalikes", '{"@u0069d":"w",' + N2 + ',"@u0069dx":1,"@u0065ntryStepId1":"zz","@u0074ransitions":'
           '[{"from@u0053tepId":"a","t@u0061rget":{"k@u0069nd":"local","toSt@u0065pId":"b","toSt@u0065pId2":"zz"}}]}',
           line("a", 2, 1))
    # The helper itself must reject a template that would not produce real escapes.
    for bad in ("no at sign", "x@y", "x@u12"):
        checked += 1
        try:
            esc(bad)
            failures.append(f"esc accepted bad template {bad!r}")
        except AssertionError:
            pass

    # Payloads are ignored and never emitted.
    secret = f'{{"id":"w","nodes":[{{"id":"a","token":"{MARKER}","n":[1,2.5e3,null]}}],"x":{{"y":"{MARKER}"}}}}'
    inspect("payload", write("secret.json", secret), 0, line("a", 1, 0), "")
    fail_line("payload-failure", write("secret-bad.json", secret.replace('"x"', '"entryStepId":"zz","x"')), "invalid_entry")

    # Phase order and error codes through the binary.
    fail_line("empty", write("empty.json", ""), "invalid_json")
    fail_line("trailing", write("trail.json", '{"id":"w","nodes":[{"id":"a"}]} x'), "invalid_json")
    fail_line("schema", write("schema.json", "[]"), "schema")
    fail_line("extends", write("ext.json", '{"extends":"x"}'), "unsupported")
    fail_line("dupkey", write("dup.json", '{"id":"a","\\u0069d":"b","nodes":[{"id":"a"}]}'), "duplicate_key")
    fail_line("bad-id", write("id.json", '{"id":"w","nodes":[{"id":"a..b"}]}'), "invalid_id")
    fail_line("dup-node", write("dn.json", '{"id":"w","nodes":[{"id":"a"},{"id":"a"}]}'), "duplicate_node")
    fail_line("missing-target", write("mt.json", '{"id":"w","nodes":[{"id":"a"}],"transitions":[' + edge("a", "q") + "]}"), "missing_target")
    fail_line("missing-source", write("ms.json", '{"id":"w","nodes":[{"id":"a"}],"transitions":[' + edge("q", "a") + "]}"), "missing_source")
    fail_line("entry", write("en.json", '{"id":"w","nodes":[{"id":"a"}],"entryStepId":null}'), "invalid_entry")
    deep = '{"id":1,"p":' + "[" * 70
    fail_line("depth", write("deep.json", deep), "limit")

    # Byte cap: exactly 1 MiB passes, one more byte is limit.
    head = '{"id":"w","nodes":[{"id":"a"}],"p":"'
    fill = (1 << 20) - len(head) - 2
    fail_line("over-cap", write("big.json", head + "x" * (fill + 1) + '"}'), "limit")
    inspect("at-cap", write("cap.json", head + "x" * fill + '"}'), 0, line("a", 1, 0), "")

    # Open, type and path failures give io without echoing the path.
    fail_line("missing", str(FX / f"{MARKER}-absent.json"), "io")
    fail_line("directory", str(FX), "io")
    fail_line("path-long", "x" * 4097, "io")
    fifo = FX / "pipe.fifo"
    os.mkfifo(fifo)
    fail_line("fifo", str(fifo), "io")
    link = FX / "link.json"
    link.symlink_to(FX / "linear.json")
    inspect("symlink", str(link), 0, line("one", 3, 2), "")

    # Stdout failures: closed descriptor and a broken pipe (SIGPIPE ignored).
    expect("closed-stdout-inspect", run(["workflow", "inspect", str(FX / "linear.json")], preexec_fn=lambda: os.close(1)),
           1, "", "noko: workflow: write_failed\n")
    expect("closed-stdout-help", run(["workflow", "--help"], preexec_fn=lambda: os.close(1)),
           1, "", "noko: workflow: write_failed\n")
    r, w = os.pipe()
    os.close(r)
    result = subprocess.run([BIN, "workflow", "--help"], stdin=subprocess.DEVNULL, stdout=w,
                            stderr=subprocess.PIPE, env=ENV, cwd=CWD, timeout=CHILD_ALLOWANCE)
    os.close(w)
    checked += 1
    if (result.returncode, result.stderr) != (1, b"noko: workflow: write_failed\n"):
        failures.append(f"broken-pipe: got {(result.returncode, result.stderr)!r}")

    # The command never creates files in its working directory.
    checked += 1
    if list(CWD.iterdir()):
        failures.append("workflow command wrote into the working directory")

    # Earlier surfaces keep their discovery suffix and are not routed to workflow.
    top = run(["--help"])
    checked += 1
    if (top.returncode != 0 or top.stderr or not top.stdout.startswith(b"noko: shipped operations")
            or b"noko.workflow.inspect" not in top.stdout or b"noko.workflow.validate" not in top.stdout):
        failures.append("top-level help changed")
    pdf = run(["pdf", "--help"])
    checked += 1
    if pdf.returncode != 0 or pdf.stderr or b"workflow" in pdf.stdout:
        failures.append("pdf help changed")
    ai = run(["ai", "--help"])
    checked += 1
    if ai.returncode != 0 or ai.stderr or b"workflow" in ai.stdout or not ai.stdout.startswith(b"noko ai run:") or ai.stdout == top.stdout:
        failures.append("ai help changed")
    version = run(["--version"])
    checked += 1
    if version.returncode != 0 or version.stderr or b"workflow" in version.stdout:
        failures.append("version output changed")
finally:
    cleanup()

if failures:
    print("\n".join(failures), file=sys.stderr)
    sys.exit(f"{len(failures)} of {checked} flowgraph checks failed")
print(f"flowgraph executable checks passed: {checked}")
