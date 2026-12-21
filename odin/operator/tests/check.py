"""Exact offline checks of root discovery on the built composed `noko` binary.

Usage: check.py NOKO_BINARY

The expected index is authored here, separately from odin/operator, and
compared byte for byte. Nothing launches a provider, binds a socket or opens a
window. Scratch directories are created under TMPDIR and left for the owner of
the run to reclaim.
"""
import hashlib
import os
import re
import stat
import subprocess
import sys
import tempfile

EXE = os.path.abspath(sys.argv[1])
REPO = os.getcwd()
FAILS = []


def check(cond, what):
    if not cond:
        FAILS.append(what)
        print(f"FAIL: {what}", file=sys.stderr)


# --------------------------------------------------------------------------
# Independently authored expectation for the root index.

HEADER = (
    "noko: shipped operations (noko --help | noko -h)\n"
    "Every command also has its own help where listed; help never reads files, starts agents or writes.\n"
    "Listing a command grants nothing: launches and writes need the explicit options shown.\n"
    "\n"
    "key:\n"
    "  GRANT  --authorize-launch --claude ABS --workdir ABS --home ABS [--model NAME]\n"
    "         (use --codex ABS in place of --claude; see the second noko.ai.run example)\n"
    "  ROOT   private store directory; N is the run id, a positive decimal\n"
    "  ABS    absolute path; $FILE, $ROOT, $WORK are your own local paths\n"
    "  Durable runs may seal one distinct --allow-model with an explicit base model;\n"
    "  repeat the matching GRANT on resume to launch. Model set needs the current\n"
    "  revision and a sealed model, and never authorizes launch or redirects running work.\n"
)
FOOTER = "\nmore: noko ai run --help, noko pdf --help, noko tui --help\n"

# group, id, label, syntax, examples, effect, auth, offline
ROWS = [
    ("general", "noko.cli.version", "print the build version",
     "noko --version", ["noko --version"], "prints one line", "none", "itself"),
    ("local workflows", "noko.workflow.inspect", "preview a workflow topology",
     "noko workflow inspect [--check-agent] [--file] FILE", ['noko workflow inspect "$FILE"'],
     "reads FILE", "none", "itself"),
    ("local workflows", "noko.workflow.validate", "report admission digests",
     "noko workflow validate [--check-agent] --file FILE", ['noko workflow validate --file "$FILE"'],
     "reads FILE, never launches", "none", "itself; noko workflow validate --help"),
    ("local workflows", "noko.workflow.run", "run a workflow once, bounded",
     "noko workflow run [GRANT] [--file] FILE", ['noko workflow run GRANT "$FILE"'],
     "reads FILE, launches agent steps", "GRANT for agent steps",
     'noko workflow validate --file "$FILE"; noko workflow run --help'),
    ("local workflows", "noko.workflow.review-run", "run a review workflow through a driver",
     "noko workflow review-run --verify V --review R --repair P --accept A --authorize-launch --review-driver ABS --workdir ABS --home ABS [--max-steps N] [--deadline-ms MS] FILE",
     ['noko workflow review-run --verify v --review r --repair p --accept a --authorize-launch --review-driver "$DRIVER" --workdir "$WORK" --home "$HOME_DIR" "$FILE"'],
     "launches the review driver", "--authorize-launch and absolute driver, workdir and home",
     'noko workflow validate --file "$FILE"; noko workflow review-run --help'),
    ("local workflows", "noko.workflow.serve", "serve a read-only loopback GraphQL view",
     "noko workflow serve [--once] [--check-agent] [--file] FILE", ['noko workflow serve --once "$FILE"'],
     "binds loopback and serves one immutable graph", "launcher secret on stdin, bearer on each request",
     'noko workflow inspect "$FILE"; noko workflow serve --help'),
    ("durable runs and sessions", "noko.workflow.run.durable", "run with durable saved state",
     "noko workflow run --store ROOT --run-id N [GRANT] [--allow-model NAME] FILE",
     ['noko workflow run --store "$ROOT" --run-id 7 GRANT "$FILE"'],
     "creates store state, launches agent steps",
     "private ROOT; GRANT for agent steps; one distinct --allow-model needs an explicit base",
     'noko workflow validate --file "$FILE"; noko workflow run --help'),
    ("durable runs and sessions", "noko.workflow.status", "read a saved run status",
     "noko workflow status --store ROOT --run-id N", ['noko workflow status --store "$ROOT" --run-id 7'],
     "reads the store", "private ROOT", "itself"),
    ("durable runs and sessions", "noko.session.status", "read a confirmed session receipt",
     "noko session status N --store ROOT [--output json]", ['noko session status 7 --store "$ROOT" --output json'],
     "reads the store", "private ROOT", "itself"),
    ("durable runs and sessions", "noko.tui.status", "view a saved run in the terminal",
     "noko tui --store ROOT --run-id N", ['noko tui --store "$ROOT" --run-id 7 > "$SNAPSHOT"'],
     "reads the store; interactive view on a terminal", "private ROOT",
     "redirect stdout for a plain snapshot; noko tui --help"),
    ("durable runs and sessions", "noko.workflow.cancel", "request cancellation of a saved run",
     "noko workflow cancel --store ROOT --run-id N", ['noko workflow cancel --store "$ROOT" --run-id 7'],
     "records the request in the store", "private ROOT",
     'noko workflow status --store "$ROOT" --run-id 7; noko workflow cancel --help'),
    ("durable runs and sessions", "noko.workflow.resume", "continue saved work",
     "noko workflow resume --store ROOT --run-id N [GRANT] [--allow-model NAME]",
     ['noko workflow resume --store "$ROOT" --run-id 7 GRANT'],
     "may write the store and launch agent steps", "private ROOT; repeat the matching GRANT to launch",
     'noko workflow status --store "$ROOT" --run-id 7; noko workflow resume --help'),
    ("durable runs and sessions", "noko.workflow.model.inspect", "read sealed model choices and history",
     "noko workflow model inspect --store ROOT --run-id N", ['noko workflow model inspect --store "$ROOT" --run-id 7'],
     "reads the store", "private ROOT", "itself"),
    ("durable runs and sessions", "noko.workflow.model.set", "record a future per-step model choice",
     "noko workflow model set --store ROOT --run-id N --if-revision R --step STEP [--step STEP] --model NAME",
     ['noko workflow model set --store "$ROOT" --run-id 7 --if-revision 0 --step review --model "$MODEL"'],
     "records a choice for future steps, never launches",
     "private ROOT; current revision R; sealed base or alternate model",
     'noko workflow model inspect --store "$ROOT" --run-id 7; noko workflow model set --help'),
    ("agent turns", "noko.ai.run", "run one authorized agent turn",
     "noko ai run --authorize-launch --claude ABS --workdir ABS --home ABS [--model NAME] --prompt-stdin",
     ['noko ai run --authorize-launch --claude "$CLAUDE" --workdir "$WORK" --home "$HOME_DIR" --prompt-stdin < "$PROMPT"',
      'noko ai run --authorize-launch --codex "$CODEX" --workdir "$WORK" --home "$WORK/empty-home" --model "$MODEL" --trusted-profile --prompt-stdin < "$PROMPT"'],
     "launches one agent turn, reads the prompt on stdin",
     "GRANT with absolute paths; trust conditions in noko ai run --help", "noko ai run --help"),
    ("local PDF files", "noko.pdf.info", "read PDF metadata",
     "noko pdf info FILE", ['noko pdf info "$FILE"'], "reads FILE", "none", "itself"),
    ("local PDF files", "noko.pdf.pages", "read PDF page geometry",
     "noko pdf pages [--pages SPEC] FILE", ['noko pdf pages --pages 1,3-5 "$FILE"'], "reads FILE", "none", "itself"),
    ("local PDF files", "noko.pdf.text", "extract PDF text",
     "noko pdf text [--pages SPEC] [--max-text-bytes N] FILE", ['noko pdf text --pages 1-2 "$FILE"'],
     "reads FILE", "none", "itself"),
]
WANT_IDS = [r[1] for r in ROWS]
check(len(WANT_IDS) == 18 and len(set(WANT_IDS)) == 18, "reference holds 18 distinct IDs")


def block(row):
    _, ident, label, syntax, examples, effect, auth, offline = row
    text = f"  {ident}  {label}\n    syntax:  {syntax}\n"
    for example in examples:
        text += f"    example: {example}\n"
    return text + f"    effect:  {effect}\n    auth:    {auth}\n    offline: {offline}\n"


def expected_index():
    text = HEADER
    last = None
    for row in ROWS:
        if row[0] != last:
            text += f"\n{row[0]}:\n"
            last = row[0]
        text += block(row)
    return (text + FOOTER).encode()


EXPECTED = expected_index()
BLOCK = re.compile(rb"^  (noko\.[a-z.-]+)  ", re.M)


def ids_of(data):
    return [m.group(1).decode() for m in BLOCK.finditer(data)]


def structural(data):
    """Reject missing, duplicate, extra, reordered IDs or wrong field lines."""
    if ids_of(data) != WANT_IDS:
        return "ids"
    for field in (b"    syntax:  ", b"    effect:  ", b"    auth:    ", b"    offline: "):
        if data.count(field) != len(WANT_IDS):
            return field.decode()
    if data.count(b"    example: ") != len(WANT_IDS) + 1:
        return "example"
    return None


def blocks_of(data):
    starts = [m.start() for m in BLOCK.finditer(data)]
    first_end = starts[0]
    pieces = []
    for i, s in enumerate(starts):
        end = starts[i + 1] if i + 1 < len(starts) else data.index(b"\nmore: ")
        pieces.append(data[s:end])
    return first_end, pieces


check(structural(EXPECTED) is None, "reference passes its own structure check")

# --------------------------------------------------------------------------
# Scratch with spaces and punctuation, credential-free HOME, secret canary.

SCRATCH = tempfile.mkdtemp(prefix="noko discovery; $x '& ")
HOME = os.path.join(SCRATCH, "home dir; $HOME 'q'")
CWD = os.path.join(SCRATCH, "cwd dir (a b)")
WORK = os.path.join(SCRATCH, "work dir")
STORE = os.path.join(SCRATCH, "store root")  # deliberately never created
SENTINEL = os.path.join(SCRATCH, "launched sentinel")
CANARY = "CANARY-secret-8f1c2d"
for d in (HOME, CWD, WORK):
    os.mkdir(d, 0o700)
FAKE = os.path.join(SCRATCH, "fake claude")
with open(FAKE, "w") as f:
    f.write(f'#!/bin/sh\necho launched >> "{SENTINEL}"\nexit 0\n')
os.chmod(FAKE, 0o700)
ENV = {"PATH": "/usr/bin:/bin", "HOME": HOME, "TMPDIR": SCRATCH, "NOKO_CANARY": CANARY,
       "ANTHROPIC_API_KEY": CANARY, "OPENAI_API_KEY": CANARY}
FILE = os.path.join(REPO, "examples", "workflows", "fanout.json")


def tree(root):
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            digest = ""
            if stat.S_ISREG(st.st_mode):
                with open(path, "rb") as fh:
                    digest = hashlib.sha256(fh.read()).hexdigest()
            seen[os.path.relpath(path, root)] = (st.st_mode, st.st_size, digest)
    return seen


def run(args, *, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=20, cwd=CWD, pre=None):
    """Run with an open, never-written stdin; a read of it would hit the timeout."""
    held_read, held_write = os.pipe()  # the write end stays open and unwritten
    try:
        return subprocess.run([EXE, *args], stdin=held_read, stdout=stdout, stderr=stderr,
                              env=ENV, cwd=cwd, preexec_fn=pre, timeout=timeout)
    except subprocess.TimeoutExpired:
        check(False, f"{args[:3]} waited for stdin or hung")
        return subprocess.CompletedProcess(args, -9, b"", b"")
    finally:
        os.close(held_read)
        os.close(held_write)


# --------------------------------------------------------------------------
# 1. Positive discovery: exact bytes, status 0, empty stderr, pipe and file.

before = tree(SCRATCH)
for alias in ("--help", "-h"):
    proc = run([alias])
    check(proc.returncode == 0, f"root {alias}: exit {proc.returncode}")
    check(proc.stderr == b"", f"root {alias}: stderr {proc.stderr!r}")
    check(proc.stdout == EXPECTED, f"root {alias}: pipe bytes differ from the independent index")
    check(structural(proc.stdout) is None, f"root {alias}: structure")
    with open(os.path.join(SCRATCH, "redirected.txt"), "wb") as sink:
        proc = run([alias], stdout=sink)
    with open(os.path.join(SCRATCH, "redirected.txt"), "rb") as fh:
        got = fh.read()
    check(proc.returncode == 0 and proc.stderr == b"", f"root {alias}: regular file status")
    check(got == EXPECTED, f"root {alias}: regular file bytes differ")
after = tree(SCRATCH)
after.pop("redirected.txt", None)
before.pop("redirected.txt", None)
check(before == after, "root help changed the scratch tree")
check(not os.path.exists(SENTINEL) and not os.path.exists(STORE), "root help launched or created a store")
check(os.listdir(HOME) == [] and os.listdir(CWD) == [], "root help wrote HOME or the working directory")
check(b"/Users" not in EXPECTED and b"/Volumes" not in EXPECTED and b"/tmp" not in EXPECTED,
      "index must not hold machine paths")
check(CANARY.encode() not in EXPECTED, "index must not echo the environment")

# --------------------------------------------------------------------------
# 2. Mutation controls: the checkers must reject each defect.

first_end, pieces = blocks_of(EXPECTED)
check(len(pieces) == 18, "18 blocks")
for i, piece in enumerate(pieces):
    deleted = EXPECTED.replace(piece, b"", 1)
    check(deleted != EXPECTED and structural(deleted) is not None, f"deleting block {WANT_IDS[i]} accepted")
    check(deleted != EXPECTED, f"deleting block {WANT_IDS[i]} equals the index")
    doubled = EXPECTED.replace(piece, piece + piece, 1)
    check(structural(doubled) is not None and doubled != EXPECTED, f"duplicating block {WANT_IDS[i]} accepted")
check(structural(EXPECTED.replace(b"noko.pdf.info", b"noko.pdf.pages", 1)) is not None, "wrong ID accepted")
check(structural(EXPECTED + pieces[0]) is not None, "extra block accepted")
check(structural(EXPECTED.replace(b"    auth:    none\n", b"", 1)) is not None, "missing field accepted")
reordered = EXPECTED.replace(pieces[1], b"@@", 1).replace(pieces[2], pieces[1], 1).replace(b"@@", pieces[2], 1)
check(structural(reordered) is not None, "reordered blocks accepted")

# --------------------------------------------------------------------------
# 3. Closed and broken output: status 1, fixed stderr, never a signal death.

closed = run(["--help"], stdout=subprocess.DEVNULL, pre=lambda: os.close(1))
check(closed.returncode == 1, f"closed stdout: exit {closed.returncode}")
check(closed.stderr == b"noko: error: writing the result failed\n", f"closed stdout stderr {closed.stderr!r}")
for alias in ("--help", "-h"):
    read_end, write_end = os.pipe()
    os.close(read_end)
    broken = run([alias], stdout=write_end)
    os.close(write_end)
    check(broken.returncode == 1, f"broken pipe {alias}: exit {broken.returncode}")
    check(broken.stderr == b"noko: error: writing the result failed\n", f"broken pipe {alias}: stderr")

# --------------------------------------------------------------------------
# 4. Narrow help and routing stay as they were.

narrow = run(["ai", "--help"])
check(narrow.returncode == 0 and narrow.stderr == b"" and narrow.stdout.startswith(b"noko ai run:"), "ai --help")
check(b"more commands" not in narrow.stdout and b"noko.workflow" not in narrow.stdout, "ai --help has no index")
for args in (["ai", "run", "--help"], ["ai", "run", "--help", "--claude", "relative"],
             ["unknown-verb", "--help"], ["--version", "--help"]):
    proc = run(args)
    check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout == narrow.stdout, f"{args}: narrow ai help")
    check(proc.stdout != EXPECTED, f"{args}: must not render the index")
check(run(["ai", "-h"]).stdout == narrow.stdout, "ai -h")
version = run(["--version"])
check(re.fullmatch(rb"noko \S+ \(odin\)\n", version.stdout) is not None and version.returncode == 0
      and version.stderr == b"", "--version stays one line")
proc = run([])
check(proc.returncode == 2 and proc.stdout == b"" and b"unknown command" in proc.stderr, "no arguments")
for args in (["unknown-verb"], ["--help=1"], ["--bogus"], ["-x"]):
    proc = run(args)
    check(proc.returncode == 2 and proc.stdout == b"", f"{args}: exit {proc.returncode}")
    check(proc.stdout != EXPECTED, f"{args}: no index")

pdf = run(["pdf", "--help"])
check(pdf.returncode == 0 and pdf.stderr == b"" and pdf.stdout.startswith(b"noko pdf:"), "pdf --help")
for leaf in ("info", "pages", "text"):
    proc = run(["pdf", leaf, "--help"])
    check(proc.returncode == 0 and proc.stdout == pdf.stdout and proc.stderr == b"", f"pdf {leaf} --help")
check(run(["pdf", "-h"]).stdout == pdf.stdout, "pdf -h")

tui_help = run(["tui", "--help"])
check(tui_help.returncode == 0 and tui_help.stderr == b"" and
      tui_help.stdout == b"noko tui --store ROOT --run-id ID\n  j/k move   r refresh   q quit   Redirect output for a plain snapshot.\n",
      "tui --help")

# Dedicated help for routes that provide it (sole --help only, never -h).
DEDICATED = {
    ("workflow", "--help"): b"usage: noko workflow inspect FILE\n",
    ("workflow", "validate", "--help"): b"usage: noko workflow validate [--check-agent] --file FILE\n",
    ("workflow", "run", "--help"): b"usage: noko workflow run [--max-steps N] [--deadline-ms N] [--authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]] FILE\n",
    ("workflow", "run", "--store", "--help"): b"usage: noko workflow run --store ROOT --run-id ID",
    ("workflow", "status", "--help"): b"usage: noko workflow status --store ROOT --run-id ID\n",
    ("workflow", "cancel", "--help"): b"usage: noko workflow cancel --store ROOT --run-id ID\n",
    ("workflow", "resume", "--help"): b"usage: noko workflow resume --store ROOT --run-id ID",
    ("workflow", "review-run", "--help"): b"usage: noko workflow review-run --verify ID --review ID --repair ID --accept ID",
    ("workflow", "serve", "--help"): b"usage: noko workflow serve [--once] FILE\n",
    ("workflow", "model", "inspect", "--help"): b"usage: noko workflow model inspect --store ROOT --run-id ID\n",
    ("workflow", "model", "set", "--help"): b"usage: noko workflow model set --store ROOT --run-id ID",
}
for args, prefix in DEDICATED.items():
    proc = run(list(args))
    check(proc.returncode == 0 and proc.stderr == b"" and proc.stdout.startswith(prefix), f"{args}: dedicated help")
    check(proc.stdout != EXPECTED and proc.stdout != narrow.stdout, f"{args}: distinct from root and ai help")
    again = run(list(args))
    check(again.stdout == proc.stdout, f"{args}: help is deterministic")
# Session status and workflow inspect have no dedicated help: usage, exit 2.
for args in (["session", "status", "--help"], ["workflow", "inspect", "--help"]):
    proc = run(args)
    check(proc.returncode == 2 and proc.stdout == b"", f"{args}: usage exit {proc.returncode}")
    check(proc.stdout != EXPECTED, f"{args}: no index")

# --------------------------------------------------------------------------
# 5. Help and syntax rejection precede every effect, even on valid-looking tails.

GRANT = ["--authorize-launch", "--claude", FAKE, "--workdir", WORK, "--home", HOME]
TAILS = [
    ["workflow", "run", "--store", STORE, "--run-id", "7", *GRANT, FILE, "--help"],
    ["workflow", "run", "--store", STORE, "--run-id", "7", "--help", *GRANT, FILE],
    ["workflow", "run", *GRANT, FILE, "--help"],
    ["workflow", "resume", "--store", STORE, "--run-id", "7", *GRANT, "--help"],
    ["workflow", "cancel", "--store", STORE, "--run-id", "7", "--help"],
    ["workflow", "status", "--store", STORE, "--run-id", "7", "--help"],
    ["workflow", "status", "--help", "--store", STORE, "--run-id", "7"],
    ["workflow", "serve", "--once", "--help"],
    ["workflow", "serve", "--once", FILE, "--help"],
    ["workflow", "model", "set", "--store", STORE, "--run-id", "7", "--if-revision", "0", "--step", "--help"],
    ["workflow", "model", "set", "--step", "--help"],
    ["workflow", "model", "inspect", "--store", STORE, "--run-id", "7", "--help"],
    ["workflow", "review-run", "--verify", "v", "--review", "r", "--repair", "p", "--accept", "a",
     "--authorize-launch", "--review-driver", FAKE, "--workdir", WORK, "--home", HOME, FILE, "--help"],
    ["ai", "run", *GRANT, "--prompt-stdin", "--help"],
    ["ai", "run", *GRANT, "--prompt-stdin", "--help", "--help"],
    ["--store", STORE, "workflow", "run", FILE],
    ["tui", "--store", STORE, "--run-id", "7", "--help"],
    ["session", "status", "7", "--store", STORE, "--help"],
    ["workflow", "run", "--store", STORE, "--run-id", "7", *GRANT, *GRANT, FILE],
    ["workflow", "status", "--store", "--run-id", "7"],
    ["workflow", "status", "--store", STORE, "--run-id"],
    ["ai", "run", "--help", "--help=1"],
    ["pdf", "info", "--help", FILE],
    # Only a sole --help/-h is root discovery; any extra argument must not render the index.
    ["--help", "--help"],
    ["-h", "-h"],
    ["-h", "workflow"],
    ["--help", "extra"],
    ["--help", ""],
    ["", "--help"],
]
snapshot = tree(SCRATCH)
for args in TAILS:
    proc = run(args)
    label = " ".join(args[:4])
    check(proc.returncode in (0, 2), f"{label}...: exit {proc.returncode}")
    check(not os.path.exists(SENTINEL), f"{label}...: launched the fake provider")
    check(not os.path.exists(STORE), f"{label}...: created a store")
    check(tree(SCRATCH) == snapshot, f"{label}...: changed the scratch tree")
    check(os.listdir(HOME) == [] and os.listdir(CWD) == [], f"{label}...: wrote HOME or cwd")
    for stream in (proc.stdout, proc.stderr):
        check(CANARY.encode() not in stream, f"{label}...: echoed a secret")
    check(proc.stdout != EXPECTED, f"{label}...: rendered the root index")

if FAILS:
    print(f"{len(FAILS)} discovery check(s) failed", file=sys.stderr)
    sys.exit(1)
print("discovery checks ok")
