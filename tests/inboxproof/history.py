"""Validate the portable Inbox history and align it with this dispatch's products."""

from itertools import islice
import json
import os
from pathlib import Path
import re
import stat

import inventory as ledger
import native_tests
import proof_dispatch as dispatch


MANIFEST_LIMIT = 128 * 1024
LOG_LIMIT = 128 * 1024
HISTORY_SELECT = r".*(?:\binboxproof (?:history|inventory|replay|checked mutant)\b|\[ERROR\]|\[FATAL\]|\[PANIC\]|unknown inboxproof mutant).*"
RUNNER = r"^\[INFO \] --- \[[^\n]+\] Starting test runner with 1 thread\.$"
REPLAY_TEST = f"main.{ledger.REPLAY}"
PRIOR_TESTS = (f"main.{ledger.INVENTORY}", "main.inboxproof_itf_rejects_invalid_actions")
SEED = r"^\[INFO \] --- \[[^\n]+\] The random seed sent to every test is: ([1-9][0-9]{0,18})\. Set with -define:ODIN_TEST_RANDOM_SEED=n\.$"
REPLY_NAMED = tuple(item for item in ledger.trace_rows() if item[0].startswith("reply/named/"))
WITNESSES = (*REPLY_NAMED, (ledger.TORN, 61))
PREFIX_SOURCES = dict(zip((name for name, _ in ledger.HISTORY_FILES[1:]),
                          (ledger.PRUNE, ledger.PRUNE, ledger.TORN, ledger.TORN), strict=True))


def require(condition, message):
    if not condition:
        raise dispatch.Rejected(message)


def canonical(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False,
                       allow_nan=False) + "\n").encode("utf-8")


def decode(raw):
    try:
        return dispatch._decode(raw.decode("utf-8"))
    except RecursionError as error:
        raise dispatch.Rejected("Inbox history JSON nesting exceeds parser limit") from error


def canonical_document(raw):
    doc = decode(raw)
    try:
        require(canonical(doc) == raw, "noncanonical Inbox history JSON")
    except RecursionError as error:
        raise dispatch.Rejected("Inbox history JSON nesting exceeds encoder limit") from error
    return doc


def keys(value, names):
    require(type(value) is dict and value.keys() == set(names.split()), f"expected Inbox history keys: {names}")


def exact(actual, expected, what):
    # JSON byte equality distinguishes bool, integer and floating-point values.
    require(canonical(actual) == canonical(expected), f"wrong Inbox history {what}")


def hex_id(value, length=64):
    return (type(value) is str and re.fullmatch(rf"[0-9a-f]{{{length}}}", value)
            and len(set(value)) > 1)


def number(value, low, high):
    return type(value) is int and low <= value <= high


def descriptor(value, limit=ledger.MAX_TRACE_BYTES):
    keys(value, "length sha256")
    require(number(value["length"], 1, limit) and hex_id(value["sha256"]), "invalid Inbox history descriptor")
    return value


def identity(raw):
    return {"length": len(raw), "sha256": dispatch._digest(raw)}


def audit_receipt(raw, manifest_pin, audit_pin):
    require(hex_id(audit_pin), "independent Inbox history audit is not pinned")
    require(hex_id(manifest_pin) and dispatch._digest(raw) == audit_pin, "Inbox history audit SHA-256 mismatch")
    doc = canonical_document(raw)
    keys(doc, "version manifestSha256 reviewSha256 reviewedCommit approved obligations results")
    require(hex_id(doc["reviewSha256"]) and hex_id(doc["reviewedCommit"], 40)
            and doc["reviewSha256"] not in (manifest_pin, audit_pin), "invalid Inbox audit review identity")
    exact(doc, {
        "version": 1, "manifestSha256": manifest_pin, "reviewSha256": doc["reviewSha256"],
        "reviewedCommit": doc["reviewedCommit"], "approved": True, "obligations": list(ledger.AUDIT_OBLIGATIONS),
        "results": {
            **{case: {"originalExit": None, "exit": 1, "rows": 12391,
                      "prefix": spec.prefix, "predecessor": spec.prefix - 1} for case, spec in ledger.ARCHIVES.items()},
            "current": {"exit": 0, "rows": 12394, "files": 211, "historyExit": 0,
                        "historyRows": 125, "historyFiles": 5},
        },
    }, "audit receipt")
    return doc


def completions(kind, rows, *, total=False):
    lines = tuple(f"inboxproof {kind} {name} {count}" for name, count in rows)
    if total:
        return (*lines, f"inboxproof {kind} complete {len(rows)} {sum(count for _, count in rows)}")
    return lines


def transcript(raw):
    output = raw.decode("utf-8")
    require(output.endswith("\n") and "\r" not in output and "\0" not in output,
            "incomplete Inbox history transcript")
    return re.sub(r"\x1b\[[0-9;]*m", "", output)


def selected(output, pattern):
    return tuple(line for line in output.splitlines() if re.fullmatch(pattern, line))


def ordered_runner(output, name, expected, *, state="Successful", additionally=()):
    """Require the complete ordered runner events through its terminal summary."""
    events = tuple(
        line for line in output.splitlines()
        if re.search(r"Test #\d+ \S+ changed state to |^Finished |^ - |\binboxproof (?:replay|inventory|history|checked mutant)\b"
                     r"|\[(?:ERROR|FATAL|PANIC)\]|\b(?:relay fixture:|unknown inboxproof mutant)", line)
    )
    require(len(events) == len(expected) + 3 + len(additionally), f"unexpected Inbox events for {name}")
    start = re.fullmatch(rf"\[INFO \] --- \[[^\n]+\] Test #(\d+) {re.escape(name)} changed state to Running\.", events[0])
    require(start is not None, f"missing Inbox runner start for {name}")
    terminal = len(expected) + 1
    require(re.fullmatch(rf"\[INFO \] --- \[[^\n]+\] Test #{start[1]} {re.escape(name)} changed state to {state}\.",
                         events[terminal]) and events[terminal + 1].startswith("Finished 1 test in ")
            and events[terminal + 2:] == additionally, f"misordered Inbox runner verdict for {name}")
    return events[1:terminal]


def history_log(raw, status):
    output = transcript(raw)
    require(type(status) is int and status == 0, "Inbox history replay failed")
    name = f"main.{ledger.HISTORY}"
    native_tests.clean((name,), status, output)
    wanted = completions("history", ledger.HISTORY_FILES, total=True)
    require(ordered_runner(output, name, wanted) == wanted,
            "wrong Inbox native history completions")


def old_failure(output, completed, diagnostic):
    ran, ended = native_tests.results(output)
    require(ran == ["1"] and ended == [(REPLAY_TEST, "Failed")]
            and "No test found for the name" not in output
            and re.fullmatch(rf"Finished 1 test in {native_tests._ELAPSED}\. The test failed\.",
                             "\n".join(native_tests._summaries(output))),
            "wrong historical Inbox runner failure")
    wanted = completions("replay", completed)
    target = diagnostic.split(" ", 1)[0]
    summary = f" - {REPLAY_TEST} \t{diagnostic}"
    events = ordered_runner(output, REPLAY_TEST, (*wanted, "", ""), state="Failed", additionally=(summary,))
    compare_line = 289 if "journalSettled" in diagnostic else 286
    require(events[:-2] == wanted
            and re.fullmatch(rf"\[ERROR\] --- \[[^\n]+\] \[events_inboxproof_reply_observe_darwin_test\.odin:{compare_line}:inboxproof_reply_compare\(\)\] {re.escape(diagnostic)}", events[-2])
            and re.fullmatch(rf"\[ERROR\] --- \[[^\n]+\] \[events_inboxproof_darwin_test\.odin:372:inboxproof_replay\(\)\] inboxproof replay failed at {re.escape(target)}", events[-1]),
            "wrong historical Inbox completions or first diagnostic")
    require(output.rstrip("\n").endswith("\n" + summary), "unaccounted historical Inbox log suffix")


def runner_seeds(output, seeds):
    require(type(seeds) is list and all(number(seed, 1, (1 << 63) - 1) for seed in seeds)
            and re.findall(SEED, output, re.M) == [str(seed) for seed in seeds],
            "wrong historical Inbox runner seeds")


def portable_log(files, entry, stem, *, pin=None, replacements=0):
    keys(entry, "checkoutReplacements name portable raw")
    name = f"transcripts/{stem}.log.baseline"
    exact(entry["name"], name, "transcript name")
    exact(entry["checkoutReplacements"], replacements, "projection replacement count")
    raw, portable = descriptor(entry["raw"], LOG_LIMIT), descriptor(entry["portable"], LOG_LIMIT)
    if pin is not None:
        exact(raw["sha256"], pin, "original transcript pin")
    content = files[name]
    exact(identity(content), portable, "portable transcript bytes")
    output = transcript(content)
    require(output.count("<checkout>") == replacements
            and not re.search(r"(?:^|[\s'\"(])/(?:[^\s/'\"]+/)+", output, re.M),
            "invalid Inbox transcript path projection")
    if replacements:
        # The custody audit binds the omitted raw bytes and the original path.
        require(raw["sha256"] != portable["sha256"]
                and raw["length"] == portable["length"] + replacements * 62, "invalid projected log lengths")
    else:
        exact(raw, portable, "unchanged transcript projection")
    return output


def compare_inventory(output, rows):
    require(selected(output, r".*\binboxproof (?:inventory|replay|history|checked mutant)\b.*")
            == completions("inventory", rows, total=True), "wrong archived Inbox inventory")
    require(not re.search(r"\[(?:ERROR|FATAL|PANIC)\]|relay fixture:", output), "failed archived Inbox inventory")


def origin_table(value, commits):
    keys(value, " ".join(commits))
    plans = {entry.destination.removeprefix("T/"): entry for entry in ledger.formal_plan() if entry.traces}
    for lane, commit in commits.items():
        origin, producer = value[lane], plans[lane]
        keys(origin, "argv commit count exit files key raven receipt streams")
        exact(origin["argv"], [arg.replace("{output}/", "{traces}/") for arg in producer.argv], "archived generator argv")
        exact((origin["commit"], origin["count"], origin["exit"], origin["raven"]),
              (commit, len(producer.traces.cases), 0, ledger.RAVEN_PIN), "archived generator identity")
        require(hex_id(origin["key"]), "invalid archived origin key")
        descriptor(origin["receipt"])
        keys(origin["streams"], "stdout")
        descriptor(origin["streams"]["stdout"])
        paths = tuple(model.path for model in ledger.MODELS)
        keys(origin["files"], " ".join(paths))
        for path in paths:
            item = origin["files"][path]
            keys(item, "resolved sha256")
            require(item["resolved"] == path and hex_id(item["sha256"]), "invalid archived generator closure")
    for model in ("reply", "relay"):
        left, right = value[f"{model}/named"], value[f"{model}/sim"]
        exact(left["files"], right["files"], "archived generator source join")
        require(left["key"] != right["key"], "duplicate archived origin key")


def archived_case(case, spec, entry, files):
    keys(entry, "argv completions exit failure manifest minimization ordered original originalExit originalSeeds "
                "origins probe reproduction reproductionSeeds revision rows")
    exact((entry["argv"], entry["exit"], entry["originalExit"], entry["failure"], entry["revision"], entry["rows"]),
          (["{probe}", "-tests:main.inboxproof_replay"], 1, None, spec.failure, ledger.OLD_PROBE_COMMIT, 12391),
          f"{case} execution")
    exact(entry["probe"], {"length": 52743304, "sha256": ledger.OLD_PROBE_SHA256}, f"{case} probe")
    exact(descriptor(entry["manifest"])["sha256"], spec.manifest, f"{case} original manifest")
    origin_table(entry["origins"], {f"{model}/{kind}": spec.generator if model == "reply" else
                                    "393406b9ce3c5d7f4a6aaf1e8116de284adbd465"
                                    for model in ("reply", "relay") for kind in ("named", "sim")})
    rows = ledger.archived_rows()
    require(type(entry["ordered"]) is list and len(entry["ordered"]) == len(rows), f"wrong {case} archive roster")
    indexed = {}
    for record, (path, count) in zip(entry["ordered"], rows, strict=True):
        require(type(record) is list and len(record) == 4, f"invalid {case} archive entry")
        exact((record[0], record[2]), (path, count), f"{case} archive order and rows")
        indexed[path] = descriptor({"length": record[1], "sha256": record[3]})
    exact(indexed[spec.target]["sha256"], spec.full, f"{case} full witness pin")
    completed = rows[:next(i for i, (path, _) in enumerate(rows) if path == spec.target)]
    exact(entry["completions"], completed, f"{case} earlier completions")
    original = portable_log(files, entry["original"], f"{case}-original", pin=spec.original,
                            replacements=38 if case == "iprun1" else 0)
    runner_seeds(original, entry["originalSeeds"])
    require(len(entry["originalSeeds"]) == 2 and entry["originalSeeds"][-1] == spec.seed, f"wrong {case} original seeds")
    starts = list(re.finditer(RUNNER, original, re.M))
    require(len(starts) == 2, f"wrong {case} original runner sequence")
    preamble, prior, replay = original[:starts[0].start()], original[starts[0].start():starts[1].start()], original[starts[1].start():]
    require(not re.search(r"inboxproof (?:inventory|replay|history)|\[(?:ERROR|FATAL|PANIC)\]|^Finished |\bError:", preamble, re.M),
            f"unexpected {case} preflight diagnostics")
    ran, ended = native_tests.results(prior)
    require(ran == ["2"] and ended == [(name, "Successful") for name in PRIOR_TESTS]
            and re.fullmatch(rf"Finished 2 tests in {native_tests._ELAPSED}\. All tests were successful\.",
                             "\n".join(native_tests._summaries(prior))),
            f"wrong {case} original inventory runner transcript")
    compare_inventory(prior, rows)
    old_failure(replay, completed, spec.failure)
    reproduction = portable_log(files, entry["reproduction"], f"{case}-reproduction", pin=spec.reproduction)
    old_failure(reproduction, completed, spec.failure)
    runner_seeds(reproduction, entry["reproductionSeeds"])
    require(len(entry["reproductionSeeds"]) == 1, f"wrong {case} reproduction run count")

    full = trace(files[f"{case}/{spec.target}.baseline"], dict(rows)[spec.target], historical=case == "iprun3")
    minimum_path = f"prefixes/{case}/{spec.target}.baseline"
    minimum_bytes = files[minimum_path]
    minimum, predecessor = spec.prefix, spec.prefix - 1
    keys(entry["minimization"], "minimum predecessor")
    later_target = spec.later_failure.split(" ", 1)[0]
    later_index = next(i for i, (path, _) in enumerate(rows) if path == later_target)
    later = (*completed, (spec.target, predecessor), *rows[len(completed) + 1:later_index])
    for name, count, prior_rows, failure in (("minimum", minimum, completed, spec.failure),
                                              ("predecessor", predecessor, later, spec.later_failure)):
        item = entry["minimization"][name]
        keys(item, "completions error exit log record rows seeds trace")
        exact((item["completions"], item["error"], item["exit"], item["rows"]), (prior_rows, failure, 1, count),
              f"{case} {name} execution")
        descriptor(item["record"])
        expected_bytes = prefix(full, count)
        exact(item["trace"], identity(expected_bytes), f"{case} {name} prefix descriptor")
        log = portable_log(files, item["log"], f"{case}-{count}")
        old_failure(log, prior_rows, failure)
        runner_seeds(log, item["seeds"])
        require(len(item["seeds"]) == 1, f"wrong {case} {name} run count")
    require(identity(minimum_bytes)["sha256"] == spec.minimum and minimum_bytes == prefix(full, minimum),
            f"wrong {case} minimized old trace bytes")
    return indexed


# Reply ITF vocabulary and bounds match the native decoder. Historical Torn
# has one reviewed exception to the action/result relation.
ACTIONS = {
    "init": ("", ()), "arm": ("Ok", ()), "witness": ("Ok|Uncertain", ("Exact|Conflict",)),
    "reserve": ("Stopped|Unrecorded|Duplicate|Conflict|Full|Busy|Uncertain|Committed",
                ("A|B", "Exact|Conflict|Stale", "Commit|Old|New|Quota|Busy")),
    "lookup": ("Duplicate|Unrecorded|No_Effect", ("Exact|Conflict",)),
    "project": ("Log_Failed|Uncertain|Ok|Torn", ("Append|Torn|Sync|SyncUnknown|Reuse",)),
    "activate": ("Stopped|Uncertain|Committed", ("Exact|Conflict|Stale", "Commit|Old|New")),
    "fence": ("Conflict|Stopped|Uncertain|Committed",
              ("Valid|StepsOver|ValueOver|TextOver|DiscordOver|Stale", "Commit|Old|New")),
    "issue": ("Entered|Cancelled", ("Current|Cancelled",)), "transport": ("Posted|Cancelled", ("Current|Cancelled",)),
    "settle": ("Ok|Uncertain", ("Confirmed|Refused|Lost", "Exact|Conflict", "Commit|Old|New")),
    "abandon": ("Stopped|Ok|Uncertain", ("Exact|Conflict", "Commit|Old|New")),
    "recover": ("Unrecorded|No_Effect|Log_Failed|Busy|Ok|Uncertain", ("Exact|Conflict", "Commit|Old|New")),
    "crash": ("Closed", ("Keep|LoseUnsynced",)),
    "reopen": ("LookupRequired|Log_Failed|Unrecorded|Delivered|Rejected|No_Effect|Uncertain|Reserved|Active|Idle", ()),
    "seen": ("Unrecorded|Uncertain|Reused|Published", ("Exact|Conflict", "Commit|Old|New")),
    "save": ("Unrecorded|Ok|Uncertain", ("Exact|Conflict|Marker|Remaining", "Commit|Old|New")),
    "prune": ("Full|Committed|Uncertain", ("Below|Equal|Above", "Room|Full", "Commit|Old|New")),
}
BOOLEANS = "open armed journalSettled terminalSnapshot seenChecked otherReceipt repaired issueAuthorized handoffProven".split()
INTEGERS = {
    "session": 2, "generation": 1, "owner": 2, "logId": 2, "attempt": 2, "attemptGeneration": 1,
    "admittedId": 2, "projections": 2, "callbacks": 2, "posts": 2, "promotions": 2,
}
ENUMS = {
    "blocked": "|Admission|Storage", "witness": "Absent|Exact|Conflict", "claim": "Absent|Reserved|Active|Released",
    "log": "Absent|Unsynced|Durable|Torn", "outcome": "Absent|Delivered|Rejected|No_Effect|Uncertain",
    "proof": "Absent|Unsettled|Settled", "issuePhase": "Absent|Fenced|Entered|Silent|Posted",
    "seen": "Absent|Exact|Conflict", "cursor": "Prior|Candidate", "rival": "|Duplicate|Busy",
}


def member(value, alternatives):
    return type(value) is str and value in alternatives.split("|")


def bigint(value, maximum):
    keys(value, "#bigint")
    require(type(value["#bigint"]) is str and value["#bigint"] in tuple(map(str, range(maximum + 1))),
            "invalid Inbox reply bigint")


def trace(raw, count, *, historical=False):
    doc = decode(raw)
    keys(doc, "#meta vars states")
    meta = doc["#meta"]
    keys(meta, "format format-description source status description timestamp")
    exact((meta["format"], meta["format-description"], meta["source"], meta["status"], doc["vars"]),
          ("ITF", "https://apalache-mc.org/docs/adr/015adr-trace.html", ledger.MODELS[0].path, "ok", ["row", "s"]),
          "Reply ITF envelope")
    description = meta["description"]
    require(type(description) is str and re.fullmatch(r"Created by Quint on [ -~]{1,180}", description)
            and number(meta["timestamp"], 0, (1 << 53) - 1), "invalid Inbox generator metadata")
    states = doc["states"]
    require(type(states) is list and len(states) == count and number(count, 1, 61), "wrong Inbox reply state count")
    for index, state in enumerate(states):
        keys(state, "#meta row s")
        exact(state["#meta"], {"index": index}, "Reply ITF row index")
        row, image = state["row"], state["s"]
        keys(row, "op args id result")
        keys(image, " ".join((*BOOLEANS, *INTEGERS, *ENUMS)))
        bigint(row["id"], 2)
        op, args, result = row["op"], row["args"], row["result"]
        require(type(op) is str and op in ACTIONS and (op == "init") == (index == 0),
                f"invalid Inbox reply operation at {index}")
        results, operands = ACTIONS[op]
        require(member(result, results) and type(args) is list and len(args) == len(operands)
                and all(member(arg, choices) for arg, choices in zip(args, operands)),
                f"invalid Inbox reply action at {index}")
        if historical and index == 20:
            exact((op, args, result), ("project", ["Torn"], "Uncertain"), "historical Torn action")
        elif op == "project":
            require((args == ["Torn"]) == (result == "Torn"), f"wrong Inbox projection result at {index}")
        require(all(type(image[name]) is bool for name in BOOLEANS)
                and all(member(image[name], choices) for name, choices in ENUMS.items()),
                f"invalid Inbox reply state at {index}")
        for name, maximum in INTEGERS.items():
            bigint(image[name], maximum)
    return doc


def prefix(doc, count):
    require(number(count, 1, len(doc["states"])), "invalid Inbox history truncation")
    return canonical({**doc, "states": doc["states"][:count]})


def delta_manifest(path):
    return [{"index": i, "fields": [{"field": [group, key], "before": old, "after": new}]}
            for i, group, key, old, new in ledger.HISTORY_DELTAS.get(path, ())]


def align(before, after, path):
    allowed = {(i, group, key): (old, new)
               for i, group, key, old, new in ledger.HISTORY_DELTAS.get(path, ())}
    observed = {}
    for index, (left, right) in enumerate(zip(before["states"], after["states"], strict=True)):
        for group in ("#meta", "row", "s"):
            for key, value in left[group].items():
                new = right[group][key]
                if canonical(value) != canonical(new):
                    coordinate = (index, group, key)
                    require(coordinate in allowed, f"unreviewed Inbox difference in {path} at {coordinate}")
                    observed[coordinate] = (value, new)
    exact([(key, observed[key]) for key in sorted(observed)],
          sorted(allowed.items()), f"typed differences in {path}")


def reference_current(current, files, tables):
    keys(current, "alignment base history inventory inventoryRevision origins paired pass")
    descriptor(current["base"])
    exact(descriptor(current["paired"])["sha256"], ledger.PAIRED_SHA256, "paired inventory pin")
    exact(current["inventoryRevision"], "18db90911d6f78f0cab015be5a8efefa55ef6288", "paired inventory revision")
    consumer = "ac57a619d77f463fa32f714a8b6b34d7024d1c36"
    origin_table(current["origins"], {
        "history": consumer,
        **{f"{model}/{kind}": ("249d7b46d035a6eeab30083d5c102fad23d75578" if model == "reply" else
                              "6640c1e0b6e3508b6ca7e7083eaa4a129e52dd08")
           for model in ("reply", "relay") for kind in ("named", "sim")},
    })
    exact(current["origins"]["history"]["files"], current["origins"]["reply/named"]["files"],
          "paired alternate generator sources")

    reference = current["alignment"]
    keys(reference, " ".join(path for path, _ in WITNESSES))
    for path, count in WITNESSES:
        case = "iprun3" if path == ledger.TORN else "iprun1"
        item = reference[path]
        keys(item, "after before case deltas rows")
        exact((item["case"], item["rows"], item["before"], item["deltas"]),
              (case, count, tables[case][path], delta_manifest(path)), f"reference alignment for {path}")
        exact(identity(files[f"{case}/{path}.baseline"]), item["before"], f"archived bytes for {path}")
        trace(files[f"{case}/{path}.baseline"], count, historical=path == ledger.TORN)
        descriptor(item["after"])
    exact(reference[ledger.TORN]["after"]["sha256"], ledger.ALTERNATE_SHA256, "paired alternate trace pin")

    for key, kind, test, stem in (("inventory", "inventory", ledger.INVENTORY, "inventory"),
                                   ("pass", "replay", ledger.REPLAY, "pass")):
        item = current[key]
        keys(item, "commit exit files log mode probe record rows seeds")
        exact((item["commit"], item["exit"], item["files"], item["mode"], item["rows"]),
              (consumer, 0, 211, kind, 12394), f"reference {kind} run")
        descriptor(item["probe"], 128 * 1024 * 1024)
        descriptor(item["record"])
        output = portable_log(files, item["log"], stem)
        native_tests.clean((f"main.{test}",), 0, output)
        runner_seeds(output, item["seeds"])
        require(len(item["seeds"]) == 1 and selected(output, HISTORY_SELECT)
                == completions(kind, ledger.trace_rows(), total=True), f"wrong reference Inbox {kind} completions")
    exact(current["inventory"]["probe"], current["pass"]["probe"], "paired consumer binary")
    item = current["history"]
    keys(item, "commit exit items log probe record seeds")
    exact((item["commit"], item["exit"]), ("87cc819cc0f70ddce7f4b9c97f70f2b4eba179ce", 0), "reference history run")
    descriptor(item["probe"], 128 * 1024 * 1024)
    descriptor(item["record"])
    keys(item["items"], " ".join(name for name, _ in ledger.HISTORY_FILES))
    for name, count in ledger.HISTORY_FILES:
        entry = item["items"][name]
        keys(entry, "rows source trace")
        exact((entry["rows"], entry["source"]), (count, reference[PREFIX_SOURCES.get(name, ledger.TORN)]["after"]),
              f"reference history source for {name}")
        derived = descriptor(entry["trace"])
        if name not in PREFIX_SOURCES:
            exact(derived, entry["source"], "reference full alternate descriptor")
        else:
            require(derived["length"] < entry["source"]["length"], "invalid reference prefix length")
    output = portable_log(files, item["log"], "history")
    history_log(output.encode("utf-8"), item["exit"])
    runner_seeds(output, item["seeds"])
    require(len(item["seeds"]) == 1, "wrong reference Inbox history run count")


def bundle_names():
    traces = [f"{'iprun3' if path == ledger.TORN else 'iprun1'}/{path}.baseline" for path, _ in WITNESSES]
    prefixes = [f"prefixes/{case}/{spec.target}.baseline" for case, spec in ledger.ARCHIVES.items()]
    logs = ["history", "inventory", "pass"]
    for case, spec in ledger.ARCHIVES.items():
        logs.extend(f"{case}-{suffix}" for suffix in ("original", "reproduction", spec.prefix, spec.prefix - 1))
    return (*traces, *prefixes, *(f"transcripts/{stem}.log.baseline" for stem in logs))


def closed_tree(root, names, *, private):
    directories = {root: set()}
    for name in names:
        require(type(name) is str and len(name) <= 160 and all(
            re.fullmatch(r"[a-z0-9][a-z0-9_.-]*", part) for part in name.split("/")),
            "invalid Inbox evidence path")
        path = root / name
        while path != root:
            directories.setdefault(path.parent, set()).add(path.name)
            path = path.parent
    for path, expected in directories.items():
        # Bound enumeration even for a tree with unexpected files.
        dispatch._canonical(path)
        info = path.lstat()
        require(stat.S_ISDIR(info.st_mode), f"expected Inbox evidence directory: {path}")
        if private:
            dispatch._directory(path)
        with os.scandir(path) as entries:
            require({entry.name for entry in islice(entries, len(expected) + 1)} == expected,
                    f"unexpected Inbox evidence directory inventory: {path}")


class Bundle:
    """Exact independently pinned input tree and its private per-run snapshot."""

    def __init__(self, root, snapshot):
        self.root, self.snapshot = root, snapshot
        self.names = ("manifest.json", "audit.json", *bundle_names())
        require(hex_id(ledger.AUDIT_SHA256), "independent Inbox history audit is not pinned")
        self.source, files = self.read(root, private=False)
        self.validate(files)
        dispatch._mkdir(snapshot)
        self.copies = {}
        for name, raw in files.items():
            path = snapshot / name
            for parent in reversed(path.parents):
                if parent.is_relative_to(snapshot) and not parent.exists():
                    dispatch._mkdir(parent)
            self.copies[name] = dispatch._write(path, raw)
        self.revalidate()

    def read(self, root, *, private):
        closed_tree(root, self.names, private=private)
        entries, files = {}, {}
        for name in self.names:
            limit = LOG_LIMIT if name.startswith("transcripts/") else ledger.MAX_TRACE_BYTES
            if name in ("manifest.json", "audit.json"):
                limit = MANIFEST_LIMIT if name == "manifest.json" else 4096
            entries[name], files[name] = dispatch._read(root / name, data=True, limit=limit, private=private)
        closed_tree(root, self.names, private=private)
        return entries, files

    def validate(self, files):
        require(dispatch._digest(files["manifest.json"]) == ledger.MANIFEST_SHA256, "Inbox history manifest SHA-256 mismatch")
        audit_receipt(files["audit.json"], ledger.MANIFEST_SHA256, ledger.AUDIT_SHA256)
        doc = canonical_document(files["manifest.json"])
        keys(doc, "cases current files version")
        exact(doc["version"], 1, "manifest version")
        keys(doc["files"], " ".join(bundle_names()))
        for name in bundle_names():
            exact(doc["files"][name], identity(files[name]), f"bundle bytes for {name}")
        keys(doc["cases"], " ".join(ledger.ARCHIVES))
        tables = {case: archived_case(case, spec, doc["cases"][case], files)
                  for case, spec in ledger.ARCHIVES.items()}
        reference_current(doc["current"], files, tables)

    def revalidate(self):
        source, files = self.read(self.root, private=False)
        copies, snapshots = self.read(self.snapshot, private=True)
        require(source == self.source and copies == self.copies and files == snapshots,
                "Inbox history source or snapshot changed")
        self.validate(snapshots)

    def inputs(self):
        return tuple(dispatch.Input(Path(entry["path"]), entry["sha256"])
                     for inventory in (self.source, self.copies) for entry in inventory.values())

    def align(self, named, alternate):
        compared, docs = [], {}
        for path, count in WITNESSES:
            case = "iprun3" if path == ledger.TORN else "iprun1"
            original = self.copies[f"{case}/{path}.baseline"]
            amended = alternate if path == ledger.TORN else named[path]
            old = trace(dispatch._intact(original, private=True, data=True), count, historical=path == ledger.TORN)
            new = trace(dispatch._intact(amended, private=True, data=True), count)
            align(old, new, path)
            docs[path] = new
            compared.append({"name": path, "rows": count, "before": original, "after": amended,
                             "deltas": delta_manifest(path)})
        derived = {name: (count, prefix(docs[PREFIX_SOURCES[name]], count))
                   for name, count in ledger.HISTORY_FILES[1:]}
        return compared, derived
