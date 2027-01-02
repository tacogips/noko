"""Checks of `noko help`, the agent guides and the workflow help.

usage: check.py source
       check.py run NOKO WORK_DIR
       check.py controls WORK_DIR

source reads files only. run drives a built command offline with an empty private
HOME and working directory. controls seeds four defects and requires that each
one is noticed. The expected words are authored here, from the table of
docs/migration/noko-help.md, not read from the guides.
"""
import concurrent.futures
import os
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
import fault_controls

MAIN = ROOT / "odin/cmd/noko/main.odin"
TEXTS = ROOT / "odin/guides/text"
LIMIT = 1800
WORKERS = 3

ACTIONS = """list show register import export update delete activate deactivate checkout create consolidate
self-improve catalog versions version restore definition inspect usage validate manifest package run
review-run status cancel resume continue reconcile rerun run-child resume-child cancel-child model manager
git-finalize convert serve""".split()

GRAPHQL = """execute document schema session inspect-session workflow-session session-health session-progress
manager-session send-manager-message replay-communication retry-communication retry-communication-delivery"""

WORDS = {word: actions.split() for word, actions in {
    "ai": "run quota decide",
    "apple": "permissions status request calendar sources list events reminders notes accounts folders get search mail mailboxes messages create update delete replace move create-folder delete-folder set-read set-flagged notifications post alarms toggle",
    "auth": "invite users revoke-user revoke-key",
    "board": "create move locate unlocate status comment promote list show view link",
    "cache": "configure put get keys protect reconcile maintain delete prune",
    "calendar": "calendars events event free-busy graphql raw-api create update delete",
    "call-step": "",
    "config": "path show init validate set",
    "connector": "list create install inspect activate resolve invoke revoke remove upgrade",
    "doctor": "storage",
    "document": "detect convert",
    "drone": "list status monitor answer cancel approve",
    "environment": "status reload session",
    "events": "init receive replay deliver ack reconcile occurrence schedules validate emit serve list replies",
    "gc": "",
    "gdocs": "document spreadsheet values developer-metadata about changes shared-drives files permissions comments replies revisions sheet folders get get-by-data-filter batch-get batch-get-by-data-filter search start-token list download export create batch-update copy-to append update clear batch-clear batch-clear-by-data-filter batch-update-by-data-filter upload copy rename move trash untrash delete",
    "gmail": "message messages collect resume digest profile labels thread threads attachment",
    "google": "auth login accounts status refresh logout revoke",
    "gql": GRAPHQL,
    "graphql": GRAPHQL,
    "hook": "claude codex cursor gemini intake",
    "instance": "create show list update remove serve reload run executions cancel",
    "knowledge": "add update show list search attach link find related export read-attachment create edit delete",
    "loop": "status evidence gates list history stats baseline findings regress diff promote recover start",
    "memory": "save load search tags related-ids metadata history undo redo show-version restore-version retire-history get put update delete snapshot gc",
    "mesh": "init peer serve nodes telemetry delegate-policy",
    "model": "list show refresh default",
    "node": "list search run install",
    "notion": "auth login accounts logout searchPages searchDataSources page pageMarkdown pageProperty block blockChildren findChildPage fileUpload downloadBlockFile downloadBlockImage database dataSource queryDataSource comments comment createPage updatePage archivePage restorePage appendBlocks updateBlock deleteBlock updateMarkdown createFileUpload createAttachmentUpload ensurePagePath uploadLocalFile publishPage",
    "package": "init validate list status pack search registry publish install ci update remove checkout sync run temp-run",
    "pdf": (
        "info pages text outline validate attachments images extract-attachments extract-images "
        "merge split extract-pages delete-pages reorder rotate set-metadata clear-metadata optimize encrypt decrypt"
    ),
    "plugin": "list enable disable log install link unlink uninstall update trust search download action exec config config-dir",
    "provider": "list show add update refresh remove serve",
    "research": "ask show close promote",
    "routine": "create inspect list disable set-status set-overlap-policy complete delete serve",
    "rrun": "",
    "run": "",
    "sandbox": "container list register remove default show",
    "search": "",
    "search-index": "rebuild sync status query",
    "send": "",
    "serve": "status health overview graphql client",
    "service": "discover serve key issue inspect revoke list",
    "session": "list latest show status logs export monitor events diff family lineage result reconcile prune health handover continue progress rerun resume step-runs",
    "setup": "container",
    "specialist": "submit status cancel smoke reconcile execute serve catalog catalog-refresh preview delegate renew run handover release resume retry",
    "storage": "put get head list delete compact container",
    "task": "list show run answer decide reconcile bind handover seal handovers awaiting serve head takeover",
    "topic": "list show activity create set-policy rename reorder pin unpin pause snooze resume settle archive",
    "tui": "",
    "version": "",
    "voice": "listen devices",
    "web": "fetch feed",
    "work": "register create retitle move locate unlocate status link unlink comment promote list lanes show tree dependencies depend undepend unblock assign deliver accept reject retry supersede reopen handover-show serve deliverable-record deliverable-list deliverable-verify",
    "worker": "classify resume cancel inspect",
    "workflow": " ".join(ACTIONS),
    "workflow-call": "",
}.items()}

failures = []
checked = 0


def check(cond, what, detail=""):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what} {detail}")


def holds_word(text, word):
    return re.search(rf"(?<![a-z0-9-]){re.escape(word)}(?![a-z0-9-])", text) is not None


def code_of(source):
    return "\n".join(line.split("//", 1)[0] for line in source.splitlines())


def dispatch_problems(main_text, texts):
    """The dispatched words, the expected words and the guide files agree."""
    code = code_of(main_text)
    dispatched = {w for w in re.findall(r'args\[1\] == "([^"]+)"', code) if not w.startswith("-")} - {"help"}
    problems = []
    # The app starts this exact private child with inherited descriptors.
    # Keep its dispatch under test and reject accidental public documentation.
    child = "__desktop-job"
    if child not in dispatched:
        problems.append("missing desktop child dispatch")
    if child in WORDS or any(child in text for text in texts.values()):
        problems.append("private desktop child advertised in public help")
    dispatched.discard(child)
    for what, other in (("expected words", set(WORDS)), ("guide files", set(texts) - {"noko"})):
        for word in sorted(dispatched - other):
            problems.append(f"dispatched {word} is missing from the {what}")
        for word in sorted(other - dispatched):
            problems.append(f"{word} of the {what} is not dispatched")
    for condition in re.findall(r"\bif\b([^{]*)\{", code):
        if 'args[1] == "workflow"' in condition:
            for action in re.findall(r'args\[2\] == "([^"]+)"', condition):
                if action not in ACTIONS:
                    problems.append(f"workflow action {action} is unknown here")
    return problems


def word_problems(texts):
    return [f"{word} {action}" for word, actions in WORDS.items() for action in actions
            if not holds_word(texts.get(word, ""), action)]


# The promise of the old report-only build. gc deletes with --yes, so no text may
# make it, whatever else it says.
GC_OLD_PROMISE = re.compile(r"removes? nothing|deletes? nothing|nothing in any mode|never (removes|deletes) anything", re.I)
GC_ROOT_LINE = "Preview expired local storage, or delete it with --yes."
GC_WARNINGS = ("--yes", "--dry-run", "preview", "cannot be recovered")


def gc_problems(body, root_line):
    """What the gc guide body and its root summary get wrong about deletion."""
    problems = []
    for what, text in (("guide", body), ("root line", root_line)):
        if GC_OLD_PROMISE.search(text):
            problems.append(f"{what} promises that nothing is deleted")
    flat = " ".join(body.split())
    problems.extend(f"guide lacks {word}" for word in GC_WARNINGS if word not in flat)
    if root_line != GC_ROOT_LINE:
        problems.append("root line differs")
    return problems


def gc_summary():
    table = (ROOT / "odin/guides/guides.odin").read_text()
    found = re.search(r'\{"gc", "([^"]*)"', table)
    return found.group(1) if found else ""


PDF_SUMMARY = "Inspect local PDFs, extract files and write new PDFs."
PDF_FORMS = {
    "extract-attachments": "--output-dir DIR FILE",
    "extract-images": "--output-dir DIR FILE",
    "split": "FILE (--each-page | --ranges 'LIST[;LIST...]') --output-dir DIR",
    "extract-pages": "FILE --pages LIST --output FILE",
    "reorder": "FILE --order LIST --output FILE",
    "rotate": "FILE --pages LIST --degrees 90|180|270|-90 --output FILE",
    "set-metadata": "FILE (FIELD [FIELD...] | --clear-metadata) --output FILE",
    "encrypt": "FILE --user-password-file F [--owner-password-file F] [--algorithm aes-256|aes-128] --output FILE",
    "decrypt": "FILE [--password-file F] --output FILE",
}
PDF_DETAILS = (
    "extract-attachments and extract-images require an existing absolute directory owned by you with mode 0700",
    "no symlinks in",
    "child must be absent",
    "an empty inventory creates nothing",
    "split creates dir, which must not exist",
    "other writers require --output file, which must not exist",
    "at least one field",
    "--clear-metadata alone",
    "--title t", "--author t", "--subject t", "--keywords t", "--creator t", "--producer t",
    "not a redaction tool",
    "as untrusted data",
    "confirmation or reporting can fail after publication",
    "inspect the destination before retrying",
    "destination collision",
)
PDF_CLI_DETAILS = (
    "at most 32 items and 512 bytes per reader spec",
    "writer list permits 65536 bytes per list",
    "inspection: 1024 pages",
    "extraction: 3 for a refused directory or destination collision",
)
PDF_OLD_CLAIMS = (
    "read-only", "never runs content", "extract commands only", "exit 0 success, 1 failure, 2 usage",
)


def pdf_problems(text, block, details, extra_details=()):
    """Match command rows and their own continuations before checking prose."""
    rows = re.findall(r"^[ \t]*noko pdf ([a-z-]+)[ \t]+([^\n]+(?:\n[ \t]{4,}[^\n]+)*)",
                      block, re.MULTILINE)
    verbs = [verb for verb, _ in rows]
    problems = [f"expected one command row for {verb}" for verb in WORDS["pdf"] if verbs.count(verb) != 1]
    for verb, operands in rows:
        if verb in PDF_FORMS and " ".join(operands.split()) != PDF_FORMS[verb]:
            problems.append(f"wrong operands for {verb}")
    flat = " ".join(details.lower().split())
    problems.extend(f"missing {line!r}" for line in (*PDF_DETAILS, *extra_details) if line.lower() not in flat)
    entire_text = " ".join(text.lower().split())
    problems.extend(f"obsolete claim {line!r}" for line in PDF_OLD_CLAIMS if line in entire_text)
    return problems


def pdf_guide_problems(guide):
    commands = guide.partition("## Commands\n")[2].partition("\n## Examples\n")[0]
    notes = guide.partition("## Notes\n")[2]
    return pdf_problems(guide, commands, notes)


def pdf_cli_problems(help_text):
    usage, _, details = help_text.partition("\nusage:\n")[2].partition("\ncommands:\n")
    problems = pdf_problems(help_text, usage, details, PDF_CLI_DETAILS)
    exits = details.partition("\nexit codes:\n")[2]
    writer_exits = " ".join(exits.partition("\n  Writers:")[2].split())
    for meaning in ("3 for a destination collision", "6 password missing or wrong", "7 for a failed write"):
        if meaning not in writer_exits:
            problems.append(f"missing writer exit meaning {meaning!r}")
    return problems


def guide_texts():
    return {path.stem: path.read_text() for path in TEXTS.glob("*.md")}


def source():
    texts = guide_texts()
    problems = dispatch_problems(MAIN.read_text(), texts)
    check(not problems, "main.odin, the words and the guide files agree", problems)
    missing = word_problems(texts)
    check(not missing, "every expected word is in its guide", missing)
    wrong = gc_problems(texts.get("gc", ""), gc_summary())
    check(not wrong, "the gc guide and root line warn about deletion", wrong)
    table = (ROOT / "odin/guides/guides.odin").read_text()
    check(f'{{"pdf", "{PDF_SUMMARY}", #load("text/pdf.md", string)}}' in table, "PDF table summary")
    wrong = pdf_guide_problems(texts.get("pdf", ""))
    check(not wrong, "PDF guide source describes the available commands", wrong)
    render = (ROOT / "odin/pdfcli/render.odin").read_text()
    pdf_help = render.partition("HELP_TEXT :: `")[2].partition("`")[0]
    wrong = pdf_cli_problems(pdf_help)
    check(not wrong, "PDF command help source describes the available commands", wrong)


def private_dir(parent, name):
    path = pathlib.Path(tempfile.mkdtemp(prefix=f"{name}-", dir=parent))
    os.chmod(path, 0o700)
    return path


def run(noko, work):
    noko = str(pathlib.Path(noko).resolve())
    work = pathlib.Path(work).resolve()
    work.mkdir(mode=0o700, parents=True, exist_ok=True)
    home, cwd = private_dir(work, "home"), private_dir(work, "cwd")
    # Refused options may still make an action look at HOME, so they get their own.
    probe_home, probe_cwd = private_dir(work, "probe-home"), private_dir(work, "probe-cwd")
    texts = guide_texts()

    def call(*args, probe=False, **kw):
        kw.setdefault("stdout", subprocess.PIPE)
        return subprocess.run([noko, *args], stdin=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=LIMIT,
                              env={"PATH": "/usr/bin:/bin", "HOME": str(probe_home if probe else home)},
                              cwd=probe_cwd if probe else cwd, **kw)

    def shown(result):
        return f"exit={result.returncode} out={result.stdout[:200]!r} err={result.stderr[:200]!r}"

    def guide(word):
        return call("help", word), call(word, "--skill")

    with concurrent.futures.ThreadPoolExecutor(max_workers=WORKERS) as pool:
        for word, (by_help, by_skill) in zip(WORDS, pool.map(guide, WORDS)):
            head = f"---\nname: noko-{word}\ndescription: ".encode()
            check(by_help.returncode == 0 and by_help.stderr == b"" and by_help.stdout.startswith(head)
                  and by_help.stdout.endswith(texts[word].encode()), f"help {word}", shown(by_help))
            check((by_skill.returncode, by_skill.stdout, by_skill.stderr) ==
                  (0, by_help.stdout, b""), f"{word} --skill equals help {word}", shown(by_skill))
            if word == "pdf":
                check(by_help.stdout.startswith(head + f"{PDF_SUMMARY}\n---\n".encode()),
                      "help pdf has the PDF summary", shown(by_help))
                wrong = pdf_guide_problems(by_help.stdout.decode())
                check(not wrong, "help pdf describes the available commands", wrong)

    root = call("help")
    check(b"__desktop-job" not in root.stdout, "desktop child is not a public command")
    for args in (("help", "__desktop-job"), ("__desktop-job", "--help"), ("__desktop-job", "--skill")):
        result = call(*args)
        check(result.returncode == 2 and not result.stdout, f"private child refuses {args}", shown(result))
    check(root.returncode == 0 and root.stderr == b"" and root.stdout.startswith(b"---\nname: noko\n"),
          "help", shown(root))
    for args in (("help", "--help"), ("help", "-h"), ("--skill",)):
        other = call(*args)
        check((other.returncode, other.stdout, other.stderr) == (0, root.stdout, b""), f"{args} equals help", shown(other))
    for word in WORDS:
        check(f"\n- `{word}`: ".encode() in root.stdout, f"root lists {word}")
    check(f"\n- `pdf`: {PDF_SUMMARY}\n".encode() in root.stdout, "root has the PDF summary")

    # What the built command prints, not only what the files hold.
    line = re.search(r"\n- `gc`: ([^\n]*)", root.stdout.decode())
    for form, shown_text in (("help gc", call("help", "gc")), ("gc --skill", call("gc", "--skill"))):
        wrong = gc_problems(shown_text.stdout.decode(), line.group(1) if line else "")
        check(shown_text.returncode == 0 and not wrong, f"{form} warns about deletion", wrong)

    for args in (("help", "nosuch-canary"), ("help", "a", "b")):
        result = call(*args)
        check(result.returncode == 2 and result.stdout == b"" and result.stderr.count(b"\n") == 1
              and result.stderr.endswith(b"\n") and b"canary" not in result.stderr, f"refused {args}", shown(result))

    forms = set()
    for text in texts.values():
        for tail in re.findall(r"(?<![\w-])noko((?: [a-z-]+)+? --help(?: --effects)?)(?![\w-])", text):
            forms.add(tuple(tail.split()))
    check(len(forms) >= 20, "at least 20 help forms are named", len(forms))
    pdf_help = None
    with concurrent.futures.ThreadPoolExecutor(max_workers=WORKERS) as pool:
        ordered = sorted(forms)
        for form, result in zip(ordered, pool.map(lambda f: call(*f), ordered)):
            check(result.returncode == 0 and result.stdout != b"", f"noko {' '.join(form)}", shown(result))
            if form == ("pdf", "--help"):
                pdf_help = result
    check(pdf_help is not None, "guides point to pdf --help")
    if pdf_help is not None:
        wrong = pdf_cli_problems(pdf_help.stdout.decode())
        check(pdf_help.stderr == b"" and not wrong, "pdf --help describes the available commands", wrong)
        split_help = call("pdf", "split", "--help")
        check((split_help.returncode, split_help.stdout, split_help.stderr) == (0, pdf_help.stdout, b""),
              "pdf split --help equals pdf --help", shown(split_help))

    long_help, short_help = call("workflow", "--help"), call("workflow", "-h")
    golden = (ROOT / "odin/flowgraph/tests/workflow_help.golden").read_bytes()
    check((long_help.returncode, long_help.stdout, long_help.stderr) == (0, golden, b""),
          "workflow --help equals odin/flowgraph/tests/workflow_help.golden", shown(long_help))
    check((short_help.returncode, short_help.stdout, short_help.stderr) == (0, long_help.stdout, b""),
          "workflow -h equals --help", shown(short_help))
    missing = [name for name in ACTIONS if f"\n  {name} ".encode() not in long_help.stdout]
    check(not missing, "workflow help names every action", missing)

    # Each listed action has an owner: only the last fallback prints this exact line.
    fallback = b"noko: workflow: usage\n"
    control = call("workflow", "nosuch", "--no-such-option", probe=True)
    check(control.returncode == 2 and control.stderr == fallback, "control: an unknown action falls back", shown(control))
    second = {"package": ["list"], "manifest": ["validate"]}
    for name in ACTIONS:
        # The owners of these print the same line as the fallback.
        if name in ("inspect", "validate", "run", "review-run"):
            continue
        result = call("workflow", name, *second.get(name, []), "--no-such-option", probe=True)
        check(result.stderr != fallback, f"workflow {name} has an owner", shown(result))
    for name in ("run", "review-run"):
        result = call("workflow", name, "--help")
        check(result.returncode == 0 and f"noko workflow {name} ".encode() in result.stdout,
              f"workflow {name} has an owner", shown(result))

    for args in (("--help",), ("-h",), ("list", "--help"), ("refresh", "--help"), ("default", "set", "-h")):
        result = call("model", *args)
        check(result.returncode == 0 and result.stderr == b"" and result.stdout.startswith(b"usage: noko model"),
              f"model help {args}", shown(result))
    result = call("model", "nosuch", "--help")
    check(result.returncode == 2 and result.stdout == b"", "model nosuch --help is usage", shown(result))

    result = call("workflow", "show", "--skill")
    check(result.returncode == 2 and result.stdout == b"", "a deeper --skill stays data", shown(result))

    read, write = os.pipe()
    os.close(read)
    try:
        broken = call("help", "workflow", stdout=write)
    finally:
        os.close(write)
    check(broken.returncode == 1, "a closed stdout is a reported failure, not a signal", broken.returncode)

    for directory in (home, cwd):
        check(not list(directory.iterdir()), "help wrote nothing", sorted(p.name for p in directory.iterdir()))


def controls(work):
    sys.path.insert(0, str(ROOT / "tests"))
    import native_tests
    from cli_selection_counts import check_transitions, plain_log

    mutants = (("skill_anywhere", "guides.skill_is_exact", "guides.help_words_route"),
               ("publish_short", "guides.render_refuses_one_byte_short", "guides.render_writes_front_matter"))
    faults = fault_controls.wanted("verify:help-guides", fault_controls.defines(
        "GUIDES_MUTANT", (name for name, *_ in mutants), "odin/guides"))
    work = pathlib.Path(work).resolve()
    work.mkdir(mode=0o700, parents=True, exist_ok=True)

    def build(mutant, names):
        out = work / f"guides-{mutant or 'clean'}"
        argv = ["odin", "test", "odin/guides", "-vet", check_modes.tool(),
                "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES={names}",
                f"-out:{out}", native_tests.STATE_LOG]
        if faults and mutant:
            # odin test removes -out: after its run unless told to keep it; the seeded run needs it.
            argv.extend(["-keep-executable", f"-define:GUIDES_MUTANT={mutant}"])
        result = subprocess.run(argv, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=LIMIT)
        return out, result

    # The runner exits 0 when no name matches, so every run must also report its test count.
    def ran(output, count):
        return f"Finished {count} test{'' if count == 1 else 's'} in" in output

    def verdict(result, names, label, *, failed=False):
        try:
            output = plain_log(result.stdout.decode("utf-8"))
            if failed:
                native_tests.failed_only(names[0], result.returncode, output)
            else:
                native_tests.clean(names, result.returncode, output)
            check_transitions(names, output, terminal="Failed" if failed else "Successful")
        except (UnicodeError, native_tests.Rejected) as error:
            check(False, label, str(error))
        else:
            check(True, label)

    # Seeded defect, the test that must fail, the test that must still pass.
    clean_names = tuple(name for row in mutants for name in row[1:])
    native_tests.clean_controls(clean_names)
    if faults:
        for _, failing, passing in mutants:
            native_tests.clean_controls((passing,))
            native_tests.failed_controls(failing)
        with concurrent.futures.ThreadPoolExecutor(max_workers=WORKERS) as pool:
            clean = pool.submit(build, "", ",".join(clean_names))
            built = [pool.submit(build, mutant, passing) for mutant, _, passing in mutants]
            _, result = clean.result()
            output = result.stdout.decode("utf-8", "replace")
            check(result.returncode == 0 and ran(output, 4), "clean run of the four named tests", output)
            verdict(result, clean_names, "exact clean run of the four named tests")
            for (mutant, failing, passing), future in zip(mutants, built):
                binary, result = future.result()
                output = result.stdout.decode("utf-8", "replace")
                check(result.returncode == 0 and ran(output, 1), f"{mutant}: {passing} still passes", output)
                verdict(result, (passing,), f"{mutant}: exact survivor")
                if not binary.exists():
                    check(False, f"{mutant}: the test binary was built")
                    continue
                seeded = subprocess.run([str(binary), f"-tests:{failing}"], cwd=ROOT, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT, timeout=LIMIT)
                output = seeded.stdout.decode("utf-8", "replace")
                check(seeded.returncode != 0 and failing.split(".")[1] in output and ran(output, 1),
                      f"{mutant}: {failing} fails", output)
                verdict(seeded, (failing,), f"{mutant}: exact seeded failure", failed=True)
    else:
        _, result = build("", ",".join(clean_names))
        output = result.stdout.decode("utf-8", "replace")
        check(result.returncode == 0 and ran(output, 4), "clean run of the four named tests", output)
        verdict(result, clean_names, "exact clean run of the four named tests")

    main_text, texts = MAIN.read_text(), guide_texts()
    check(not dispatch_problems(main_text, texts), "the unchanged main.odin agrees")
    hidden = main_text.replace('"__desktop-job"', '"__unexpected-child"')
    found = dispatch_problems(hidden, texts)
    check("missing desktop child dispatch" in found and any("__unexpected-child" in p for p in found),
          "private dispatch is exact", found)
    leaked = {**texts, "noko": texts["noko"] + "\n__desktop-job\n"}
    check("private desktop child advertised in public help" in dispatch_problems(main_text, leaked),
          "leaked desktop child is detected")
    seeded = main_text + '\n\tif len(args) >= 2 && args[1] == "zzcommand" {}\n'
    problems = dispatch_problems(seeded, texts)
    check(any("zzcommand" in problem for problem in problems), "new_command is noticed", problems)

    # The old promise is noticed even beside both flags.
    seeded_gc = texts["gc"] + "\nThis build removes nothing in any mode.\n"
    check(gc_problems(seeded_gc, GC_ROOT_LINE) == ["guide promises that nothing is deleted"],
          "old_promise is noticed", gc_problems(seeded_gc, GC_ROOT_LINE))
    check(gc_problems(texts["gc"], "Report expired local storage and remove nothing.")
          == ["root line promises that nothing is deleted", "root line differs"], "old_summary is noticed")

    check(not word_problems(texts), "the unchanged guides hold every word")
    lost = dict(texts, session=re.sub(r"(?<![a-z0-9-])lineage(?![a-z0-9-])", "x", texts["session"]))
    check(word_problems(lost) == ["session lineage"], "lost_action is noticed", word_problems(lost))
    # A connector write and the conversion action cannot drop out of their guides.
    for word, action in (("notion", "publishPage"), ("gdocs", "untrash"), ("apple", "set-flagged"),
                         ("calendar", "free-busy"), ("workflow", "convert")):
        lost = dict(texts)
        lost[word] = re.sub(rf"(?<![a-z0-9-]){action}(?![a-z0-9-])", "x", texts[word])
        check(word_problems(lost) == [f"{word} {action}"], f"lost {word} {action} is noticed", word_problems(lost))


def main():
    args = sys.argv[1:]
    if args == ["source"]:
        source()
    elif len(args) == 3 and args[0] == "run":
        run(args[1], args[2])
    elif len(args) == 2 and args[0] == "controls":
        controls(args[1])
    else:
        sys.exit("usage: check.py source | run NOKO WORK_DIR | controls WORK_DIR")
    print(f"checked={checked} failures={len(failures)}")
    sys.exit(1 if failures else 0)


main()
