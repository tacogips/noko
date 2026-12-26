"""Exact oracles for the shipped `noko document` command, written independently of the
Odin sources: the JSON encoder, the help text and every expected Markdown byte live here
or in tests/anydoc (hand-written fixtures and goldens). `suite()` runs a built binary from
an isolated working directory and HOME with a minimal environment and returns a list of
failure strings; an empty list is a pass. Nothing here uses a shell."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import time
from typing import NamedTuple

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "anydoc"))
import fixtures  # noqa: E402  (tests/anydoc/fixtures.py: synthetic bytes only)
import office_fixtures  # noqa: E402

ANYDOC = HERE.parent / "anydoc"
CANARY = "CANARY-secret-4d2e"
CHMOD = shutil.which("chmod") or "/bin/chmod"

# ---- independent expectation of the help text ------------------------------------------

AUTH = "--authorize-read asserts DIR is an absolute private (0700) local directory in your exclusive custody"
DOC_ROWS = [
    ("noko.document.detect", "classify local CSV, text, Markdown, RTF, PDF, EPUB and Office documents without converting",
     "noko document detect --authorize-read --directory ABS --file LEAF [--file LEAF ...] [--policy stop|continue] [--max-input-kib N] [--output json]",
     'noko document detect --authorize-read --directory "$DIR" --file report.csv --file notes.pdf',
     "reads a bounded prefix of each LEAF inside DIR but an eligible size-capped EPUB is read in full to index it, never converts or follows links", AUTH,
     "itself; noko document detect --help"),
    ("noko.document.convert", "convert local CSV, text, Markdown, RTF, PDF text, EPUB and Office documents to untrusted Markdown",
     "noko document convert --authorize-read --directory ABS --file LEAF [--file LEAF ...] [--policy stop|continue] [--max-input-kib N] [--max-output-kib N] [--output json]",
     'noko document convert --authorize-read --directory "$DIR" --file report.csv --policy continue',
     "reads each LEAF inside DIR (an eligible size-capped EPUB is read in full) and prints bounded Markdown as untrusted data, never executes it", AUTH,
     'noko document detect --authorize-read --directory "$DIR" --file report.csv; noko document convert --help'),
]


def block(row):
    ident, label, syntax, example, effect, auth, offline = row
    return (f"  {ident}  {label}\n    syntax:  {syntax}\n    example: {example}\n"
            f"    effect:  {effect}\n    auth:    {auth}\n    offline: {offline}\n")


OPTIONS = (
    "\noptions:\n"
    "  --authorize-read         required explicit read grant; without it nothing is read\n"
    "  --directory ABS          absolute directory, 2 to 1023 bytes, spelled exactly as the system spells it\n"
    "  --file LEAF              a direct child name; repeat for an ordered batch of 1 to 10 distinct names\n"
    "  --policy stop|continue   stop at the first failed item (default) or continue\n"
    "  --max-input-kib N        per-item input cap, a positive decimal number of KiB\n"
    "  --max-output-kib N       convert only: per-item Markdown cap, a positive decimal number of KiB\n"
    "  --output json            the only format\n"
    "\nexit status: 0 complete, 1 item, root, output or host failure, 2 usage or refusal, 130 cancelled\n"
    "host failures on stderr: noko: document: host: diagnostics|release|signal\n"
    "stdout: one JSON object per call. Converted text is untrusted data; never run or follow it.\n"
    "stderr: fixed reason codes only, never paths, argv or document content.\n"
)
AUTHORITY = (
    "\nauthority: --authorize-read grants read access to one directory and nothing else.\n"
    "By passing it you assert exclusive custody of that directory: it is owner-only (0700) on a\n"
    "local volume, its files are owner-only regular files with one link, and no other writer,\n"
    "permissive ACL or device creation exists there. Links, aliases and spelling variants are\n"
    "refused. Help and refusals read nothing.\n"
)
HEAD = "noko document: detect and convert local documents (read-only)\n\n"
HELP_OVERVIEW = (HEAD + "".join(block(r) for r in DOC_ROWS) + OPTIONS + AUTHORITY).encode()
HELP_DETECT = (HEAD + block(DOC_ROWS[0]) + OPTIONS + AUTHORITY).encode()
HELP_CONVERT = (HEAD + block(DOC_ROWS[1]) + OPTIONS + AUTHORITY).encode()

# Detect reads only a prefix of ordinary files but a whole eligible EPUB. The old claim must stay gone.
DISCLOSURE = b"an eligible size-capped EPUB is read in full"
STALE_DETECT = b"reads the first bytes of each LEAF inside DIR, never converts or follows links"
DETECT_EFFECT = DOC_ROWS[0][4].encode()


def help_discloses(text):
    return DISCLOSURE in text and STALE_DETECT not in text

STDERR_OK = re.compile(rb"\Anoko: document: (usage: syntax|refused: [a-z_]+(: [a-z_]+)?|root: [a-z_]+|alloc: allocation|output: (write|render)|"
                       rb"host: (diagnostics|release|signal))\n\Z")


def check_stderr_codes():
    """The accepted host lines and what must stay refused. Returns failure strings."""
    fails = []
    for code in (b"diagnostics", b"release", b"signal"):
        line = b"noko: document: host: " + code + b"\n"
        if not STDERR_OK.match(line):
            fails.append(f"{line!r} refused")
    good = b"noko: document: host: release"
    for bad in (b"noko: document: host: other\n", good + b": /private/x\n", good + b" SECRET\n",
                good + b"\n" + good + b"\n", good + b"\nx\n", good):
        if STDERR_OK.match(bad):
            fails.append(f"{bad!r} accepted")
    return fails

# ---- independent JSON encoder ------------------------------------------------------------


def jstr(text):
    out = ['"']
    for ch in text:
        o = ord(ch)
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif o < 0x20 or o == 0x7F:
            out.append("\\u%04x" % o)
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def expected_result(op, items, reason, usage):
    """items: ('fail', name) | ('ok', fmt, input_bytes) | ('md', fmt, input_bytes, bytes, truncated)"""
    result = "classification" if op == "detect" else "markdown"
    done = len(items)
    failed = sum(1 for i in items if i[0] == "fail")
    parts = []
    for index, item in enumerate(items):
        if item[0] == "fail":
            parts.append('{"index":%d,"failure":%s}' % (index, jstr(item[1])))
        elif item[0] == "ok":
            parts.append('{"index":%d,"format":%s,"input_bytes":%d}' % (index, jstr(item[1]), item[2]))
        else:
            parts.append('{"index":%d,"format":%s,"input_bytes":%d,"untrusted":true,"truncated":%s,"markdown":%s}'
                         % (index, jstr(item[1]), item[2], "true" if item[4] else "false", jstr(item[3].decode("utf-8"))))
    usage_text = '{"input":%d,"output":%d,"work":%d,"reads":%d,"pages":%d}' % tuple(usage)
    text = ('{"id":"noko.document.%s","version":1,"result":%s,"reason":%s,"completed":%d,"succeeded":%d,"failed":%d,"usage":%s,"items":[%s]}\n'
            % (op, jstr(result), jstr(reason), done, done - failed, failed, usage_text, ",".join(parts)))
    return text.encode()


def usage_of(stdout):
    """Counters are the Budget of the run: integers in declaration order. Their values are the
    implementation's accounting; the structure and order are checked here."""
    try:
        doc = json.loads(stdout.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        return None
    usage = doc.get("usage")
    if not isinstance(usage, dict) or list(usage) != ["input", "output", "work", "reads", "pages"]:
        return None
    if not all(isinstance(v, int) and not isinstance(v, bool) and v >= 0 for v in usage.values()):
        return None
    if list(doc) != ["id", "version", "result", "reason", "completed", "succeeded", "failed", "usage", "items"]:
        return None
    return list(usage.values())


# ---- fixtures -------------------------------------------------------------------------------

CASES = []
for table in ("cases.txt", "office_cases.txt"):
    for raw in (ANYDOC / table).read_text().splitlines():
        line = raw.strip()
        if line and not line.startswith("#"):
            CASES.append(line.split())


def snake(name):
    return name.lower()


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
            seen[os.path.relpath(path, root)] = (st.st_mode, st.st_size, digest, os.readlink(path) if stat.S_ISLNK(st.st_mode) else "")
    return seen


def make_private(path):
    path.mkdir(mode=0o700, parents=False)
    os.chmod(path, 0o700)
    return path


def build_fixtures(fx):
    fixtures.build(fx)
    extras = {
        "a1024.txt": b"a" * 1024,
        "a1025.txt": b"a" * 1025,
        "jp400.txt": ("日" * 400).encode(),
        "cr.txt": b"x\r\ny\r\n",
    }
    for name, data in extras.items():
        p = fx / name
        p.write_bytes(data)
        os.chmod(p, 0o600)
    return {**fixtures.FILES, **fixtures.EPUB_FILES, **office_fixtures.files(), **extras}


# ---- the suite --------------------------------------------------------------------------------

SECTIONS = ("help", "refusals", "convert", "detect", "policy", "kib", "root", "pipes", "release", "cancel")


LIMIT = 1800


def interrupted(argv, delay, popen=subprocess.Popen, sleep=time.sleep, **options):
    """Starts `argv`, sends SIGINT after `delay` seconds and returns (exit, stdout,
    stderr). The child is owned until it is reaped: any failure abandons it and then
    propagates as it was."""
    proc = popen(argv, **options)
    try:
        sleep(delay)
        proc.send_signal(signal.SIGINT)
        out, err = proc.communicate(timeout=LIMIT)
    except BaseException as error:
        abandon(proc, error)
        raise
    return proc.returncode, out, err


def abandon(proc, error):
    """Kills, drains and reaps an owned child. Each step runs whether or not the one
    before it worked; a failure is noted on `error` and never replaces it."""

    def attempt(step, action):
        try:
            action()
        except BaseException as failure:
            error.add_note(f"cleanup {step}: {failure!r}")
            return False
        return True

    def kill_live():
        if proc.poll() is None:
            proc.kill()

    attempt("kill", kill_live)
    if attempt("drain", lambda: proc.communicate(timeout=LIMIT)):
        return
    for name in ("stdin", "stdout", "stderr"):
        pipe = getattr(proc, name, None)
        if pipe is not None:
            attempt(f"close {name}", pipe.close)
    attempt("wait", lambda: proc.wait(timeout=LIMIT))


class _Pipe:
    def __init__(self, broken):
        self.broken, self.closes = broken, 0

    def close(self):
        self.closes += 1
        if self.broken:
            raise OSError("bad descriptor")


class _Child:
    """A scripted process: what `interrupted` calls, counted."""

    def __init__(self, fault):
        self.fault, self.kills, self.reaps, self.signals, self.drains = fault, 0, 0, 0, 0
        self.waits = []
        self.returncode = 0 if fault == "exited" else None
        self.stdin, self.stdout, self.stderr = None, _Pipe(fault == "drain"), _Pipe(False)

    def send_signal(self, number):
        self.signals += 1
        if self.fault in ("signal", "exited"):
            raise OSError("no such process")

    def communicate(self, timeout):
        self.drains += 1
        if self.fault in ("timeout", "drain") and self.drains == 1:
            raise subprocess.TimeoutExpired("child", timeout)
        if self.fault == "drain":
            raise OSError("read failed")  # nothing was reaped
        self._reap()
        return b"out", b"err"

    def wait(self, timeout):
        self.waits.append(timeout)
        self._reap()
        return self.returncode

    def _reap(self):
        if self.returncode is None:
            self.returncode = -signal.SIGKILL if self.kills else 130
        self.reaps += 1

    def poll(self):
        return self.returncode

    def kill(self):
        self.kills += 1


def check_interrupted():
    """The owned child under a timeout, a failing drain, a failing signal, a child that
    had exited already and a normal completion. Returns the failures."""
    fails = []
    for fault, kills, drains, raised in (("timeout", 1, 2, subprocess.TimeoutExpired),
                                         ("drain", 1, 2, subprocess.TimeoutExpired),
                                         ("signal", 1, 1, OSError), ("exited", 0, 1, OSError), ("none", 0, 1, None)):
        child = _Child(fault)
        seen, result, notes = None, None, []
        try:
            result = interrupted(["child"], 0, popen=lambda argv: child, sleep=lambda seconds: None)
        except (subprocess.TimeoutExpired, OSError) as error:
            seen = type(error)
            notes = getattr(error, "__notes__", [])
        if seen is not raised:
            fails.append(f"{fault}: raised {seen}, want {raised}")
        if (child.kills, child.drains, child.reaps) != (kills, drains, 1):
            fails.append(f"{fault}: {child.kills} kills, {child.drains} drains, {child.reaps} reaps, want {kills}, {drains}, 1")
        # A separate bounded wait and closed pipes only when the drain did not reap.
        waits = [LIMIT] if fault == "drain" else []
        closes = (1, 1) if fault == "drain" else (0, 0)
        if child.waits != waits or (child.stdout.closes, child.stderr.closes) != closes:
            fails.append(f"{fault}: waits {child.waits} closes {child.stdout.closes},{child.stderr.closes}")
        visible = any("cleanup drain" in n for n in notes) and any("cleanup close stdout" in n for n in notes)
        if visible != (fault == "drain") or (fault != "drain" and notes):
            fails.append(f"{fault}: cleanup notes {notes}")
        if fault == "none" and result != (130, b"out", b"err"):
            fails.append(f"none: result {result}")
    return fails


class Seen(NamedTuple):
    """What one judged command did. `want` is the expected stdout of a successful
    case (None when its usage was unreadable) or the expected stderr line of a refusal."""
    what: str
    returncode: int
    stdout: bytes
    stderr: bytes
    want: object


def suite(binary, work, label, only=None, log=None, observed=None):
    """Run the checks against `binary`. `work` is an existing private scratch directory.
    `observed`, a list, receives one Seen for each success and refusal case."""
    only = set(only or SECTIONS)
    fails = []

    def check(cond, what):
        if not cond:
            fails.append(f"{label}: {what}")
            if log:
                print(f"FAIL {label}: {what}", file=log, flush=True)

    base = make_private(Path(work) / f"cli-{label}")
    fx = make_private(base / "fx")
    home = make_private(base / "home")
    cwd = make_private(base / "cwd")
    tmp = make_private(base / "tmp")
    files = build_fixtures(fx)
    directory = os.path.realpath(fx)
    env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "TMPDIR": str(tmp), "NOKO_CANARY": CANARY,
           "ANTHROPIC_API_KEY": CANARY, "OPENAI_API_KEY": CANARY}
    before = {"fx": tree(fx), "home": tree(home), "cwd": tree(cwd)}

    def run(args, *, stdout=subprocess.PIPE, pre=None, timeout=LIMIT, fixed_cwd=None):
        return subprocess.run([str(binary), *args], stdin=subprocess.DEVNULL, stdout=stdout, stderr=subprocess.PIPE,
                              env=env, cwd=fixed_cwd or cwd, preexec_fn=pre, timeout=timeout)

    def doc(verb, names, *opts, d=None, auth=True):
        args = ["document", verb]
        if auth:
            args.append("--authorize-read")
        args += ["--directory", d if d is not None else directory]
        for n in names:
            args += ["--file", n]
        return args + list(opts)

    def stderr_clean(proc, what, names=()):
        err = proc.stderr
        check(err == b"" or STDERR_OK.match(err) is not None, f"{what}: stderr not a fixed code: {err[:120]!r}")
        # Runtime roots (the private temp, HOME and the resolved parents of each) plus the
        # well-known macOS top-level directories.
        roots = {str(p).encode() for p in (directory, home, tmp, Path(directory).resolve(), Path(tmp).resolve())}
        for secret in (*sorted(roots), CANARY.encode(), b"/Users", b"/Volumes", b"/private"):
            check(secret not in err, f"{what}: stderr leaks {secret!r}")
        for n in names:
            check(len(n) < 3 or n.encode() not in err, f"{what}: stderr leaks the leaf {n!r}")

    def success(proc, what, op, items, reason="complete", exit_code=0, names=()):
        check(proc.returncode == exit_code, f"{what}: exit {proc.returncode} want {exit_code}: {proc.stderr[:200]!r}")
        check(proc.stderr == b"", f"{what}: stderr {proc.stderr[:200]!r}")
        usage = usage_of(proc.stdout)
        check(usage is not None, f"{what}: usage or key order malformed: {proc.stdout[:200]!r}")
        if observed is not None:
            want = None if usage is None else expected_result(op, items, reason, usage)
            observed.append(Seen(what, proc.returncode, proc.stdout, proc.stderr, want))
        if usage is not None:
            want = expected_result(op, items, reason, usage)
            check(proc.stdout == want, f"{what}: stdout differs\n got  {proc.stdout[:400]!r}\n want {want[:400]!r}")
            md = sum(len(i[3]) for i in items if i[0] == "md")
            check(usage[1] >= md, f"{what}: output counter {usage[1]} below emitted {md}")
        check(proc.stdout.endswith(b"}\n") and proc.stdout.count(b"\n") == 1, f"{what}: not one compact line")

    def refused(proc, what, code, exit_code=2):
        if observed is not None:
            observed.append(Seen(what, proc.returncode, proc.stdout, proc.stderr, code))
        check(proc.returncode == exit_code, f"{what}: exit {proc.returncode} want {exit_code}")
        check(proc.stdout == b"", f"{what}: stdout {proc.stdout[:120]!r}")
        check(proc.stderr == code.encode() + b"\n" if isinstance(code, str) else False, f"{what}: stderr {proc.stderr!r} want {code!r}")
        stderr_clean(proc, what)

    # ---- help: deterministic, effect free, exact -------------------------------------------------
    if "help" in only:
        for args, want in ((["document", "--help"], HELP_OVERVIEW), (["document", "-h"], HELP_OVERVIEW),
                           (["document", "detect", "--help"], HELP_DETECT), (["document", "detect", "-h"], HELP_DETECT),
                           (["document", "convert", "--help"], HELP_CONVERT), (["document", "convert", "-h"], HELP_CONVERT)):
            p = run(args)
            check(p.returncode == 0 and p.stderr == b"" and p.stdout == want, f"help {args}: exit {p.returncode}, bytes differ")
            check(run(args).stdout == p.stdout, f"help {args}: not deterministic")
        for verb, want in (("detect", HELP_DETECT), ("convert", HELP_CONVERT)):
            out = run(["document", verb, "--help"]).stdout
            check(DISCLOSURE in out and STALE_DETECT not in out, f"{verb} help lacks the EPUB read-in-full statement")
            check(not help_discloses(want.replace(DISCLOSURE, b"", 1)), f"{verb} help without the statement accepted")
        stale = HELP_DETECT.replace(DETECT_EFFECT, STALE_DETECT, 1)
        check(DETECT_EFFECT in HELP_DETECT and not help_discloses(stale), "restored prefix-only detect help accepted")
        root = run(["--help"])
        for row in DOC_ROWS:
            check(block(row).encode() in root.stdout, f"root help lacks the {row[0]} block")
        check(b"noko document --help" in root.stdout, "root help does not point to document help")
        for n, a in enumerate((["document", "--help", "x"], ["document", "detect", "--help", "--file", "a"], ["document"],
                               ["document", "-h", "-h"])):
            p = run(a)
            refused(p, f"mixed help {a}", "noko: document: usage: syntax")

    # ---- refusals: exit 2, nothing on stdout, a fixed code, the directory never touched -----------------
    if "refusals" in only:
        missing_dir = os.path.join(directory, "does-not-exist")  # reaching the host would give exit 1 (root)
        base_args = ["--directory", missing_dir, "--file", "a.csv"]
        matrix = [
            (["document"], "noko: document: usage: syntax"),
            (["document", "frobnicate", "--authorize-read", *base_args], "noko: document: usage: syntax"),
            (["document", "convert", *base_args], "noko: document: refused: no_grant"),
            (["document", "detect", *base_args], "noko: document: refused: no_grant"),
            (["document", "detect", "--directory", missing_dir, "--file", "春.epub"], "noko: document: refused: no_grant"),
            (["document", "convert", "--directory", missing_dir, "--file", "春.epub"], "noko: document: refused: no_grant"),
            (["document", "convert", "--authorize-read", "--authorize-read", *base_args], "noko: document: usage: syntax"),
            (["document", "convert", "--authorize-read", "--directory", missing_dir], "noko: document: refused: batch_length"),
            (["document", "convert", "--authorize-read", "--file", "a.csv"], "noko: document: usage: syntax"),
            (["document", "convert", "--authorize-read", *base_args, "--policy", "stop", "--policy", "continue"], "noko: document: refused: duplicate_field"),
            (["document", "convert", "--authorize-read", *base_args, "--output", "json", "--output", "json"], "noko: document: refused: duplicate_field"),
            (["document", "convert", "--authorize-read", *base_args, "--max-input-kib", "1", "--max-input-kib", "2"], "noko: document: refused: duplicate_field"),
            (["document", "convert", "--authorize-read", *base_args, "--max-output-kib", "1", "--max-output-kib", "2"], "noko: document: refused: duplicate_field"),
            (["document", "detect", "--authorize-read", *base_args, "--max-output-kib", "1"], "noko: document: refused: wrong_operation"),
            (["document", "convert", "--authorize-read", *base_args, "--max-input-kib", "250001"], "noko: document: refused: bad_value"),
            (["document", "convert", "--authorize-read", *base_args, "--max-output-kib", "7813"], "noko: document: refused: bad_value"),
            (["document", "convert", "--authorize-read", "--directory", missing_dir, "--file", "a/b"], "noko: document: refused: rejected: bad_name"),
            (["document", "convert", "--authorize-read", "--directory", missing_dir, "--file", ".."], "noko: document: refused: rejected: bad_name"),
            (["document", "convert", "--authorize-read", "--directory", missing_dir, "--file", "a:b"], "noko: document: refused: rejected: bad_name"),
            (["document", "convert", "--authorize-read", "--directory", missing_dir, "--file", "a\x01b"], "noko: document: refused: rejected: bad_name"),
            (["document", "convert", "--authorize-read", "--directory", missing_dir, "--file", "a\udcff"], "noko: document: refused: rejected: bad_name"),
            (["document", "convert", "--authorize-read", "--directory", missing_dir, "--file", "a\x7f"], "noko: document: refused: rejected: bad_name"),
            (["document", "convert", "--authorize-read", "--directory", missing_dir, "--file", "a\u0085b"], "noko: document: refused: rejected: bad_name"),
            (["document", "convert", "--authorize-read", "--directory", directory + "/\udcff", "--file", "a"], "noko: document: refused: bad_directory"),
            (["document", "convert", "--authorize-read", "--directory", directory + "/a\x01", "--file", "a"], "noko: document: refused: bad_directory"),
            (["document", "convert", "--authorize-read", "--directory", missing_dir, "--file", "a", "--file", "a"], "noko: document: refused: rejected: duplicate_name"),
            (["document", "convert", "--authorize-read", "--directory", missing_dir, "--file", "ok", "--file", "../x"], "noko: document: refused: rejected: bad_name"),
            (["document", "convert", "--authorize-read", "--directory", "relative", "--file", "a"], "noko: document: refused: bad_directory"),
            (["document", "convert", "--authorize-read", "--directory", "/", "--file", "a"], "noko: document: refused: bad_directory"),
            (["document", "convert", "--authorize-read", "--directory", directory + "/", "--file", "a"], "noko: document: refused: bad_directory"),
            (["document", "convert", "--authorize-read", "--directory", directory + "//x", "--file", "a"], "noko: document: refused: bad_directory"),
            (["document", "convert", "--authorize-read", "--directory", directory + "/./x", "--file", "a"], "noko: document: refused: bad_directory"),
            (["document", "convert", "--authorize-read", "--directory", directory + "/../x", "--file", "a"], "noko: document: refused: bad_directory"),
            (["document", "convert", "--authorize-read", "--directory", directory + "/a\\b", "--file", "a"], "noko: document: refused: bad_directory"),
            (["document", "convert", "--authorize-read", "--directory", directory + "/a:b", "--file", "a"], "noko: document: refused: bad_directory"),
            (["document", "convert", "--authorize-read", "--directory", "/" + "a" * 1023, "--file", "a"], "noko: document: refused: bad_directory"),
        ]
        for args, code in matrix:
            refused(run(args), f"refusal {args[1:3]} {code[-24:]}", code)
        # Invalid syntax, including every override-shaped flag, stays usage.
        for tail in (["--converter", "x"], ["--url", "http://x"], ["--provider", "p"], ["--shell"], ["--environment", "A=B"],
                     ["--file=a.csv"], ["--directory=" + missing_dir], ["--policy", "later"], ["--output", "text"], ["--output"],
                     ["--max-input-kib", "0"], ["--max-input-kib", "01"], ["--max-input-kib", "+1"], ["--max-input-kib", "1e3"],
                     ["--max-input-kib", "18446744073709551616"], ["--max-output-kib", "-1"], ["--"], ["stray"], ["-x"],
                     ["--file", "--authorize-read"], ["--file", "-a"]):
            refused(run(["document", "convert", "--authorize-read", *base_args, *tail]), f"syntax {tail}", "noko: document: usage: syntax")
        # Empty, 10, 11 and 51 names against a real private directory.
        names = [f"n{i:02d}.txt" for i in range(51)]
        for count, want in ((10, None), (11, "noko: document: refused: rejected: bad_count"), (51, "noko: document: refused: batch_length")):
            p = run(doc("detect", names[:count], "--policy", "continue"))
            if want:
                refused(p, f"{count} names", want)
            else:
                check(p.returncode == 1 and p.stdout.count(b'"failure":"io"') == 10, f"10 missing names: exit {p.returncode}")
        # 65 slots cannot be exceeded.
        p = run(["document", "detect", "--authorize-read", "--directory", directory] + ["--file", "x"] * 65)
        refused(p, "slot capacity", "noko: document: usage: syntax")

    # ---- convert: Japanese, escapes, CSV, RTF, PDF, malformed, locked, unsupported, special files --------
    if "convert" in only:
        batch = []
        for row in CASES:
            batch.append(row)
        for start in range(0, len(batch), 10):
            chunk = batch[start:start + 10]
            names = [r[0] for r in chunk]
            p = run(doc("convert", names, "--policy", "continue"))
            items = []
            for name, fmt, failure, golden in chunk:
                if failure != "None":
                    items.append(("fail", snake(failure)))
                else:
                    data = (ANYDOC / "golden" / golden).read_bytes()
                    items.append(("md", snake(fmt), len(files[name]), data, False))
            failures = sum(1 for i in items if i[0] == "fail")
            success(p, f"convert {names[0]}..", "convert", items, exit_code=1 if failures else 0, names=names)
            stderr_clean(p, f"convert {names[0]}..", names)
        # The literal contract values, not read from a golden.
        p = run(doc("convert", ["three.pdf"]))
        success(p, "three.pdf", "convert", [("md", "pdf", len(files["three.pdf"]), b"Alpha One\nBeta Two\nGamma Three", False)])
        p = run(doc("convert", ["basic.csv"]))
        success(p, "basic.csv", "convert", [("md", "csv", 20, b"| name | value |\n| --- | --- |\n| alpha | 42 |", False)])
        p = run(doc("convert", ["jp.txt", "japanese.csv"]))
        success(p, "japanese", "convert", [("md", "text", 9, "日本語".encode(), False),
                                           ("md", "csv", len(files["japanese.csv"]), "| 名前 | 値 |\n| --- | --- |\n| 日本語 | 42 |".encode(), False)])
        p = run(doc("convert", ["sample.rtf"]))
        success(p, "sample.rtf", "convert", [("md", "rtf", len(files["sample.rtf"]), "Café and ☃ é end\nSecond line".encode(), False)])
        # EPUB: the literal contract text of the spring book (spine A, B, A; B stored first).
        p = run(doc("convert", ["春.epub"]))
        success(p, "春.epub", "convert", [("md", "epub", len(files["春.epub"]), "春\n\n海\n\n春".encode(), False)], names=["春.epub"])
        # A failing book is a closed item failure at exit 1, with no parser text or leaf name.
        for name, code in (("badopf.epub", "malformed"), ("flags1.epub", "unsupported"), ("empty.epub", "missing_text")):
            p = run(doc("convert", [name]))
            success(p, name, "convert", [("fail", code)], reason="stopped", exit_code=1, names=[name])
            stderr_clean(p, name, [name])
            for leak in (b"container", b"mimetype", b"opf", b"xhtml", b"zip"):
                check(leak not in p.stdout.lower(), f"{name}: stdout leaks {leak!r}")
        # Escaping: tab, quote, backslash and a control character survive as data.
        p = run(doc("convert", ["quoted.csv"]))
        got = json.loads(p.stdout.decode()) if p.returncode == 0 else {}
        check(got.get("items", [{}])[0].get("untrusted") is True, "converted content is not marked untrusted")
        check(b'"markdown":' in p.stdout and b'\\"' in p.stdout, "quote in content is not escaped")
        stderr_clean(p, "quoted.csv")

    # ---- detect ------------------------------------------------------------------------------------------
    if "detect" in only:
        names = ["basic.csv", "notes.txt", "readme.md", "sample.rtf", "three.pdf", "japanese.csv", "sheet.xlsx", "noext", "missing.csv", "link.csv"]
        p = run(doc("detect", names, "--policy", "continue"))
        items = [("ok", "csv", len(files["basic.csv"])), ("ok", "text", len(files["notes.txt"])), ("ok", "markdown", len(files["readme.md"])),
                 ("ok", "rtf", len(files["sample.rtf"])), ("ok", "pdf", len(files["three.pdf"])), ("ok", "csv", len(files["japanese.csv"])),
                 ("ok", "excel", len(files["sheet.xlsx"])), ("fail", "unsupported"), ("fail", "io"), ("fail", "denied")]
        success(p, "detect batch", "detect", items, exit_code=1, names=names)
        check(b"markdown\":" not in p.stdout.replace(b'"format":"markdown"', b""), "detect printed converted content")
        check(b"untrusted" not in p.stdout, "detect printed a conversion marker")
        # A book is classified without conversion; a spoofed or flagged first member is unsupported.
        names = ["春.epub", "Mixed.EpUb", "badcrc.epub", "book.epub", "flags8.epub", "renamed.txt", "badopf.epub"]
        p = run(doc("detect", names, "--policy", "continue"))
        items = [("ok", "epub", len(files["春.epub"])), ("ok", "epub", len(files["Mixed.EpUb"])), ("ok", "epub", len(files["badcrc.epub"])),
                 ("fail", "unsupported"), ("fail", "unsupported"), ("fail", "unsupported"), ("fail", "malformed")]
        success(p, "detect books", "detect", items, exit_code=1, names=names)
        check(b"untrusted" not in p.stdout and b'"markdown"' not in p.stdout, "detect printed book content")
        stderr_clean(p, "detect books", names)

    # ---- policy -----------------------------------------------------------------------------------------------
    if "policy" in only:
        names = ["basic.csv", "missing.csv", "notes.txt"]
        stop = run(doc("convert", names))
        success(stop, "stop policy", "convert",
                [("md", "csv", 20, b"| name | value |\n| --- | --- |\n| alpha | 42 |", False), ("fail", "io")], reason="stopped", exit_code=1)
        explicit = run(doc("convert", names, "--policy", "stop"))
        check(explicit.stdout == stop.stdout, "explicit stop differs from the default")
        cont = run(doc("convert", names, "--policy", "continue"))
        success(cont, "continue policy", "convert",
                [("md", "csv", 20, b"| name | value |\n| --- | --- |\n| alpha | 42 |", False), ("fail", "io"),
                 ("md", "text", len(files["notes.txt"]), (ANYDOC / "golden/notes.out").read_bytes(), False)], exit_code=1)
        # A failing last item with nothing after it is still stopped under Stop.
        last = run(doc("convert", ["basic.csv", "missing.csv"]))
        check(last.returncode == 1 and b'"reason":"stopped"' in last.stdout, "last failure under stop")
        # Order is the argument order, not directory or alphabetical order.
        rev = run(doc("detect", ["notes.txt", "basic.csv"]))
        check(rev.returncode == 0 and rev.stdout.index(b'"format":"text"') < rev.stdout.index(b'"format":"csv"'), "batch order not preserved")

    # ---- KiB boundaries ------------------------------------------------------------------------------------------
    if "kib" in only:
        ok = run(doc("convert", ["a1024.txt"], "--max-input-kib", "1"))
        success(ok, "input at 1 KiB", "convert", [("md", "text", 1024, b"a" * 1024, False)])
        over = run(doc("convert", ["a1025.txt"], "--max-input-kib", "1"))
        success(over, "input at 1 KiB + 1", "convert", [("fail", "limit")], reason="stopped", exit_code=1)
        edge = run(doc("convert", ["a1024.txt"], "--max-output-kib", "1"))
        success(edge, "output at 1 KiB", "convert", [("md", "text", 1024, b"a" * 1024, False)])
        cut = run(doc("convert", ["a1025.txt"], "--max-output-kib", "1"))
        success(cut, "output at 1 KiB + 1", "convert", [("md", "text", 1025, b"a" * 1024, True)])
        utf = run(doc("convert", ["jp400.txt"], "--max-output-kib", "1"))
        success(utf, "UTF-8 cut on a scalar boundary", "convert", [("md", "text", 1200, ("日" * 341).encode(), True)])
        # A longer book is cut on a scalar boundary at the output cap and marked truncated.
        book_cut = run(doc("convert", ["long.epub"], "--max-output-kib", "1"))
        success(book_cut, "book at 1 KiB output", "convert", [("md", "epub", len(files["long.epub"]), ("あ" * 341).encode(), True)])
        book_full = run(doc("convert", ["long.epub"]))
        success(book_full, "book at the default output", "convert", [("md", "epub", len(files["long.epub"]), ("あ" * 2000).encode(), False)])
        top = run(doc("detect", ["a1024.txt"], "--max-input-kib", "250000"))
        check(top.returncode == 0, "the input ceiling in KiB is accepted")

    # ---- root authority ---------------------------------------------------------------------------------------------
    if "root" in only:
        def root_fail(args, what, codes=("alias",), *, timeout=LIMIT):
            p = run(args, timeout=timeout)
            check(p.returncode == 1 and p.stdout == b"", f"{what}: exit {p.returncode}, stdout {p.stdout[:80]!r}")
            check(any(p.stderr == f"noko: document: root: {c}\n".encode() for c in codes), f"{what}: stderr {p.stderr!r} want one of {codes}")
            stderr_clean(p, what)

        link = base / "dirlink"
        os.symlink(directory, link)
        root_fail(doc("detect", ["basic.csv"], d=str(link)), "symlinked directory", codes=("alias", "open"))
        inner = base / "linked-parent"
        os.symlink(os.path.dirname(directory), inner)
        root_fail(doc("detect", ["basic.csv"], d=str(inner / os.path.basename(directory))), "symlinked ancestor", codes=("alias", "open"))
        spelled = os.path.abspath(fx)
        if spelled != directory:
            root_fail(doc("detect", ["basic.csv"], d=spelled), "alias spelling of the directory", codes=("alias", "open"))
        pub = make_private(base / "pub")
        os.chmod(pub, 0o755)
        (pub / "a.csv").write_bytes(b"a,b\n")
        root_fail(doc("detect", ["a.csv"], d=os.path.realpath(pub)), "public directory", codes=("bad_directory",))
        root_fail(doc("detect", ["passwd"], d="/usr"), "directory owned by another user", codes=("bad_directory",))
        root_fail(doc("detect", ["x"], d=directory + "/basic.csv"), "a file as the directory", codes=("open", "alias"))
        root_fail(doc("detect", ["x"], d=directory + "/missing-dir"), "a missing directory", codes=("open",))
        # Nonlocal volume: the automounted home map on a Mac is never MNT_LOCAL.
        auto = "/System/Volumes/Data/home"
        if os.path.isdir(auto):
            root_fail(doc("detect", ["x"], d=auto), "nonlocal mount",
                      codes=("not_local", "alias", "indeterminate", "open"), timeout=10)
        # Extended ACL on the directory and on a child.
        acl_dir = make_private(base / "acl-dir")
        (acl_dir / "a.csv").write_bytes(b"a,b\n")
        os.chmod(acl_dir / "a.csv", 0o600)
        r = subprocess.run([CHMOD,"+a", "everyone deny delete", str(acl_dir)], capture_output=True)
        check(r.returncode == 0, "could not create the ACL fixture on a directory")
        root_fail(doc("detect", ["a.csv"], d=os.path.realpath(acl_dir)), "ACL on the directory", codes=("acl",))
        subprocess.run([CHMOD,"-N", str(acl_dir)], capture_output=True)  # lets Raven remove the fixture
        acl_child = make_private(base / "acl-child")
        (acl_child / "a.csv").write_bytes(b"a,b\n")
        os.chmod(acl_child / "a.csv", 0o600)
        (acl_child / "b.csv").write_bytes(b"a,b\n")
        os.chmod(acl_child / "b.csv", 0o600)
        r = subprocess.run([CHMOD,"+a", "everyone deny delete", str(acl_child / "b.csv")], capture_output=True)
        check(r.returncode == 0, "could not create the ACL fixture on a file")
        root_fail(doc("detect", ["a.csv", "b.csv"], d=os.path.realpath(acl_child)), "ACL on a later child", codes=("acl",))
        # The ACL check comes before any data is read: a clean prefix is not reported either.
        clean = run(doc("detect", ["a.csv"], d=os.path.realpath(acl_child)))
        check(clean.returncode == 0, "a child without an ACL is refused because of its sibling")
        subprocess.run([CHMOD,"-N", str(acl_child / "b.csv")], capture_output=True)  # lets Raven remove the fixture
        # Case or normalization alias of an existing child, when this volume folds case.
        folds = (fx / "BASIC.CSV").exists()
        p = run(doc("detect", ["BASIC.CSV"], "--policy", "continue"))
        if folds:
            root_fail(doc("detect", ["BASIC.CSV"]), "case alias of a child")
        else:
            check(p.returncode == 1 and b'"failure":"io"' in p.stdout, "an absent case variant is a per-item failure")
        # Unreadable and special children are per-item results, never a hang or a write.
        p = run(doc("detect", ["fifo.csv", "adir.csv", "public.csv", "hard_a.csv"], "--policy", "continue"))
        success(p, "special children", "detect", [("fail", "denied")] * 4, exit_code=1)

    # ---- closed and broken stdout --------------------------------------------------------------------------------------
    if "pipes" in only:
        closed = run(doc("convert", ["basic.csv"]), stdout=subprocess.DEVNULL, pre=lambda: os.close(1))
        check(closed.returncode == 1 and closed.stderr == b"noko: document: output: write\n", f"closed stdout: {closed.returncode} {closed.stderr!r}")
        r, w = os.pipe()
        os.close(r)
        broken = run(doc("convert", ["basic.csv"]), stdout=w)
        os.close(w)
        check(broken.returncode == 1 and broken.stderr == b"noko: document: output: write\n", f"broken pipe: {broken.returncode} {broken.stderr!r}")
        for args in (["document", "--help"], ["document", "convert", "-h"]):
            r, w = os.pipe()
            os.close(r)
            h = run(args, stdout=w)
            os.close(w)
            check(h.returncode == 1 and h.stderr == b"noko: document: output: write\n", f"help on a broken pipe {args}: {h.returncode}")
        # A regular file receives exactly the bytes a pipe would.
        sink = base / "out.json"
        with open(sink, "wb") as fh:
            f = run(doc("convert", ["basic.csv"]), stdout=fh)
        piped = run(doc("convert", ["basic.csv"]))
        check(f.returncode == 0 and sink.read_bytes() == piped.stdout, "file and pipe results differ")
        sink.unlink()
        # A closed stderr must not let the directory grant take its slot. Which slot the
        # authority walk ends in alternates with the depth, so two depths one apart.
        shallow = make_private(base / "slot")
        for root in (shallow, make_private(shallow / "deeper")):
            (root / "basic.csv").write_bytes(files["basic.csv"])
            os.chmod(root / "basic.csv", 0o600)
            args = doc("convert", ["basic.csv"], d=os.path.realpath(root))
            normal = run(args)
            bare = run(args, pre=lambda: os.close(2))
            what = f"closed stderr in {root.name}"
            check(normal.returncode == 0 and normal.stderr == b"", f"{what}: baseline exit {normal.returncode} {normal.stderr[:200]!r}")
            check(bare.returncode == 0 and bare.stderr == b"", f"{what}: exit {bare.returncode} {bare.stderr[:200]!r}")
            check(bare.stdout == normal.stdout, f"{what}: stdout differs: {bare.stdout[:200]!r}")

    # ---- the rest of the CLI is untouched --------------------------------------------------------------------------------------
    if "release" in only:
        v = run(["--version"])
        check(re.fullmatch(rb"noko \S+ \(odin\)\n", v.stdout) is not None and v.returncode == 0 and v.stderr == b"", "--version")
        for args in (["docs"], ["document-x"], ["Document"], ["doc"]):
            p = run(args)
            check(p.returncode == 2 and p.stdout == b"", f"{args} must stay an unknown command, got exit {p.returncode}")
        pdf = run(["pdf", "--help"])
        check(pdf.returncode == 0 and pdf.stdout.startswith(b"noko pdf:"), "pdf --help")
        for tail in (["--version", "--help"], ["--help", "document"]):
            p = run(tail)
            check(p.stdout != HELP_OVERVIEW, f"{tail}: leaked document help")

    # ---- cancellation at an item boundary (SIGINT) ---------------------------------------------------------------------------------
    if "cancel" in only:
        big = make_private(base / "big")
        row = b"1,2,3,4\n" * 3_000_000
        names = []
        for i in range(8):
            name = f"big{i}.csv"
            (big / name).write_bytes(row)
            os.chmod(big / name, 0o600)
            names.append(name)
        cancelled = None
        outcomes = []
        for delay in (0.25, 0.15, 0.35, 0.1, 0.5, 0.2):
            code, out, err = interrupted(
                [str(binary), *doc("convert", names, "--policy", "continue", d=os.path.realpath(big))], delay,
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, cwd=cwd)
            outcomes.append(code)
            if code == 130:
                cancelled = (out, err)
                break
            if code == -signal.SIGINT:
                check(out == b"", "a signal before the latch printed output")
        check(cancelled is not None, f"SIGINT never produced a cancelled batch: {outcomes}")
        if cancelled:
            out, err = cancelled
            doc_json = json.loads(out.decode())
            check(err == b"" and doc_json["reason"] == "cancelled", "cancelled batch reason or stderr")
            done = doc_json["completed"]
            check(done < 8 and len(doc_json["items"]) == done, f"cancelled prefix {done}")
            check([i["index"] for i in doc_json["items"]] == list(range(done)), "cancelled prefix is not in order")
            check(doc_json["succeeded"] + doc_json["failed"] == done, "cancelled counters")

    # ---- nothing was written anywhere ------------------------------------------------------------------------------------------------
    after = {"fx": tree(fx), "home": tree(home), "cwd": tree(cwd)}
    for key in before:
        check(before[key] == after[key], f"{key} changed during the suite")
    return fails
