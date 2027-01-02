"""Bounded Quint cases for the shared formal evidence executor."""

from contextlib import ExitStack, contextmanager
from dataclasses import dataclass, replace
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import threading
import time

NATIVE_SECONDS = 180
SEED = 42
SAMPLES = 20000
NAMES = ("bounded_used", "bounded_init", "bounded_step")
IDENT = r"[A-Za-z_][A-Za-z_0-9]*"
WEAK_FACT = " and (s.head.exists implies s.head.gen != s.sh.gen)"
DECIMAL = r"(?:0|[1-9][0-9]*)"
RESULT = re.compile(rf"(holds|violated) ({IDENT}): (veil|simulator), ([1-9][0-9]*) (state|states)"
                    rf"(?:, seed ({DECIMAL}))?")
STATE = re.compile(r"^\[State ([0-9]+)\][ \t]*", re.M)
WIRE_HEADER = re.compile(rf"\[State ({DECIMAL})\]")
ASSIGNMENT = re.compile(rf"({IDENT}) = (.+)")
WIRE_VALUE = re.compile(rf'"(?:\\.|[^"\\])*"|-?{DECIMAL}|true|false|Rec\(|List\(|, |\)')


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def json_unique(text):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError(f"duplicate JSON key {key}")
            result[key] = value
        return result

    return json.loads(text, object_pairs_hook=unique)


def model_tokens(text):
    # Keep offsets, quoted imports and multiline declarations. Ignore comments
    # and do not mistake record labels or string contents for declarations.
    return [m for m in re.finditer(r'//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"|'
                                    + IDENT + r"|[^\s]", text)
            if not m.group().startswith(("//", "/*"))]


def original_variables(source, module):
    tokens = [m.group() for m in model_tokens(source.read_text())]
    if tokens.count("module") != 1 or tokens[:2] != ["module", module]:
        raise ValueError(f"expected a single {module} module in {source}")
    return tuple(right for left, right in zip(tokens, tokens[1:]) if left == "var")


@dataclass(frozen=True)
class Staged:
    root: Path
    source: Path
    harness: Path
    files: dict
    originals: dict

    def check(self):
        for paths in (self.files, self.originals):
            for path, digest in paths.items():
                if sha(path) != digest:
                    raise ValueError(f"bounded source changed: {path}")


def stage(source, original, root, source_root, module, init, step, depth):
    source_root = source_root.resolve()
    original = original.resolve(strict=True)
    source = source.resolve(strict=True)
    if source.name == "bounded.qnt" or (source != original and source.name != "weak.qnt"):
        raise ValueError("invalid bounded source name")
    if source != original:
        data = original.read_bytes()
        needle = WEAK_FACT.encode()
        if data.count(needle) != 1 or source.read_bytes() != data.replace(needle, b""):
            raise ValueError("weak source must delete exactly the reviewed conjunct")
    else:
        data = original.read_bytes()

    rel = original.relative_to(source_root).with_name(source.name)
    files = {}
    originals = {original: hashlib.sha256(data).hexdigest()}
    if source != original:
        originals[source] = hashlib.sha256(data.replace(needle, b"")).hexdigest()

    def copy(current, logical, imports_from):
        target = root / logical
        if target in files:
            if files[target] != originals.get(current, files[target]):
                raise ValueError(f"two sources map to {logical}")
            return
        content = current.read_bytes()
        digest = hashlib.sha256(content).hexdigest()
        if originals.setdefault(current, digest) != digest:
            raise ValueError(f"source changed during staging: {current}")
        tokens = [m.group() for m in model_tokens(content.decode())]
        for left, right in zip(tokens, tokens[1:]):
            if left in {"var", "val", "def", "action", "run", "type", "const", "module", "as"} and right in NAMES:
                raise ValueError(f"reserved harness name {right} in {current}")
        target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with target.open("xb") as stream:
            stream.write(content)
        files[target] = digest
        for left, right in zip(tokens, tokens[1:]):
            if left != "from" or not right.startswith('"'):
                continue
            imported = Path(json.loads(right))
            if imported.is_absolute():
                raise ValueError(f"absolute Quint import in {current}")
            if imported.suffix != ".qnt":
                imported = Path(str(imported) + ".qnt")
            # Preserve lexical import paths, including the names of contained
            # symlinks. Read bytes only from contained source files.
            next_logical = Path(os.path.normpath(logical.parent / imported))
            if next_logical.parts[0] == "..":
                raise ValueError(f"escaping Quint import in {current}")
            next_origin = imports_from / imported
            dependency = next_origin.resolve(strict=True)
            dependency.relative_to(source_root)
            if next_origin != dependency:
                # Preserve this path to catch a changed symlink target.
                originals[next_origin] = sha(dependency)
            copy(dependency, next_logical, dependency.parent)

    copy(source, rel, original.parent)
    staged_source = root / rel
    harness = staged_source.with_name("bounded.qnt")
    with harness.open("x") as out:
        out.write(harness_text(module, rel.stem, init, step, depth))
    files[harness] = sha(harness)
    staged = Staged(root, staged_source, harness, files, originals)
    staged.check()
    return staged


def harness_text(module, stem, init, step, depth):
    return (f'module bounded {{\n'
            f'  import {module}.* from "./{stem}"\n'
            f'  var bounded_used: int\n'
            f"  action bounded_init = all {{ {init}, bounded_used' = 0 }}\n"
            f"  action bounded_step = all {{ bounded_used < {depth}, {step}, bounded_used' = bounded_used + 1 }}\n"
            f'}}\n')


def integer(value):
    if type(value) is int:
        return value
    if isinstance(value, dict) and set(value) == {"#bigint"}:
        digits = value["#bigint"]
        if isinstance(digits, str) and re.fullmatch(r"-?(?:0|[1-9][0-9]*)", digits):
            return int(digits)
    raise ValueError("expected an exact Quint integer")


def itf_value(value):
    if type(value) is int:
        return {"#bigint": str(value)}
    if type(value) in (bool, str):
        return value
    if isinstance(value, list):
        return [itf_value(item) for item in value]
    if isinstance(value, dict):
        if "#bigint" in value:
            return {"#bigint": str(integer(value))}
        return {key: itf_value(item) for key, item in value.items()}
    raise ValueError("value has no lossless ITF representation")


def printed_state(text):
    """Decode JSON/ITF and the plain Quint record syntax used for states."""
    try:
        return json_unique(text)
    except json.JSONDecodeError:
        pass
    token = re.compile(r'\s*("(?:\\.|[^"\\])*"|-?[0-9]+|' + IDENT + r'|[{}\[\](),:])')
    parts = []
    pos = 0
    while text[pos:].strip():
        match = token.match(text, pos)
        if not match:
            raise ValueError("unsupported Quint state syntax")
        parts.append(match[1])
        pos = match.end()
    tokens = iter(parts)
    current = next(tokens, None)

    def take(expected=None):
        nonlocal current
        value = current
        if value is None or (expected is not None and expected != value):
            raise ValueError("incomplete Quint state")
        current = next(tokens, None)
        return value

    def parse():
        start = take()
        if start == "{":
            result = {}
            while current != "}":
                key = take()
                key = json.loads(key) if key.startswith('"') else key
                if key in result:
                    raise ValueError("duplicate Quint field")
                take(":")
                result[key] = parse()
                if current == "}":
                    break
                take(",")
            take("}")
            return result
        if start in ("[", "List"):
            stop = "]" if start == "[" else ")"
            if start == "List":
                take("(")
            result = []
            while current != stop:
                result.append(parse())
                if current == stop:
                    break
                take(",")
            take(stop)
            return result
        if start in ("true", "false"):
            return start == "true"
        if start.startswith('"'):
            return json.loads(start)
        if re.fullmatch(r"-?[0-9]+", start):
            return int(start)
        raise ValueError("unsupported Quint value")

    state = parse()
    if current is not None:
        raise ValueError("trailing state data")
    return state


def witness(text, depth, variables, *, allow_projection=False):
    """Decode the existing inline JSON/ITF or plain record witness format."""
    matches = list(STATE.finditer(text))
    if not matches or matches[0].start() != 0 or any(match[1] != str(i) for i, match in enumerate(matches)):
        raise ValueError("missing or unordered witness states")
    if len(matches) - 1 > depth:
        raise ValueError("witness exceeds the requested bound")
    states = []
    for i, match in enumerate(matches):
        end = matches[i + 1].start() if i + 1 < len(matches) else len(text)
        states.append(printed_state(text[match.end():end].strip()))
    check_witness(states, variables, allow_projection)
    return states


def check_witness(states, variables, allow_projection):
    expected = {*variables, "bounded_used"}
    for index, state in enumerate(states):
        if not isinstance(state, dict):
            raise ValueError("witness state must be a record")
        fields = set(state) - {"#meta"}
        if (fields != expected and
                not (allow_projection and "bounded_used" in fields and fields <= expected)):
            raise ValueError("witness state does not match the model variables")
        if integer(state["bounded_used"]) != index:
            raise ValueError("witness counter did not start at zero and increment consecutively")


def assignment_value(text):
    """Consume Raven's exact value delimiters, including Rec's alternating keys and values."""
    position = 0

    def take():
        nonlocal position
        token = WIRE_VALUE.match(text, position)
        if token is None:
            raise ValueError("unsupported or incomplete Quint assignment value")
        position = token.end()
        return token[0]

    def parse(start, depth):
        if depth > 256:
            raise ValueError("Quint assignment value exceeds the printer nesting limit")
        if start in ("Rec(", "List("):
            record = start == "Rec("
            result = {} if record else []
            token = take()
            if token == ")":
                return result
            while True:
                if record:
                    if not token.startswith('"'):
                        raise ValueError("unpaired Quint record key")
                    key = json.loads(token)
                    if key in result:
                        raise ValueError("duplicate Quint field")
                    if take() != ", ":
                        raise ValueError("unpaired Quint record key")
                    result[key] = parse(take(), depth + 1)
                else:
                    result.append(parse(token, depth + 1))
                separator = take()
                if separator == ")":
                    return result
                if separator != ", ":
                    raise ValueError("invalid Quint value delimiter")
                token = take()
        if start.startswith('"'):
            return json.loads(start)
        if start in ("true", "false"):
            return start == "true"
        if re.fullmatch(rf"-?{DECIMAL}", start):
            return int(start)
        raise ValueError("unsupported Quint assignment value")

    value = parse(take(), 0)
    if position != len(text):
        raise ValueError("trailing Quint assignment value data")
    return value


def assignment_witness(lines, depth, variables, *, allow_projection=False):
    states = []
    for line in lines:
        header = WIRE_HEADER.fullmatch(line)
        if header:
            if header[1] != str(len(states)) or (states and not states[-1]):
                raise ValueError("missing or unordered witness states")
            if len(states) > depth:
                raise ValueError("witness exceeds the requested bound")
            states.append({})
            continue
        field = ASSIGNMENT.fullmatch(line)
        if field is None or not states:
            raise ValueError("expected an ordered witness state header or assignment")
        if field[1] in states[-1]:
            raise ValueError("duplicate Quint assignment")
        states[-1][field[1]] = assignment_value(field[2])
    if not states or not states[-1]:
        raise ValueError("missing or incomplete witness states")
    check_witness(states, variables, allow_projection)
    return states


def control_states(states, variables):
    if len(states) != 2 or any(set(s) - {"#meta"} != set(variables) for s in states):
        raise ValueError("control requires exactly two complete projected states")
    if any(not (isinstance(state["cur"], dict) and isinstance(state["prev"], dict)
                and isinstance(state["inp"], dict) and isinstance(state["inp"].get("op"), str)
                and isinstance(state["status"], str)) for state in states):
        raise ValueError("control states do not match the original variable types")
    first, second = states
    cur = first["cur"]
    if second["prev"] != cur:
        raise ValueError("control endpoint did not retain its actual predecessor")
    if not (first["inp"]["op"] == "init" and first["status"] == "Ok" and first["prev"] == cur
            and cur["head"]["exists"] is True and cur["sh"]["on"] is True
            and integer(cur["head"]["gen"]) == integer(cur["sh"]["gen"])):
        raise ValueError("control did not start in the weakened frame")


def project_control(states, variables, target):
    projected = [{key: value for key, value in state.items() if key != "bounded_used"} for state in states]
    normalized = [
        {key: value if key == "#meta" else itf_value(value) for key, value in state.items()}
        for state in projected
    ]
    control_states(normalized, variables)
    data = json.dumps({"vars": list(variables), "states": normalized}, ensure_ascii=False) + "\n"
    if json_unique(data)["states"] != normalized:
        raise ValueError("control trace did not round-trip")
    with target.open("x") as out:
        out.write(data)


@dataclass(frozen=True)
class Case:
    suite: str
    step: str
    invariant: str
    depth: int
    expect: str
    init: str
    action: str
    staged: Staged
    logical_source: str
    variables: tuple
    argv: tuple
    preflight: tuple
    runner: object
    artifact: Path | None = None
    seconds: int = NATIVE_SECONDS
    reason: str = ""
    purpose: str = "suite"
    reservation: object = None
    endpoint: str | None = None
    parent_attempt: dict | None = None
    prepare_env: object = None
    installation: dict | None = None
    check_installation: object = None

    def __post_init__(self):
        if self.purpose != "fallback":
            if self.seconds != NATIVE_SECONDS or self.reason:
                raise ValueError("native searches require 180 seconds")
            return
        from local_quint_fallback import FALLBACK_LIMITS
        limit = FALLBACK_LIMITS.get(self.step) if self.suite == "search-index" else None
        if (not self.reason.strip() or not self.parent_attempt or not self.installation or not self.endpoint
                or (limit is None and self.seconds != NATIVE_SECONDS)
                or (limit is not None and ((self.seconds, self.reason) != limit
                                          or self.init != "anywhere" or self.depth != 1))):
            raise ValueError("invalid authorized fallback limit or context")

    def inputs(self):
        self.staged.check()
        if self.check_installation:
            self.check_installation()
        return {
            "source": self.logical_source,
            "files": {str(path.relative_to(self.staged.root)): sha(path) for path in self.staged.files},
            "original": next(iter(self.staged.originals.values())),
            "argv": self.normalized_argv(self.argv),
            "preflight": [self.normalized_argv(argv) for argv in self.preflight],
            "suite": self.suite, "step": self.step, "init": self.init, "action": self.action,
            "depth": self.depth, "invariant": self.invariant, "expect": self.expect,
            "seconds": self.seconds, "reason": self.reason, "purpose": self.purpose,
            "artifact": self.artifact.name if self.artifact else None,
            "implementation": {name: sha(Path(__file__).with_name(name)) for name in
                               ("local_quint.py", "local_quint_native.py", "local_quint_fallback.py")},
            "native_attempt": self.parent_attempt, "installation": self.installation,
        }

    def normalized_argv(self, command):
        def normalize(arg):
            if Path(arg).is_relative_to(self.staged.root):
                return "<stage>/" + str(Path(arg).relative_to(self.staged.root))
            if self.endpoint and arg == self.endpoint:
                return "<endpoint>"
            if self.artifact and arg == str(self.artifact):
                return "<artifact>/" + self.artifact.name
            return arg

        return [normalize(arg) for arg in command]

    def command(self, cwd):
        argv = list(self.argv)
        if "--out-itf" in argv:
            name = "induction-control.raw.itf.json" if self.purpose == "control-artifact" else self.artifact.name
            argv[argv.index("--out-itf") + 1] = str(cwd / name)
        return argv

    def judge(self, execution, cwd):
        if self.purpose == "fallback":
            from local_quint_fallback import judge
            return judge(self, execution, cwd)
        if self.purpose == "control-artifact":
            return judge_rust_artifact(self, execution, cwd)
        return judge_native(self, execution, cwd)


RETRIEVAL_GOALS = {
    "neverPublish": ("publish", "Ok"), "neverReturn": ("search", "Ok"),
    "neverRevoked": (None, "Denied"), "neverInterrupted": ("publish", "Interrupted"),
    "neverStale": (None, "Stale"),
}
SEARCH_GOALS = {
    "neverPublish": ("publish", "Ok"), "neverBoth": ("publish", "Ok"),
    "neverBusy": (None, "Busy"), "neverDenied": (None, "Denied"), "neverStale": (None, "Stale"),
    "neverSource": (None, "Source"), "neverInterrupted": (None, "Interrupted"),
}
INDEX_STEP_USES = ("nth in advance, replaceAt in advance, nth in bump, replaceAt in bump, "
                   "nth in syncVerdict, nth in eligible, nth in readVerdict, nth in doQuery")
SEARCH_USES = "replaceAt in setw, nth in advance, nth in anyReq, nth in moved, nth in rows"
REVIEWED_WALKS = (
    ("odin/retrieval/model.qnt", "model", "init", "safe", {"safe"},
     "nth in step, replaceAt in advance, nth in advance, replaceAt in clear"),
    ("odin/retrieval/model.qnt", "model", "init", "reachable", RETRIEVAL_GOALS,
     "nth in step, replaceAt in advance, nth in advance, replaceAt in clear"),
    ("odin/searchcli/model.qnt", "model", "init", "safe", {"safe"}, SEARCH_USES + ", nth in safe"),
    ("odin/searchcli/model.qnt", "model", "init", "reachable", SEARCH_GOALS, SEARCH_USES),
    ("odin/searchindex/model.qnt", "model", "init", "safe", {"inductive"},
     INDEX_STEP_USES + ", nth in has, nth in safe, nth in framedState"),
    ("odin/searchindex/model.qnt", "model", "anywhere", "safe", {"inductive"},
     "nth in framedState, nth in has, " + INDEX_STEP_USES + ", nth in safe"),
    ("odin/searchindex/weak.qnt", "model", "anywhere", "reachable", {"inductive"},
     "nth in framedState, nth in has, " + INDEX_STEP_USES + ", nth in safe"),
    ("odin/connectors/webcollect/collect.qnt", "collect", "init", "safe", {"safe"},
     "nth in pending, nth in dispose, replaceAt in dispose, nth in commit, nth in safe"),
)
WEAK_SOURCE = "odin/searchindex/weak.qnt"
VERIFY_DIAGNOSTIC = "raven: engine veil (default): checks every reachable state"
FALLBACK_DIAGNOSTIC = "raven: engine veil (refute fallback): checks every reachable state"
EXIT3_DIAGNOSTICS = (
    "raven: no verdict: Quint did not report a verdict (quint verify exit 3)",
    "raven: --backend tlc also visits every reachable state (needs Java)",
)


def literal_walk(case, module):
    """Prove an empty walk for the subset of modules containing only literal declarations."""
    declaration = re.compile(rf'(?:(import) ({IDENT}) \. \* from ("[^"]+")|'
                             rf"(action|pure val|val) ({IDENT}) = (?:true|false|-? ?{DECIMAL})) ")
    primary = {}
    for path in case.staged.files:
        if path == case.staged.harness:
            continue
        tokens = " ".join(token[0] for token in model_tokens(path.read_bytes().decode("utf-8")))
        body = re.fullmatch(rf"module ({IDENT}) \{{ (.*)\}}", tokens)
        if not body or (path == case.staged.source and body[1] != module):
            return False
        names = {}
        offset = 0
        while offset < len(body[2]):
            match = declaration.match(body[2], offset)
            if match is None:
                return False
            if match[1]:
                imported = Path(json.loads(match[3]))
                if imported.suffix != ".qnt":
                    imported = Path(str(imported) + ".qnt")
                target = Path(os.path.normpath(path.parent / imported))
                if imported.is_absolute() or target not in case.staged.files or target == case.staged.harness:
                    return False
            else:
                kind, name = match[4], match[5]
                if name in names:
                    return False
                names[name] = kind
            offset = match.end()
        if path == case.staged.source:
            primary = names
    return (primary.get(case.init) == primary.get(case.action) == "action"
            and primary.get(case.invariant) in ("val", "pure val"))


def native_selection(case):
    staged = case.staged
    staged.check()
    rel = staged.source.relative_to(staged.root)
    if (str(rel) != case.logical_source or staged.harness != staged.source.with_name("bounded.qnt")
            or staged.source not in staged.files or staged.harness not in staged.files):
        raise ValueError("staged source and harness do not match the native case")
    if (case.expect not in ("safe", "reachable") or type(case.depth) is not int or case.depth < 0
            or (case.expect == "reachable" and case.depth == 0)
            or not all(re.fullmatch(IDENT, name) for name in (case.init, case.action, case.invariant))):
        raise ValueError("invalid native request selectors or bound")
    source = staged.source.read_bytes()
    tokens = model_tokens(source.decode("utf-8"))
    if len(tokens) < 2 or tokens[0][0] != "module" or not re.fullmatch(IDENT, tokens[1][0]):
        raise ValueError("missing staged source module")
    module = tokens[1][0]
    if staged.harness.read_bytes() != harness_text(module, rel.stem, case.init, case.action, case.depth).encode():
        raise ValueError("staged harness differs from the requested selectors or bound")
    if case.variables != original_variables(staged.source, module):
        raise ValueError("witness variables differ from the staged source")

    checkout = Path(__file__).resolve().parents[1]
    original = next(iter(staged.originals), None)
    weak = case.logical_source == WEAK_SOURCE
    known = any(case.logical_source == row[0] for row in REVIEWED_WALKS)
    if known:
        expected = checkout / ("odin/searchindex/model.qnt" if weak else rel)
        if original != expected:
            raise ValueError("unrecognized origin for the reviewed native source")
        data = expected.read_bytes()
        if weak:
            needle = WEAK_FACT.encode()
            if data.count(needle) != 1 or data.replace(needle, b"") != source:
                raise ValueError("weak source must delete exactly the reviewed conjunct")
        elif source != data:
            raise ValueError("staged native source differs from its reviewed origin")

    if case.artifact and not (weak and case.suite == "search-index" and case.depth == 1
                              and case.step == "quint-induction-control"):
        raise ValueError("invalid native control artifact request")
    for path, selected_module, init, expect, properties, uses in REVIEWED_WALKS:
        if ((path, selected_module, init, expect, "step")
                == (case.logical_source, module, case.init, case.expect, case.action)
                and case.invariant in properties):
            return uses
    if not known and literal_walk(case, module):
        return ""
    raise ValueError("no reviewed definedness diagnostic for the staged native selection")


def native_command(case, execution):
    argv = execution["argv"]
    if (not isinstance(argv, list) or len(argv) < 4 or not all(isinstance(arg, str) for arg in argv)
            or argv != list(case.argv)):
        raise ValueError("actual native argv differs from the case")
    if (case.endpoint is not None or execution.get("endpoint") is not None or case.prepare_env is not None
            or case.seconds != NATIVE_SECONDS or type(execution["seconds"]) is not int
            or execution["seconds"] != NATIVE_SECONDS):
        raise ValueError("native request requires a null endpoint and 180 seconds")
    executable, harness = argv[0], argv[3]
    for path in (executable, harness):
        if not Path(path).is_absolute() or path != os.path.normpath(path) or path.startswith("//"):
            raise ValueError("native argv requires canonical absolute executable and harness paths")
    # The evidence executor authenticates the original stage on reuse. Its
    # private case carries the original argv and the current checked bytes.
    relative = case.staged.harness.relative_to(case.staged.root)
    if not harness.endswith("/" + str(relative)):
        raise ValueError("native argv uses the wrong harness path")
    common = ["--main", "bounded", "--init", "bounded_init", "--step", "bounded_step"]
    if case.expect == "safe":
        expected = [executable, "quint", "verify", harness, *common, "--invariant", case.invariant]
    else:
        expected = [executable, "quint", "refute", harness, case.invariant, *common,
                    "--seed", str(SEED), "--sim-samples", str(SAMPLES), "--sim-steps", str(case.depth)]
    if argv != expected:
        raise ValueError("native argv differs from the exact requested options")


def state_types(states, input_name, status_name, *, projected=False):
    for state in states:
        for name in ("cur", "prev", input_name):
            if (name in state or not projected) and not isinstance(state.get(name), dict):
                raise ValueError("witness state does not match the original variable types")
        if ((input_name in state and not isinstance(state[input_name].get("op"), str))
                or ((status_name in state or not projected) and not isinstance(state.get(status_name), str))):
            raise ValueError("witness state does not match the original variable types")


def check_endpoint(case, states):
    input_name, status_name = ("input", "decision") if case.suite == "web-fetch" else ("inp", "status")
    state_types(states, input_name, status_name)
    if case.init == "init":
        first = states[0]
        if (first[input_name]["op"] != "init" or first[status_name] != "Ok"
                or itf_value(first["prev"]) != itf_value(first["cur"])):
            raise ValueError("witness did not begin at the original initializer")
    if case.expect != "reachable":
        return
    goals = {"retrieval": RETRIEVAL_GOALS, "search-operator": SEARCH_GOALS}.get(case.suite, {})
    if case.invariant not in goals:
        raise ValueError("unknown suite and witness goal")
    state = states[-1]
    op, status = goals[case.invariant]
    violated = (op is None or state[input_name]["op"] == op) and state[status_name] == status
    if case.invariant in ("neverReturn", "neverBoth"):
        shown = state["cur"].get("shown")
        if not isinstance(shown, list):
            raise ValueError("witness shown field must be a list")
        violated = violated and (len(shown) == 3 if case.invariant == "neverBoth" else bool(shown))
    if not violated:
        raise ValueError("witness endpoint does not violate the named property")


def check_projected_control(states):
    # A missing variable can require the separate Rust artifact. Any present
    # variable must still agree with every control check it can substantiate.
    state_types(states, "inp", "status", projected=True)
    first, second = states
    if (("inp" in first and first["inp"]["op"] != "init")
            or ("status" in first and first["status"] != "Ok")):
        raise ValueError("control did not start in the weakened frame")
    frames = [state[name] for state, name in ((first, "cur"), (first, "prev"), (second, "prev")) if name in state]
    for frame in frames:
        if not (frame["head"]["exists"] is True and frame["sh"]["on"] is True
                and integer(frame["head"]["gen"]) == integer(frame["sh"]["gen"])):
            raise ValueError("control did not start in the weakened frame")
    if frames and any(itf_value(frame) != itf_value(frames[0]) for frame in frames[1:]):
        raise ValueError("control witness has an inconsistent predecessor")


def verdict(result, why):
    return dict(result=result, accepted=result == "passed", verdict=why, engine=None,
                seed=None, state_count=None, witness_depth=None, artifacts={})


def wire_lines(data, channel):
    text = data.decode("utf-8")
    if text and not text.endswith("\n"):
        raise ValueError(f"truncated {channel}")
    if re.search(r"[\x00-\x09\x0b-\x1f\x7f-\x9f]", text):
        raise ValueError(f"control character in native {channel}")
    return text.split("\n")[:-1]


def decode_native_transcript(case, stdout, stderr, code, *, timeout=False):
    """Judge the two pinned wire streams without materializing a control artifact."""
    uses = native_selection(case)
    refute = case.expect == "reachable"
    suffix = f", and that {uses} have a value" if uses else ""
    simulation = (f"raven: engine simulator (refute): seed {SEED}, {SAMPLES} samples, "
                  f"{case.depth} steps, 4 threads")
    miss = f"raven: no violation in {SAMPLES} samples, which proves nothing; checking every reachable state with veil"
    veil = [simulation, miss, FALLBACK_DIAGNOSTIC + suffix] if refute else [VERIFY_DIAGNOSTIC + suffix]

    lines = wire_lines(stdout, "stdout")
    diagnostics = wire_lines(stderr, "stderr")
    result_line = re.compile(r"^\s*(holds|violated)\b")
    if any(result_line.match(line) for line in diagnostics):
        raise ValueError("result on stderr")
    failure = re.compile(r"^\s*(?:error[: ]|panic[: ]|fatal[: ]|traceback\b)|"
                         r"\bundefined (?:value|operator|expression)|"
                         r"segmentation fault|command not found|not installed", re.I)
    if any(failure.search(line) for line in diagnostics):
        raise ValueError("native engine reported a failure")
    if timeout:
        if lines or diagnostics != veil:
            raise ValueError("native timeout without complete Veil dispatch evidence")
        return verdict("no verdict", "native timeout"), []
    if code == -9 and not any(result_line.match(line) for line in lines):
        return verdict("killed", "native process killed"), []
    if code == 3 and not lines and diagnostics == [*veil, *EXIT3_DIAGNOSTICS]:
        # Raven uses this report for unknown status too. The dispatcher
        # requires a confirmed timeout before it can use a parent search.
        return verdict("no verdict", "native engine returned no verdict"), []

    result = RESULT.fullmatch(lines[-1]) if lines else None
    if result is None or code not in (0, 1) or sum(bool(result_line.match(line)) for line in lines) != 1:
        raise ValueError("missing matching final native result")
    polarity, invariant, engine, count, inflection, result_seed = result.groups()
    if invariant != case.invariant:
        raise ValueError("wrong native property")
    if inflection != ("state" if count == "1" else "states"):
        raise ValueError("wrong native state count inflection")
    if engine == "simulator":
        if not refute or polarity != "violated":
            raise ValueError("simulator is invalid for this native request or result")
        if result_seed != str(SEED):
            raise ValueError("missing or mismatched Rust seed")
        if diagnostics != [simulation]:
            if len(diagnostics) > 1 and diagnostics[0] == simulation:
                raise ValueError("unexpected diagnostics alongside a Rust witness")
            raise ValueError("mismatched simulator diagnostic seed, samples, steps or threads")
    elif result_seed is not None or diagnostics != veil:
        raise ValueError("wrong Veil seed or definedness diagnostic sequence")
    expected = "violated" if refute else "holds"
    if (polarity == expected) != (code == 0):
        raise ValueError("native status disagrees with result")

    states = []
    depth = None
    status = "passed" if code == 0 else "failed"
    state_count = int(count)
    if polarity == "violated":
        control = case.logical_source == WEAK_SOURCE
        projection = control and bool(case.artifact) and code == 0
        states = assignment_witness(lines[:-1], case.depth, case.variables, allow_projection=projection)
        depth = len(states) - 1
        if state_count != len(states):
            raise ValueError("native violation state count disagrees with witness")
        if control:
            if depth != 1:
                raise ValueError("control endpoint must be one transition from the initial frame")
            if projection and any(set(case.variables) - state.keys() for state in states):
                check_projected_control(states)
                status = "artifact needed"
            else:
                control_states([{key: itf_value(value) for key, value in state.items() if key != "bounded_used"}
                                for state in states], case.variables)
        else:
            check_endpoint(case, states)
    elif lines[:-1]:
        raise ValueError("unexpected stdout prefix alongside holds")

    out = verdict(status, f"{polarity} {invariant}")
    return dict(out, engine="rust" if engine == "simulator" else engine,
                seed=SEED if engine == "simulator" else None,
                state_count=state_count, witness_depth=depth), states


def judge_native(case, execution, cwd):
    """Judge the separated, closed logs and record the raw status independently."""
    try:
        if (execution["launch_error"] is not None or execution["cleanup"] != "complete"
                or execution["cancelled"] is not None or execution.get("logComplete") is False):
            raise ValueError("launch, cleanup, log or cancellation failure")
        code, timeout = execution["exit"], execution["timeout"]
        if (type(code) is not int or type(timeout) is not bool
                or execution["signal"] != (-code if code < 0 else None)):
            raise ValueError("missing or inconsistent process status")
        native_command(case, execution)
        stdout = Path(execution["stdout"]).read_bytes()
        stderr = Path(execution["stderr"]).read_bytes()
        judged, states = decode_native_transcript(case, stdout, stderr, code, timeout=timeout)
        if case.artifact and judged["accepted"]:
            target = cwd / case.artifact.name
            project_control(states, case.variables, target)
            judged["artifacts"][target.name] = str(target)
        return judged
    except (ValueError, KeyError, TypeError, OSError, RecursionError) as error:
        return verdict("failed", str(error))


def judge_rust_artifact(case, execution, cwd):
    from local_quint import ANSI, COUNTEREXAMPLE, FAILED_NAME, VIOLATION

    if (execution["exit"] != 1 or execution["timeout"] or execution["launch_error"]
            or execution["cleanup"] != "complete" or execution.get("cancelled")):
        return verdict("failed", "Rust artifact did not exit with a genuine violation")
    try:
        stdout = ANSI.sub("", Path(execution["stdout"]).read_text()).splitlines()
        stderr = ANSI.sub("", Path(execution["stderr"]).read_text()).splitlines()
        results = [line for line in stdout if line.startswith(("[ok]", "[violation]"))]
        names = [match[1] for line in stdout if (match := FAILED_NAME.fullmatch(line))]
        errors = [line.strip() for line in (*stdout, *stderr) if line.lstrip().startswith("error")]
        if (len(results) != 1 or not VIOLATION.fullmatch(results[0]) or names != [case.invariant]
                or errors != [COUNTEREXAMPLE] or not STATE.search("\n".join(stdout))):
            raise ValueError("Rust artifact is missing the named violating verdict")
        raw = cwd / "induction-control.raw.itf.json"
        trace = json_unique(raw.read_text())
        if (set(trace["vars"]) != {*case.variables, "bounded_used"}
                or len(trace["vars"]) != len(case.variables) + 1):
            raise ValueError("Rust artifact used the wrong variable schema")
        states = trace["states"]
        if len(states) != 2 or any(integer(state["bounded_used"]) != i for i, state in enumerate(states)):
            raise ValueError("Rust artifact must contain two consecutive bounded states")
        target = cwd / case.artifact.name
        project_control(states, case.variables, target)
    except (OSError, ValueError, KeyError, TypeError) as error:
        return verdict("failed", str(error))
    return dict(verdict("passed", "Rust emitted the named induction control witness"),
                engine="rust", seed=SEED, witness_depth=1,
                artifacts={target.name: str(target), raw.name: str(raw)})


def supervise(argv, cwd, stdout, stderr, seconds, env=None):
    # Use the existing owned-group cleanup and signal guard.
    import local_quint as legacy

    started = time.monotonic()
    process = None
    code = None
    launch_error = None
    timed_out = False
    cleanup = "complete"
    cancelled = None
    main = threading.current_thread() is threading.main_thread()
    guard = main and not legacy._HELD.is_set()
    if guard:
        legacy._HELD.set()
    try:
        with Path(stdout).open("xb") as out, Path(stderr).open("xb") as err:
            if not legacy._STOPPED:
                try:
                    process = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                               stdout=out, stderr=err, start_new_session=True, shell=False)
                except OSError as error:
                    launch_error = str(error)
            if process is not None:
                deadline = time.monotonic() + seconds
                try:
                    while not legacy._STOPPED:
                        remaining = deadline - time.monotonic()
                        if remaining <= 0:
                            timed_out = process.poll() is None
                            break
                        try:
                            process.wait(timeout=min(legacy.POLL, remaining))
                            break
                        except subprocess.TimeoutExpired:
                            continue
                except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                    cleanup = f"process supervision failed: {error}"
                finally:
                    try:
                        gone = legacy._wait_group(process, legacy.POLL)
                    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                        cleanup = f"process group inspection failed: {error}"
                        gone = False
                    if not gone:
                        try:
                            legacy._end_group(process)
                        except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                            cleanup = f"process group cleanup failed: {error}"
                    code = process.poll()
            cancelled = legacy._STOPPED[0] if legacy._STOPPED else None
    except OSError as error:
        cleanup = f"log open or close failed: {error}"
    finally:
        if guard:
            legacy._HELD.clear()
    return dict(exit=code, signal=-code if code is not None and code < 0 else None,
                timeout=timed_out, cancelled=cancelled, launch_error=launch_error,
                cleanup=cleanup, pgid=process.pid if process else None, started=started,
                ended=time.monotonic(), stdout=str(stdout), stderr=str(stderr))


@contextmanager
def pair_reservations(checks, *, seconds=NATIVE_SECONDS):
    """Reserve both global slots without entering from an inherited task slot."""
    if os.environ.get("NOKO_CHECK_IN_SLOT"):
        raise ValueError("overlap requires both slots outside a single-slot task")
    with ExitStack() as slots:
        with checks.pool.Control() as control:
            deadline = threading.Timer(seconds, control.stopping.set)
            deadline.start()
            try:
                lock = slots.enter_context((checks.slot_directory().resolve() / "overlap.lock").open("a"))
                checks.wait_for_lock(control, lock.fileno())
                first = slots.enter_context(checks.take_slot(control))
                second = slots.enter_context(checks.take_slot(control))
                # Same shared reservation as heavy_lock(), with bounded,
                # cancellable acquisition alongside the two slot waits.
                heavy = slots.enter_context((checks.slot_directory() / "heavy.lock").open("a"))
                while not control.stopping.is_set():
                    try:
                        fcntl.flock(heavy, fcntl.LOCK_SH | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        control.stopping.wait(0.2)
                else:
                    raise checks.pool.Stopped()
            except checks.pool.Stopped:
                if control.received:
                    raise SystemExit(128 + control.received[0])
                raise
            finally:
                deadline.cancel()
                deadline.join()
        yield first, second


def fallback_case(case, **changes):
    return replace(case, purpose="fallback", preflight=(), reservation=None, **changes)
