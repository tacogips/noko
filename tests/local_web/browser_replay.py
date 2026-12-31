"""Replay the browser Quint corpus through the inline production reducer."""

import argparse
import base64
import hashlib
from html.parser import HTMLParser
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[2]
MODEL = Path("odin/localweb/browser.qnt")
ASSET = ROOT / "odin/webcli/browser.html"
JSC = Path("/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc")
START, END = "/*replay:start*/", "/*replay:end*/"
SUFFIX = ".itf.json"
SIMULATIONS, SIMULATION_ROWS = 1000, 61
BATCH = 32

# Named run lengths come from browser.qnt. A trace ending early must fail
# even when all of the rows that happen to be present agree.
DIRECTED = {
    "selection": 19, "bindingChanges": 26, "wrongTarget": 7, "refusals": 18,
    "interruptions": 18, "denial401": 8, "denial403": 8, "staleTicket": 15,
    "ticketAcrossChanges": 15, "revocation": 9, "revokePending": 8, "lifecycle": 13,
    "droppedTicket_counterexample": 8, "retainedRevokedDetail_counterexample": 8,
}
MUTATIONS = (
    ("ticket", "droppedTicket_counterexample", "staleTicket", "handled"),
    ("revoke", "retainedRevokedDetail_counterexample", "revocation", "s.detail"),
)

READ = ("none", "bootstrap", "detail")
PHASE = ("cold", "loading", "ready", "selected", "blocked", "interrupted")
STAGE = (*READ, "before", "after")
OPS = ("init", "connect", "refresh", "select", "switch", "bootstrap", "complete",
       "fail", "deny", "revoke", "disconnect", "restore")
RESULT = ("none", "invalid_request", "missing", "conflict", "too_large", "unavailable",
          "malformed", "wrong_origin", "redirect", "deadline", "interrupted",
          "unauthenticated", "forbidden")
BINDING = {
    "host": frozenset((0, 1, 2)), "profile": frozenset((0, 1, 2)),
    "port": frozenset((0, 4100, 4200)), "workflows": bool, "workers": bool,
}
TARGET = frozenset((0, 1, 2))
DETAIL = {"binding": BINDING, "target": TARGET}
VIEW = {
    "phase": PHASE, "binding": BINDING, "target": TARGET, "stage": STAGE,
    "retired": bool, "candidate": DETAIL, "detail": DETAIL,
    "lastResult": (*RESULT, "pending", "ready", "success", "binding_changed", "wrong_target", "revoked"),
}
ROW = {
    "inp": {"op": OPS, "ticket": ("none", "current", "obsolete"), "seen": BINDING,
            "target": TARGET, "result": RESULT},
    "handled": bool, "dispatch": READ, "s": VIEW, "previousOnObsolete": VIEW,
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


class InlineScript(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=False)
        self.scripts = []
        self.active = None

    def handle_starttag(self, tag, attrs):
        if tag == "script":
            require(attrs in ([], [("type", "text/javascript")]), "expected a classic inline script")
            self.active = []

    def handle_endtag(self, tag):
        if tag == "script":
            require(self.active is not None, "unexpected script closing tag")
            self.scripts.append("".join(self.active))
            self.active = None

    def handle_data(self, data):
        if self.active is not None:
            self.active.append(data)


def reducer_source():
    document = ASSET.read_bytes().decode("utf-8")
    require(document.count(START) == document.count(END) == 1,
            f"{ASSET}: expected exactly one pair of replay markers")
    page = InlineScript()
    page.feed(document)
    page.close()
    require(page.active is None and len(page.scripts) == 1, f"{ASSET}: expected one complete script")
    prefix, start, remainder = page.scripts[0].partition(START)
    body, end, _ = remainder.partition(END)
    require(start and end and re.fullmatch(
        r"""\s*\(\s*(?:\(\s*\)\s*=>|function\s*\(\s*\))\s*\{\s*(['"])use strict\1\s*;\s*""",
        prefix,
    ), f"{ASSET}: replay must start the script's strict IIFE")
    require(re.search(r"\bfunction\s+reduce\s*\(\s*s\s*,\s*e\s*\)", body),
            f"{ASSET}: missing function reduce(s,e) in replay slice")
    return start + body + end


def unique_object(items):
    result = {}
    for key, value in items:
        require(key not in result, f"duplicate JSON key {key!r}")
        result[key] = value
    return result


def reject_constant(value):
    raise ValueError(f"invalid JSON constant {value}")


def exact_keys(value, keys, where):
    require(type(value) is dict, f"{where}: expected object")
    missing, extra = set(keys) - value.keys(), value.keys() - set(keys)
    require(not missing and not extra, f"{where}: missing {sorted(missing)}, extra {sorted(extra)}")


def decode(value, schema, where):
    if isinstance(schema, dict):
        exact_keys(value, schema, where)
        return {key: decode(value[key], kind, f"{where}.{key}") for key, kind in schema.items()}
    if isinstance(schema, frozenset):
        exact_keys(value, ("#bigint",), where)
        digits = value["#bigint"]
        require(type(digits) is str and digits in {str(number) for number in schema},
                f"{where}: unexpected finite ITF integer {digits!r}")
        return int(digits)
    if schema is bool:
        require(type(value) is bool, f"{where}: expected boolean")
    else:
        require(type(value) is str and value in schema, f"{where}: unexpected label {value!r}")
    return value


def load_trace(path, expected_count):
    try:
        document = json.loads(path.read_text(encoding="utf-8"),
                              object_pairs_hook=unique_object, parse_constant=reject_constant)
        exact_keys(document, ("#meta", "vars", "states"), "ITF")
        meta = document["#meta"]
        require(type(meta) is dict and meta.get("format") == "ITF" and meta.get("status") == "ok" and
                type(meta.get("source")) is str and Path(meta["source"]).parts[-3:] == MODEL.parts,
                "expected a successful ITF recording from odin/localweb/browser.qnt")
        variables = document["vars"]
        require(type(variables) is list and all(type(var) is str for var in variables) and
                len(variables) == len(ROW) and set(variables) == set(ROW),
                f"unexpected ITF variables {variables!r}")
        states = document["states"]
        require(type(states) is list and len(states) == expected_count,
                f"expected {expected_count} ITF rows from this run")
        rows = []
        for index, state in enumerate(states):
            where = f"row {index}"
            exact_keys(state, ("#meta", *ROW), where)
            meta = state["#meta"]
            require(type(meta) is dict and type(meta.get("index")) is int and meta["index"] == index,
                    f"{where}: unexpected ITF index")
            row = decode({key: state[key] for key in ROW}, ROW, where)
            require((row["inp"]["op"] == "init") == (index == 0), f"{where}: misplaced init")
            rows.append(row)
        return {"name": str(path), "rows": rows}
    except ValueError as error:
        raise ValueError(f"{path}: {error}") from error


def inventory(directory, expected_names):
    require(directory.is_dir(), f"{directory}: expected a trace directory")
    found, misplaced = set(), []
    for path in directory.rglob(f"*{SUFFIX}"):
        if path.parent == directory and path.is_file() and not path.is_symlink():
            found.add(path.name)
        else:
            misplaced.append(str(path.relative_to(directory)))
    missing, extra = set(expected_names) - found, found - set(expected_names)
    require(not missing and not extra and not misplaced,
            f"{directory}: trace inventory mismatch with {len(missing)} missing {sorted(missing)[:8]}, "
            f"extra {len(extra)} {sorted(extra)[:8]}, misplaced {sorted(misplaced)[:8]}")


def mutation_source(source, edit, name):
    old, new = edit
    require(old and old != new and source.count(old) == 1 and
            not any(marker in old or marker in new for marker in (START, END)),
            f"{name}: edit must change exactly one section of the marked production reducer")
    return source.replace(old, new, 1)


def witness_pair(name, negative, safe, field):
    index = 7
    bad, good = negative["rows"], safe["rows"]
    require(len(bad) == index + 1 and bad[:index] == good[:index] and
            bad[index]["inp"] == good[index]["inp"] and bad[index] != good[index],
            f"{name}: negative witness must share the directed safe prefix and diverge at row {index}")
    expected_input = ("complete", "obsolete") if name == "ticket" else ("revoke", "none")
    inp = good[index]["inp"]
    require((inp["op"], inp["ticket"]) == expected_input, f"{name}: wrong witness input")
    return {"name": name, "negative": negative, "safe": safe, "field": field, "index": index}


def literal(value):
    # Paths and ITF text are data even when they contain JavaScript or HTML syntax.
    return json.dumps(value, separators=(",", ":")).replace("<", r"\u003c")


def trace_argument(trace):
    # Keep the complete browser program's syntax tree small. Parse and release
    # one trace at a time, including when the browser page carries the full corpus.
    return f"JSON.parse({literal(literal(trace))})"


def reducer_definition(name, source):
    return f'const {name} = (() => {{\n"use strict";\n{source}\nreturn reduce;\n}})();\n'


def program(driver, source, actions, message, browser=False):
    if browser:
        report = """const output = document.getElementById("result");
output.dataset.status = ok ? "pass" : "fail";
output.textContent = lines.join("\\n");"""
    else:
        report = 'for (const line of lines) print(line);\nif (!ok) quit(1);'
    return ('(() => {\n"use strict";\n' + driver +
            '\nconst lines = [];\nlet ok = false;\ntry {\n' + reducer_definition("clean", source) +
            "".join(actions) + f"lines.push({literal(message)});\nok = true;\n" +
            '} catch (error) {\nlines.push("FAIL: " + error.message);\n}\n' + report + '\n})();\n')


def run_jsc(executable, work, driver, source, actions, message):
    script = work / "browser-replay.js"
    script.write_text(program(driver, source, actions, message), encoding="utf-8")
    try:
        result = subprocess.run([executable, script], timeout=60, check=False,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                encoding="utf-8", errors="replace")
    except subprocess.TimeoutExpired as error:
        if error.stdout:
            print(error.stdout.decode("utf-8", errors="replace"), end="", flush=True)
        raise
    print(result.stdout, end="", flush=True)
    require(result.returncode == 0 and result.stdout.splitlines()[-1:] == [message],
            f"JavaScriptCore exited {result.returncode} without a complete pass for {message!r}")


def write_browser_page(path, driver, source, actions, message):
    script = program(driver, source, actions, message, browser=True)
    require(not re.search(r"</?script\b|<!--", script, re.I), "unsafe inline script delimiter")
    normalized = script.replace("\r\n", "\n").replace("\r", "\n").encode()
    digest = base64.b64encode(hashlib.sha256(normalized).digest()).decode("ascii")
    with path.open("x", encoding="utf-8", newline="") as page:
        page.write('<!doctype html>\n<meta charset="utf-8">\n'
                   '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; '
                   f'script-src \'sha256-{digest}\'; base-uri \'none\'; form-action \'none\'">\n'
                   '<title>Browser reducer replay</title>\n'
                   '<pre id="result" data-status="running">Running replay</pre>\n<script>')
        page.write(script)
        page.write("</script>\n")


def directed_actions(named, args, source):
    for name, trace in named.items():
        if not name.endswith("_counterexample"):
            yield f"mustReplay(clean, {trace_argument(trace)});\n"
    yield f"checkComparator(clean, {trace_argument(named['staleTicket'])});\n"
    for name, bad, good, field in MUTATIONS:
        pair = witness_pair(name, named[bad], named[good], field)
        mutant = mutation_source(source, getattr(args, f"{name}_edit"), name)
        yield reducer_definition(name, mutant)
        yield f"lines.push(...checkMutation(clean, {name}, {trace_argument(pair)}));\n"


def simulation_batches(directory, names):
    for start in range(0, len(names), BATCH):
        batch = names[start:start + BATCH]
        yield [
            f"mustReplay(clean, {trace_argument(load_trace(directory / name, SIMULATION_ROWS))});\n"
            for name in batch
        ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directed", type=Path, required=True)
    parser.add_argument("--simulated", type=Path, required=True)
    for name, *_ in MUTATIONS:
        parser.add_argument(f"--{name}-edit", nargs=2, metavar=("BEFORE", "AFTER"), required=True)
    engine = parser.add_mutually_exclusive_group()
    engine.add_argument("--jsc", type=Path, default=JSC)
    engine.add_argument("--browser-page", type=Path, help="write an offline HTML runner without executing it")
    args = parser.parse_args()
    source = reducer_source()
    driver = Path(__file__).with_suffix(".js").read_text(encoding="utf-8")
    model_runs = re.findall(r"(?m)^\s*run\s+(\w+)_run\s*=", (ROOT / MODEL).read_text(encoding="utf-8"))
    require(len(model_runs) == len(DIRECTED) and set(model_runs) == set(DIRECTED),
            "browser.qnt directed runs differ from the pinned replay inventory")
    directed_names = {name: f"{name}_run{SUFFIX}" for name in DIRECTED}
    simulated_names = [f"{index}{SUFFIX}" for index in range(SIMULATIONS)]
    inventory(args.directed, directed_names.values())
    inventory(args.simulated, simulated_names)
    named = {name: load_trace(args.directed / filename, DIRECTED[name])
             for name, filename in directed_names.items()}
    directed = list(directed_actions(named, args, source))
    batches = simulation_batches(args.simulated, simulated_names)
    complete = (f"PASS browser reducer: {len(named)} directed traces ({sum(DIRECTED.values())} rows), "
                f"{SIMULATIONS} simulations ({SIMULATIONS * SIMULATION_ROWS} rows), "
                "5 comparator controls, 2 negative witnesses, 2 mutants killed")
    if args.browser_page:
        write_browser_page(args.browser_page, driver, source,
                           [*directed, *(action for batch in batches for action in batch)], complete)
        print(f"Wrote offline browser runner to {args.browser_page}")
        return
    with tempfile.TemporaryDirectory(prefix="browser-replay-") as directory:
        work = Path(directory)
        run_jsc(args.jsc, work, driver, source, directed, "Directed replay and controls passed")
        checked = 0
        for batch in batches:
            first = checked
            checked += len(batch)
            run_jsc(args.jsc, work, driver, source, batch, f"Simulated traces {first}–{checked - 1} passed")
    print(complete)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        sys.exit(f"FAIL browser reducer replay: {error}")
