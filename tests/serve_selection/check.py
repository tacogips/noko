#!/usr/bin/env python3
"""Acceptance for exclusive `noko workflow serve` selection.

    .raven/raven builds run -- python3 -B tests/serve_selection/check.py NOKO_DEBUG NOKO_SPEED

Both arguments are freshly built `noko` executables. The real binaries prove
exact exits and streams: one denial and one admitted request per mode, where an
admitted request stops at a controlled failure before any bind. Silence alone
cannot show that no host was entered, so a disposable instrumented copy of the
sources replaces every host entry with a trap that names it. A second copy
drops one mode from the classifier and must be caught. Everything is private
under RAVEN_RUN_DIR. No network, provider, user data or UI. Stdlib only.
"""
import ast
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
if len(sys.argv) != 3 or not sys.argv[1] or not all(os.path.isabs(a) for a in sys.argv[1:] if a):
    sys.exit("usage: check.py ABSOLUTE_NOKO_DEBUG ABSOLUTE_NOKO_SPEED")
BINARIES = sys.argv[1:]
RUN = Path(tempfile.mkdtemp(prefix="serve-selection.", dir=run_dir(ROOT)))
for name in ("home", "tmp", "cwd"):
    (RUN / name).mkdir(mode=0o700)
TMP = str(RUN / "tmp")
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(RUN / "home"), "TMPDIR": TMP, "TMP": TMP, "TEMP": TMP}
BUILD_ENV = dict(os.environ, TMPDIR=TMP, TMP=TMP, TEMP=TMP)

# Never created. Admitted requests name it, so they cannot reach real state.
ABSENT = str(RUN / "admitted-absent")
SEEDED = RUN / "seeded"
SEEDED.mkdir(mode=0o700)
(SEEDED / "sentinel").write_bytes(b"keep\n")

P = "usage: noko workflow serve "
USAGE = {
    "unified": P + "--configuration --profiles --profile-dir ROOT --allow FIELD --once [GRANTS]\n",
    "--configuration": P + "--configuration --profile-dir ROOT --profile NAME --allow read|update-appearance --once\n",
    "--managed": P + "--managed catalog --keys DIR --instance I --generation G --scope S ...\n"
    + P + "--managed runtime N --store ROOT --keys DIR --instance I --generation G --scope session.status\n",
    "--session-directory": P + "--session-directory --store ROOT --once\n",
    "--session-activity": P + "--session-activity N --store ROOT --once --allow health|progress\n",
    "--loop-views": P + "--loop-views DEFINITION ID@REV [ID@REV ...] --store ROOT --once\n",
    "--manager": P + "--manager ID --store ROOT --once --allow read|send|replay|retry [--if-revision R]\n",
    "--catalog": P + "--catalog [--once] [--read] [--source] [--author] [--delete] [--allow-dependency ID ...]\n",
    "--configuration-profiles": P + "--configuration-profiles --profile-dir ROOT --allow "
    "read|create-profile|switch-profile|remove-profile --once\n",
    "--configuration-admin": P + "--configuration-admin NAME --root ROOT --once --allow FIELD [GRANTS]\n",
    "--runtime": P + "--runtime N --store ROOT --once\n",
    "--launch": P + "--launch N --store ROOT --once [--max-steps K] [--deadline-ms D] [GRANT] FILE\n",
    "--execute-workflow": P + "--execute-workflow N --workflow-name NAME --workflow-id ID --store ROOT --once "
    "[--max-steps K] [--deadline-ms D] [LAUNCH VALUES] [GRANT] FILE\n",
    "--generation": P + "--generation G --runtime N --store ROOT\n",
    "console": P + "--generation G --runtime N --store ROOT --console PROFILE\n",
    "--session-diff": P + "--session-diff LEFT RIGHT --store ROOT --once\n",
    "--control": P + "--control ID --store ROOT --once --allow cancel|resume|continue --if-revision R "
    "[--question-id Q] [GRANT]\n",
    "--rerun": P + "--rerun --once --allow rerun --if-revision R --store ROOT --run-id C --from-run P --from-step S "
    "GRANT\n       noko workflow serve --lineage C --store ROOT --once\n",
    "--rerun-session": P + "--rerun-session --workflow-id ID --once --allow rerun --if-revision R --store ROOT "
    "--run-id C --from-run P --from-step S [--max-steps K] GRANT\n",
    "--session-views": P + "--session-views N --store ROOT --once --allow family|result|progress\n",
    "--session-snapshot": P + "--session-snapshot N --store ROOT --once --allow snapshot\n",
    "file": "noko: workflow serve: usage\n",
}
USAGE["--lineage"] = USAGE["--rerun"]

ENTRIES = (
    ("unified", "config_unified_serve_main"),
    ("--configuration", "config_serve_main"),
    ("--managed", "managed_serve_main"),
    ("--session-directory", "session_directory_serve_main"),
    ("--session-activity", "activity_serve_main"),
    ("--loop-views", "loop_serve_main"),
    ("--manager", "manager_serve_main"),
    ("--catalog", "catalog_serve_main"),
    ("--configuration-profiles", "config_profiles_serve_main"),
    ("--configuration-admin", "config_admin_serve_main"),
    ("--runtime", "runtime_serve_main"),
    ("--launch", "launch_serve_main"),
    ("--execute-workflow", "execute_serve_main"),
    ("--generation", "generation_serve_main"),
    ("--session-diff", "diff_serve_main"),
    ("--control", "control_serve_main"),
    ("--rerun", "rerun_serve_main"),
    ("--lineage", "rerun_serve_main"),
    ("--rerun-session", "session_rerun_main"),
    ("--session-views", "views_serve_main"),
    ("--session-snapshot", "snapshot_serve_main"),
    ("file", "flowapi.process_main"),
)
if len({key for key, _ in ENTRIES}) != len(ENTRIES):
    sys.exit("duplicate selection entry")
ENTRY = dict(ENTRIES)
HEADS = [key for key, _ in ENTRIES if key.startswith("--")]
ROOT_TOKEN = "{case-root}"


INSTANCE = "000102030405060708090a0b0c0d0e0f"
DIGEST = "0123456789abcdef" * 4


def forms(root):
    """(variant, entry key, tail, reason of the controlled failure) for every admitted form."""
    grant = ["--authorize-launch", "--claude", root + "/launcher", "--workdir", root + "/work",
             "--home", root + "/home"]
    once = ["--store", root, "--once"]
    flow = root + "/flow.json"
    keys = ["--keys", root, "--instance", INSTANCE]
    rerun_ops = ["--once", "--allow", "rerun", "--if-revision", "12", "--store", root, "--run-id", "8", "--from-run", "7",
                 "--from-step", "review", *grant]
    generation = ["--generation", "1", "--runtime", "1", "--store", root]
    return [
        ("unified", "unified", ["--configuration", "--profiles", "--profile-dir", root, "--allow", "configuration", "--once"], "secret"),
        ("managed-catalog", "--managed", ["--managed", "catalog", *keys, "--generation", "1", "--scope", "catalog.read"], "managed"),
        ("session-directory", "--session-directory", ["--session-directory", *once], "secret"),
        ("session-activity", "--session-activity", ["--session-activity", "1", *once, "--allow", "health"], "secret"),
        ("loop-views", "--loop-views", ["--loop-views", DIGEST, "1@1", *once], "secret"),
        ("manager", "--manager", ["--manager", "1", *once, "--allow", "read"], "secret"),
        ("catalog-once", "--catalog", ["--catalog", "--once", "--read", "--allow-dependency", "dep"], "secret"),
        ("configuration-profiles", "--configuration-profiles", ["--configuration-profiles", "--profile-dir", root, "--allow", "read", "--once"], "secret"),
        ("configuration-admin", "--configuration-admin", ["--configuration-admin", "default", "--root", root, "--once", "--allow",
                                   "updateAssistantConfiguration"], "secret"),
        ("runtime", "--runtime", ["--runtime", "1", *once], "secret"),
        ("launch", "--launch", ["--launch", "1", *once, flow], "operands"),
        ("execute-workflow", "--execute-workflow", ["--execute-workflow", "1", "--workflow-name", "demo", "--workflow-id", "demo-1", *once, flow],
         "operands"),
        ("generation", "--generation", generation, "secret"),
        ("session-diff", "--session-diff", ["--session-diff", "1", "2", *once], "secret"),
        ("control", "--control", ["--control", "1", *once, "--allow", "cancel", "--if-revision", "1"], "secret"),
        ("rerun", "--rerun", ["--rerun", *rerun_ops], "secret"),
        ("lineage", "--lineage", ["--lineage", "8", *once], "secret"),
        ("rerun-session", "--rerun-session", ["--rerun-session", "--workflow-id", "demo", *rerun_ops], "operands"),
        ("session-views", "--session-views", ["--session-views", "1", *once, "--allow", "family"], "secret"),
        ("session-snapshot", "--session-snapshot", ["--session-snapshot", "1", *once, "--allow", "snapshot"], "secret"),
        ("configuration", "--configuration", ["--configuration", "--profile-dir", root, "--profile", "dev", "--allow", "read", "--once"], "secret"),
        ("managed-runtime", "--managed", ["--managed", "runtime", "1", "--store", root, *keys, "--generation", "2", "--scope", "session.status"],
         "managed"),
        ("console", "--generation", [*generation, "--console", "dev"], "grant"),
        ("runtime-events", "--runtime", ["--runtime", "1", *once, "--events"], "secret"),
        ("runtime-models", "--runtime", ["--runtime", "1", *once, "--models"], "secret"),
        ("catalog-operations", "--catalog", ["--catalog", "--read", "--source", "--author", "--delete"], "secret"),
        ("positional-file", "file", [flow], "secret"),
        ("once-positional-file", "file", ["--once", flow], "secret"),
        ("explicit-file", "file", ["--file", flow], "secret"),
        ("once-explicit-file", "file", ["--once", "--file", flow], "secret"),
        ("check-file", "file", ["--check-agent", "--file", flow], "secret"),
        ("once-check-file", "file", ["--once", "--check-agent", "--file", flow], "secret"),
    ]


# The help constant each mode prints. The parsers that own them are unchanged by
# selection, so the declared bytes are the expected output.
HELP = {
    "--configuration": "CONFIG_SERVE_HELP",
    "--managed": "MANAGED_HELP",
    "--session-activity": "ACTIVITY_SERVE_USAGE",
    "--loop-views": "LOOP_SERVE_HELP",
    "--manager": "MANAGER_SERVE_HELP",
    "--catalog": "CATALOG_SERVE_HELP",
    "--configuration-profiles": "CONFIG_PROFILES_HELP",
    "--configuration-admin": "CONFIG_ADMIN_HELP",
    "--runtime": "RUNTIME_SERVE_HELP",
    "--launch": "LAUNCH_SERVE_HELP",
    "--execute-workflow": "EXECUTE_SERVE_HELP",
    "--generation": "GEN_HELP",
    "--session-diff": "DIFF_SERVE_HELP",
    "--control": "CONTROL_SERVE_HELP",
    "--rerun": "RERUN_SERVE_HELP",
    "--lineage": "RERUN_SERVE_HELP",
    "--rerun-session": "SESSION_RERUN_HELP",
    "--session-views": "VIEWS_SERVE_HELP",
    "--session-snapshot": "SNAPSHOT_SERVE_HELP",
}
LITERAL = re.compile(r'''\s*(`[^`]*`|"(?:\\.|[^"\\\n])*"|[A-Z][A-Z0-9_]*)''')
PLUS = re.compile(r"[ \t]*\+")


def constant(name):
    """The text of one Odin string constant: literals and names joined by +."""
    found = []
    for folder in ("odin/cmd/noko", "odin/flowapi"):
        for path in sorted((ROOT / folder).glob("*.odin")):
            text = path.read_text()
            found += [(text, m.end()) for m in re.finditer(rf"^{name} ::", text, re.M)]
    if len(found) != 1:
        sys.exit(f"constant {name}: {len(found)} declarations")
    text, at = found[0]
    value = ""
    while True:
        m = LITERAL.match(text, at)
        if not m:
            sys.exit(f"constant {name}: not a literal string expression")
        token, at = m.group(1), m.end()
        if token[0] == "`":
            value += token[1:-1]
        elif token[0] == '"':
            value += ast.literal_eval(token)
        else:
            value += constant(token)
        more = PLUS.match(text, at)
        if not more:
            return value
        at = more.end()


def helps():
    """(variant, entry key, tail, exit status, exact stream)."""
    out = []
    for head in HEADS:
        if head == "--session-directory":
            out.append((head, head, [head, "--help"], 2, USAGE[head]))
        else:
            out.append((head, head, [head, "--help"], 0, constant(HELP[head])))
    out += [
        ("unified", "unified", ["--configuration", "--profiles", "--help"], 0, constant("CONFIG_UNIFIED_HELP")),
        ("managed-catalog", "--managed", ["--managed", "catalog", "--help"], 0, constant("MANAGED_CATALOG_HELP")),
        ("managed-runtime", "--managed", ["--managed", "runtime", "--help"], 0, constant("MANAGED_RUNTIME_HELP")),
        ("short-snapshot", "--session-snapshot", ["--session-snapshot", "-h"], 0, constant("SNAPSHOT_SERVE_HELP")),
        ("file", "file", ["--help"], 0, constant("HELP_TEXT")),
    ]
    return out


def denials(root, admitted):
    """(variant, tail, usage key) for requests that must reach no host."""
    by_head = {}
    for _, key, tail, _ in admitted:
        by_head.setdefault("--configuration" if key == "unified" else tail[0], tail)
    catalog, runtime = by_head["--catalog"], by_head["--runtime"]
    snapshot, rerun = by_head["--session-snapshot"], by_head["--rerun"]
    out = [(head, [head, head], "unified" if head == "--configuration" else head) for head in HEADS]
    step = rerun.index("--from-step") + 1
    out += [
        # Both orders and late selectors.
        ("catalog-then-snapshot", [*catalog, *snapshot], "--catalog"),
        ("snapshot-then-catalog", [*snapshot, *catalog], "--catalog"),
        ("runtime-then-directory", [*runtime, "--session-directory"], "--runtime"),
        ("runtime-then-catalog", [*runtime, "--catalog"], "--catalog"),
        ("runtime-then-profiles", [*runtime, "--configuration-profiles"], "--configuration-profiles"),
        ("runtime-then-admin", [*runtime, "--configuration-admin"], "--configuration-admin"),
        ("snapshot-then-configuration", [*snapshot, "--configuration"], "unified"),
        ("catalog-then-rerun", [*catalog, "--rerun"], "--rerun"),
        # Selectors and unknown flags in permissive data slots.
        ("selector-as-dependency", ["--catalog", "--read", "--allow-dependency", "--runtime"], "--catalog"),
        ("unknown-dependency", ["--catalog", "--read", "--allow-dependency", "--bogus"], "--catalog"),
        ("selector-as-step", [*rerun[:step], "--catalog", *rerun[step + 1:]], "--rerun"),
        ("unknown-workflow-name", ["--execute-workflow", "1", "--workflow-name", "--bogus", "--workflow-id", "id", "--store", root, "--once",
          root + "/flow.json"], "--execute-workflow"),
        ("selector-as-store", ["--generation", "1", "--runtime", "1", "--store", "--launch"], "--generation"),
        ("selector-as-console-store", ["--generation", "1", "--runtime", "1", "--store", "--launch", "--console", "dev"], "console"),
        # Displaced nested spellings and modifiers.
        ("displaced-profiles", ["--configuration", "--profile-dir", root, "--profiles"], "unified"),
        ("bare-profiles", ["--profiles"], "file"),
        ("bare-console", ["--console", "dev"], "file"),
        # Misplaced file operands and unknown modes.
        ("leading-file", [root + "/flow.json", "--session-activity"], "file"),
        ("displaced-catalog", ["--once", "--catalog"], "--catalog"),
        ("displaced-manager", ["--file", "--manager"], "file"),
        ("unknown", ["--bogus"], "file"),
        ("unknown-then-loop", ["--bogus", "--loop-views"], "file"),
        ("once-unknown", ["--once", "--bogus"], "file"),
        ("empty", [], "file"),
    ]
    return out


FAILURES = []
COUNTS = {}
OBSERVED = []
CHILD_CALLS = []


def check(key, cond, what):
    mode, _, _, _, assertion = key
    group = f"{mode} {assertion}"
    OBSERVED.append((key, tuple(CHILD_CALLS)))
    CHILD_CALLS.clear()
    COUNTS[group] = COUNTS.get(group, 0) + 1
    if not cond:
        FAILURES.append(f"{group}: {what}")
        print(f"FAIL {group}: {what}", flush=True)


# Authored apart from the Odin constant, so the help is checked twice.
CONTROL_HELP = """usage: noko workflow serve --control ID --store ROOT --once --allow cancel --if-revision R
       noko workflow serve --control ID --store ROOT --once --allow resume --if-revision R [GRANT]
       noko workflow serve --control ID --store ROOT --once --allow continue --if-revision R --question-id Q GRANT
Serve exactly one confirmed workflow mutation on 127.0.0.1 over GraphQL. ID is
the run id (a positive decimal), ROOT an absolute private store, R the checked
revision and Q the 224 hex character question id of a parked run. GRANT is the
complete launch grant of "noko workflow resume" and is separate consent. stdin
carries exactly 64 lowercase hex characters and one LF, then EOF; the request
sends it as "Authorization: Bearer <secret>". On success stdout receives one
line, http://127.0.0.1:PORT/graphql. Exactly one request is served, the server
stops after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.
Mutation: workflowCancel(ifRevision: "R")
          workflowResume(ifRevision: "R")
          workflowContinue(ifRevision: "R", questionId: "Q", answer: true)
Only the named mutation is mounted. The answer is true or false and both
continue. The result is one String, the confirmed revision in decimal. A
refused, stale, busy, unconfirmed or expired operation answers with a fixed
error and no data. After a lost reply, inspect with "noko session status".

Session mutations on a run bound to the workflow ID W:
  --allow stopSession --if-revision R --workflow-id W
  --allow resumeSession --if-revision R --workflow-id W [GRANT]
  --allow continueSession --if-revision R --workflow-id W [GRANT]
  --allow continueSession --if-revision R --workflow-id W --question-id Q GRANT
Mutation: stopSession(input: {workflowId: "W", sessionId: "ID"})
          resumeSession(input: {workflowId: "W", sessionId: "ID"})
            { result { accepted status diagnostics } sessionId status
              lineage { sessionId parentSessionId rootSessionId entryMode sourceStepId } }
          continueSession(input: {workflowId: "W", sessionId: "ID", input: {}})
            { accepted status diagnostics }
With Q the input is {answer: true} or {answer: false}. Reasons, manager
sessions, acknowledgements and other input are refused before any read.
"""


def control_tails(root):
    def tail(verb, revision="1", workflow="demo"):
        return ["--control", "1", "--store", root, "--once", "--allow", verb, "--if-revision", revision,
                "--workflow-id", workflow]

    return [
        ("help", ["--control", "--help"], "control help"),
        ("stop", tail("stopSession"), "control tails"),
        ("resume", tail("resumeSession"), "control tails"),
        ("continue", tail("continueSession"), "control tails"),
        ("launch-on-stop", [*tail("stopSession"), "--authorize-launch"], "control tails"),
        ("zero-revision", tail("stopSession", "0"), "control tails"),
        ("question-on-resume", [*tail("resumeSession"), "--question-id", "ab" * 112], "control tails"),
        ("bad-workflow", tail("continueSession", workflow="bad name"), "control tails"),
    ]


def rooted(tail, root):
    return [arg.replace(ROOT_TOKEN, root) for arg in tail]


def control_session_checks(binary, label, controls):
    for variant, template, assertion in controls:
        tail = rooted(template, ABSENT)
        got = run(binary, tail)
        if variant == "help":
            ok = got == (0, CONTROL_HELP, "")
        elif variant in ("stop", "resume", "continue"):
            ok = got == (1, "", "noko: workflow serve: secret\n") and not os.path.lexists(ABSENT)
        else:
            ok = got == (2, "", USAGE["--control"]) and stdin_offset(binary, tail) == 0
        check((label, ABSENT, "control", variant, assertion), ok, f"{tail}: {got}")


def run(binary, tail, stdin=b"x\n", timeout=30):
    """Bounded: run() kills and reaps the child on timeout."""
    feed = {"stdin": stdin} if isinstance(stdin, int) else {"input": stdin}
    p = subprocess.run([binary, "workflow", "serve", *tail], capture_output=True, env=ENV, cwd=RUN / "cwd",
                       timeout=timeout, **feed)
    CHILD_CALLS.append(("offset" if isinstance(stdin, int) else "run", tuple(tail)))
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def tree(root):
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            body = "" if os.path.isdir(path) else hashlib.sha256(Path(path).read_bytes()).hexdigest()
            seen[os.path.relpath(path, root)] = (st.st_mode, st.st_ino, st.st_mtime_ns, body)
    return seen


def silent_stdin(binary, tail):
    """Exit with a writer that never writes or closes."""
    p = subprocess.Popen([binary, "workflow", "serve", *tail], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, env=ENV, cwd=RUN / "cwd")
    try:
        status = p.wait(timeout=20)
        CHILD_CALLS.append(("held", tuple(tail)))
        return status
    except subprocess.TimeoutExpired:
        return None
    finally:
        if p.poll() is None:
            p.kill()
        p.wait()
        for stream in (p.stdin, p.stdout, p.stderr):
            stream.close()


def stdin_offset(binary, tail):
    """Bytes of a seekable stdin the process consumed."""
    path = RUN / "stdin-sentinel"
    path.write_bytes(b"sentinel\n" * 16)
    fd = os.open(path, os.O_RDONLY)
    try:
        run(binary, tail, stdin=fd)
        return os.lseek(fd, 0, os.SEEK_CUR)
    finally:
        os.close(fd)


DENIAL_ASSERTIONS = ("denial", "silent stdin", "unread stdin", "no effects")
DENIAL_ROOTS = (str(SEEDED), str(RUN / "never-created"))


def real_binary(binary, label, admitted, help_cases, denied):
    for root in DENIAL_ROOTS:
        for variant, template, key in denied:
            tail = rooted(template, root)
            before = tree(SEEDED)
            got = run(binary, tail)
            def observe(assertion, ok, detail):
                check((label, root, "denial", variant, assertion), ok, f"{tail}: {detail}")

            observe("denial", got == (2, "", USAGE[key]), got)
            observe("silent stdin", silent_stdin(binary, tail) == 2, "waited on stdin")
            observe("unread stdin", stdin_offset(binary, tail) == 0, "consumed stdin")
            observe("no effects", tree(SEEDED) == before and not (RUN / "never-created").exists(), "tree changed")
    # The offset probe does see a read.
    check((label, "", "control", "offset", "probe control"),
          stdin_offset(binary, ["--catalog", "--read"]) > 0, "the sentinel never moves")
    for variant, _, template, reason in admitted:
        tail = rooted(template, ABSENT)
        code, out, err = run(binary, tail)
        if reason == "managed":
            expected = re.fullmatch(r"noko: workflow serve: (refused|unsafe path|busy|corrupt store|unavailable)\n", err)
        else:
            expected = err == f"noko: workflow serve: {reason}\n"
        check((label, ABSENT, "form", variant, "admitted"),
              code == 1 and out == "" and bool(expected), f"{tail}: {(code, out, err)}")
    for variant, _, tail, status, expected in help_cases:
        code, out, err = run(binary, tail)
        want = (status, expected, "") if status == 0 else (status, "", expected)
        check((label, "", "help", variant, "help"), (code, out, err) == want, f"{tail}: {(code, out, err)}")
    check((label, ABSENT, "control", "absent", "absent root"),
          not os.path.lexists(ABSENT), "an admitted control created its root")


TRAP = '''
serve_trap :: proc(name: string) -> int {
\t_ = pdfcli.write_all(.Err, "TRAP ")
\t_ = pdfcli.write_all(.Err, name)
\t_ = pdfcli.write_all(.Err, "\\n")
\treturn 77
}
'''


def stage_probe(name):
    """Build a private copy whose host entries only name themselves."""
    copy = RUN / name
    shutil.copytree(ROOT / "odin", copy / "odin", ignore=shutil.ignore_patterns(".raven"))
    os.symlink(ROOT / "vendor", copy / "vendor")
    main = copy / "odin" / "cmd" / "noko" / "main.odin"
    original = main.read_text()
    text = original
    start = text.index('if len(args) >= 3 && args[1] == "workflow" && args[2] == "serve" {')
    end = text.index("// Local durable manager messages of one committed run.")
    block, replaced = re.subn(r"os\.exit\(([a-z_]+_main|flowapi\.process_main)\(tail\)\)", r'os.exit(serve_trap("\1"))',
                              text[start:end])
    if replaced != len(set(ENTRY.values())):
        sys.exit(f"instrumentation replaced {replaced} entries, expected {len(set(ENTRY.values()))}")
    text = text[:start] + block + text[end:] + TRAP
    fault_controls.adapt(main, original, text)
    return copy


SNAPSHOT_CASE = '	case "--session-snapshot": return .Session_Snapshot\n'


def drop_snapshot(copy):
    main = copy / "odin/cmd/noko/main.odin"
    original = main.read_text()
    if original.count(SNAPSHOT_CASE) != 1:
        sys.exit("session snapshot selector must occur exactly once")
    main.write_text(original.replace(SNAPSHOT_CASE, ""))


def build_probe(name, copy):
    binary = RUN / f"{name}.bin"
    # A compile failure stops the run here and never counts as a detection.
    subprocess.run(["odin", "build", str(copy / "odin" / "cmd" / "noko"), *check_modes.plain(), "-vet", "-thread-count:1", "-vet-packages:main",
                    f"-out:{binary}"], env=BUILD_ENV, cwd=ROOT, check=True, timeout=900)
    return str(binary)


def trapped(binary, admitted, help_cases, denied):
    for family, root, cases in (("form", ABSENT, admitted), ("help", "", help_cases)):
        for variant, key, template, *_ in cases:
            tail = rooted(template, root)
            got = run(binary, tail)
            check(("trap", root, family, variant, "admitted"), got == (77, "", f"TRAP {ENTRY[key]}\n"), f"{tail}: {got}")
    root = str(SEEDED)
    for variant, template, key in denied:
        tail = rooted(template, root)
        got = run(binary, tail)
        check(("trap", root, "denial", variant, "denial"), got == (2, "", USAGE[key]), f"{tail}: {got}")


# The named collision: a newer selector late in another mode's request.
COLLISION = ["--catalog", "--read", "--session-snapshot"]


def late_snapshot_selector_is_refused(binary):
    return run(binary, COLLISION) == (2, "", USAGE["--catalog"])


# Mandatory variant identities stay independent of the executable fixture rows.
REQUIRED_FORMS = set("""
unified managed-catalog session-directory session-activity loop-views manager catalog-once
configuration-profiles configuration-admin runtime launch execute-workflow generation session-diff
control rerun lineage rerun-session session-views session-snapshot configuration managed-runtime
console runtime-events runtime-models catalog-operations positional-file once-positional-file
explicit-file once-explicit-file check-file once-check-file
""".split())
REQUIRED_HELP = {"unified", "managed-catalog", "managed-runtime", "short-snapshot", "file"}
REQUIRED_DENIALS = set("""
catalog-then-snapshot snapshot-then-catalog runtime-then-directory runtime-then-catalog
runtime-then-profiles runtime-then-admin snapshot-then-configuration catalog-then-rerun
selector-as-dependency unknown-dependency selector-as-step unknown-workflow-name selector-as-store
selector-as-console-store displaced-profiles bare-profiles bare-console leading-file displaced-catalog
displaced-manager unknown unknown-then-loop once-unknown empty
""".split())
REQUIRED_CONTROLS = {"help", "stop", "resume", "continue", "launch-on-stop", "zero-revision",
                     "question-on-resume", "bad-workflow"}


def inventory():
    native = (ROOT / "odin/cmd/noko/serve_selection_test.odin").read_text()
    declaration = re.search(r"^SEL_HEADS :: \[\d+\]string\{([^}]+)\}", native, re.M)
    if not declaration or re.findall(r'"([^"]+)"', declaration[1]) != HEADS:
        sys.exit("selection heads differ from SEL_HEADS")

    admitted = forms(ROOT_TOKEN)
    help_cases = helps()
    denied = denials(ROOT_TOKEN, admitted)
    controls = control_tails(ROOT_TOKEN)
    for family, cases, required, argv_at in (
        ("form", admitted, REQUIRED_FORMS, 2),
        ("help", help_cases, REQUIRED_HELP | set(HEADS), 2),
        ("denial", denied, REQUIRED_DENIALS | set(HEADS), 1),
        ("control", controls, REQUIRED_CONTROLS, 1),
    ):
        variants = {row[0] for row in cases}
        tails = {tuple(row[argv_at]) for row in cases}
        if len(variants) != len(cases) or len(tails) != len(cases):
            sys.exit(f"{family} inventory has duplicate variant or argv")
        if required - variants:
            sys.exit(f"{family} inventory missing {sorted(required - variants)}")
    if {key for _, key, _, _ in admitted} != set(ENTRY):
        sys.exit("form entry coverage differs")
    help_rows = {variant: (key, tail) for variant, key, tail, _, _ in help_cases}
    denial_rows = {variant: (tail, key) for variant, tail, key in denied}
    for head in HEADS:
        if help_rows[head] != (head, [head, "--help"]):
            sys.exit(f"missing head help: {head}")
        if denial_rows[head] != ([head, head], "unified" if head == "--configuration" else head):
            sys.exit(f"missing repeated head denial: {head}")
    for variant, first, second in (
        ("catalog-then-snapshot", "--catalog", "--session-snapshot"),
        ("snapshot-then-catalog", "--session-snapshot", "--catalog"),
    ):
        tail, key = denial_rows[variant]
        if not tail or tail[0] != first or second not in tail[1:] or key != "--catalog":
            sys.exit(f"collision coverage differs: {variant}")
    return admitted, help_cases, denied, controls


def ledger(modes, admitted, help_cases, denied, controls, faults):
    def observation(mode, root, family, variant, assertion, *calls):
        return (mode, root, family, variant, assertion), tuple((kind, tuple(argv)) for kind, argv in calls)

    for mode in modes:
        for root in DENIAL_ROOTS:
            for variant, template, _ in denied:
                tail = rooted(template, root)
                for assertion, calls in zip(DENIAL_ASSERTIONS, [(("run", tail),), (("held", tail),),
                                                                (("offset", tail),), ()], strict=True):
                    yield observation(mode, root, "denial", variant, assertion, *calls)
        yield observation(mode, "", "control", "offset", "probe control", ("offset", ["--catalog", "--read"]))
        for variant, _, template, _ in admitted:
            yield observation(mode, ABSENT, "form", variant, "admitted", ("run", rooted(template, ABSENT)))
        for variant, _, tail, _, _ in help_cases:
            yield observation(mode, "", "help", variant, "help", ("run", tail))
        yield observation(mode, ABSENT, "control", "absent", "absent root")
        for variant, template, assertion in controls:
            tail = rooted(template, ABSENT)
            calls = [("run", tail)]
            if variant not in ("help", "stop", "resume", "continue"):
                calls.append(("offset", tail))
            yield observation(mode, ABSENT, "control", variant, assertion, *calls)
    for family, root, cases in (("form", ABSENT, admitted), ("help", "", help_cases)):
        for variant, _, template, *_ in cases:
            yield observation("trap", root, family, variant, "admitted", ("run", rooted(template, root)))
    for variant, template, _ in denied:
        root = str(SEEDED)
        yield observation("trap", root, "denial", variant, "denial", ("run", rooted(template, root)))
    collision = ("run", COLLISION)
    yield observation("mutant", "", "collision", "snapshot", "baseline", collision)
    if faults:
        yield observation("mutant", "", "collision", "snapshot", "detected", collision, collision)


def require_execution(planned, observed):
    if observed != planned or CHILD_CALLS:
        for index, (actual, expected) in enumerate(zip(observed, planned)):
            if actual != expected:
                sys.exit(f"selection execution mismatch at {index}: got {actual}, expected {expected}")
        sys.exit(f"selection execution mismatch: got {len(observed)} assertions, expected {len(planned)}, "
                 f"unaccounted child calls {CHILD_CALLS}")


def main():
    faults = fault_controls.wanted("verify:serve-selection", [
        ("snapshot selector", "odin/cmd/noko/main.odin", SNAPSHOT_CASE),
    ])
    admitted, help_cases, denied, controls = inventory()
    binaries = check_modes.given((("debug", BINARIES[0]), ("speed", BINARIES[1])))
    planned = list(ledger(check_modes.select(("debug", "speed")), admitted, help_cases, denied, controls, faults))
    for label, binary in binaries:
        real_binary(binary, label, admitted, help_cases, denied)
        control_session_checks(binary, label, controls)
    baseline = build_probe("trapped", stage_probe("trapped"))
    trapped(baseline, admitted, help_cases, denied)
    check(("mutant", "", "collision", "snapshot", "baseline"), late_snapshot_selector_is_refused(baseline),
          "late_snapshot_selector_is_refused")
    if faults:
        copy = stage_probe("mutant")
        drop_snapshot(copy)
        mutant = build_probe("mutant", copy)
        got = run(mutant, COLLISION)
        check(("mutant", "", "collision", "snapshot", "detected"),
              not late_snapshot_selector_is_refused(mutant) and got == (77, "", "TRAP catalog_serve_main\n"),
              f"late_snapshot_selector_is_refused survived the mutant: {got}")
    require_execution(planned, OBSERVED)
    expected = {}
    for (mode, _, _, _, assertion), _ in planned:
        group = f"{mode} {assertion}"
        expected[group] = expected.get(group, 0) + 1
    if COUNTS != expected:
        sys.exit(f"check counts differ: {COUNTS}")
    if FAILURES:
        sys.exit(f"{len(FAILURES)} of {sum(COUNTS.values())} checks failed")
    print(f"serve selection: {sum(COUNTS.values())} checks passed, scratch {RUN}")
    for name in (("trapped", "mutant") if faults else ("trapped",)):
        shutil.rmtree(RUN / name)


if __name__ == "__main__":
    main()
