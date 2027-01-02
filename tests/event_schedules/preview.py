"""Offline preview admission checks and production replay."""
from contextlib import ExitStack
import fcntl
import json
import os
import re
import select
import stat
import subprocess
from pathlib import Path

HERE = Path(__file__).resolve().parent
DRY, READ = "--dry-run", "--read-only"
REFUSED = (2, b"", b"events schedules cancel does not support --dry-run or --read-only\n")
DOCUMENT = (b'{"keep":{"f":1.50e+400},"sources":['
            b'{"kind":"cron","id":"a","schedule":"0 * * * * *","paused":false},'
            b'{"kind":"cron","id":"b","schedule":"0 * * * * *"},'
            b'{"kind":"cron","id":"p","schedule":"0 * * * * *","paused":true}],'
            b'"rules":[{"id":"r","source":"a","workflow":"none","input_template":{}}]}\n')
PAUSED = DOCUMENT.replace(b'"paused":false', b'"paused":true')


def regression(exe, fixture, schedules, check):
    for args in json.loads((HERE / "preview-regression.json").read_text()):
        root = fixture(DOCUMENT)
        result = schedules(exe, root, *args)
        data = (root / "events.json").read_bytes()
        check(result == REFUSED and data == DOCUMENT,
              f"preview regression {args}: {result!r}; active row committed={data == PAUSED}")
    result = schedules(exe, None, "cancel", "a", DRY)
    check(result == REFUSED, f"preview unset-root regression: {result!r}")

HELP = (
    b"Usage: noko events schedules {list|inspect ID|cancel ID} [--output json|jsonl|text|table]\n"
    b"  Also accepted without effect: --scope --event-file --file --mock-scenario --status --limit --runtime-environment-channel\n"
    b"  --dry-run and --read-only have no effect on list or inspect and are unsupported for cancel.\n"
    b"  Set NOKO_EVENTS_OFFLINE_ROOT to the absolute private directory holding events.json.\n"
)
MISSING = (1, b"", b"schedule not found\n")
UNSET = (1, b"", b"cannot read event configuration: NOKO_EVENTS_OFFLINE_ROOT is not set\n")
BUSY = (1, b"", b"event configuration is busy\n")


def snapshot(tree):
    entries = {}

    def capture(path):
        st = path.lstat()
        content = None
        if stat.S_ISLNK(st.st_mode):
            content = os.readlink(path)
        elif stat.S_ISREG(st.st_mode):
            content = path.read_bytes()
        entries[path] = (st.st_mode, st.st_dev, st.st_ino, st.st_size,
                         st.st_uid, st.st_gid, st.st_nlink, st.st_mtime_ns, st.st_ctime_ns, content)
        if stat.S_ISDIR(st.st_mode):
            for child in sorted(path.iterdir()):
                capture(child)

    capture(tree)
    return entries


def watch(stack, entries):
    queue = select.kqueue()
    stack.callback(queue.close)
    flags = (select.KQ_NOTE_WRITE | select.KQ_NOTE_DELETE | select.KQ_NOTE_RENAME |
             select.KQ_NOTE_EXTEND | select.KQ_NOTE_ATTRIB | select.KQ_NOTE_LINK | select.KQ_NOTE_REVOKE)
    changes = []
    for path, (mode, *_) in entries.items():
        if stat.S_ISDIR(mode) or path.name == "events.json":
            fd = os.open(path, os.O_EVTONLY | os.O_NOFOLLOW)
            stack.callback(os.close, fd)
            changes.append(select.kevent(fd, filter=select.KQ_FILTER_VNODE,
                                         flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR, fflags=flags))
    queue.control(changes, 0, 0)
    return queue, len(changes)


def inert(work, invoke, expected, label, check):
    before = snapshot(work)
    with ExitStack() as stack:
        queue, count = watch(stack, before)
        actual = invoke()
        events = queue.control(None, count, 0)
        after = snapshot(work)
    check(actual == expected, f"{label}: expected {expected!r}, got {actual!r}")
    changed = [str(p.relative_to(work)) for p in before.keys() | after.keys()
               if before.get(p) != after.get(p)]
    check(not changed, f"{label}: changed tree entries {sorted(changed)}")
    check(not events, f"{label}: unexpected vnode events {events}")


def positioned(op, id_, flags):
    return [*flags[0], op, *flags[1], *([id_] if id_ else []), *flags[2]]


def placed(flag, position):
    return [[flag] if i == position else [] for i in range(3)]


def ordering(check):
    source = (HERE.parents[1] / "odin/cmd/noko/events_schedules_darwin.odin").read_text()
    parser = source.split("sch_parse :: proc", 1)[1].split("\n}\n", 1)[0]
    main = source.split("schedules_main :: proc", 1)[1]
    refusal = (
        'if cmd.op == .Cancel && preview {\n'
        '        return sch_error(2, "events schedules cancel does not support --dry-run or --read-only")\n'
        '    }'
    )
    parser = parser.expandtabs(4)
    early = "if code := sch_parse(args, &cmd); code != 0 {\n        return code\n    }"
    main = main.expandtabs(4)
    check(0 <= parser.find("if cmd.help") < parser.find("if cmd.count !=") <
          parser.find(refusal) < parser.find("cmd.id ="), "preview refusal must follow help and arity inside sch_parse")
    check(not re.search(r"\b(?:getenv|ROOT_VARIABLE|eventschedulefile|open|flock)\b", parser),
          "schedule parser may not resolve a root or access storage")
    calls = [main.find(call) for call in ("posix.getenv", "eventschedulefile.cancel(", "eventschedulefile.read(")]
    check(main.startswith("(args: []string) -> int {\n    cmd: Sch_Command\n    " + early) and
          all(i >= 0 and i > main.index(early) for i in calls),
          "schedules_main must return parse errors before root access or storage calls")


def row_output(row, next_time, id_, paused, second):
    return row(id_, "0 * * * * *", paused, next_time=None if paused else next_time(second))


def projection(row, next_time, op, id_, paused, second):
    if op == "list":
        rows = ",".join(row_output(row, next_time, key, key in paused, second) for key in ("a", "b", "p"))
        return f"[{rows}]\n".encode()
    return (row_output(row, next_time, id_, id_ in paused, second) + "\n").encode()


def cli(exe, work, fixture, schedules, timed, row, next_time, check):
    calibration = work / "vnode-calibration"
    calibration.mkdir(mode=0o700)
    with ExitStack() as stack:
        queue, count = watch(stack, snapshot(calibration))
        transient = calibration / "transient"
        transient.touch()
        transient.unlink()
        check(any(event.fflags & select.KQ_NOTE_WRITE for event in queue.control(None, count, 0)),
              "kqueue missed a transient create/unlink")

    placements = [placed(flag, i) for flag in (DRY, READ) for i in range(3)]
    placements += [[[first, second], [], []] for first, second in ((DRY, READ), (READ, DRY))]
    placements += [[[DRY], [], [READ]], [[READ], [DRY], []], [[DRY], [DRY], []], [[], [READ], [READ]]]
    cases = ("active", "paused", "missing", "unset", "absent", "invalid", "locked")
    for case in cases:
        id_ = {"paused": "p", "missing": "missing"}.get(case, "a")
        with ExitStack() as stack:
            root = None
            if case == "absent":
                root = work / "absent-preview"
            elif case != "unset":
                root = fixture(b"not json" if case == "invalid" else DOCUMENT)
                nested = root / "nested"
                nested.mkdir(mode=0o700)
                (nested / "sentinel").write_bytes(b"keep")
                if case == "locked":
                    fd = os.open(root, os.O_RDONLY)
                    stack.callback(os.close, fd)
                    fcntl.flock(fd, fcntl.LOCK_EX)
                    inert(work, lambda: schedules(exe, root, "cancel", id_), BUSY, "plain locked cancel", check)

            def observed(args, expected):
                inert(work, lambda: schedules(exe, root, *args), expected, f"{case} {args}", check)

            for flags in placements:
                observed(positioned("cancel", id_, flags), REFUSED)
            observed([READ, "--output", "json", "cancel", DRY, id_, "--limit=1", READ], REFUSED)
            for flag in (DRY, READ):
                for i in range(3):
                    for value in ("", "true", "false"):
                        message = b"invalid option\n" if not value else f"unknown option {flag}\n".encode()
                        observed(positioned("cancel", id_, placed(f"{flag}={value}", i)), (2, b"", message))

    root = fixture(DOCUMENT)
    for selected in (None, root):
        for args in ([DRY, "cancel", "--help"], ["cancel", READ, "--help"],
                     [READ, "cancel", "--help", DRY], ["cancel", "a", DRY, "--help", READ]):
            inert(work, lambda: schedules(exe, selected, *args), (0, HELP, b""), f"preview help {args}", check)
    for args, message in ((["cancel", DRY], b"invalid event command arguments\n"),
                          (["cancel", DRY, "a", "b"], b"invalid event command arguments\n"),
                          (["cancel", "a", READ, "--output=yaml", "--help"], b"invalid output format\n")):
        inert(work, lambda: schedules(exe, root, *args), (2, b"", message), f"precedence {args}", check)
    paused = {"p"}
    for op, id_ in (("list", ""), ("inspect", "a"), ("inspect", "b"), ("inspect", "p")):
        for flags in ((DRY,), (READ,), (DRY, READ), (READ, READ, DRY, DRY)):
            timed(exe, root, positioned(op, id_, [flags[:1], [], flags[1:]]),
                  lambda second: projection(row, next_time, op, id_, paused, second))
    check((root / "events.json").read_bytes() == DOCUMENT, "preview reads changed the file")

    root = fixture(DOCUMENT)
    for args in ([DRY, "cancel", "a"], ["cancel", "b", READ], ["cancel", DRY, "p"], ["cancel", "missing", READ]):
        inert(work, lambda: schedules(exe, root, *args), REFUSED, f"before plain cancel {args}", check)

    def reopen(paused_ids):
        for op, id_ in (("list", ""), ("inspect", "a"), ("inspect", "b"), ("inspect", "p")):
            timed(exe, root, positioned(op, id_, [[], [], []]),
                  lambda second: projection(row, next_time, op, id_, paused_ids, second))
        check(schedules(exe, root, "inspect", "missing") == MISSING, "missing row appeared on reopen")

    reopen({"p"})
    output = (0, (row("a", "0 * * * * *", True) + "\n").encode(), b"")
    value_root = fixture(DOCUMENT)
    check(schedules(exe, value_root, "cancel", "a", "--file=--dry-run") == output,
          "plain cancel with preview text in an option value")
    check((value_root / "events.json").read_bytes() == PAUSED, "cancel with option value changed unexpected bytes")
    check(schedules(exe, root, "cancel", "a") == output, "plain active cancel")
    check((root / "events.json").read_bytes() == PAUSED, "plain cancel changed bytes outside selected pause")
    reopen({"a", "p"})
    check(schedules(exe, root, "cancel", "a") == output, "plain paused retry")
    check((root / "events.json").read_bytes() == PAUSED, "plain paused retry changed bytes")
    check(schedules(exe, root, "cancel", "missing") == MISSING, "plain missing cancel")
    check((root / "events.json").read_bytes() == PAUSED, "plain missing cancel changed bytes")


TRACE_LENGTHS = {
    "dry_run": 2, "read_only_run": 2, "unavailable_run": 3, "help_run": 2,
    "reads_run": 3, "plain_run": 3, "retry_run": 4, "missing_run": 3,
}
IDS = {"a", "b", "p"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique_object(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), "duplicate ITF object key")
    return result


def pause_set(value):
    require(type(value) is dict and set(value) == {"#set"}, "expected ITF set")
    items = value["#set"]
    require(type(items) is list and all(type(item) is str and item in IDS for item in items)
            and len(set(items)) == len(items), "invalid pause set")
    return set(items)


def decode(path, length):
    trace = json.loads(path.read_text(), object_pairs_hook=unique_object)
    require(set(trace) == {"#meta", "vars", "states"} and
            trace["#meta"]["format"] == "ITF" and trace["#meta"]["status"] == "ok" and
            trace["vars"] == ["input", "prior", "result"], "invalid ITF header")
    states = trace["states"]
    require(type(states) is list and len(states) == length, "unexpected trace length")
    for index, state in enumerate(states):
        require(set(state) == {"#meta", "input", "prior", "result"} and
                state["#meta"] == {"index": index} and type(state["#meta"]["index"]) is int, "invalid ITF state")
        inp, out = state["input"], state["result"]
        require(set(inp) == {"op", "id", "flags", "available"} and
                set(out) == {"code", "output", "dispatched", "paused"}, "unexpected ITF fields")
        op, id_, flags, available = (inp[k] for k in ("op", "id", "flags", "available"))
        allowed_ops = {"cancel", "inspect", "help", "list"} if index else {"init"}
        require(type(op) is str and op in allowed_ops and type(id_) is str and
                (id_ in IDS | {"missing"} if op in ("cancel", "inspect") else id_ == "") and
                type(available) is bool and type(flags) is list and len(flags) == 3 and
                all(type(part) is list and all(f in (DRY, READ) for f in part) for part in flags), "invalid ITF inputs")
        encoded = out["code"]
        kind = out["output"]
        require(type(encoded) is dict and set(encoded) == {"#bigint"} and encoded["#bigint"] in ("0", "1", "2") and
                type(out["dispatched"]) is bool and type(kind) is str and
                kind in {"init", "usage", "help", "root", "missing", "row", "list"}, "invalid ITF result")
        prior, paused = pause_set(state["prior"]), pause_set(out["paused"])
        code = int(encoded["#bigint"])
        if index == 0:
            require((flags, available, code, kind, out["dispatched"], prior, paused) ==
                    ([[], [], []], True, 0, "init", False, {"p"}, {"p"}), "invalid ITF initialization")
        else:
            require(kind != "init" and out["dispatched"] == (kind in ("row", "list", "missing")),
                    "inconsistent ITF dispatch")
        yield op, id_, flags, available, code, kind, prior, paused


def replay(exe, trace, length, fixture, schedules, timed, row, next_time, check):
    root = fixture(DOCUMENT)

    def reopen(paused):
        timed(exe, root, ["list"], lambda second: projection(row, next_time, "list", "", paused, second))
        sources = json.loads((root / "events.json").read_bytes())["sources"]
        return {s["id"] for s in sources if s.get("paused") is True}

    actual_paused = reopen({"p"})
    for index, (op, id_, flags, available, code, kind, prior, paused) in enumerate(decode(trace, length)):
        label = f"{trace.name} state {index}"
        check(actual_paused == prior, f"{label}: prior pause set {actual_paused}")
        if index == 0:
            continue
        args = positioned("cancel" if op == "help" else op, id_, flags)
        if op == "help":
            args.append("--help")
        selected = root if available else None
        if kind in ("row", "list"):
            # Compare the full projection across the clock bracket, including
            # status and empty stderr. Use only decoded inputs for invocation.
            require(code == 0 and (kind == "list") == (op == "list"), f"{label}: inconsistent output class")
            timed(exe, selected, args, lambda second: projection(row, next_time, op, id_, paused, second))
        else:
            status, stdout, stderr = {"usage": REFUSED, "help": (0, HELP, b""),
                                      "root": UNSET, "missing": MISSING}[kind]
            require(code == status, f"{label}: inconsistent exit")
            actual = schedules(exe, selected, *args)
            check(actual == (code, stdout, stderr), f"{label}: {args} returned {actual!r}")
        actual_paused = reopen(paused)
        check(actual_paused == paused, f"{label}: reopened pause set {actual_paused}, expected {paused}")


def formal(scratch, check):
    scratch.mkdir(mode=0o700)
    base = HERE.parents[1] / "odin/eventschedules/proofs/Schedules.lean"
    combined = base.read_bytes() + b"\n" + (HERE / "Preview.lean").read_bytes()
    if not check(not re.search(rb"\b(sorry|admit|axiom|native_decide)\b", combined), "preview proof escape"):
        return []
    proof = scratch / "PreviewCombined.lean"
    proof.write_bytes(combined)
    model = HERE / "preview.qnt"
    stages = [
        ("lean", ["lean", str(proof)]),
        ("raven-quint", [str(HERE.parents[1] / ".raven/raven"), "quint", "check", str(model)]),
        ("quint-named", ["quint", "test", str(model), "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", str(scratch / "{test}.itf.json")]),
        ("quint-invariant", ["quint", "run", str(model), "--backend", "rust", "--seed=12345",
                             "--invariant=safe", "--max-samples=100", "--max-steps=12", "--verbosity=1"]),
    ]
    ok = True
    for name, cmd in stages:
        log = scratch / f"{name}.log"
        code = None
        with log.open("wb") as stream:
            stream.write(("$ " + " ".join(cmd) + "\n").encode())
            stream.flush()
            try:
                code = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=stream, stderr=subprocess.STDOUT,
                                      timeout=60).returncode
            except (OSError, subprocess.TimeoutExpired) as exc:
                stream.write(f"\n{exc}\n".encode())
            stream.write(f"\n[exit {code}]\n".encode())
        print(f"preview {name}: exit {code} log: {log}", flush=True)
        if not check(code == 0, f"preview {name}: exit {code}, log {log}"):
            ok = False
    named = {p.name.removesuffix(".itf.json"): p for p in scratch.glob("*.itf.json")}
    complete = check(named.keys() == TRACE_LENGTHS.keys(), f"unexpected named traces {sorted(named)} in {scratch}")
    return [(named[name], length) for name, length in TRACE_LENGTHS.items()] if ok and complete else []
