#!/usr/bin/env python3
"""Mandatory, foreground Slice A gate. See docs/migration/browser-launch-gate.md."""

import ast
from contextlib import nullcontext
import hashlib
import importlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "tests/browser_account"
MANIFEST_SHA256 = "4697f3cc77d8c19ec4a2e6ba9b3e96a3e9c4cca7d8ef2768a61af8c13c86f879"
PYTHON = (sys.executable, "-IB")
MODEL = "odin/localweb/account.qnt"
PROOF = "odin/localweb/proofs/AccountPort.lean"
PACKED = "odin/webcli/browser.html"
ACCOUNT = "odin/localweb/account.odin"
FORMAL = "scripts/migration/formal.py"
LIMIT = 180
SUITES = ("nominal", "sim", "mutant")
CONTROL_NAMES = (
    "test_source_closure", "test_witness_inventory", "test_stale_evidence", "test_broken_log",
    "test_replay_dispatch", "test_wrong_mutation", "test_installed_identity", "test_mode_matrix",
)
REPLAY_CONTROLS = (
    "duplicate_json_key_and_bad_state_inventory_are_refused",
    "missing_and_mutated_trace_are_refused_before_native_execution",
    "stale_model_digest_is_refused", "omitted_duplicate_and_changed_native_rows_are_refused",
    "mutant_must_first_diverge_at_the_intended_cut", "itf_successor_must_keep_every_observation",
)
HEX = re.compile(r"[0-9a-f]{64}")
ANSI = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")


class GateError(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise GateError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def key(value):
    return sha(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())


def unique(pairs):
    result = {}
    for name, value in pairs:
        require(name not in result, f"duplicate key {name}")
        result[name] = value
    return result


def bad_constant(value):
    raise GateError(f"invalid JSON constant {value}")


def decode(data):
    return json.loads(data, object_pairs_hook=unique, parse_constant=bad_constant)


def regular(path):
    info = path.lstat()
    require(path.is_absolute() and path.resolve(strict=True) == path
            and stat.S_ISREG(info.st_mode) and info.st_nlink == 1,
            f"expected a canonical single-link regular file: {path}")
    return info


def describe(path):
    before = regular(path)
    with path.open("rb") as stream:
        opened = os.fstat(stream.fileno())
        require(os.path.samestat(before, opened), f"input replaced while opening: {path}")
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    after = regular(path)
    require((before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) ==
            (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns),
            f"input changed while hashing: {path}")
    return dict(path=str(path), length=after.st_size, sha256=digest)


def verify_ref(row, parent):
    require(type(row) is dict and set(row) == {"path", "length", "sha256"}
            and isinstance(row["path"], str) and type(row["length"]) is int
            and isinstance(row["sha256"], str) and HEX.fullmatch(row["sha256"]), "invalid evidence reference")
    path = Path(row["path"])
    require(path.is_relative_to(parent) and describe(path) == row, f"broken evidence: {path}")
    return path


def exact(actual, expected, label):
    require(actual == expected, f"{label}: inventory or identity changed")


def write(path, value):
    with path.open("xb") as stream:
        stream.write(json.dumps(value, indent=2, sort_keys=True).encode() + b"\n")
        stream.flush()
        os.fsync(stream.fileno())
    return describe(path)


def local_path(root, name):
    require(isinstance(name, str) and name and not Path(name).is_absolute()
            and Path(name).as_posix() == name and ".." not in Path(name).parts,
            f"invalid checkout path: {name!r}")
    return root / name


def source_rows(root, names):
    return [{**describe(local_path(root, name)), "path": name} for name in names]


def check_sources(root, rows):
    names = [row["path"] for row in rows]
    exact(names, sorted(set(names)), "reviewed source order")
    exact(source_rows(root, names), rows, "reviewed source bytes")


# Odin's lexer permits nested comments and backtick strings. Tokenizing them
# prevents a comment or a fixture string from masquerading as an import/load.
TOKEN = re.compile(r'//[^\n]*|/\*|\*/|"(?:[^"\\]|\\.)*"|`[^`]*`|'
                   r"'(?:[^'\\]|\\.)*'|[A-Za-z_][A-Za-z_0-9]*|[^\s]")
ARCH = {"amd64", "arm64", "i386", "arm32", "wasm32", "wasm64p32", "riscv64"}
OS = {"darwin", "linux", "windows", "freebsd", "openbsd", "netbsd", "haiku", "essence",
      "js", "wasi", "freestanding", "orca", "android", "ios"}


def odin_edges(text):
    tokens = []
    cursor = 0
    while match := TOKEN.search(text, cursor):
        token = match[0]
        cursor = match.end()
        if token == "/*":
            depth = 1
            for marker in re.finditer(r"/\*|\*/", text[cursor:]):
                depth += 1 if marker[0] == "/*" else -1
                if depth == 0:
                    cursor += marker.end()
                    break
            require(depth == 0, "unterminated Odin comment")
        elif not token.startswith("//"):
            tokens.append(token)
    imports, loads, links = set(), set(), set()
    package = None
    for index, token in enumerate(tokens):
        if token == "package" and package is None:
            package = tokens[index + 1]
        if token == "import":
            foreign = index > 0 and tokens[index - 1] == "foreign"
            start = index + 1
            if not tokens[start].startswith(('"', '`', "{")):
                start += 1
            end = tokens.index("}", start) if tokens[start] == "{" else start + 1
            target = links if foreign else imports
            target.update(odin_string(value) for value in tokens[start:end] if value.startswith(('"', '`')))
        if token in ("load", "load_hash", "load_directory") and tokens[index - 1:index] == ["#"]:
            require(tokens[index + 1] == "(", "malformed Odin load")
            operand = tokens[index + 2]
            if operand.startswith(('"', '`')) and tokens[index + 3] in (",", ")"):
                loads.add(odin_string(operand))
            else:
                # The runtime compiler report must resolve computed operands.
                loads.add("<computed>")
    require(package is not None, "missing Odin package")
    return dict(package=package, imports=sorted(imports), loads=sorted(loads), links=sorted(links))


def odin_string(token):
    return token[1:-1] if token.startswith("`") else json.loads(token)


def selected_file(path, text, target, test):
    parts = path.stem.split("_")
    if parts[-1] == "test":
        parts.pop()
    if parts and parts[-1] in ARCH:
        if parts.pop() != target:
            return False
    if parts and parts[-1] in OS and parts[-1] != "darwin":
        return False
    tags = re.findall(r"(?m)^#\+(\w+)(?:[ \t]+([^\n]*))?", text)
    for tag, value in tags:
        if tag == "ignore" or tag == "test" and not test:
            return False
        if tag == "build":
            options = {"darwin", target}
            if not any(all((word[1:] not in options) if word.startswith("!") else word in options
                           for word in group.split()) for group in value.split(",")):
                return False
    return True


def odin_collection(root, path, name):
    collection, sep, tail = name.partition(":")
    if sep and collection in {"base", "core", "vendor"}:
        return None
    require(not sep or collection == "noko", f"unresolved Odin collection: {name}")
    candidate = root / "odin" / tail if sep else path.parent / name
    resolved = candidate.resolve(strict=True)
    require(resolved.is_relative_to(root) and resolved.is_dir()
            and Path(os.path.abspath(candidate)) == resolved, f"unresolved Odin import {name} in {path}")
    return resolved


def odin_graph(root, entry, target, test):
    queue = [local_path(root, entry)]
    visited = set()
    files = {}
    while queue:
        folder = queue.pop()
        if folder in visited:
            continue
        visited.add(folder)
        require(folder.resolve(strict=True) == folder and folder.is_dir(), f"invalid package: {folder}")
        old_count = len(files)
        for path in sorted(folder.glob("*.odin")):
            regular(path)
            source = path.read_text()
            # Odin's test build mode also selects tagged files in imported packages.
            if not selected_file(path, source, target, test):
                continue
            edge = odin_edges(source)
            files[path.relative_to(root).as_posix()] = edge
            queue.extend(dependency for name in edge["imports"]
                         if (dependency := odin_collection(root, path, name)) is not None)
        require(len(files) > old_count, f"no selected Odin files: {folder}")
    return dict(sorted(files.items()))


def python_edges(root, sources, directories):
    result = {}
    for name in sources:
        path = local_path(root, name)
        imports = set()
        for node in ast.walk(ast.parse(path.read_bytes(), filename=name)):
            if isinstance(node, ast.Import):
                imports.update(alias.name for alias in node.names)
            if isinstance(node, ast.ImportFrom):
                require(node.level in (0, 1) and node.module, f"unresolved relative Python import in {name}")
                if node.level == 1:
                    regular(path.parent / (node.module.replace(".", "/") + ".py"))
                if node.module == "migration":
                    imports.update(f"migration.{alias.name}" for alias in node.names)
                else:
                    imports.add(node.module)
        edges = {}
        for module in sorted(imports):
            stem = module.replace(".", "/")
            hits = [candidate for directory in directories for candidate in
                    (root / directory / (stem + ".py"), root / directory / stem / "__init__.py")
                    if candidate.exists() or candidate.is_symlink()]
            require(len(hits) <= 1 and (not hits or module.split(".")[0] not in sys.stdlib_module_names),
                    f"shadowed Python import {module} in {name}")
            if hits:
                regular(hits[0])
                edges[module] = hits[0].relative_to(root).as_posix()
            else:
                require(module.split(".")[0] in sys.stdlib_module_names,
                        f"unresolved Python import {module} in {name}")
        result[name] = edges
    return result


def check_graphs(manifest, target):
    require(target in manifest["buildGraphs"], f"unreviewed Darwin architecture {target}")
    for build_id, config in manifest["builds"].items():
        entry = config["entry"]
        expected = manifest["buildGraphs"][target][build_id]
        edges = {name: manifest["odinEdges"][name] for name in expected}
        exact(odin_graph(ROOT, entry, target, config["test"]), edges, f"{entry} selected sources and edges")


def load_manifest():
    path = HERE / "launch.json"
    regular(path)
    data = path.read_bytes()
    exact(sha(data), MANIFEST_SHA256, "pinned launch manifest")
    manifest = decode(data)
    exact(manifest["version"], 1, "manifest version")
    exact(set(manifest["builds"]), set.union(*(set(graph) for graph in manifest["buildGraphs"].values())),
          "reviewed build plan")
    return manifest



def procedure_calls(path, procedure):
    source = path.read_text()
    spans = re.findall(r"(?ms)^" + re.escape(procedure) + r" :: proc\b(.*?)^}", source)
    require(len(spans) == 1, f"missing or duplicate reviewed procedure {procedure} in {path}")
    # Keep lexical call order for review, including repeated error-path calls.
    # Full byte pins cover branch conditions, argument aliases and indirect calls.
    code = re.sub(r'//[^\n]*|"(?:[^"\\]|\\.)*"|`[^`]*`', " ", spans[0])
    return re.findall(r"\b((?:[A-Za-z_]\w*\.)?[A-Za-z_]\w*)\s*\(", code)

def check_inventory(manifest):
    check_sources(ROOT, manifest["sources"])
    py = manifest["pythonEdges"]
    exact(python_edges(ROOT, py, manifest["pythonRoots"]), py, "Python import closure")
    frozen = {row["path"] for row in manifest["sources"]}
    require(set(py) <= frozen and all(set(edges.values()) <= frozen for edges in py.values()),
            "unbound Python input")
    for name in manifest["closureDirectories"]:
        directory = local_path(ROOT, name)
        suffixes = (".qnt",) if name == "odin/localweb" else (".lean", ".lean.in")
        actual = sorted(path.relative_to(ROOT).as_posix() for path in directory.rglob("*")
                        if path.name.endswith(suffixes))
        exact(actual, manifest["closureDirectories"][name], f"{name} formal closure")
    exact(sha((ROOT / PACKED).read_bytes()), manifest["document"]["sha256"], "numeric document")
    exact((ROOT / PACKED).stat().st_size, manifest["document"]["length"], "numeric document size")
    require(manifest["document"]["length"] <= 15360, "numeric document exceeds cap")
    exact(manifest["traceNames"], {
        "nominal": [name + ".itf.json" for name in manifest["runs"]["nominal"]],
        "mutant": [name + ".itf.json" for name in manifest["runs"]["mutant"]],
        "sim": [f"{index}.itf.json" for index in range(1000)],
    }, "literal trace plan")
    for row in manifest["dispatch"]["calls"]:
        exact(procedure_calls(local_path(ROOT, row["path"]), row["procedure"]), row["calls"],
              f"{row['procedure']} lexical call inventory")
    exact(manifest["dispatch"]["success"], ["health", "numeric_document"], "public dispatch contract")
    exact(manifest["dispatch"]["prohibited"],
          ["lifecycle", "account", "ordinary_resource", "graphql", "worker", "session_database_creation"],
          "forbidden dispatch contract")
    directed = manifest["traceNames"]["nominal"] + manifest["traceNames"]["mutant"]
    exact(set(manifest["witnesses"]), set(directed), "directed witness membership")
    mutate = manifest["mutations"]
    exact(len(mutate), 10, "compiled mutation inventory")
    exact({row["id"] + "_counterexample_run" for row in mutate}, set(manifest["runs"]["mutant"]),
          "directed mutation names")
    selections = manifest["nativeTests"]
    exact([len(row["tests"]) for row in selections], [6, 7, 4, 3, 4], "native test counts")
    for selection in selections:
        names = selection["tests"]
        require(len(set(names)) == len(names)
                and all(name.startswith(selection["package"] + ".") for name in names),
                "invalid native test selection")
    for row in mutate:
        exact(manifest["witnesses"][row["id"] + "_counterexample_run.itf.json"][row["row"]][0],
              row["operand"], "compiled mutation operand")
        edit_source((ROOT / ACCOUNT).read_text(), row)


def import_dependencies():
    # Paths were verified before loading local code. The entry points use
    # absolute Python and isolated-mode subprocesses with explicitly added roots.
    for directory in ("scripts", "scripts/migration", "tests", "tests/browser_account", "tests/local_web"):
        sys.path.append(str(ROOT / directory))
    import check_modes

    names = ("formal", "formal_evidence", "odin_paths", "replay", "workflow_process")
    entries = ("scripts/check_modes.py", FORMAL, "scripts/migration/formal_evidence.py", "scripts/odin_paths.py",
               "tests/browser_account/replay.py", "tests/workflow_process.py")
    modules = (check_modes, *(importlib.import_module(name) for name in names))
    for module, entry in zip(modules, entries):
        exact(Path(module.__file__).resolve(strict=True), ROOT / entry, "verification driver origin")
    return modules


def requested_modes(check_modes):
    release = os.environ.get(check_modes.VARIABLE, "")
    require(release in ("", "1"), "invalid Odin release mode")
    modes = tuple(check_modes.select(("none", "speed")))
    exact(len(modes), 2 if release else 1, "selected modes count")
    exact(modes[0], "none", "selected modes baseline")
    exact(modes[-1], check_modes.last(), "selected modes final")
    return modes


def complete_modes(records, modes):
    exact(list(records), list(modes), "completed mode matrix")


def checked_log(record, parent, expected_inputs):
    require(type(record.get("exit")) is int and record["exit"] == 0
            and record.get("cleanup") == "complete", "child lacks clean terminal exit")
    exact(record.get("inputs"), expected_inputs, "child inputs")
    log = verify_ref(record["log"], parent)
    return ANSI.sub("", log.read_text())


def plain_env(work):
    env = {"PATH": "/usr/bin:/bin", "LANG": "C", "LC_ALL": "C"}
    for name, dirname in (("HOME", "home"), ("XDG_CONFIG_HOME", "config"),
                          ("XDG_DATA_HOME", "data"), ("XDG_STATE_HOME", "state"),
                          ("XDG_CACHE_HOME", "cache")):
        private = work / dirname
        private.mkdir(mode=0o700)
        env[name] = str(private)
    env.update(TMPDIR=str(work), TMP=str(work), TEMP=str(work))
    return env


def run_child(argv, cwd, env, log, timeout, record):
    """Merge the complete transcript and reap on every exit, including signals."""
    code, status = None, "interrupted"
    with log.open("xb") as output:
        child = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=output,
                                 stderr=subprocess.STDOUT, process_group=0)
        try:
            code = child.wait(timeout)
            status = "complete"
        except subprocess.TimeoutExpired:
            status = "timeout"
        finally:
            # A timed-out or interrupted wrapper must first get a chance to
            # reap its own children, including solver-owned process groups.
            if code is None or status != "complete":
                try:
                    os.killpg(child.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                try:
                    code = child.wait(15)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(child.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    code = child.wait()
            record["exit"] = code
            output.flush()
            os.fsync(output.fileno())
    return code, status


class Run:
    def __init__(self, directory, scratch, formal, manifest):
        self.directory = directory
        self.scratch = scratch
        self.formal = formal
        self.manifest = manifest
        self.children = {}
        self.inputs = {}
        self.temporary = 0

    def private(self):
        self.temporary += 1
        folder = self.scratch / str(self.temporary)
        folder.mkdir(mode=0o700)
        return folder

    def record_input(self, path):
        row = describe(path)
        prior = self.inputs.setdefault(row["path"], row)
        exact(row, prior, "input changed during the gate")
        return row

    def invoke(self, name, argv, *, env=None, cwd=ROOT, limit=LIMIT, inputs=None, heavy=False):
        require(name not in self.children and re.fullmatch(r"[\w.-]+", name), "duplicate or invalid child ID")
        argv = list(map(str, argv))
        log = self.directory / f"{name}.log"
        record = dict(argv=argv, cwd=str(cwd), seconds=limit, inputs=inputs, exit=None, cleanup="incomplete")
        try:
            with self.formal.budget(False) if heavy else nullcontext():
                record["exit"], record["cleanup"] = run_child(argv, cwd, env, log, limit, record)
        finally:
            if log.exists():
                record["log"] = describe(log)
            self.children[name] = write(self.directory / f"{name}.child.json", record)
            print(f"{name} exit {record['exit']} log {log}", flush=True)
        return checked_log(record, self.directory, inputs)

    def check_children(self, names):
        exact(list(self.children), names, "completed child inventory")
        for ref in self.children.values():
            child = decode(verify_ref(ref, self.directory).read_bytes())
            checked_log(child, self.directory, child["inputs"])


def unittest_result(output, cls, names, module):
    lines = [line for line in output.splitlines() if " ... " in line]
    expected = [f"{name} ({module}.{cls}.{name}) ... ok" for name in sorted(names)]
    exact(lines, expected, cls)
    exact(re.findall(r"(?m)^Ran (\d+) tests? in \S+s$", output), [str(len(names))], f"{cls} count")
    require(output.rstrip().endswith("\nOK") and not re.search(r"(?m)^(ERROR|FAIL|SKIP)", output),
            f"{cls} lacks terminal OK")


def formal_commands(manifest, traces):
    commands = {}
    for label, template in manifest["formalCommands"].items():
        commands[label] = [word.replace("{D}", str(traces)) for word in template]
    return commands


def formal_inputs(driver, command, raven, revision):
    options = list(command)
    if options[:2] == ["--seconds", "180"]:
        options = options[2:]
    raw = options[0] == "quint"
    spec, = (Path(word) for word in options if word.endswith((".qnt", ".lean")))
    if "--out-itf" in options:
        index = options.index("--out-itf") + 1
        options[index] = "{traces}/" + Path(options[index]).name
    return driver.fingerprint(options if raw else options[1:], spec, LIMIT, raven, revision,
                              actual=driver.tool_input("quint") if raw else driver.file_input(raven))


def formal_judge(label, output, names, mutations, audit):
    require(not re.search(r"(?im)^\s*(?:error\b|✗|❌|\[error\]|\[violation\]|raven: no verdict)", output),
            f"{label}: contradictory formal verdict")
    if label == "proof":
        exact(re.findall(r"(?m)^axiom audit ok: .*AccountPort\.lean \((\d+) declarations, (\d+) theorems?, "
                         r"only propext/Classical\.choice/Quot\.sound\)$", output),
              [(str(audit["declarations"]), str(audit["theorems"]))], "AccountPort axiom audit")
    if label in names:
        require(not re.search(r"(?mi)^\s*(?:[1-9][0-9]* (?:failing|skipped|pending)|not ok)\b", output),
                f"{label}: unexpected failed or skipped test")
        listed = re.findall(r"(?m)^\s*(?:ok|✓|✔)\s+(\w+)(?: passed \d+ test\(s\))?\s*$", output)
        exact(sorted(listed), sorted(names[label]), f"{label} passing tests")
        exact(re.findall(r"(?m)^\s*(\d+) passing(?:\s+\([^\n]+\))?\s*$", output),
              [str(len(names[label]))], f"{label} terminal passing count")
    if label == "sim":
        require(len(re.findall(r"(?m)^\[ok\] No violation found \([^\n]+\)\.$", output)) == 1,
                "missing unique Rust simulation verdict")
    if label == "verify":
        exact(len(re.findall(r"(?mi)^holds safe: veil, [1-9][0-9]* states\b.*$", output)), 1,
              "Veil exhaustive state count")
        require("checks every reachable state" in output, "missing exhaustive Veil dispatch")
    if label.startswith("refute-"):
        prop = mutations[label.removeprefix("refute-")]["property"]
        exact(re.findall(r"(?m)^violated ([^:\s]+): simulator, [1-9][0-9]* states?, seed 42$", output),
              [prop], f"{label} Rust violation")
        require(re.search(r"(?m)^raven: engine simulator \(refute\): seed 42, 20000 samples, 20 steps\b", output)
                and "refute fallback" not in output, f"{label}: wrong refutation engine or options")


def witness_rows(rows):
    return [[row.inp, row.expected] for row in rows]


def require_witness(rows, expected, label):
    exact(witness_rows(rows), expected, f"{label} ordered operands and observations")


def corpus_suite(run, replay, traces, suite):
    expected = run.manifest["traceNames"][suite]
    folder = traces / suite
    require(folder.resolve() == folder and folder.is_dir(), f"invalid trace directory: {folder}")
    exact(sorted(path.name for path in folder.iterdir()), sorted(expected), f"{suite} exported trace set")
    products, corpus = {}, {}
    for name in sorted(expected):
        path = folder / name
        ref = run.record_input(path)
        require(0 < ref["length"] <= replay.MAX_TRACE_BYTES, f"invalid trace length for {name}")
        data = path.read_bytes()
        exact(sha(data), ref["sha256"], f"{name} trace bytes")
        rows = replay.decode_trace(data, name, suite)
        if suite != "sim":
            require_witness(rows, run.manifest["witnesses"][name], name)
        products[f"{suite}/{name}"] = ref
        corpus[name] = rows
    return products, corpus


def run_formal(run, replay, evidence, raven, revision, env):
    traces = run.directory / "traces"
    traces.mkdir(mode=0o700)
    for suite in SUITES:
        (traces / suite).mkdir(mode=0o700)
    steps, corpus, exported, records = {}, {}, {}, {}
    mutations = {row["id"]: row for row in run.manifest["mutations"]}
    for label, command in formal_commands(run.manifest, traces).items():
        stamp, inputs = formal_inputs(run.formal, command, raven, revision)
        exact(stamp, evidence.key(inputs), f"{label} fingerprint")
        require(inputs["tools"].get("raven") and inputs["tools"].get("lean" if label == "proof" else "quint"),
                f"{label}: missing pinned formal tool")
        if label != "proof":
            require(inputs["tools"].get("evaluator") and inputs["tools"].get("node"),
                    f"{label}: missing Quint evaluator inputs")
        output = run.invoke("formal-" + label, [*PYTHON, FORMAL, *command], env=env, limit=3 * LIMIT,
                            inputs=stamp)
        if label == "verify" or label.startswith("refute-"):
            properties = ["safe"] if label == "verify" else [mutations[label[7:]]["property"]]
            require(run.formal.verdict(run.directory / f"formal-{label}.log",
                                       "verify" if label == "verify" else "refute", properties),
                    f"{label}: incomplete search verdict")
        formal_judge(label, output, run.manifest["runs"], mutations, run.manifest["portAudit"])
        products = {}
        if label in SUITES:
            products, corpus[label] = corpus_suite(run, replay, traces, label)
            exported.update(products)
        search = None
        if label == "verify" or label.startswith("refute-"):
            action = "verify" if label == "verify" else "refute"
            arguments = run.formal.search_arguments(action, command[6:])
            search = run.formal.search_identity(Path(MODEL), action, arguments, LIMIT)
        exact(formal_inputs(run.formal, command, raven, revision), (stamp, inputs), f"{label} final inputs")
        child = run.children["formal-" + label]
        records[label] = write(run.directory / f"formal-{label}.json",
                               dict(child=child, fingerprint=inputs, key=stamp, products=products, search=search))
        if label in (*SUITES, "check", "disabled"):
            steps[label] = dict(status="passed", exit=0, log=str(run.directory / f"formal-{label}.log"))
    exact(len(exported), 1047, "formal export count")
    ledger = write(run.directory / "ledger.json",
                   dict(module="account", model=MODEL, modelSha256=sha((ROOT / MODEL).read_bytes()),
                        expected=run.manifest["runs"], steps=steps,
                        traces={name: row["sha256"] for name, row in exported.items()}))
    return dict(steps=records, ledger=ledger, exported=exported), traces, corpus


def edit_source(text, mutation):
    before, after = mutation["before"], mutation["after"]
    require(before and after != before and text.count(before) == 1, f"{mutation['id']}: nonunique edit")
    return text.replace(before, after, 1)


def require_cut(clean, edited, operands, mutation):
    cut = mutation["row"]
    require(type(cut) is int and cut > 0 and len(clean) == len(edited) == len(operands) == cut + 1,
            f"{mutation['id']}: incomplete native prefix")
    exact(operands[cut], mutation["operand"], f"{mutation['id']} operand")
    exact(clean[:cut], edited[:cut], f"{mutation['id']} observations before cut")
    field, baseline, changed = mutation["native"]
    exact((clean[cut].get(field), edited[cut].get(field)), (baseline, changed),
          f"{mutation['id']} intended first native field")


def native_rows(output, replay, count):
    lines = output.splitlines()
    exact(len(lines), count, "native prefix row count")
    rows = []
    for index, line in enumerate(lines):
        cols = line.split("\t")
        require(cols[:2] == ["0", str(index)] and len(cols) == 2 + len(replay.FIELDS)
                and all(replay.WORD.fullmatch(value) for value in cols[2:]), "unexpected native prefix observation")
        rows.append(dict(zip(replay.FIELDS, cols[2:])))
    return rows


def executable(path):
    ref = describe(path)
    require(ref["length"] and regular(path).st_mode & 0o111 and os.access(path, os.X_OK),
            f"empty or nonexecutable artifact {path}")
    return ref


def installed_identity(build, installed, mode):
    exact(build["mode"], mode, "installation build mode")
    binary = Path(build["binary"]["path"])
    exact(executable(binary), build["binary"], "built executable")
    observed = executable(installed)
    exact((observed["length"], observed["sha256"]),
          (build["binary"]["length"], build["binary"]["sha256"]), "installed executable bytes")
    require(not binary.samefile(installed), "installed file shares build inode")
    return observed


def build_inputs(root, graph, odin_root):
    paths = {root / name for name in graph}
    system = set()
    for name, edge in graph.items():
        for operand in (*edge["loads"], *edge["links"]):
            if operand.startswith("system:"):
                system.add(operand)
            elif operand == "<computed>":
                raise GateError(f"unresolved computed build input in {name}")
            elif ":" in operand:
                collection, tail = operand.split(":", 1)
                require(collection in {"base", "core", "vendor"}, f"unresolved link/load collection {operand}")
                paths.add(odin_root / collection / tail)
            elif edge["links"] and operand in edge["links"] and "/" not in operand:
                system.add(operand)
            else:
                paths.add(Path(os.path.abspath((root / name).parent / operand)))
    return paths, sorted(system)


def dependency_report(report, checkout, odin_root, graph, entry_remap):
    data = decode(report.read_bytes())
    require(type(data) is dict, "missing compiler dependency object")
    found = {}
    listed_loads = set()
    for name, edge in graph.items():
        for operand in edge["loads"]:
            listed_loads.add(Path(os.path.abspath((checkout / name).parent / operand)))
    for kind in ("source_files", "load_files"):
        names = data.get(kind)
        require(type(names) is list and all(isinstance(name, str) for name in names),
                f"missing compiler {kind} inventory")
        require(len(set(names)) == len(names), f"duplicate compiler {kind} input")
        for name in names:
            path = Path(name)
            ref = describe(path)
            logical = entry_remap.get(path, path)
            require(logical.is_relative_to(checkout) or logical.is_relative_to(odin_root),
                    f"unresolved compiler input {path}")
            if kind == "load_files" and logical.is_relative_to(checkout):
                require(logical in listed_loads, f"unreviewed compiler load {logical}")
            found[path] = ref
    compiler_sources = {entry_remap.get(Path(name), Path(name)) for name in data["source_files"]}
    exact({path.relative_to(checkout).as_posix() for path in compiler_sources if path.is_relative_to(checkout)},
          set(graph), "compiler selected checkout source closure")
    if checkout / PACKED in listed_loads:
        require(str(checkout / PACKED) in data["load_files"], "compiler omitted numeric document load")
    return dict(sorted((str(path), row) for path, row in found.items()))


def build(run, workflow, tool, target, entry, mode, label, *, flags=(), env, mutation=None, test=False):
    odin, odin_root = tool["odin"], Path(tool["root"])
    mode_flag = "-o:" + mode
    folder = run.directory / label
    folder.mkdir(mode=0o700)
    binary, dependencies = folder / "binary", folder / "dependencies.json"
    build_id = entry + (":test" if test else "")
    config = run.manifest["builds"][build_id]
    graph = {path: run.manifest["odinEdges"][path] for path in run.manifest["buildGraphs"][target][build_id]}
    closure, links = build_inputs(ROOT, graph, odin_root)
    entry_remap = {}
    collections = []
    if entry.endswith("/replay"):
        collection = ROOT / "odin"
        if mutation:
            collection = folder / "odin"
            for name in graph:
                if name.startswith("odin/"):
                    original = ROOT / name
                    copied = folder / name
                    copied.parent.mkdir(parents=True, exist_ok=True)
                    data = original.read_bytes()
                    if name == ACCOUNT:
                        data = edit_source(data.decode(), mutation).encode()
                    with copied.open("xb") as stream:
                        stream.write(data)
                    entry_remap[copied] = original
                    closure.add(copied)
        collections.append(f"-collection:noko={collection}")
    args = ["-vet", mode_flag, *flags, *collections, "-export-dependencies:json",
            f"-export-dependencies-file:{dependencies}"]
    sdk = Path(tool["sdk"])
    for name in links:
        library = name.removeprefix("system:")
        if library.endswith(".framework"):
            stub = sdk / "System/Library/Frameworks" / library / (library.removesuffix(".framework") + ".tbd")
        else:
            stub = sdk / "usr/lib" / ("lib" + library + ".tbd")
        closure.add(stub.resolve(strict=True))
    before = [describe(path) for path in sorted(closure)]
    receipt_inputs = dict(tool=key(tool), sources=before, systemLinks=links, mode=mode, target=target,
                          entry=entry, flags=args, collection=collections)
    def compile_one(_label, argv):
        exact(argv[:2], ["odin", "build"], "test build helper dispatch")
        return run.invoke(label, [odin["path"], *argv[1:]], env=env, limit=1800,
                          inputs=key(receipt_inputs), heavy=True)
    if config["test"]:
        workflow.test_build(compile_one, label, entry, binary, args)
    else:
        compile_one(label, ["odin", "build", entry, *args, f"-out:{binary}"])
    after = [describe(path) for path in sorted(closure)]
    exact(after, before, f"{label} compiled input bytes")
    reports = dependency_report(dependencies, ROOT, odin_root, graph, entry_remap)
    for path, row in reports.items():
        if Path(path).is_relative_to(odin_root):
            exact(row, tool["libraryFiles"].get(path), "compiler library input changed")
    for row in (*after, *reports.values()):
        previous = run.inputs.setdefault(row["path"], row)
        exact(previous, row, "compiler input changed between builds")
    receipt = dict(**receipt_inputs, compilerDependencies=reports, dependencies=run.record_input(dependencies),
                   binary=run.record_input(binary), child=run.children[label])
    exact(executable(binary), receipt["binary"], f"{label} executable")
    receipt_ref = write(folder / "build.json", receipt)
    run.inputs[receipt_ref["path"]] = receipt_ref
    return receipt, receipt_ref, binary


def replay_result(text, suite, ledger, binary, model_sha, traces, mutations):
    expected_start = f"{suite} model sha256 {model_sha} ledger sha256 {ledger} consumer sha256 {binary}"
    expected_end = f"{suite}: {len(traces)} traces, {sum(map(len, traces.values()))} observed rows including init"
    lines = text.splitlines()
    exact(lines[:2], [expected_start, f"{suite} native exit 0"], f"{suite} replay identity and exit")
    exact(lines[-1:], [expected_end], f"{suite} replay terminal counts")
    changed = []
    if suite == "mutant":
        for mutation in sorted(mutations, key=lambda row: row["id"]):
            name = mutation["id"] + "_counterexample_run.itf.json"
            op = mutation["operand"]
            changed.append(f"expected divergence {name} row {mutation['row']} {op['op']} {op['arg']} {op['host']}: ")
    exact(len(lines[2:-1]), len(changed), f"{suite} replay divergence count")
    for line, prefix in zip(lines[2:-1], changed):
        require(line.startswith(prefix), f"{suite} wrong divergence dispatch")
        fields = ast.literal_eval(line[len(prefix):])
        mutation = next(row for row in mutations if prefix.startswith(f"expected divergence {row['id']}_"))
        field, model, clean = mutation["model"]
        require(type(fields) is dict and fields.get(field) == (model, clean), f"{suite} wrong model divergence")


def verify_corpus_refs(result, directory):
    verify_ref(result["ledger"], directory)
    root = directory / "traces"
    exact(sorted(path.name for path in root.iterdir()), sorted(SUITES), "trace directories")
    for suite in SUITES:
        folder = root / suite
        require(folder.resolve(strict=True) == folder and folder.is_dir(), f"linked trace suite {suite}")
        exact(sorted(path.name for path in folder.iterdir()),
              sorted(Path(name).name for name in result["exported"] if name.startswith(suite + "/")),
              f"{suite} retained product membership")
    for label, ref in result["steps"].items():
        record = decode(verify_ref(ref, directory).read_bytes())
        exact(record["key"], key(record["fingerprint"]), f"{label} evidence fingerprint")
        child = decode(verify_ref(record["child"], directory).read_bytes())
        checked_log(child, directory, record["key"])
        for name, product in record["products"].items():
            exact(product, result["exported"][name], f"{label} selected product")
            verify_ref(product, directory)


def run_mode(run, workflow, replay, tool, target, mode, env, formal_result, traces, corpus):
    records = dict(tests={}, replay={}, mutations={})
    for config in run.manifest["nativeTests"]:
        package = config["package"]
        label = f"{mode}-{package}"
        work = run.private()
        fixture_env = plain_env(work)
        flags = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", *config["flags"]]
        if config["rootDefine"]:
            scratch = work / "custody"
            scratch.mkdir(mode=0o700)
            flags.append(f"-define:{config['rootDefine']}={scratch}")
        _, receipt, binary = build(run, workflow, tool, target, config["entry"], mode, label + "-build",
                                   flags=flags, env=env, test=True)
        names = config["tests"]
        def run_test(_label, argv, expect):
            exact(expect, (0,), "native test exit expectation")
            return run.invoke(label + "-test", argv, cwd=work, env=fixture_env,
                              inputs=receipt["sha256"], heavy=True)
        output, ok = workflow.test_run(run_test, label, str(binary), names, len(names))
        require(ok and not re.search(r"\bskipp(?:ed|ing)\b", output, re.I), f"{label}: {output}")
        records["tests"][package] = dict(build=receipt, run=run.children[label + "-test"], selected=names)

    _, receipt, binary = build(run, workflow, tool, target, "tests/browser_account/replay", mode,
                               mode + "-runner", env=env)
    records["runner"] = receipt
    ledger = formal_result["ledger"]
    model_sha = sha((ROOT / MODEL).read_bytes())
    binary_sha = executable(binary)["sha256"]
    replay_driver = run.record_input(HERE / "replay.py")
    for suite in SUITES:
        verify_corpus_refs(formal_result, run.directory)
        work = run.directory / f"{mode}-{suite}-work"
        work.mkdir(mode=0o700)
        label = f"{mode}-replay-{suite}"
        dispatch = key(dict(build=receipt, ledger=ledger, corpus=formal_result["exported"], driver=replay_driver))
        fixture_env = plain_env(run.private())
        text = run.invoke(label, [*PYTHON, HERE / "replay.py", work, binary, ledger["path"], traces, suite],
                          env=fixture_env, limit=2 * LIMIT, inputs=dispatch, heavy=True)
        replay_result(text, suite, ledger["sha256"], binary_sha, model_sha, corpus[suite], run.manifest["mutations"])
        verify_corpus_refs(formal_result, run.directory)
        exact(executable(binary)["sha256"], binary_sha, "consumer after replay")
        records["replay"][suite] = run.children[label]

    for mutation in run.manifest["mutations"]:
        label = f"{mode}-mutation-{mutation['id']}"
        _, mutant_receipt, mutant = build(run, workflow, tool, target, "tests/browser_account/replay", mode,
                                         label + "-build", env=env, mutation=mutation)
        name = mutation["id"] + "_counterexample_run.itf.json"
        operands = [row.inp for row in corpus["mutant"][name][:mutation["row"] + 1]]
        work = run.private()
        fixture_env = plain_env(work)
        operand_ref = write(run.directory / f"{label}-operands.json", [operands])
        run.inputs[operand_ref["path"]] = operand_ref
        clean = run.invoke(label + "-clean", [binary, operand_ref["path"]], cwd=work, env=fixture_env,
                           inputs=key([receipt, operand_ref]), heavy=True)
        edited = run.invoke(label + "-edited", [mutant, operand_ref["path"]], cwd=work, env=fixture_env,
                            inputs=key([mutant_receipt, operand_ref]), heavy=True)
        require_cut(native_rows(clean, replay, len(operands)), native_rows(edited, replay, len(operands)),
                    operands, mutation)
        records["mutations"][mutation["id"]] = dict(build=mutant_receipt, operands=operand_ref,
            clean=run.children[label + "-clean"], edited=run.children[label + "-edited"])

    return records


def run_installed(run, workflow, tool, target, mode, env):
    build_record, cli_receipt, cli = build(run, workflow, tool, target, "odin/cmd/noko", mode,
                                          mode + "-cli", env=env)
    installed = cli.parent / "bin" / "noko"
    installed.parent.mkdir(mode=0o700)
    with cli.open("rb") as source, installed.open("xb") as dest:
        shutil.copyfileobj(source, dest)
        dest.flush()
        os.fsync(dest.fileno())
    installed.chmod(0o500)
    installed_ref = installed_identity(build_record, installed, mode)
    run.inputs[installed_ref["path"]] = installed_ref
    work = run.private()
    label = mode + "-installed"
    packed = run.manifest["document"]
    output = run.invoke(label, [*PYTHON, HERE / "launch.py", work, installed, ROOT / PACKED],
                        env=plain_env(work), inputs=key([cli_receipt, installed_ref, packed]), heavy=True)
    installed_result(output, run.manifest["installed"], installed_ref["sha256"], packed["sha256"])
    exact(installed_identity(build_record, installed, mode), installed_ref, "installed identity after fixture")
    return dict(build=cli_receipt, file=installed_ref, run=run.children[label])


def installed_result(text, cases, installed_sha, packed_sha):
    lines = text.splitlines()
    exact(lines[:1], [f"installed CLI sha256 {installed_sha}  packed document sha256 {packed_sha}"],
          "relocated installation and packed digest")
    exact([line for line in lines if line.startswith("ok Slice A ")],
          ["ok Slice A " + name for name in cases["cases"]], "installed fixture cases")
    terminal = [line for line in lines if line.startswith("authority-loss")]
    require(len(terminal) == 2, "missing installed loss observations")
    loss_index = lines.index("ok Slice A loss")
    require(all(lines.index(line) < loss_index for line in terminal), "loss observations out of order")
    for line, restored in zip(terminal, cases["restored"]):
        require(re.fullmatch(f"authority-loss terminal status [01] \\(restored={restored}\\)", line),
                "wrong installed loss terminal observation")
    require(lines[-1] == "ok Slice A " + cases["cases"][-1], "missing installed terminal case")


def expected_children(manifest, modes):
    labels = ["gate-controls", "replay-controls", "git-head", "git-status", "gitlinks", "private-custody",
              "odin-version", "odin-root",
              "darwin-sdk", "darwin-sdk-version", "darwin-clang", "darwin-linker",
              "lean-version", "quint-version", "node-version"]
    labels += ["formal-" + name for name in manifest["formalCommands"]]
    for mode in modes:
        for test in manifest["nativeTests"]:
            base = mode + "-" + test["package"]
            labels.extend((base + "-build", base + "-test"))
        labels += [mode + "-runner", *(f"{mode}-replay-{suite}" for suite in SUITES)]
        for mutant in manifest["mutations"]:
            base = f"{mode}-mutation-{mutant['id']}"
            labels.extend((base + "-build", base + "-clean", base + "-edited"))
    for mode in modes:
        labels.extend((mode + "-cli", mode + "-installed"))
    labels.extend(("git-head-final", "git-status-final", "gitlinks-final"))
    return labels


def tool_identity(run, formal, raven, env):
    pins = run.manifest["toolVersions"]
    compiler = shutil.which("odin", path=env.get("PATH"))
    require(compiler, "pinned Odin is unavailable")
    odin = run.record_input(Path(compiler).resolve(strict=True))
    version = run.invoke("odin-version", [odin["path"], "version"], env=env).strip()
    require(re.search(r"\b" + re.escape(pins["odin"]) + r"\b", version), "Odin version drift")
    root = Path(run.invoke("odin-root", [odin["path"], "root"], env=env).strip()).resolve(strict=True)
    libraries = {}
    for collection in ("base", "core", "vendor"):
        directory = root / collection
        require(directory.is_dir(), f"missing Odin {collection} collection")
        for path in sorted(directory.rglob("*")):
            if path.suffix in {".odin", ".a", ".o", ".s", ".asm", ".h", ".c", ".dylib", ".txt", ".json"}:
                libraries[str(path)] = run.record_input(path)
    sdk = run.invoke("darwin-sdk", ["/usr/bin/xcrun", "--show-sdk-path"], env=env).strip()
    sdk_version = run.invoke("darwin-sdk-version", ["/usr/bin/xcrun", "--show-sdk-version"], env=env).strip()
    require(Path(sdk).is_absolute() and Path(sdk).is_dir() and sdk_version, "missing Darwin SDK")
    linkers = {}
    for name in ("clang", "linker"):
        found = run.invoke("darwin-" + name, ["/usr/bin/xcrun", "--find", "ld" if name == "linker" else name],
                           env=env).strip()
        linkers[name] = run.record_input(Path(found).resolve(strict=True))
    raven_input = run.record_input(raven.resolve(strict=True))
    for name in ("lean", "quint", "node"):
        tool = formal.tool_input(name)
        require(tool, f"missing pinned formal tool {name}")
        invocation = tool["invocation"]
        run.record_input(Path(invocation).resolve(strict=True))
        version_text = run.invoke(name + "-version", [invocation, "--version"], env=os.environ.copy()).strip()
        if name in pins:
            require(re.search(r"\b" + re.escape(pins[name]) + r"\b", version_text), f"{name} version drift")
    prepared = {}
    for tree in run.manifest["prepared"]:
        top = local_path(ROOT, tree)
        require(top.is_dir(), f"missing prepared archive tree {tree}")
        paths = sorted(path for path in top.rglob("*") if path.suffix in {".a", ".o", ".h", ".dylib", ".odin"})
        require(paths, f"no prepared inputs in {tree}")
        prepared[tree] = [run.record_input(path) for path in paths]
    return dict(odin=odin, root=str(root), version=version, sdk=sdk, raven=raven_input,
                python=run.record_input(Path(sys.executable).resolve(strict=True)),
                pythonVersion=platform.python_version(),
                environment={name: env[name] for name in ("PATH", "DEVELOPER_DIR", "SDKROOT",
                                                       "MACOSX_DEPLOYMENT_TARGET") if name in env},
                sdkVersion=sdk_version, linkers=linkers, prepared=prepared, libraryFiles=libraries, machine=platform.machine(),
                system=platform.release())



def check_gitlinks(run, git, env, label):
    output = run.invoke(label, [*git, "ls-tree", "-r", "HEAD", "vendor"], env=env)
    gitlinks = {}
    for line in output.splitlines():
        if not line.startswith("160000 "):
            continue
        match = re.fullmatch(r"160000 commit ([0-9a-f]{40})\t(.+)", line)
        require(match is not None, "invalid gitlink row")
        digest, path = match.groups()
        require(path not in gitlinks, "duplicate pinned dependency")
        gitlinks[path] = digest
    exact(gitlinks, run.manifest["gitlinks"], "pinned dependency revisions")


def check_custody(run, work, env):
    text = run.invoke("private-custody", ["/bin/ls", "-lde", str(work)], env=env)
    require(len(text.splitlines()) == 1 and text.startswith("drwx------")
            and text[10:11] != "+" and work == work.resolve() and work.stat().st_uid == os.getuid(),
            "fixture scratch must be canonical, private and ACL-free")

def closed_context(manifest):
    # mise wiring is checked structurally to permit the one approved
    # additive edit without a digest cycle. All original tasks must match.
    config = tomllib.loads((ROOT / "mise.toml").read_text())
    gate = config["tasks"].pop("verify:browser-launch", None)
    deps = config["tasks"]["test"]["depends"]
    if gate is not None:
        exact(gate, manifest["miseTask"], "mandatory A task")
        exact(deps.count("verify:browser-launch"), 1, "test dependency multiplicity")
        deps.remove("verify:browser-launch")
    else:
        require("verify:browser-launch" not in deps, "dangling test dependency")
    exact(key(config), manifest["miseBaseline"], "baseline task definitions")
    return gate is not None


def validate_authority(formal, manifest):
    for name in os.environ:
        require(not name.startswith(("RAVEN_TOOL_", "DYLD_", "LD_"))
                and (not os.environ[name] or name not in {"NOKO_FORMAL_RAVEN", "ODIN_ROOT", "NODE_OPTIONS",
                                                         "NODE_PATH", "PYTHONPATH", "PYTHONHOME"}),
                f"unapproved tool override {name}")
    formal.mandatory_fresh()
    raven, owner = formal.selected_raven()
    exact(raven.resolve(strict=True), (ROOT / ".raven/raven").resolve(strict=True), "selected Raven executable")
    exact(owner, ROOT / "vendor/raven", "selected Raven owner")
    revision = formal.selected_revision(owner)
    exact(revision, manifest["ravenRevision"], "Raven gitlink")
    return raven, revision


def stop(number, _frame):
    raise SystemExit(128 + number)


def main():
    require(not sys.argv[1:], "the standalone gate takes no arguments")
    require(Path.cwd() == ROOT and sys.platform == "darwin", "run from the checkout root on Darwin")
    manifest = load_manifest()
    check_inventory(manifest)
    wired = closed_context(manifest)
    machine = {"arm64": "arm64", "x86_64": "amd64"}.get(platform.machine())
    check_graphs(manifest, machine)
    modes_helper, formal, evidence, odin_paths, replay, workflow = import_dependencies()
    asset = importlib.import_module("browser_asset")
    exact(Path(asset.__file__).resolve(), ROOT / "tests/local_web/browser_asset.py", "browser receipt reader")
    asset_record = asset.check()
    exact(replay.reviewed_inventory((ROOT / MODEL).read_text()),
          {name: set(rows) for name, rows in manifest["runs"].items()}, "model declarations")
    exact(tuple(manifest["dispatch"]["nativeObservations"]), replay.FIELDS, "native observation schema")
    modes = requested_modes(modes_helper)
    raven, revision = validate_authority(formal, manifest)
    formal_env = dict(os.environ)
    formal_env.update(NO_COLOR="1")
    base = (ROOT / ".raven").resolve(strict=True)
    retained = Path(tempfile.mkdtemp(prefix="browser-launch.", dir=base))
    print(f"Slice A evidence {retained}", flush=True)
    statuses = {"formalA": "open", "currentA": "open", "productionA": "open"}
    result = dict(version=1, modes=list(modes), statuses=statuses, mandatoryTask=wired,
                  manifest=describe(HERE / "launch.json"), gate=describe(HERE / "gate.py"),
                  ravenRevision=revision, asset=asset_record)
    log_plan = expected_children(manifest, modes)
    try:
        with tempfile.TemporaryDirectory(prefix="run.", dir=odin_paths.build_dir(ROOT)) as temporary:
            work = Path(temporary).resolve(strict=True)
            run = Run(retained, work, formal, manifest)
            temp_env = dict(TMPDIR=str(work), TMP=str(work), TEMP=str(work))
            formal_env.update(temp_env)
            os.environ.update(temp_env, NO_COLOR="1")
            clean_env = {name: value for name, value in formal_env.items()
                         if name in {"PATH", "DEVELOPER_DIR", "SDKROOT", "MACOSX_DEPLOYMENT_TARGET"}}
            clean_env.update(plain_env(run.private()), PATH=formal_env["PATH"])

            controls = run.invoke("gate-controls", [*PYTHON, "-m", "unittest", "discover", "-v",
                                  "-s", HERE, "-p", "test_gate.py"], env=plain_env(run.private()))
            unittest_result(controls, "GateControls", CONTROL_NAMES, "test_gate")
            controls = run.invoke("replay-controls", [*PYTHON, "-m", "unittest", "discover", "-v",
                                  "-s", HERE / "replay", "-p", "test_replay.py"], env=plain_env(run.private()))
            unittest_result(controls, "AccountReplayControls", ["test_" + name for name in REPLAY_CONTROLS],
                            "test_replay")
            git = ["/usr/bin/git", "--no-optional-locks"]
            result["commit"] = run.invoke("git-head", [*git, "rev-parse", "HEAD"], env=clean_env).strip()
            require(re.fullmatch(r"[0-9a-f]{40}", result["commit"]), "invalid checked revision")
            status_command = [*git, "status", "--porcelain=v1", "--untracked-files=all"]
            exact(run.invoke("git-status", status_command, env=clean_env), "", "reviewable clean checkout")
            check_gitlinks(run, git, clean_env, "gitlinks")
            check_custody(run, work, clean_env)
            run.record_input(ROOT / "mise.toml")
            result["toolchain"] = tool_identity(run, formal, raven, clean_env)
            result["formal"], traces, corpus = run_formal(run, replay, evidence, raven, revision, formal_env)
            verify_corpus_refs(result["formal"], retained)
            statuses["formalA"] = "passed"
            completed = {}
            for mode in modes:
                completed[mode] = run_mode(run, workflow, replay, result["toolchain"], machine, mode, clean_env,
                                           result["formal"], traces, corpus)
            complete_modes(completed, modes)
            result["checks"] = completed
            statuses["currentA"] = "passed"
            result["installed"] = {}
            for mode in modes:
                result["installed"][mode] = run_installed(run, workflow, result["toolchain"], machine, mode, clean_env)
            complete_modes(result["installed"], modes)
            check_inventory(manifest)
            check_graphs(manifest, machine)
            exact(closed_context(manifest), wired, "task wiring after checks")
            exact(run.invoke("git-head-final", [*git, "rev-parse", "HEAD"], env=clean_env).strip(),
                  result["commit"], "checked commit")
            exact(run.invoke("git-status-final", status_command, env=clean_env), "", "clean checked revision")
            check_gitlinks(run, git, clean_env, "gitlinks-final")
            exact(describe(HERE / "launch.json"), result["manifest"], "final pinned manifest")
            exact(describe(HERE / "gate.py"), result["gate"], "final gate driver")
            run.check_children(log_plan)
            for row in run.inputs.values():
                exact(describe(Path(row["path"])), row, "retained execution input")
            verify_corpus_refs(result["formal"], retained)
            statuses["productionA"] = "awaiting applicable gates and independent acceptance"
            result["inputs"] = list(run.inputs.values())
            result["children"] = run.children
        # An attempt directory is unique. Publish the immutable aggregate only
        # once its children and disposable storage have completed cleanup.
        pending = retained / "result.pending"
        write(pending, result)
        pending.rename(retained / "result.json")
        evidence.sync_dir(retained)
    except BaseException:
        result.update(children=run.children if "run" in locals() else {}, cleanup="incomplete or failed")
        write(retained / "failed.json", result)
        raise
    print(f"Slice A verification complete {retained / 'result.json'}", flush=True)
    return 0


if __name__ == "__main__":
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, stop)
    try:
        sys.exit(main())
    except (ValueError, OSError, KeyError, subprocess.SubprocessError) as error:
        sys.exit(f"browser launch gate: {error}")
