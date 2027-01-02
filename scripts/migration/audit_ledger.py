"""Read-only reconciliation of the migration ledgers and their source witnesses."""
from collections import Counter, defaultdict
from contextlib import redirect_stdout
import csv
from dataclasses import dataclass
from functools import lru_cache
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys
import tempfile
import tomllib

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import migration_inventory as inventory

ROOT = Path(__file__).resolve().parents[2]
DOCS = ROOT / "docs/migration"
REPORT = DOCS / "noko-p3-ledger-discrepancies.md"
PIN = "a5e62e1aa6e2420f1a24de437dcba95ebf516340"
DESIGN_BASE = "04c9e454ef998a5babbe8635fb6098bc2082208e"
SCENARIO_RELATION = "9dc8ce6ba920464a6111119215a26412e06fde8a2419720892d114088636006b"
TARGET_RELATION = "d8f6527668c84b8a0a7ddf544f73eb016392411eaee507c5215448a37669df40"
CONTRACT = "testdata/contracts/gaps.toml"
AUDIT = "testdata/audit/"
MAIN = "odin/cmd/noko/main.odin"
OPERATOR = "odin/operator/operator.odin"
CATALOG = "odin/connectors/catalog/catalog.odin"
GOOGLE_SPEC = "odin/connectors/googleservice/spec/spec.odin"
GOOGLE_DISPLAY = "odin/operator/family_googleservice.odin"
CONNECTOR_ROUTES = "odin/operator/connector_routes.odin"
CLI_SPEC = "odin/catalog/clispec/clispec.odin"
CURSOR = "noko workflow versions --before-snapshot"
PROVIDER_SAVE = "noko provider save"
SCHEMAS = {
    "capabilities": ("legacy_id rust_disposition reason ledger routes rust_targets rust_tests", (0,), 1692),
    "replacements": ("legacy_id gate", (0,), 394),
    "deferred": ("journey legacy_id", (1,), 61),
    "service": ("path line gate", (0, 1), 110),
    "cli-differences": ("rust_gap command routes", (0, 1), 58),
}
ASSIGNMENTS = ("source key journey", (0, 1), None)
REFERENCES = ("path title routes old_status headings tasks unchecked decisions references sha256", (0,), None)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(data):
    if isinstance(data, str):
        data = data.encode("utf-8")
    return hashlib.sha256(data).hexdigest()


@dataclass(frozen=True)
class Row:
    line: int
    key: tuple
    values: tuple


def parse_rows(source, text, schema):
    header, columns, count = schema
    header = header.split()
    reader = csv.reader(io.StringIO(text, newline=""), delimiter="\t", quoting=csv.QUOTE_NONE, strict=True)
    require(next(reader, None) == header, f"{source}: unexpected header")
    rows = {}
    end = reader.line_num
    for values in reader:
        line = end + 1
        end = reader.line_num
        require(len(values) == len(header) and line == end and "\0" not in "".join(values),
                f"{source}:{line}: malformed TSV row")
        key = tuple(values[i] for i in columns)
        require(all(key), f"{source}:{line}: empty identity")
        if source == "service":
            require(re.fullmatch(r"[1-9][0-9]*", key[1]), f"service:{line}: invalid line")
            key = key[0], int(key[1])
        require(key not in rows, f"{source}:{line}: duplicate identity {key!r}")
        rows[key] = Row(line, key, tuple(values))
    require(count is None or len(rows) == count, f"{source}: expected {count} rows, found {len(rows)}")
    return rows


def compare_rows(source, rows, expected):
    missing = expected.keys() - rows.keys()
    extra = rows.keys() - expected.keys()
    changed = [key for key in expected.keys() & rows.keys() if expected[key] != rows[key].values]
    require(not (missing or extra or changed),
            f"{source}: missing {sorted(missing)!r}; extra {sorted(extra)!r}; changed {sorted(changed)!r}")


def git(*args, stdin=None):
    require(args[0] in {"cat-file", "ls-tree"}, "pin.command: expected a local Git object read")
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    env.update(GIT_NO_LAZY_FETCH="1", GIT_NO_REPLACE_OBJECTS="1", GIT_OPTIONAL_LOCKS="0",
               GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
    return subprocess.run(["git", "-C", ROOT, "-c", "protocol.allow=never", *args],
                          input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          check=True, env=env, timeout=60).stdout


class RustTree:
    def __init__(self, revision=PIN):
        require(inventory.NOKO == PIN, "historical inventory pin changed")
        self.revision = revision
        require(re.fullmatch("[0-9a-f]{40}", revision), f"pin.mismatch: {revision}")
        try:
            kind = git("cat-file", "-t", revision).strip()
        except subprocess.CalledProcessError:
            raise ValueError(f"pin.missing: {revision}") from None
        require(kind == b"commit", f"pin.mismatch: missing commit {revision}")
        self.entries = {}
        for record in git("ls-tree", "-rzt", revision).split(b"\0"):
            if record:
                metadata, name = record.split(b"\t", 1)
                mode, kind, oid = metadata.split()
                path = name.decode("utf-8")
                require(path not in self.entries and not path.startswith("/")
                        and all(piece not in ("", ".", "..") for piece in path.split("/"))
                        and re.fullmatch(rb"[0-9a-f]{40}", oid), f"pin.path: {path}")
                self.entries[path] = (mode, kind, oid)
        self.sources = {}

    def kind(self, path):
        mode, kind, _ = self.entries.get(path, (None, None, None))
        return "file" if mode in (b"100644", b"100755") else {
            b"tree": "directory", b"commit": "gitlink", b"blob": "non-file blob", None: "absent",
        }[kind]

    def load(self, paths):
        paths = sorted(set(paths) - self.sources.keys())
        for path in paths:
            require(self.kind(path) == "file", f"{self.revision}:{path}: required regular file missing")
        if not paths:
            return
        objects = [self.entries[path][2] for path in paths]
        stream = io.BytesIO(git("cat-file", "--batch", stdin=b"\n".join(objects) + b"\n"))
        for path, oid in zip(paths, objects, strict=True):
            header = stream.readline().split()
            require(len(header) == 3 and header[:2] == [oid, b"blob"], f"{PIN}:{path}: malformed object")
            require(re.fullmatch(rb"0|[1-9][0-9]*", header[2]), f"{self.revision}:{path}: invalid blob size")
            size = int(header[2])
            data = stream.read(size)
            require(len(data) == size and stream.read(1) == b"\n", f"{PIN}:{path}: incomplete object")
            self.sources[path] = data.decode("utf-8")
        require(not stream.read(1), "unexpected data from git cat-file")

    def toml(self, path):
        self.load([path])
        return tomllib.loads(self.sources[path])

    @lru_cache(maxsize=None)
    def locate(self, ref, namespace=None):
        path, sep, number = ref.rpartition(":")
        line = int(number) if sep and number.isdecimal() else None
        path = path if line is not None else ref
        kind = self.kind(path)
        if kind == "file":
            if line is not None:
                self.load([path])
                require(0 < line <= len(self.sources[path].splitlines()), f"{PIN}:{ref}: line out of range")
            return f"{path}:{line}" if line is not None else path
        if kind == "directory":
            return f"{ref} [non-file: directory at pin]"
        if kind != "absent":
            return f"{ref} [non-file: {kind} at pin]"
        if namespace:
            return f"{ref} [absent at pin; {namespace}]"
        return f"{ref} [absent or unmapped at pin]"

    def index_tests(self):
        return rust_definitions(self)


# Preserve offsets while masking comments and literals. Rust block comments
# nest, and raw strings have a delimiter determined by their opening hashes.
RUST_IGNORED = re.compile(
    r'(?P<block>/\*)|//[^\n]*|(?P<raw>b?r(?P<hash>\#*)"(?s:.*?)"(?P=hash))'
    r'|b?"(?:\\.|[^"\\])*"|b?\'(?:\\.|[^\'\\\n])\'', re.S
)
RUST_COMMENT_MARKER = re.compile(r"/\*|\*/")


def rust_code(text):
    output = []
    offset = 0
    while match := RUST_IGNORED.search(text, offset):
        output.append(text[offset:match.start()])
        offset = match.end()
        if match["block"]:
            depth = 1
            for marker in RUST_COMMENT_MARKER.finditer(text, offset):
                depth += 1 if marker[0] == "/*" else -1
                if depth == 0:
                    offset = marker.end()
                    break
            require(depth == 0, "scenario.binding: unclosed Rust comment")
        output.append(re.sub(r"[^\n]", " ", text[match.start():offset]))
    output.append(text[offset:])
    return "".join(output)


@dataclass(frozen=True)
class RustDefinition:
    package: str
    path: str
    target: str
    modules: tuple
    first: int
    start: int
    end: int
    parameters: str
    attributes: tuple


def brace_pairs(code):
    stack, ends = [], {}
    for match in re.finditer(r"[{}]", code):
        if match[0] == "{":
            stack.append(match.start())
        else:
            require(stack, "scenario.binding: unbalanced Rust definition")
            ends[stack.pop()] = match.start() + 1
    require(not stack, "scenario.binding: unclosed Rust definition")
    return ends


def rust_definitions(tree):
    paths = [path for path in tree.entries if path.endswith((".rs", "/Cargo.toml"))
             and tree.kind(path) == "file"]
    tree.load([*paths, "Cargo.toml"])
    packages = {}
    for path in [*paths, "Cargo.toml"]:
        if path.endswith("Cargo.toml"):
            manifest = tomllib.loads(tree.sources[path])
            name = manifest.get("package", {}).get("name")
            if isinstance(name, str):
                packages[PurePosixPath(path).parent] = (name, manifest)
    definitions = defaultdict(list)
    for path in paths:
        if not path.endswith(".rs"):
            continue
        source = PurePosixPath(path)
        folder = next((parent for parent in source.parents if parent in packages), None)
        if folder is None:
            continue
        package, manifest = packages[folder]
        relative = source.relative_to(folder)
        parts = relative.parts
        stem = relative.stem
        target, modules = "lib", ()
        if parts[0] == "tests":
            root = folder / "tests" / parts[1] / "main.rs"
            if len(parts) > 2 and root.as_posix() in tree.sources:
                target = "integration"
                modules = (*parts[2:-1], stem) if stem not in ("mod", "main") else parts[2:-1]
                if modules and not re.search(
                        r"\bmod\s+" + re.escape(modules[0]) + r"\s*[;{]", rust_code(tree.sources[root.as_posix()])):
                    target = "unlinked-test-module"
            else:
                target = "integration" if len(parts) == 2 else "unlinked-test-module"
                modules = (*parts[1:-1], stem) if stem not in ("mod", "main") else parts[1:-1]
        elif parts[:2] == ("src", "bin"):
            tail = parts[2:]
            target = "bin/" + (stem if len(tail) == 1 else tail[0])
            modules = (*tail[1:-1], stem) if len(tail) > 1 and stem not in ("main", "mod") else tail[1:-1]
        elif parts[0] == "src":
            modules = (*parts[1:-1], stem) if stem not in ("lib", "mod", "main") else parts[1:-1]
        else:
            target, modules = "other", (*parts[:-1], stem)
        for kind in ("test", "bin"):
            for declared in manifest.get(kind, ()):
                if declared.get("path") == relative.as_posix():
                    target = "integration" if kind == "test" else "bin/" + declared["name"]
                    modules = (declared["name"],) if kind == "test" else ()
        text = tree.sources[path]
        code = rust_code(text)
        ends = brace_pairs(code)
        inline = [(m[1], m.end() - 1, ends[m.end() - 1])
                  for m in re.finditer(r"\bmod\s+(\w+)\s*\{", code)]
        for match in re.finditer(r"\bfn\s+([a-zA-Z_]\w*)\s*\(([^{}]*?)\)[^{};]*\{", code):
            start = match.start()
            body = match.end() - 1
            first = code.count("\n", 0, start) + 1
            attrs = re.search(r"((?:^\s*#\[[^\n]+\]\s*\n)+)[^\n]*\Z", code[:start], re.M)
            namespace = (*modules, *(name for name, left, right in inline if left < start < right))
            definitions[match[1]].append(RustDefinition(
                package, path, target, namespace, first, start, ends[body],
                text[match.start(2):match.end(2)],
                tuple(line for line in text[attrs.start(1):attrs.end(1)].splitlines() if line.strip())
                if attrs else (),
            ))
    return definitions


def test_candidates(definitions, reference):
    namespace, separator, suffix = reference.partition(" ")
    package, qualifier, target = namespace.partition("::")
    if not (separator and package and suffix):
        return [], []
    *modules, symbol = suffix.split("::")
    candidates = [entry for entry in definitions.get(symbol, ()) if entry.package == package]
    if qualifier and (target == "integration" or target.startswith("bin/")):
        exact = [entry for entry in candidates if entry.target == target]
    elif qualifier:
        exact = [entry for entry in candidates if target == "::".join(entry.modules)
                 or (entry.target == "integration" and entry.modules[:1] == (target,))]
    else:
        exact = candidates
    if modules:
        exact = [entry for entry in exact if entry.modules == tuple(modules)]
    return exact, candidates


def resolve_test(tree, definitions, reference):
    if " " not in reference:
        return tree.locate(reference, "unmapped test reference")
    exact, candidates = test_candidates(definitions, reference)
    if len(exact) == 1:
        entry = exact[0]
        return f"{reference} → {entry.path}:{entry.first} [definition]"
    matches = ", ".join(f"{entry.path}:{entry.first}" for entry in (exact or candidates))
    status = "ambiguous" if exact else "unmapped module or target"
    return f"{reference} [{status}: {matches}]" if matches else f"{reference} [absent or unmapped test]"


def pinned_capabilities(tree, rows):
    manifest = tree.toml(AUDIT + "traceability.toml")
    includes = manifest["include"]
    require(len(includes) == len(set(includes)), "include.duplicate: testdata/audit/traceability.toml")
    require(manifest["schema"] == 1
            and all(re.fullmatch(r"traceability/[\w-]+\.toml", item) for item in includes),
            "malformed traceability includes")
    tree.load(AUDIT + path for path in includes)
    expected, items = {}, {}
    for path in includes:
        ledger = tree.toml(AUDIT + path)
        raw = tree.sources[AUDIT + path]
        starts = [raw.count("\n", 0, m.start()) + 1 for m in re.finditer(r"^\[\[row\]\]\s*$", raw, re.M)]
        require(ledger["schema"] == 1, f"{path}: unsupported traceability schema")
        for line, item in zip(starts, ledger["row"], strict=True):
            identifier = item["id"]
            require((identifier,) not in expected, f"duplicate pinned capability {identifier}")
            targets, tests = item["rust_targets"], item["test_evidence"]
            expected[(identifier,)] = (identifier, item["disposition"], item.get("exclusion_reason", ""),
                                       path, inventory.route(identifier, " ".join(targets)), str(len(targets)),
                                       str(len(tests)))
            items[identifier] = (f"{AUDIT}{path}:{line}", item)
    frozen = tree.toml(AUDIT + "frozen-inventory.toml")
    require(frozen["schema"] == 1, "unsupported frozen inventory schema")
    for field in ("ids", "surface_cli"):
        ids = frozen[field]
        require(len(ids) == len(set(ids)) and set(ids) <= items.keys(), f"invalid frozen {field}")
        if field == "surface_cli":
            require(all(i.startswith("cli:") for i in ids), "non-CLI frozen surface entry")
    compare_rows("capabilities", rows, expected)
    dispositions = Counter(item["disposition"] for _, item in items.values())
    require(dispositions == dict(ported=843, replaced=392, excluded=455, remediated=2), "capabilities.dispositions")
    cli = Counter(item["disposition"] for key, (_, item) in items.items() if key.startswith("cli:"))
    require(cli == dict(ported=234, replaced=10, excluded=57), "capabilities.cli")
    require((len(frozen["ids"]), len(frozen["surface_cli"])) == (1375, 292), "capabilities.frozen")
    return items, frozen


def pinned_differences(tree, rows):
    contract = tree.toml(CONTRACT)
    raw = tree.sources[CONTRACT]
    expected, refs = {}, {}
    for group in ("missing_catalog_paths", "uncatalogued_live_leaves"):
        block = re.search(r"^" + group + r" = \[\n(.*?)^\]", raw, re.M | re.S)
        require(block, f"{CONTRACT}: missing array source span: {group}")
        lines = {}
        for match in re.finditer(r'^\s*("(?:\\.|[^"\\])*")\s*,[ \t]*$', block[1], re.M):
            command = tomllib.loads("value = " + match[1])["value"]
            require(command not in lines, f"{CONTRACT}: duplicate {command}")
            lines[command] = raw.count("\n", 0, block.start(1) + match.start(1)) + 1
        require(set(lines) == set(contract[group]), f"{CONTRACT}: incomplete source spans: {group}")
        for command in contract[group]:
            key = (group, command)
            expected[key] = (*key, inventory.route(command))
            refs[key] = f"{CONTRACT}:{lines[command]}"
    compare_rows("cli-differences", rows, expected)
    return refs


def plans(sources, ledgers, tree, references):
    capabilities = ledgers["capabilities"]
    owners = {}
    for name, index in (("replacements", 1), ("deferred", 0)):
        plan = sources.read(f"docs/migration/{name}.md")
        scenarios = {}
        for line, value in enumerate(plan.splitlines(), 1):
            match = re.fullmatch(r"\| ([a-z]+) \| ([^|]+) \| ([^|]+) \|", value)
            if match:
                gate, prerequisite, scenario = match.groups()
                require(gate not in scenarios, f"{name}.md: duplicate gate {gate}")
                scenarios[gate] = (sources.span(f"docs/migration/{name}.md", line, line), prerequisite, scenario)
        for (identifier,), row in ledgers[name].items():
            gate = row.values[index]
            require(gate in scenarios and identifier not in owners, f"{name}: invalid assignment {row.key}")
            owners[identifier] = (name, gate, scenarios[gate])
    excluded = {key[0]: row.values[2] for key, row in capabilities.items() if row.values[1] == "excluded"}
    require(len(excluded) == 455 and excluded.keys() == owners.keys(), "incomplete exclusion partition")
    for identifier, reason in excluded.items():
        require(owners[identifier][0] == ("deferred" if reason == "deferred_phase8" else "replacements"),
                f"{identifier}: wrong exclusion owner")
    service = ledgers["service"]
    paths = [f"impl-plans/active/{stem}.md" for stem in inventory.SERVICE]
    require_p6(tree, paths, references)
    compare_rows("service", service, {(path, line): (path, str(line), gate)
                                      for path, line, gate in inventory.service_checks(tree.sources)})
    return owners


def require_p6(tree, paths, references):
    tree.load(paths)
    for path in paths:
        require((path,) in references and digest(tree.sources[path]) == references[(path,)].values[-1],
                f"{PIN}:{path}: pinned P6 plan hash mismatch")


class Sources:
    def __init__(self, overrides=None):
        self.overrides = overrides or {}
        self.inputs = {}

    def read(self, path):
        if path not in self.inputs:
            content = self.overrides.get(path)
            if content is None:
                source = ROOT / path
                require(source.resolve(strict=True).is_relative_to(ROOT) and source.is_file(),
                        f"{path}: expected a regular in-checkout source")
                content = source.read_bytes().decode("utf-8")
            self.inputs[path] = content
        return self.inputs[path]

    def span(self, path, first, last):
        lines = self.read(path).splitlines(keepends=True)
        require(0 < first <= last <= len(lines), f"{path}: invalid span {first}–{last}")
        return f"{path}:{first}–{last} #{digest(''.join(lines[first - 1:last]))[:16]}"


@dataclass(frozen=True)
class Token:
    value: str
    line: int
    end_line: int


ODIN_TOKEN = re.compile(
    r'\s+|//[^\n]*|/\*|"(?:\\.|[^"\\])*"|`[^`]*`|\'(?:\\.|[^\'\\])*\''
    r'|[A-Za-z_]\w*|\d+|::|:=|==|!=|>=|<=|&&|\|\||[^\s]'
)
PAIRS = {"(": ")", "[": "]", "{": "}"}
IDENTIFIER = re.compile(r"[A-Za-z_]\w*")


def lex(text):
    tokens = []
    line = 1
    pos = 0
    while pos < len(text):
        match = ODIN_TOKEN.match(text, pos)
        require(match, f"unsupported token on line {line}")
        value = match[0]
        end = match.end()
        if value == "/*":
            depth = 1
            for marker in re.finditer(r"/\*|\*/", text[end:]):
                depth += 1 if marker[0] == "/*" else -1
                if not depth:
                    end += marker.end()
                    break
            require(not depth, f"unterminated comment on line {line}")
        end_line = line + text.count("\n", pos, end)
        if not (value.isspace() or value.startswith(("//", "/*"))):
            require(value not in ('"', "'", "`"), f"unterminated string on line {line}")
            tokens.append(Token(value, line, end_line))
        line, pos = end_line, end
    return tokens


def values(tokens):
    return [token.value for token in tokens]


def balanced(tokens):
    openings, result = [], {}
    for index, value in enumerate(values(tokens)):
        if value in PAIRS:
            openings.append(index)
        elif value in PAIRS.values():
            require(openings and PAIRS[tokens[openings[-1]].value] == value,
                    f"unbalanced scope on line {tokens[index].line}")
            result[openings.pop()] = index
    require(not openings, "unclosed scope")
    return result


def split(tokens, separator):
    scopes = balanced(tokens)
    start = index = 0
    while index < len(tokens):
        if tokens[index].value == separator:
            yield tokens[start:index]
            start = index + 1
        index = scopes.get(index, index) + 1
    if start < len(tokens):
        yield tokens[start:]


def find(tokens, pattern):
    words = values(tokens)
    return [i for i in range(len(words) - len(pattern) + 1) if words[i:i + len(pattern)] == pattern]


def scope_after(tokens, signature):
    hits = find(tokens, signature)
    require(len(hits) == 1, f"unknown or duplicate declaration: {' '.join(signature)}")
    scopes = balanced(tokens)
    i = hits[0] + len(signature)
    while i < len(tokens):
        if tokens[i].value == "{":
            return tokens[i + 1:scopes[i]]
        i = scopes.get(i, i) + 1
    raise ValueError(f"missing declaration body: {' '.join(signature)}")


def token_ref(sources, path, tokens):
    return sources.span(path, tokens[0].line, tokens[-1].end_line)


def check_procedure(sources, path, tokens, name, first, last, sha, contract):
    body = scope_after(tokens, [name, "::", "proc"])
    require(body and token_ref(sources, path, body) == f"{path}:{first}–{last} #{sha}",
            f"{contract}: {name} changed in {path}")


def string_value(token):
    if token.startswith("`"):
        return token[1:-1]
    return json.loads(token)


def fields(tokens):
    result = {}
    for field in split(tokens, ","):
        require(len(field) >= 3 and field[1].value == "=" and field[0].value not in result,
                f"unrecognized or duplicate entry field: {values(field)}")
        result[field[0].value] = field[2:]
    return result


@dataclass
class Entry:
    symbol: str
    identifier: str
    group: str
    syntax: str
    refs: list


# The append contract is independent of the production table and JOIN_ROWS.
CLIENT_TUPLE = "--endpoint U --instance I --generation G --ref R --run-id N"
CLIENT_PROFILE = "noko serve client"
REGISTRY_SUFFIX = (
    ("Service_Key_List", "noko.service.key.list", "noko service key list --keys DIR",
     ("Reads_Store", "Writes_Store"), "Store_Write", 1363, 1369, "eb9bc3bd0003ce53"),
    ("Serve_Client_Enroll", "noko.serve.client.enroll",
     f"{CLIENT_PROFILE} enroll --profile-dir P {CLIENT_TUPLE} --pid PID --auth-origin A --auth-pid APID --user USER",
     ("Reads_Profile", "Writes_Profile", "Network"), "Profile_Write", 1370, 1377, "e377927c4c804f6e"),
    ("Serve_Client_Save", "noko.serve.client.save", f"{CLIENT_PROFILE} save --profile-dir P NAME {CLIENT_TUPLE}",
     ("Reads_Profile", "Writes_Profile"), "Profile_Write", 1378, 1385, "8de45433f12288a2"),
    ("Serve_Client_List", "noko.serve.client.list", f"{CLIENT_PROFILE} list --profile-dir P",
     ("Reads_Profile",), "None", 1386, 1393, "37fc7f7d5d4f1a58"),
    ("Serve_Client_Show", "noko.serve.client.show", f"{CLIENT_PROFILE} show --profile-dir P NAME",
     ("Reads_Profile",), "None", 1394, 1401, "843888d331a5c708"),
    ("Serve_Client_Use", "noko.serve.client.use", f"{CLIENT_PROFILE} use --profile-dir P NAME",
     ("Reads_Profile", "Writes_Profile"), "Profile_Write", 1402, 1409, "db76f451eeb9457c"),
    ("Serve_Client_Remove", "noko.serve.client.remove", f"{CLIENT_PROFILE} remove --profile-dir P NAME",
     ("Reads_Profile", "Writes_Profile"), "Profile_Write", 1410, 1417, "19aecc6d2e24f2a0"),
    ("Serve_Client_Status", "noko.serve.client.status",
     f"{CLIENT_PROFILE} status --profile-dir P ({CLIENT_TUPLE} | --remote NAME | --selected)",
     ("Reads_Profile", "Network"), "Loopback", 1418, 1425, "213f0bbffc6b2fe6"),
)


# Each connector entry shares one Operation. Its ordinal is Entry.index.
# Keep this list independent of both production descriptors and the CLI join.
GOOGLE_SUFFIX = (
    ("projects.list", "Reader", "Read"), ("projects.get", "Reader", "Read"),
    ("services.list", "Reader", "Read"), ("services.get", "Reader", "Read"),
    ("keys.list", "Reader", "Read"), ("keys.get", "Reader", "Read"),
    ("iam.test", "Reader", "Read"), ("quotas.list", "Reader", "Read"),
    ("overrides.list", "Reader", "Read"), ("services.enable", "Writer", "Write"),
    ("overrides.create", "Writer", "Write"), ("overrides.update", "Writer", "Write"),
    ("overrides.delete", "Deleter", "Delete"), ("keys.create", "Writer", "Write"),
    ("keys.restrict", "Writer", "Write"), ("projects.delete", "Deleter", "Delete"),
    ("projects.restore", "Deleter", "Write"), ("keys.delete", "Deleter", "Delete"),
    ("keys.restore", "Deleter", "Write"), ("billing.get", "Admin", "Read"),
    ("billing.link", "Admin", "Write"), ("billing.unlink", "Admin", "Write"),
)


def google_projection(sources, join):
    """Join the typed descriptor, presentation and independent entry-point contract."""
    spec, display, routes = (lex(sources.read(path)) for path in (GOOGLE_SPEC, GOOGLE_DISPLAY, CONNECTOR_ROUTES))
    for path, tokens, name, first, last, sha in (
        (GOOGLE_SPEC, spec, "at", 85, 86, "9311d34ca7ce1d20"),
        (GOOGLE_DISPLAY, display, "google_service_at", 165, 208, "badaa14a80750546"),
        (GOOGLE_DISPLAY, display, "google_service_auth", 123, 130, "5d6430039928d7d2"),
        (GOOGLE_DISPLAY, display, "google_service_argv_matches", 137, 148, "8208958da10686fc"),
        (CONNECTOR_ROUTES, routes, "connector_count", 7, 7, "e425b6257303a4ec"),
        (CONNECTOR_ROUTES, routes, "connector_at", 12, 15, "0bfa8e23a20afca9"),
    ):
        check_procedure(sources, path, tokens, name, first, last, sha, "registry.connector")
    mutation = " (--plan | --apply ID --confirm DIGEST)"
    for source, contract in (
        (spec, 'FAMILY :: "google-service"'),
        (spec, 'PROJECTION_PREFIX :: "noko.connector." + FAMILY + "."'),
        (spec, 'COUNT :: len(rows) - 1'),
        (display, 'GOOGLE_SERVICE_COUNT :: spec.COUNT'),
        (display, 'GOOGLE_SERVICE_COMMAND :: "noko connector " + spec.FAMILY + " "'),
        (display, f'GOOGLE_SERVICE_MUTATION :: {json.dumps(mutation)}'),
    ):
        require(len(find(source, values(lex(contract)))) == 1, f"registry.connector: {contract}")

    def rows(source, signature):
        return list(split(scope_after(source, values(lex(signature))), ","))

    ids = rows(spec, "ID :: enum u8")
    descriptors = rows(spec, "rows := [ID]Descriptor")
    presentation = rows(display, "google_service_display := #partial [spec.ID]Google_Service_Display")
    check = scope_after(join, ["production_join_google_service_catalog_matches_registered_operations", "::", "proc"])
    expected = rows(check, "expected := [22]Expected")
    require(len(ids) == len(descriptors) == 23 and len(presentation) == len(expected) == len(GOOGLE_SUFFIX) == 22
            and values(ids[0]) == ["Invalid"] and values(descriptors[0]) == [".", "Invalid", "=", "{", "}"],
            "registry.connector: expected 22 distinct Google Service ordinals")
    entries = []
    for i, (suffix, role, effect) in enumerate(GOOGLE_SUFFIX):
        symbol, = values(ids[i + 1])
        row, text = descriptors[i + 1], presentation[i]
        name = json.dumps(suffix)
        problem = f"registry.connector: ordinal {159 + i} {suffix}"
        require(values(row[:4]) == values(text[:4]) == [".", symbol, "=", "{"]
                and symbol.lower() == suffix.replace(".", "_"), problem)
        fields = [values(field) for field in split(row[4:-1], ",")]
        require(len(fields) == 12 and fields[:6] == [
            ["VERSION"], [".", symbol], [name], ["PROJECTION_PREFIX", "+", name], [name], [".", role]
        ] and fields[10] == ["false" if effect == "Read" else "true"]
                and values(expected[i]) == ["{", name, ",", ".", effect, "}"], problem)
        syntax, example = (values(field) for field in split(text[4:-1], ","))
        tail = ["+", "GOOGLE_SERVICE_MUTATION"] if effect != "Read" else []
        require(syntax[:2] == example[:2] == ["GOOGLE_SERVICE_COMMAND", "+"] and syntax[3:] == tail
                and len(example) == 3, problem)
        argv = string_value(syntax[2])
        sample = string_value(example[2])
        account = {"Reader": "cloud-read", "Writer": "cloud-write", "Deleter": "cloud-delete", "Admin": "cloud-admin"}[role]
        require((argv + " ").startswith(f"{suffix} --account NAME --grant {suffix} ")
                and (sample + " ").startswith(f"{suffix} --account {account} --grant {suffix} ")
                and sample.endswith(" --plan") == bool(tail), problem)
        refs = [token_ref(sources, GOOGLE_SPEC, row), token_ref(sources, GOOGLE_DISPLAY, text)]
        entries.append(Entry("Connector", "noko.connector.google-service." + suffix, "Connector",
                             "noko connector google-service " + argv + (mutation if tail else ""), refs))
    return entries


def registry(sources):
    path_tokens = {path: lex(sources.read(path)) for path in (
        OPERATOR, CATALOG, CLI_SPEC, "odin/operator/window.odin", "odin/operator/tree.odin",
        "odin/operator/deliverable.odin", "odin/operator/handover.odin")}
    operator = path_tokens[OPERATOR]
    enum = []
    for member in split(scope_after(operator, ["Operation", "::", "enum", "u8"]), ","):
        require(len(member) == 1 and IDENTIFIER.fullmatch(member[0].value),
                f"unknown operator enum construct {values(member)}")
        enum.append(member[0].value)
    require(len(enum) == len(set(enum)), "duplicate operator enum value")
    constants, named = {}, {}
    for path, tokens in path_tokens.items():
        words = values(tokens)
        scopes = balanced(tokens)
        prefix = "clispec." if path == CLI_SPEC else ""
        if path == CATALOG:
            prefix = "catalog."
        for i in range(len(tokens) - 3):
            if words[i + 1] != "::" or not IDENTIFIER.fullmatch(words[i]):
                continue
            name = prefix + words[i]
            if words[i + 2:i + 4] == ["Entry", "{"]:
                require(name not in named, f"duplicate named entry {name}")
                named[name] = (path, tokens[i:scopes[i + 3] + 1], fields(tokens[i + 4:scopes[i + 3]]))
            if words[i + 2].startswith(('"', '`')) and re.fullmatch(r"[A-Z][A-Z_0-9]*", words[i]):
                end = i + 3
                while end < len(tokens) and words[end] == "+":
                    end += 2
                require(name not in constants, f"duplicate string constant {name}")
                constants[name] = (path, tokens[i + 2:end])

    def evaluate(tokens, refs, prefix="", stack=()):
        text = []
        for part in split(tokens, "+"):
            word = "".join(values(part))
            if len(part) == 1 and word.startswith(('"', '`')):
                text.append(string_value(word))
            else:
                name = word if "." in word else prefix + word
                require(name in constants and name not in stack, f"unresolved string expression: {word}")
                path, expr = constants[name]
                refs.append(token_ref(sources, path, expr))
                text.append(evaluate(expr, refs, name.rpartition(".")[0] + "." if "." in name else "",
                                     (*stack, name)))
        return "".join(text)

    entries, descriptors_by_key, named_keys = {}, {}, set()
    table = scope_after(operator, ["TABLE", ":=", "#", "partial", "[", "Operation", "]", "Entry"])
    for row in split(table, ","):
        require(len(row) >= 4 and row[0].value == "." and row[2].value == "=",
                f"unknown operator table construct {values(row[:8])}")
        name = row[1].value
        require(name in enum and name not in entries, f"invalid or duplicate operator table key {name}")
        refs = [token_ref(sources, OPERATOR, row)]
        if row[3].value == "{":
            require(balanced(row).get(3) == len(row) - 1, f"{name}: invalid inline entry")
            data = fields(row[4:-1])
        else:
            require(len(row) == 4 and row[3].value in named, f"{name}: unresolved named entry")
            path, span, data = named[row[3].value]
            refs.append(token_ref(sources, path, span))
            named_keys.add(name)
        require(values(data["op"]) == [".", name], f"{name}: mismatched entry op")
        identifier = evaluate(data["id"], refs)
        syntax = evaluate(data["syntax"], refs)
        group = values(data["group"])
        require(len(group) == 2 and group[0] == ".", f"registry.group: {name}")
        entries[name] = Entry(name, identifier, group[1], syntax, refs)
        descriptors_by_key[name] = data

    count = len(entries)
    at = scope_after(operator, ["at", "::", "proc"])
    projection = lex('if op >= .Document_Detect && op <= .Document_Convert { e, ok = project(op, index - int(Operation.Document_Detect)) }')
    require(find(at, values(projection)) and find(at, ["e", ",", "ok", "=", "with_catalog", "(", "with_window", "(", "TABLE"]),
            "registry.projection: unrecognized operator projection or syntax overlay")
    require(not any(symbol in entries for symbol in ("Document_Detect", "Document_Convert")),
            "connector projection shadows a table row")
    symbols = ["Document_Detect", "Document_Convert"]
    connector = path_tokens[CATALOG]
    descriptors = list(split(scope_after(connector, ["TABLE", ":=", "[", "?", "]", "Descriptor"]), ","))
    require(len(descriptors) == 2, "incomplete connector projection")
    require(enum[67:71] == ["Search", *symbols, "Serve_Runtime"], "registry.projection: ordinal boundary")
    require(count == 157 and len(enum) == 160 and enum[-1] == "Connector",
            "registry.population: expected 157 table rows, 2 documents and a shared Connector kind")
    enum = enum[:-1]  # Only the original 159 entries have a one-to-one enum mapping.
    projector = scope_after(operator, ["project_descriptor", "::", "proc"])
    for clause in (
        ["effects", "!=", "{", ".", "Reads_Local", "}"],
        ["d", ".", "scopes", "!=", "{", ".", "Read_Private_Directory", "}"],
        ["group", "=", ".", "Document"], ["grant", "=", ".", "Read_Directory"],
    ):
        require(find(projector, clause), f"registry.projection: {' '.join(clause)}")
    require(find(scope_after(operator, ["project", "::", "proc"]), ["catalog", ".", "at", "(", "position", ")"])
            and find(scope_after(connector, ["at", "::", "proc"]), ["TABLE", "[", "index", "]"]),
            "connector projection changed its ordinal lookup")
    for symbol, row in zip(symbols, descriptors, strict=True):
        require(row[0].value == "{" and balanced(row).get(0) == len(row) - 1, "unknown connector entry")
        data = fields(row[1:-1])
        require(values(data["op"]) == [".", symbol.removeprefix("Document_")],
                f"connector projection changed ordinal for {symbol}")
        require(values(data["effect"]) == ["{", ".", "Reads_Local", "}"]
                and values(data["scopes"]) == ["{", ".", "Read_Private_Directory", "}"],
                f"registry.projection: {symbol}")
        refs = [token_ref(sources, OPERATOR, at), token_ref(sources, CATALOG, row)]
        entries[symbol] = Entry(symbol, evaluate(data["id"], refs, "catalog."), "Document",
                                evaluate(data["syntax"], refs, "catalog."), refs)
    for path, name, first, last, sha in (
        (OPERATOR, "at", 1436, 1451, "5a0c88d759d1d324"),
        (OPERATOR, "count", 1430, 1430, "384093ef9a8a1954"),
        (OPERATOR, "project", 1467, 1471, "1ec49dff8f9446bc"),
        (OPERATOR, "project_descriptor", 1477, 1503, "9db1d70871a4f7a1"),
        (CATALOG, "at", 116, 117, "0f0e4dd04971e7fb"),
    ):
        check_procedure(sources, path, path_tokens[path], name, first, last, sha, "registry.projection")

    for path, name in (("odin/operator/window.odin", "with_window"), (OPERATOR, "with_catalog")):
        body = scope_after(path_tokens[path], [name, "::", "proc"])
        for i in find(body, ["r", ".", "syntax", "="]):
            preceding = body[:i]
            selectors = find(preceding, ["case", "."] if name == "with_window" else ["if", "e", ".", "op", "==", "."])
            require(selectors, f"{name}: syntax lacks a known operation selector")
            symbol = preceding[selectors[-1] + (2 if name == "with_window" else 6)].value
            expression = [part for part in body[i + 4:] if part.line == body[i].line]
            require(symbol in entries and expression, f"{name}: unknown syntax overlay")
            entry = entries[symbol]
            previous = entry.syntax
            entry.refs.append(token_ref(sources, path, body[i:i + 4] + expression))
            entry.syntax = evaluate(expression, entry.refs)
            require(entry.syntax.startswith(previous), f"{name}: overlay dropped earlier syntax")

    require(set(enum) == entries.keys(), f"incomplete operator registry: {sorted(set(enum) - entries.keys())}")
    ordered = [entries[name] for name in enum]
    duplicates = sorted(key for key, count in Counter(e.identifier for e in ordered).items() if count > 1)
    require(not duplicates, f"registry.duplicate: duplicate operator ID {duplicates}")
    prefix = [(i, e.symbol, e.identifier, e.group, e.syntax) for i, e in enumerate(ordered[:151])]
    require(digest(encode(prefix)) == "5a7051db1094e10fe9b1b3ebcdedb9bac98a8cdaad8d243ee40ab32dde3f94dc",
            "registry.prefix: historical ordinal relation changed")
    require(named_keys == set(enum[83:91] + enum[139:148]),
            "registry.population: expected 140 inline rows and 17 named rows at reviewed ordinals")
    for i, (symbol, identifier, syntax, effects, grant, first, last, sha) in enumerate(REGISTRY_SUFFIX, 151):
        entry = ordered[i]
        require(entry.symbol == symbol, f"registry.suffix: expected {symbol} at ordinal {i}")
        data = descriptors_by_key[symbol]
        effect = values(data.get("effect", ()))
        expected_effect = values(lex("{" + ", ".join("." + name for name in effects) + "}"))
        require((entry.identifier, entry.group, entry.syntax) == (identifier, "Managed", syntax)
                and effect == expected_effect
                and values(data.get("grant", ())) == [".", grant]
                and values(data.get("result", ())) == [".", "Json"]
                and command_prefixes(entry.syntax) == (identifier.replace(".", " "),)
                and entry.refs[0] == f"{OPERATOR}:{first}–{last} #{sha}",
                f"registry.suffix: {symbol} descriptor changed")
    join_path = "odin/cmd/noko/production_registry_join_test.odin"
    join = lex(sources.read(join_path))
    first, = find(join, ["JOIN_FIRST", "::"])
    first = int(join[first + 2].value)
    join_rows = list(split(scope_after(join, ["JOIN_ROWS", ":=", "[", "?", "]", "Join_Row"]), ","))
    require(first == 119 and len(join_rows) == 40,
            "registry join test requires JOIN_FIRST 119 and 40 rows")
    for i, row in enumerate(join_rows, first):
        require(values(row) == ["{", json.dumps(ordered[i].identifier), ",", ".", ordered[i].group, "}"],
                f"registry join test disagrees at ordinal {i}")
    require(first + len(join_rows) == len(ordered), "registry join test omits an added ordinal")
    ordered.extend(google_projection(sources, join))
    require(len(ordered) == len({entry.identifier for entry in ordered}) == 181,
            "registry.connector: duplicate or missing discovery ID")
    return ordered, count


@dataclass
class Route:
    line: int
    predicates: tuple
    exit: str
    ref: str
    paths: tuple


def route_paths(predicates):
    """Extract literal argv prefixes; any remaining predicate stays on the route."""
    literals = defaultdict(set)
    for predicate in predicates:
        # Terms in nested alternatives may be correlated. Keep them as candidates.
        for index, literal in re.findall(r'\bargs \[ ([1-9][0-9]*) \] == ("(?:\\.|[^"\\])*")', predicate):
            literals[int(index)].add(string_value(literal))
    paths = ["noko"]
    position = 1
    while position in literals:
        paths = [f"{path} {part}" for path in paths for part in sorted(literals[position])]
        require(len(paths) <= 128, "unbounded argv alternatives")
        position += 1
    return tuple(paths if position > 1 else ())


def dispatch(sources):
    tokens = scope_after(lex(sources.read(MAIN)), ["main", "::", "proc"])
    words = values(tokens)
    scopes = balanced(tokens)
    headers = {}
    cases = {}
    routes = []
    for i, word in enumerate(words):
        if word in ("if", "when", "switch", "for"):
            end = i + 1
            while end < len(tokens) and words[end] not in ("{", "}"):
                end = scopes.get(end, end) + 1
            require(end < len(tokens) and words[end] == "{", f"{MAIN}:{tokens[i].line}: unknown dispatch scope")
            headers[end] = (i, " ".join(words[i:end]))
    active = []
    for i, word in enumerate(words):
        if active and scopes[active[-1]] == i:
            active.pop()
        if word == "{":
            active.append(i)
        if word == "case" and active and active[-1] in headers:
            start = active[-1]
            end = words.index(":", i + 1)
            cases[start] = (i, " ".join(words[i:end + 1]))
        if words[i:i + 4] != ["os", ".", "exit", "("]:
            continue
        end = scopes[i + 3]
        predicates = []
        for start in active:
            if start in headers:
                predicates.append(headers[start])
            if start in cases:
                predicates.append(cases[start])
        expression = " ".join(words[i + 4:end])
        ref = token_ref(sources, MAIN, tokens[predicates[0][0] if predicates else i:end + 1])
        conditions = tuple(condition for _, condition in predicates)
        routes.append(Route(tokens[i].line, conditions, expression, ref, route_paths(conditions)))
    require(routes and not routes[-1].predicates and routes[-1].exit == "aicli . process_main ( args )",
            "unknown main dispatch fallback")
    require(all(route.predicates for route in routes[:-1]), "unexpected unguarded exit before fallback")
    return routes


def check_appended_dispatch(sources, routes):
    for root, order, handler in (
        ("serve", 37, "webcli . process_main"),
        ("worker", 51, "workerhost . process_main"),
        ("service", 141, "service_main"),
    ):
        spelling = f"noko {root}"
        matches = [i for i, route in enumerate(routes, 1) if spelling in route.paths]
        require(matches == [order], f"registry.dispatch: {root} root order or uniqueness changed")
        route = routes[order - 1]
        require(route.predicates == (f'if len ( args ) >= 2 && args [ 1 ] == "{root}"',)
                and route.exit == f"{handler} ( args [ 2 : ] )",
                f"registry.dispatch: {root} root predicate, order or exit changed")

    # The private supervisor must precede public dispatch. The S3 listener
    # must win over the existing S3 command without shadowing it.
    desktop = [i for i, route in enumerate(routes, 1) if "noko __desktop-job" in route.paths]
    require(desktop == [3] and routes[2].predicates == (
        "when ODIN_OS == . Darwin", 'if len ( args ) >= 2 && args [ 1 ] == "__desktop-job"')
        and routes[2].exit == "desktop_job_main ( args [ 2 : ] )",
        "registry.dispatch: private desktop job selection or exit changed")
    supervisors = [i for i, route in enumerate(routes, 1)
                   if "SERVICE_CHILD_SUPERVISOR" in " ".join(route.predicates)]
    require(supervisors == [4] and routes[3].paths == () and routes[3].predicates == (
        "when ODIN_OS == . Darwin", "if len ( args ) >= 2 && args [ 1 ] == SERVICE_CHILD_SUPERVISOR")
        and routes[3].exit == "service_child_owner ( args [ 2 : ] )",
        "registry.dispatch: service child supervisor selection or exit changed")
    for suffix, order, size, target in (
        (" serve", 127, 4, "storage_s3_serve_main"),
        ("", 128, 3, "storage_s3_main"),
    ):
        spelling = f"noko storage s3{suffix}"
        matches = [i for i, route in enumerate(routes, 1) if spelling in route.paths]
        predicate = f'if len ( args ) >= {size} && args [ 1 ] == "storage" && args [ 2 ] == "s3"'
        if suffix:
            predicate += ' && args [ 3 ] == "serve"'
        require(matches == [order] and routes[order - 1].predicates == (predicate,) and
                routes[order - 1].exit == f"{target} ( args [ {size} : ] )",
                f"registry.dispatch: {spelling} selection or exit changed")

    # These spans cover complete scoped paths from verb selection through
    # execution. They do not count as historical runtime evidence.
    for path, procedures in (
        ("odin/cmd/noko/service_main.odin", (("service_main", 13, 91, "1f239d68c4cd9f0c"),)),
        ("odin/cmd/noko/service_child_darwin.odin", (("service_child_owner", 27, 36, "2772e3c79a24eec7"),)),
        ("odin/cmd/noko/storage_s3_serve_darwin.odin", (("storage_s3_serve_main", 21, 43, "8ea30e42388964e3"),)),
        ("odin/cmd/noko/service_key_darwin.odin", (
            ("service_key_parse", 129, 155, "4ae948f6da6b0928"),
            ("service_key_main", 223, 269, "6e574b11c73a69ba"),
        )),
        ("odin/cmd/noko/service_key_inventory_darwin.odin", (
            ("key_list_buffer", 72, 90, "1aea906c819df347"),
            ("key_list", 94, 98, "1451c24248e26351"),
        )),
        ("odin/webcli/client_darwin.odin", (("client_main", 41, 78, "5cb813a78f84a608"),)),
        ("odin/serviceclient/selection.odin", (("parse", 150, 189, "e4d9d489fac0214e"),)),
        ("odin/serviceclient/client_darwin.odin", (
            ("read_status", 153, 209, "fc5636fd3195bda7"),
            ("manage", 333, 392, "8953616a68a6fb81"),
            ("execute", 396, 411, "1887266362be3de6"),
            ("publish_status", 510, 535, "c5de77d6d4f8e838"),
        )),
        ("odin/workerhost/lease_cli_darwin.odin", (
            ("lease_selected", 53, 58, "24f1b367e912b4e5"),
            ("lease_command", 436, 451, "6c3bcda346c6a6eb"),
            ("classify_command", 456, 457, "2181f6f7e77203cb"),
            ("resume_command", 462, 463, "97e4350a73cae7fb"),
            ("cancel_command", 468, 469, "468644d772019f95"),
            ("inspect_command", 474, 475, "031086d9140c0a30"),
        )),
    ):
        tokens = lex(sources.read(path))
        for name, first, last, sha in procedures:
            check_procedure(sources, path, tokens, name, first, last, sha, "registry.dispatch")


PROCEDURE = re.compile(r"(?m)^([a-zA-Z_]\w*)\s*::\s*proc\b")
IMPORT = re.compile(r'(?m)^import(?:[ \t]+([a-zA-Z_]\w*))?[ \t]+"([^"]+)"')
CALL = re.compile(r"(?:(\w+) \. )?\b([a-zA-Z_]\w*) \(")
CMD_PACKAGE = "odin/cmd/noko"


class Selectors:
    """Bounded source candidates reached from actual main selectors or handlers."""

    def __init__(self, sources):
        self.sources = sources

    @lru_cache(maxsize=None)
    def definitions(self, package):
        definitions = defaultdict(list)
        folder = ROOT / package
        for source in sorted(folder.glob("*.odin")):
            if source.stem.endswith(("_test", "_replay")):
                continue
            path = source.relative_to(ROOT).as_posix()
            text = self.sources.read(path)
            for match in PROCEDURE.finditer(text):
                definitions[match[1]].append(path)
        return definitions

    @lru_cache(maxsize=None)
    def imports(self, path):
        result = {}
        for alias, target in IMPORT.findall(self.sources.read(path)):
            if ":" in target:
                continue
            directory = (ROOT / path).parent.joinpath(target).resolve()
            if directory.is_relative_to(ROOT) and directory.is_dir():
                result[alias or directory.name] = directory.relative_to(ROOT).as_posix()
        return result

    @lru_cache(maxsize=None)
    def body(self, path, symbol):
        text = self.sources.read(path)
        tokens = lex(text)
        try:
            return scope_after(tokens, [symbol, "::", "proc"])
        except ValueError as error:
            raise ValueError(f"{path}: {error}") from error

    def edges(self, path, text):
        package = PurePosixPath(path).parent.as_posix()
        imports = self.imports(path)
        for alias, symbol in CALL.findall(text):
            target = imports.get(alias) if alias else package
            if target:
                for definition in self.definitions(target).get(symbol, ()):
                    yield definition, symbol

    @lru_cache(maxsize=None)
    def literals(self, path, symbol):
        tokens = self.body(path, symbol)
        result = defaultdict(list)
        for i, token in enumerate(tokens):
            if not token.value.startswith(('"', '`')):
                continue
            leaf = token.value[1:-1]
            if not re.fullmatch(r"(?:--)?[A-Za-z][A-Za-z0-9_-]*", leaf):
                continue
            word = tokens[i - 1].value if i else ""
            if word in ("==", "!=") and i >= 2 and (
                    tokens[i - 2].value == "]" or re.search(
                        r"action|arg|verb|word|cmd|command|prefix|tail|name", tokens[i - 2].value, re.I)):
                result[leaf].append((token.line, f"comparison {word}"))
            if word in ("case", ","):
                j = i - 1
                while j > 0 and (tokens[j].value == "," or tokens[j].value.startswith(('"', '`'))):
                    j -= 1
                if tokens[j].value == "case":
                    result[leaf].append((token.line, "case label"))
        return result

    @lru_cache(maxsize=None)
    def downstream(self, expression):
        seen = set()
        frontier = sorted(set(self.edges(MAIN, expression)))
        # Two procedure hops: entry selectors/handlers, then their direct
        # calls. Beyond that depth a domain-level spelling is too ambiguous.
        for depth in range(2):
            following = set()
            for path, symbol in frontier:
                if (path, symbol) in seen:
                    continue
                seen.add((path, symbol))
                if depth == 0:
                    words = " ".join(values(self.body(path, symbol)))
                    following.update(self.edges(path, words))
            frontier = sorted(following)
        return tuple(sorted(seen))

    def candidates(self, command, routes):
        leaf = command.rsplit(" ", 1)[-1]
        matches = []
        for route in routes:
            if not any(command.startswith(path + " ") for path in route.paths):
                continue
            expression = " ".join((*route.predicates, route.exit))
            for path, symbol in self.downstream(expression):
                for line, kind in self.literals(path, symbol).get(leaf, ()):
                    platform = "Darwin source" if path.endswith("_darwin.odin") else "source"
                    matches.append(f"{symbol} {kind}, {platform} {self.sources.span(path, line, line)}")
        return list(dict.fromkeys(matches))


def command_prefixes(syntax):
    prefixes = []
    for form in re.split(r"\s*\|\s*(?=noko(?:\s|$))", syntax):
        connector = re.match(r"noko connector google-service [a-z]+[.][a-z]+(?= |$)", form)
        if connector:
            prefixes.append(connector[0])
            continue
        match = re.match(r"noko(?: (?:[a-z0-9][a-z0-9-]*))*(?=\s|[|\[]|$)", form)
        if not match:
            continue
        prefix = match[0]
        tail = form[match.end():].lstrip()
        if prefix == "noko" and tail.startswith("-"):
            prefixes.append(f"{prefix} {tail.split()[0]}")
        elif re.match(r"\([a-z][a-z0-9-]*(?: \(| \||\))", tail):
            # The grouped verb forms in the registry use literal lowercase
            # words, alternatives, and at most a nested choice of subverbs.
            tokens = lex(tail)
            end = balanced(tokens)[0]
            for verb in verb_choices(tokens[1:end]):
                require(len(prefixes) < 4096, f"registry.syntax: too many alternatives for {prefix}")
                prefixes.append(f"{prefix} {verb}")
        else:
            prefixes.append(prefix)
    return tuple(dict.fromkeys(prefixes))


def verb_choices(tokens):
    for option in split(tokens, "|"):
        require(option and re.fullmatch(r"[a-z][a-z0-9-]*", "".join(values(option[:1]))),
                f"unsupported discovery verb group {values(option)}")
        if len(option) == 1:
            yield option[0].value
        elif option[1].value == "(" and balanced(option).get(1) == len(option) - 1:
            for subcommand in verb_choices(option[2:-1]):
                yield f"{option[0].value} {subcommand}"
        else:
            # Hyphenated verb words are lexed separately in Odin source.
            spelling = "".join(values(option))
            require(re.fullmatch(r"[a-z][a-z0-9-]*", spelling) and
                    all(token.value == "-" for token in option[1::2]),
                    f"unsupported discovery verb group {values(option)}")
            yield spelling


def command_links(command, registry_index, routes):
    # Discovery syntax has an independently parsed argv prefix. A required
    # option after that prefix remains in its full syntax, not a separate leaf.
    discovery = registry_index.get(command, [])
    roots = []
    for route in routes:
        matching = [path for path in route.paths if command == path or command.startswith(path + " ")]
        if matching:
            roots.append(f"{route.ref} ({'literal branch' if command in matching else 'family candidate'})")
    return discovery, roots


@dataclass(frozen=True)
class LineWitness:
    path: str
    first: int
    last: int
    sha: str
    claim: str


def witness(sources, spec):
    ref = sources.span(spec.path, spec.first, spec.last)
    require(ref.endswith("#" + spec.sha), f"stale witness: {spec.path}:{spec.first}–{spec.last} ({spec.claim})")
    return f"{spec.claim} at {ref}"


def select_route(routes, handler, literals=(), selector=None):
    matches = [r for r in routes if r.exit.startswith(handler + " (")
               and all(any(json.dumps(literal) in p for p in r.predicates) for literal in literals)
               and (selector is None or any(selector in p for p in r.predicates))]
    require(len(matches) == 1, f"missing or ambiguous main route {handler} {literals}")
    return matches[0]


def routes_in_order(*routes):
    require([r.line for r in routes] == sorted({r.line for r in routes}),
            "reviewed dispatch priority changed")


def special_cli(sources, routes, registry_index):
    explicit = {}
    report = select_route(routes, "graphql_session_report_main", ("gql", "session-health", "session-progress"))
    graph = select_route(routes, "graphql_main", ("gql",))
    snapshot = select_route(routes, "snapshot_cli_main", selector="sessionsnapshot . selector_of")
    routes_in_order(snapshot, report, graph)
    intake = select_route(routes, "hook_main", ("hook", "intake"))
    hook = select_route(routes, "hookcli . process_main", ("hook",))
    routes_in_order(intake, hook)
    cursor = select_route(routes, "lifecycle_main", ("workflow",), "lifecycle_selected")
    fallback = select_route(routes, "flowgraph . process_main", ("workflow",))
    routes_in_order(cursor, fallback)
    model = select_route(routes, "model_main", ("model",))
    provider = select_route(routes, "provider_main", ("provider",))
    require(PROVIDER_SAVE not in registry_index and all(PROVIDER_SAVE not in r.paths for r in routes),
            "provider save now has discovery or direct dispatch; re-evaluate its spelling")
    for command, route, source_keys, positive_keys, negative_keys, note in CLI_CASES:
        route = {"snapshot": snapshot, "report": report, "graph": graph, "hook": hook,
                 "cursor": cursor, "model": model, "provider": provider}[route]
        selector_keys = {"cursor-selected", "cursor-token", "cursor-option", "graph-select", "snapshot-select",
                         "report-run", "hook-parse", "hook-vendor", "model-parse", "provider-parse"}
        explicit[command] = (
            route.ref,
            [witness(sources, WITNESSES[key]) for key in source_keys if key in selector_keys],
            [witness(sources, WITNESSES[key]) for key in source_keys if key not in selector_keys],
            [witness(sources, WITNESSES[key]) for key in positive_keys],
            [witness(sources, WITNESSES[key]) for key in negative_keys], note,
        )
    return explicit


# Reviewed contiguous spans. A changed assertion or selector requires review
# before it can be used as a witness again.
WITNESSES = {
    'snapshot-host': LineWitness('odin/cmd/noko/snapshot_cli_darwin.odin', 136, 152, '45634e08fa6a1d25',
        'Darwin snapshot parser and confirmed-store handler'),
    'model-ok': LineWitness('tests/model_list/check.py', 279, 284, '34b59aef511f3528',
        'known ID returns exact JSON and text and changes no records'),
    'model-guide': LineWitness('odin/guides/text/model.md', 9, 11, 'd582f59694a65998',
        'model guide publishes show syntax'),
    'hook-guide': LineWitness('odin/guides/text/hook.md', 7, 13, 'f07be41a65a923eb',
        'hook guide publishes distinct vendor and intake spellings'),
    'hook-refuse': LineWitness('tests/agenthook/check.py', 188, 198, 'bc8f94e2dba7d8c7',
        'strict dry run refuses missing context and leaves receipts untouched'),
    'gather-case': LineWitness('tests/data_steps/check.py', 245, 258, '45da07c10de47662',
        'local Gather orders receipts and rejects a changed item'),
    'gather-unit': LineWitness('odin/datastep/gather_test.odin', 33, 60, '70007bcf5f20253d',
        'Gather evaluates runner receipts and rejects inconsistent evidence'),
    'worker-drain': LineWitness('tests/worker_settings/worker_settings_test.odin', 251, 276, 'c53ff2ac41c7a1dd',
        'local worker test drains a claimed item before joining'),
    'cursor-selected': LineWitness('odin/cmd/noko/lifecycle_darwin.odin', 27, 38, 'bebce0298c928679',
        'lifecycle selects direct versions'),
    'cursor-dispatch': LineWitness('odin/cmd/noko/lifecycle_darwin.odin', 42, 50, 'b076dd2c0e002517',
        'lifecycle calls definition CLI'),
    'cursor-option': LineWitness('odin/definitioncli/parse.odin', 109, 124, 'c7f04eb2f0a26e1f',
        'direct Versions grammar admits Before_Snapshot'),
    'cursor-token': LineWitness('odin/definitioncli/parse.odin', 68, 71, '7e57a0daaf1f9b5a',
        'option spelling'),
    'cursor-parse': LineWitness('odin/cmd/noko/definition_cli_darwin.odin', 989, 997, 'c1b08b80d7caf7d4',
        'direct handler parses versions'),
    'cursor-run': LineWitness('odin/cmd/noko/definition_cli_darwin.odin', 595, 621, 'eb67ddc3129dd595',
        'select listed cursor and build exclusive page'),
    'cursor-serve': LineWitness('odin/webcli/webcli_darwin.odin', 173, 187, '6bae7dff183bda88',
        'serve refuses the cursor option'),
    'cursor-entry': LineWitness('odin/webcli/webcli_darwin.odin', 712, 724, 'b122d72e19332a9c',
        'serve client and ordinary serve report cursor usage before execution'),
    'cursor-page': LineWitness('tests/definition_cli/check.py', 184, 185, '3da5673cd74a1707',
        'next page and empty oldest page'),
    'cursor-refuse': LineWitness('tests/definition_cli/check.py', 186, 188, 'd8ca21b388b918b2',
        'unknown and malformed cursors'),
    'graph-select': LineWitness('odin/cmd/noko/graphql_darwin.odin', 57, 70, '491017239667a251',
        'document, execute and schema grammar'),
    'graph-run': LineWitness('odin/cmd/noko/graphql_darwin.odin', 151, 174, '503c33d8244bdf7d',
        'manager precedence and document or schema handler'),
    'graph-ok': LineWitness('tests/graphql_document/check.py', 650, 657, '8b503c26b9b042ef',
        'both aliases return exact successful JSON for both document verbs'),
    'graph-refuse': LineWitness('tests/graphql_document/check.py', 441, 458, '77b350071f6561d9',
        'execute and schema reject malformed argv under both prefixes'),
    'schema-ok': LineWitness('tests/graphql_document/check.py', 659, 662, '59e0224253ddf042',
        'both schema profiles return exact SDL under both prefixes'),
    'schema-output': LineWitness('tests/graphql_document/check.py', 535, 546, 'ad1cbbb656e7123b',
        'gql schema refuses closed stdout'),
    'snapshot-select': LineWitness('odin/sessionsnapshot/sessionsnapshot.odin', 25, 31, '237555b6955ba55e',
        'exact aliases and action pairs select snapshots'),
    'snapshot-ok': LineWitness('tests/graphql_session_manager/e2e.py', 505, 515, '1150a518706c93e3',
        'all three aliases read the parked snapshot in JSON, JSONL and text'),
    'snapshot-refuse': LineWitness('tests/graphql_session_manager/e2e.py', 516, 523, 'faa7211fed2b86d4',
        'missing run and missing store return distinct errors'),
    'snapshot-argv': LineWitness('tests/graphql_document/check.py', 461, 473, 'f75edd8a60207f2a',
        'snapshot and activity aliases refuse bad operands'),
    'health-ok': LineWitness('tests/session_activity/check.py', 134, 145, '4ea1c99729945e81',
        'gql session-health returns typed health and activity'),
    'progress-ok': LineWitness('tests/session_activity/check.py', 146, 154, '8f709867f163ce17',
        'gql session-progress returns typed progress'),
    'report-text': LineWitness('tests/session_activity/check.py', 156, 161, '23d915ab87b1214f',
        'session helpers compare text output'),
    'report-run': LineWitness('odin/cmd/noko/activity_cli_darwin.odin', 204, 218, '7027075b2c030892',
        'select health/progress grant, parse and refuse before reading'),
    'report-handler': LineWitness('odin/cmd/noko/activity_cli_darwin.odin', 220, 247, '2847500484cee3ed',
        'initialize confirmed activity read and execute the selected typed query'),
    'hook-run': LineWitness('odin/hookcli/host_darwin.odin', 117, 122, '73f96645dfc0844c',
        'vendor route parses before reading'),
    'hook-parse': LineWitness('odin/hookcli/hookcli.odin', 30, 43, '9ea6b381bba2aae0',
        'vendor parsed from first operand'),
    'hook-vendor': LineWitness('odin/agenthook/agenthook.odin', 155, 167, '3fd40efab982c24d',
        'vendor switch accepts gemini'),
    'hook-ok': LineWitness('tests/agenthook/check.py', 157, 158, '1f3350f1a202dec6',
        'Gemini hook succeeds and appends its receipt'),
    'hook-expect': LineWitness('tests/agenthook/check.py', 119, 121, 'ccaed8a7dcb199f3',
        'fixture asserts exact status and streams'),
    'model-parse': LineWitness('odin/cmd/noko/model_cli_darwin.odin', 41, 46, '0b976f97eada4e83',
        'show switches to single-model mode'),
    'model-main': LineWitness('odin/cmd/noko/model_cli_darwin.odin', 104, 112, 'af7e56c99c94e2e5',
        'model routes through its parser'),
    'model-show': LineWitness('odin/cmd/noko/model_cli_darwin.odin', 152, 168, 'ccfbc3c6420d3755',
        'unknown ID refused, known ID rendered'),
    'model-refuse': LineWitness('tests/default_root/cli_check.py', 143, 143, '66f99931d62f3976',
        'unknown model returns exact diagnostic and status 1'),
    'provider-parse': LineWitness('odin/cmd/noko/providers_cli_darwin.odin', 101, 113, '4dd7b3d925cdfcfc',
        'parser accepts add and update and rejects unrecognized save'),
    'provider-main': LineWitness('odin/cmd/noko/providers_cli_darwin.odin', 397, 403, 'f83884f2988114d1',
        'parse failure returns usage'),
    'provider-help': LineWitness('tests/help_guides/check.py', 74, 74, '11174efc7f099330',
        'guide check expects add and update spellings'),
    'provider-state': LineWitness('tests/providers/check.py', 183, 200, 'f7b434961d78d9a3',
        'alternative create/update, stale admission, and reread'),
    'provider-race': LineWitness('tests/providers/check.py', 685, 716, '34ec46537cd887ac',
        'alternative competing updates leave only the winner'),
    'worker-parse': LineWitness('odin/workerhost/cli_darwin.odin', 425, 439, '3ca70bfc86b1738b',
        'bare worker and status refuse; inspect is a distinct action'),
}

CURSOR_SOURCES = ("cursor-selected", "cursor-dispatch", "cursor-parse", "cursor-token", "cursor-option", "cursor-run")
GRAPH_SOURCES = ("graph-select", "graph-run")
SNAPSHOT_SOURCES = ("snapshot-select", "snapshot-host")
RUNTIME_OPEN = "Run the cited checks after integration; compare the observable Rust contract and failure cases."
CLI_CASES = [
    (CURSOR, "cursor", (*CURSOR_SOURCES, "cursor-serve", "cursor-entry"), ("cursor-page",), ("cursor-refuse",),
     "Direct workflow history only. Catalog versions has separate syntax and serve rejects this flag. " + RUNTIME_OPEN),
    ("noko workflow versions", "cursor", CURSOR_SOURCES, ("cursor-page",), ("cursor-refuse",), RUNTIME_OPEN),
    ("noko gql document", "graph", GRAPH_SOURCES, ("graph-ok",), (),
     "The reviewed malformed-document controls use execute. Find a document-specific refusal and run both."),
    ("noko gql execute", "graph", GRAPH_SOURCES, ("graph-ok",), ("graph-refuse",), RUNTIME_OPEN),
    ("noko gql schema", "graph", GRAPH_SOURCES, ("schema-ok",), ("graph-refuse", "schema-output"), RUNTIME_OPEN),
    *((f"noko gql {leaf}", "snapshot", SNAPSHOT_SOURCES, ("snapshot-ok",), ("snapshot-refuse", "snapshot-argv"),
       RUNTIME_OPEN) for leaf in ("session", "inspect-session", "workflow-session")),
    ("noko gql session-health", "report", ("report-run", "report-handler"), ("health-ok",), ("snapshot-argv",), RUNTIME_OPEN),
    ("noko gql session-progress", "report", ("report-run", "report-handler"), ("progress-ok", "report-text"),
     ("snapshot-argv",), RUNTIME_OPEN),
    ("noko hook gemini", "hook", ("hook-run", "hook-parse", "hook-vendor"), ("hook-ok", "hook-expect"), ("hook-refuse",),
     "The vendor path is separate from intake. Compare Rust receipt behavior and run verify:agent-hook-events."),
    ("noko model show", "model", ("model-main", "model-parse", "model-show"), ("model-ok",), ("model-refuse",),
     "Compare the Rust display contract and run verify:model-list and verify:default-root."),
    (PROVIDER_SAVE, "provider", ("provider-main", "provider-parse", "provider-help", "provider-state", "provider-race"),
     (), (), "Exact save is absent from the accepted parser spellings. Compare add/update as candidate intents "
     "across create, update, stale revision, failure and persisted state; run verify:providers."),
]


def scenarios(sources):
    path = "docs/migration/service.md"
    text = sources.read(path)
    matches = list(re.finditer(r"^## ([a-z]+)$", text, re.M))
    gates = {}
    for i, match in enumerate(matches):
        first = text.count("\n", 0, match.start()) + 1
        end = matches[i + 1].start() if i + 1 < len(matches) else len(text)
        last = text.count("\n", 0, end)
        name = match[1]
        require(name not in gates, f"duplicate service gate {name}")
        gates[name] = (sources.span(path, first, last), text[match.end():end].strip())
    require(gates.keys() == {gate for group in inventory.SERVICE.values() for gate in group},
            "service gates do not match pinned assignment vocabulary")
    return gates


def cli_join(capabilities, differences):
    exact, parent = {}, {}
    for key in differences:
        _, command = key
        require(command.startswith("noko "), f"unexpected command prefix {command!r}")
        identifier = "cli:" + command.removeprefix("noko ")
        if (identifier,) in capabilities:
            exact[key] = identifier
        elif command == CURSOR:
            identifier = "cli:workflow versions"
            require((identifier,) in capabilities, "missing direct workflow versions parent")
            parent[key] = identifier
    excluded = sum(capabilities[(i,)].values[1] == "excluded" for i in exact.values())
    require(len(exact) == excluded == 46 and len(parent) == 1 and len(differences) - len(exact) == 12,
            "historical CLI join shape changed")
    return exact, parent


def capability_cli(identifier):
    require(identifier.startswith("cli:"), f"not a CLI identity {identifier}")
    return "noko " + identifier.removeprefix("cli:")


def record(row, **evidence):
    return {"key": list(row.key), "line": row.line, "values": list(row.values),
            "status": "open", **evidence}


def encode(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")) + "\n"


def check_round_trip(artifact, ledgers):
    require(artifact["ledgers"].keys() == ledgers.keys(), "serialized ledger groups differ")
    for name, rows in ledgers.items():
        actual = {}
        for item in artifact["ledgers"][name]:
            key = tuple(item["key"])
            require(key not in actual, f"{name}: duplicate serialized key {key!r}")
            actual[key] = Row(item["line"], key, tuple(item["values"]))
        changed = sorted(key for key in rows.keys() | actual.keys() if rows.get(key) != actual.get(key))
        require(not changed, f"{name}: missing, extra or changed serialized keys {changed!r}")


def rust_refs(tree, item, definitions):
    targets = [f"{ref} → {tree.locate(ref)}" for ref in item["rust_targets"]]
    plans_found = []
    for key, value in item.items():
        if key == "plan_ref":
            plans_found.append(f"{value} → {tree.locate(value)}")
        elif key.endswith("_ref"):
            plans_found.append(f"{key}={value}")
    tests = [resolve_test(tree, definitions, reference) for reference in item["test_evidence"]]
    return targets, plans_found, tests


def current_cli(command, index, routes, special, owner=None, selectors=None):
    discovery, candidates = command_links(command, index, routes)
    guides = {"noko model show": "model-guide", "noko hook gemini": "hook-guide"}
    if command in guides and selectors:
        discovery = [*discovery, witness(selectors.sources, WITNESSES[guides[command]])]
    evidence = special.get(command)
    if owner:
        family = command.split()[1]
        gate = owner[1]
        if family == "worker":
            intent = "Compare worker inspection, remote-only lease and no local fallback with the old command."
        elif family == "ask":
            intent = "Compare durable turn and tool-client behavior; include confirm/dismiss decision race."
        elif family == "bot":
            intent = "Compare the mapped gate through MainBot topics, delegated work or schedules."
        elif family in ("remote", "serve"):
            intent = "Compare the assigned endpoint or single-use pairing scenario, including revocation."
        else:
            intent = "Compare the original observable action with the assigned gate."
        intent += f" Follow {owner[0]}/{gate}."
    else:
        intent = "Trace exact argv through selector and handler; compare success, refusal and observable Rust behavior."
    parser_candidates = selectors.candidates(command, routes) if selectors else []
    result = dict(spelling=command, discovery=discovery, branch_candidates=candidates,
                  selector_candidates=parser_candidates, branch=None, selectors=[], handlers=[],
                  positive=[], refusal=[], alternative=intent if owner else None,
                  status="open", next_check=intent)
    if evidence:
        branch, selector_refs, handler_refs, positive, negative, note = evidence
        if command == PROVIDER_SAVE:
            intent = "Odin provider add and update are candidate operator intents; GraphQL save is a different interface."
        elif owner:
            intent = "Compare worker inspect through the assigned worker replacement gate."
        elif command.startswith("noko gql "):
            intent = command.replace("noko gql ", "noko graphql ")
        else:
            intent = None
        result.update(branch=branch, selectors=selector_refs, handlers=handler_refs, positive=positive,
                      refusal=negative, alternative=intent, next_check=note)
        if command == PROVIDER_SAVE:
            result.update(spelling_status="absent", alternative_evidence=handler_refs, handlers=[])
    result["missing"] = [field for field in ("discovery", "branch", "selectors", "handlers", "positive", "refusal")
                         if not result[field]]
    return result


def historical_service(tree, sources, path, line):
    numbered = tree.sources[path].splitlines()
    original = numbered[line - 1]
    match = re.fullmatch(r"(\s*)[-*] \[ \](.*)", original)
    require(match, f"service.text: {(path, line)!r}")
    continuation = []
    for next_line in numbered[line:]:
        if not next_line.startswith(match[1] + "  ") or re.match(r"^\s*[-*] \[", next_line):
            break
        continuation.append(next_line)
    later = {
        ("p6-server-http-graphql.md", 903): ((905, 969), "Verify queue custody, takeover, and joined shutdown."),
        ("p6-plugin-host-catalog.md", 1162): ((1171, 1221), "Verify durable Gather recovery and separately authorized mixed routes."),
    }.get((PurePosixPath(path).name, line))
    if later is None:
        return original, continuation, [], "Map the original checkbox to the specific consumer, replay and refusal."
    numbers, note = later
    refs = [f"{path}:{number} {numbered[number - 1]}" for number in numbers]
    refs.append(sources.span("docs/migration/service.md", 3, 9))
    return original, continuation, refs, note


def bound_sources(sources, base):
    names = [f"docs/migration/{name}.tsv" for name in
             (*SCHEMAS, "assignments", "references", "issues", "riela")]
    names += [f"docs/migration/{name}.md" for name in ("assignments", "deferred", "replacements", "service")]
    names += [f"docs/migration/parity-{name}.md" for name in
              ("authority", "cli", "clients", "integrations", "plans", "runtime", "service", "topics")]
    base.load(names)
    for path in names:
        current = sources.read(path)
        original = base.sources[path]
        if current == original:
            continue
        name = PurePosixPath(path).stem
        if path.endswith(".tsv") and (name in SCHEMAS or name == "assignments"):
            schema = SCHEMAS.get(name, ASSIGNMENTS)
            actual = parse_rows(name, current, schema)
            before = parse_rows(name, original, schema)
            for key in sorted(before.keys() | actual.keys()):
                if actual.get(key) != before.get(key):
                    code = {"replacements": "owner.binding", "deferred": "owner.binding",
                            "service": "service.line", "assignments": "triage.binding"}.get(name, "key.changed")
                    raise ValueError(f"{code}: {name} {key!r}")
        raise ValueError(f"{'report.coverage' if name.startswith('parity-') else 'owner.binding'}: {path}")


def triage_bindings(sources, ledgers, assignments, references):
    path = "docs/migration/assignments.md"
    journeys = {}
    for line, text in enumerate(sources.read(path).splitlines(), 1):
        match = re.fullmatch(r"\| ([a-z]+) \| ([^|]+) \|", text)
        if match:
            journey, expectation = match.groups()
            require(journey not in journeys, f"triage.binding: duplicate journey {journey}")
            journeys[journey] = {"source": sources.span(path, line, line), "expectation": expectation}
    issues = parse_rows("issues", sources.read("docs/migration/issues.tsv"), (
        "id line severity rust_status routes historical_evidence", (0,), None))
    riela = parse_rows("riela", sources.read("docs/migration/riela.tsv"), REFERENCES)
    population = {
        "capabilities": (ledgers["capabilities"], 0, 4, 239),
        "cli-differences": (ledgers["cli-differences"], 1, 2, 17),
        "issues": (issues, 0, 4, 31), "riela": (riela, 0, 2, 55),
        "references": (references, 0, 2, 0),
    }
    keys = set()
    for name, (rows, key_index, route, count) in population.items():
        projected = [row.values[key_index] for row in rows.values() if row.values[route] == "triage"]
        require(len(projected) == len(set(projected)) == count, f"triage.binding: {name}")
        keys.update((name, key) for key in projected)
    require(keys == assignments.keys(), f"triage.binding: {sorted(keys ^ assignments.keys())}")
    bindings = []
    for key, row in sorted(assignments.items()):
        journey = row.values[-1]
        require(journey in journeys, f"triage.binding: {key!r}")
        bindings.append(record(row, **journeys[journey]))
    return bindings


def pinned_scenarios(items):
    relation = sorted([ref.rsplit(":", 1)[0].removeprefix(AUDIT), key, index, test]
                      for key, (ref, item) in items.items()
                      for index, test in enumerate(item["test_evidence"]))
    require(len(relation) == 1514 and len({edge[-1] for edge in relation}) == 912
            and digest(encode(relation).removesuffix("\n")) == SCENARIO_RELATION,
            "scenario.binding: pinned occurrence relation")
    targets = sorted([ref.rsplit(":", 1)[0].removeprefix(AUDIT), key, index, path]
                     for key, (ref, item) in items.items() for index, path in enumerate(item["rust_targets"]))
    require(len(targets) == 1585 and len({edge[-1] for edge in targets}) == 702
            and digest(encode(targets).removesuffix("\n")) == TARGET_RELATION,
            "target.changed: pinned target relation")
    return relation


def rust_scenario(tree, definitions, reference):
    exact, candidates = test_candidates(definitions, reference)
    if len(exact) != 1:
        return {"reference": reference, "candidates": [f"{e.path}:{e.first}" for e in exact or candidates],
                "state": "open", "next_check": "Resolve the Cargo target, module and case inputs before comparing assertions."}
    entry = exact[0]
    raw = tree.sources[entry.path][entry.start:entry.end]
    code = rust_code(raw)
    assertions = [entry.first + code.count("\n", 0, use.start()) for use in re.finditer(
        r"\b(?:assert\w*|matches|panic|ensure)\s*!", code)]
    _, _, qualified = reference.partition(" ")
    helpers = []
    visited = {(entry.path, entry.start)}
    pending = [(entry, code)]
    while pending:
        owner, body = pending.pop()
        for call in re.finditer(r"(?<![.\w])([a-zA-Z_]\w*)\s*\(", body):
            local = [item for item in definitions.get(call[1], ()) if item.path == owner.path
                     and item.modules == owner.modules]
            if len(local) != 1:
                continue
            helper, = local
            key = helper.path, helper.start
            if key in visited:
                continue
            require(len(visited) < 128, f"scenario.binding: too many same-module helpers for {reference}")
            visited.add(key)
            source = tree.sources[helper.path][helper.start:helper.end]
            masked = rust_code(source)
            assertions_in_helper = [helper.first + masked.count("\n", 0, use.start()) for use in re.finditer(
                r"\b(?:assert\w*|matches|panic|ensure)\s*!", masked)]
            helpers.append({"path": helper.path, "first": helper.first, "function": call[1],
                            "last": helper.first + source.count("\n"), "sha256": digest(source),
                            "direct_assertions": assertions_in_helper})
            pending.append((helper, masked))
    return {"reference": reference, "package": entry.package, "target": entry.target,
            "module": entry.modules, "path": entry.path, "function": qualified.rsplit("::", 1)[-1],
            "parameter_source": entry.parameters, "attributes": entry.attributes, "first": entry.first,
            "last": entry.first + raw.count("\n"), "sha256": digest(raw), "direct_assertions": assertions,
            "local_helper_candidates": sorted(helpers, key=lambda helper: helper["first"]),
            "state": "open", "next_check": "Confirm helper reachability, case inputs and the Odin comparison."}


def parity_populations(sources, ledgers, exact, items):
    caps, repl, deferred, service, diffs = (ledgers[name] for name in SCHEMAS)
    cap_lines = {row.line: key for key, row in caps.items()}
    diff_lines = {row.line: key for key, row in diffs.items()}
    repl_lines = {row.line: key for key, row in repl.items()}
    report = {}

    def ranges(index, spelling):
        keys = []
        for term in spelling.split():
            first, _, last = term.partition("-")
            keys.extend(index[line] for line in range(int(first), int(last or first) + 1))
        require(len(keys) == len(set(keys)), f"report.coverage: overlapping ranges {spelling}")
        return set(keys)

    def partition(name, line_index, expected, groups):
        found = set()
        partitions = {}
        for label, spelling in groups.items():
            keys = ranges(line_index, spelling)
            require(not found & keys, f"report.coverage: {name}.{label} overlaps")
            partitions[label] = sorted(keys)
            found.update(keys)
        require(found == expected, f"report.coverage: {name} {sorted(found ^ expected)}")
        return partitions

    def members(fragment):
        return {key for key, row in caps.items()
                if row.values[3] == f"traceability/{fragment}.toml" and row.values[1] != "excluded"}

    def gates(names):
        return {key for key, row in repl.items() if row.values[1] in names}

    def ownership(name, first, groups, named_counts):
        path = f"docs/migration/parity-{name}.md"
        lines = sources.read(path).splitlines()
        found = {}
        for group, (table, keys) in groups.items():
            require(len(keys) == named_counts[group], f"report.coverage: {path} {group}")
            found[group] = [{"ledger": table, "key": key} for key in sorted(keys)]
        report[name] = {"source": sources.span(path, first, len(lines)), "groups": found,
                        "status": "historical", "pending": "Review original assertions and consumer outcomes."}

    def twins(name, first, selection, count, extra=None):
        groups = {"replacements": ("replacements", selection), "capabilities": ("capabilities", selection)}
        counts = {"replacements": count, "capabilities": count}
        if extra:
            group, table, keys, length = extra
            groups[group], counts[group] = (table, keys), length
        ownership(name, first, groups, counts)

    for name, first, names, count, lo, hi in (
        ("authority", 11, ("remote", "worker", "secrets", "service"), 81, 38, 47),
        ("topics", 13, ("turn", "topic", "activity", "schedule", "memory", "knowledge"), 140, 2, 37),
    ):
        selection = gates(names)
        difference = {diff_lines[n] for n in range(lo, hi + 1)}
        require({(exact[key],) for key in difference} <= selection, f"report.coverage: {name} CLI twins")
        twins(name, first, selection, count, ("differences", "cli-differences", difference, hi-lo+1))
    report["authority"]["replacements_by_gate"] = partition("authority", repl_lines,
        gates(("remote", "worker", "secrets", "service")), {
            "remote": "24-28 30-32 162 163 166 191-196 199 201 204 262 278-279 294-298 309-310 341 344 362 363 391",
            "worker": "29 33 34 59 66 157 269", "secrets": "392-395",
            "service": "15 16 120-131 146-148 138 187 200 231 232 242 248 249 263 330 342 343 345 346 347 351 352 353",
        })
    report["topics"]["replacements_by_gate"] = partition("topics", repl_lines,
        gates(("turn", "topic", "activity", "schedule", "memory", "knowledge")), {
            "turn": "2-9 156 167-179 203 205-206 280-282 299-304 311 381-389",
            "topic": "10-14 47-52 56-58 183-186 239-240 250 264-265 270-271 283-287 305 329 336 339-340 348-349 390",
            "activity": "36-37 180 188 272 288 306 331 335",
            "schedule": "38-40 53-55 181 276-277 291-293 308 332 337-338 350 354",
            "memory": "41-46 150-151 182 273-275 289-290 307",
            "knowledge": "17-23 63-64 108-110 113 207-208 268",
        })
    for name in ("authority", "topics"):
        for gate, keys in report[name]["replacements_by_gate"].items():
            require(set(keys) == gates((gate,)), f"report.coverage: {name}.{gate}")

    cli = {key for key, row in caps.items() if row.values[3] == "traceability/cli.toml"}
    groups = {status: ("capabilities", {key for key in cli if caps[key].values[1] == status})
              for status in ("ported", "replaced", "excluded")}
    groups["differences"] = ("cli-differences", {diff_lines[n] for n in range(48, 60)})
    ownership("cli", 33, groups, dict(ported=234, replaced=10, excluded=57, differences=12))
    shell = gates(("shell",))
    work = members("web-desktop")
    infra = members("vemna-delta-app-infra")
    clients = work | infra | shell | deferred.keys()
    ownership("clients", 7, {"web": ("capabilities", work), "infra": ("capabilities", infra),
                             "capabilities": ("capabilities", clients), "shell": ("replacements", shell),
                             "deferred": ("deferred", deferred.keys())},
              dict(web=34, infra=51, capabilities=160, shell=14, deferred=61))
    report["clients"]["capability_subgroups"] = partition("clients", cap_lines, work | infra | shell, {
        "profiles": "1648-1652 1666-1667", "catalog": "1653 1658-1662",
        "lifecycle": "1654-1657", "services": "1664 1669 1672 1675 1681 1693",
        "brokers": "1668 1670 1671 1679", "device_and_boot": "1665 1673-1674 1676-1678 1680",
        "infra_control": "801 844", "infra_bot": "815",
        "infra_services": "823-825 954-956 973-975 994", "infra_revision": "839",
        "infra_links": "846-854 915-942",
        "shell_native": "667 782 786-787 792 796 861", "shell_retired": "788 795 822 833-834",
        "shell_settings": "882 893",
    })
    retained = members("vemna-gateways") | members("subsystem-units")
    connector, provider = gates(("connector",)), gates(("provider",))
    ownership("integrations", 13, {"retained": ("capabilities", retained),
                                 "connector": ("replacements", connector),
                                 "provider": ("replacements", provider),
                                 "exclusions": ("capabilities", connector | provider)},
              dict(retained=269, connector=10, provider=9, exclusions=19))
    report["integrations"]["capability_subgroups"] = partition("integrations", cap_lines,
        retained | connector | provider, {
            "Shell": "313 318-323 383-387 403-406", "Plugin": "315 316 388",
            "API": "317 1008 1011 1012 1019 1022 1036", "AI": "314 324 340",
            "Doc": "325 341 1063 1070", "PDF": "412-414", "Login": "1001 1009 1026 1027 1029 1030 1069 1079 1086",
            "Mail": "327 344-348 1045 1051 1053 1055 1061 1066 1072 1077 1090 1092 1095",
            "Office": "375-381 1046 1067 1071 1078 1081 1083 1089", "Cal": "329 350 351 1119 1120 1125 1134 1135 1137",
            "Web": "401 402 1112 1118 1128 1140 1147 1149 1156 1160 1161",
            "Notion": "335 365 366 1003 1007 1021 1024 1028 1033",
            "Apple": "326 342 343 1044 1050 1052 1054 1056 1058 1064 1073 1076 1080 1084 1087 1091 1094",
            "S3": "336 367 1111 1113 1117 1129 1138 1144 1155 1157 1167",
            "Service": "332 359-361 390 393 996 1000 1010 1014 1016 1031 1037 1039",
            "OCR": "330 352-355 1124 1127 1130 1163 1168",
            "Wrike": "337 368-370 997 998 1004 1006 1015 1018 1032 1035 1038 1041 1042",
            "YouTube": "339 373 374 995 1002 1020 1025", "X": "338 371 372 999 1005 1013 1017 1023 1034 1040",
            "Hook": "391 392 1048 1068", "Resend": "394 395 399 1115 1123 1131 1133 1139 1141 1150 1165 1169",
            "IG": "333 362 382 1101 1103 1105", "Threads": "407-409 1099 1100 1102 1104 1106-1110",
            "Ads": "331 356-358 1114 1122 1142 1143 1153 1154 1162 1164",
            "Meta": "334 363 364 410 411 1116 1126 1136 1152 1166 1171",
            "TikTok": "396 397 400 1132 1151 1158 1159 1170",
            "Analytics": "328 349 389 398 1047 1049 1065 1075 1082 1085 1088 1093 1096 1097",
            "Release": "1146", "Connector": "45 304 312 560 943 1043 1057 1059 1060 1062",
            "Provider": "663 826 889 1098 1121 1145 1148 1172 1203",
        })
    plans = members("vemna-plans")
    evidence = gates(("evidence",))
    ownership("plans", 39, {"retained": ("capabilities", plans),
                           "evidence": ("replacements", evidence),
                           "evidence_twins": ("capabilities", evidence)},
              dict(retained=347, evidence=117, evidence_twins=117))
    features = {key: item["rust_targets"] for key, (_, item) in items.items()
                if key.startswith("vemna-feature:") and item["rust_targets"]}
    require(len(features) == 510, "report.coverage: plans feature join population")
    tested = []
    by_prefix = defaultdict(list)
    path_edges = {}
    for key, in sorted(plans):
        item = items[key][1]
        identifier = key.split(":", 2)[2]
        prefix = identifier.removesuffix(".md").partition("-")[0]
        by_prefix[prefix].append(key)
        tested.extend(item["test_evidence"])
        targets = [value.rstrip("/") for value in item["rust_targets"]]
        candidates = sorted(feature for feature, paths in features.items()
                            if any(t == p.rstrip("/") or t.startswith(p.rstrip("/") + "/")
                                   or p.startswith(t + "/") for t in targets for p in paths))
        path_edges[key] = {"plan_ref": item["plan_ref"], "targets": item["rust_targets"],
                           "features": candidates, "status": "open"}
    require(sum(bool(edge["features"]) for edge in path_edges.values()) == 310
            and len(tested) == 361 and len({edge["plan_ref"] for edge in path_edges.values()}) == 73,
            "report.coverage: plans exact source references")
    require(Counter({prefix: len(keys) for prefix, keys in by_prefix.items()}) == {
        "p0": 9, "p1": 10, "p2": 9, "p3": 70, "p4": 24, "p5": 11, "p6": 18, "p7": 51, "p7b": 8,
        "p8": 2, "p9": 4, "p10": 1, "px": 11, "w0": 15, "run00": 7, "run04": 8, "run05": 9,
        "run06a": 9, "run09": 27, "run10": 9, "run11": 13, "run12": 11, "run13": 11,
    }, "report.coverage: plans prefix partition")
    report["plans"].update(plan_prefixes=dict(by_prefix), target_candidates=path_edges)
    runtime = members("vemna-cli") | members("vemna-core-services") | members("vemna-inventory-reconcile")
    replacements = gates(("storage", "workflow"))
    ownership("runtime", 9, {"retained": ("capabilities", runtime),
                            "exclusions": ("capabilities", replacements),
                            "replacements": ("replacements", replacements)},
              dict(retained=292, exclusions=23, replacements=23))
    report["runtime"]["capability_subgroups"] = partition("runtime", cap_lines, runtime, {
        "Entry": "457-458 478 525-526 544 548 588 615 721 1191 1232",
        "Config": "421 472 479 485 589 683 752 767 1189 1231 1235-1237",
        "Plan": "433 455 462 603-610 631 710 724-725 728 735-736 742 770 776",
        "Run": "441 491 528 545 587 696-698 705 708 723 726 729 733 741 746 750-751 760 778 1186",
        "Catalog": "418 546-547 571-583 626 707 711-720 744 754 775 1194",
        "Journal": "420 430 443 534 538-539 551 612-613 676-678 706 737 1233",
        "Session": "431 434-435 475 532 535-537 540-541 722 755",
        "Work": "481-483 486-490 563-566 623 675 682 684-688 699 740 747 759 1188 1190",
        "Retention": "415 437 445-448 470 567 590 630 689-694 709 727 1184 1228",
        "Package": "456 533 549-550 552-555 562 625",
        "Execution": "416-417 429 439 449 473-474 542 570 629 674 680 731-732 734 745 763 766 777 1183 1187",
        "Provider": "529 594-602 672-673 700-702 738 756-757 761",
        "Plugin": "432 436 438 440 442 444 450-454 460-461 463-468 484 561 568-569 584-586 730 748 762 764-765 1185 1229",
        "Service": "424 459 471 477 543 616 619 621-622 679 703-704 743 753 758 768 774 1238",
        "Events": "422-423 425-428 476 527 611 617 620 681 695",
        "Observe": "469 624 628 739 749 769",
    })
    server = {key for key in service if key[0].endswith("/p6-server-http-graphql.md")}
    plugin = service.keys() - server
    ownership("service", 9, {"server": ("service", server), "plugin": ("service", plugin)}, dict(server=62, plugin=48))
    by_gate = {}
    gate_order = ("records", "dispatch", "build", "replay", "provider", "entry", "catalog")
    for family, keys, counts in (
        ("server", server, (0, 21, 18, 16, 0, 6, 1)), ("plugin", plugin, (27, 2, 4, 0, 14, 0, 1)),
    ):
        for gate, count in zip(gate_order, counts, strict=True):
            selected = sorted(key for key in keys if service[key].values[-1] == gate)
            require(len(selected) == count, f"report.coverage: service {family}.{gate}")
            by_gate[f"{family}.{gate}"] = selected
    report["service"]["source_gate_keys"] = by_gate
    return report


def index_reverse(records, operations, branches, relation):
    edges = defaultdict(list)
    for row in records["capabilities"]:
        for scenario in row["scenarios"]:
            edges[scenario["reference"]].append([scenario["include"], row["key"][0], scenario["index"],
                                                   scenario["reference"]])
    require(sorted(edge for group in edges.values() for edge in group) == relation,
            "reverse.missing: original scenario occurrence")
    historical = defaultdict(list)
    for row in records["capabilities"]:
        key, = row["key"]
        if key.startswith("cli:"):
            historical[capability_cli(key)].append(["capabilities", row["key"]])
    for row in records["cli-differences"]:
        historical[row["key"][1]].append(["cli-differences", row["key"]])
    current = defaultdict(lambda: {"registry": [], "dispatch": []})
    for entry in operations:
        for item in entry["prefixes"]:
            current[item["spelling"]]["registry"].append(entry["id"])
    for entry in branches:
        for item in entry["prefixes"]:
            current[item["spelling"]]["dispatch"].append(entry["order"])
    return {"scenarios": dict(edges), "commands": [
        {"command": spelling, "original": historical[spelling], **current[spelling],
         "status": "open"} for spelling in sorted(current.keys() | historical.keys())]}


def task_witnesses(sources):
    tasks = tomllib.loads(sources.read("mise.toml"))["tasks"]
    registrations = tasks["test"]["depends"]
    result = {}
    for key, spec in sorted(WITNESSES.items()):
        if not spec.path.startswith(("tests/", "odin/")):
            continue
        stem = spec.path.removesuffix("/check.py")
        options = {spec.path}
        if spec.path.endswith("_test.odin"):
            options.add(str(PurePosixPath(spec.path).parent))
        if spec.path.endswith("/check.py"):
            options.add(stem)
        locations = []
        for name, task in tasks.items():
            if not name.startswith(("test:", "verify:")):
                continue
            runs = task.get("run", [])
            if isinstance(runs, str):
                runs = [runs]
            if any(re.search(r"(?<![\w/.-])" + re.escape(path) + r"(?![\w/.-])", run)
                   for path in options for run in runs):
                locations.append({"task": name, "aggregate": name in registrations,
                                  "depends": task.get("depends", []), "selection": "literal candidate"})
        result[key] = {"path": spec.path, "first": spec.first, "last": spec.last, "sha256_prefix": spec.sha,
                       "claim": spec.claim, "task_candidates": locations, "result": "open"}
    return result


def reconcile(sources=None):
    sources = sources or Sources()
    ledgers = {name: parse_rows(name, sources.read(f"docs/migration/{name}.tsv"), schema)
               for name, schema in SCHEMAS.items()}
    assignments = parse_rows("assignments", sources.read("docs/migration/assignments.tsv"), ASSIGNMENTS)
    references = parse_rows("references", sources.read("docs/migration/references.tsv"), REFERENCES)
    base = RustTree(DESIGN_BASE)
    bound_sources(sources, base)
    triage = triage_bindings(sources, ledgers, assignments, references)
    tree = RustTree()
    items, frozen = pinned_capabilities(tree, ledgers["capabilities"])
    scenario_relation = pinned_scenarios(items)
    rust_diff = pinned_differences(tree, ledgers["cli-differences"])
    owners = plans(sources, ledgers, tree, references)
    # Use the historical owner/vocabulary check alongside the stricter parser.
    if not sources.overrides:
        with redirect_stdout(io.StringIO()):
            inventory.check_replacements([row.values for row in ledgers["capabilities"].values()], DOCS)
    gates = scenarios(sources)
    definitions = tree.index_tests()

    ordered, table_count = registry(sources)
    routes = dispatch(sources)
    check_appended_dispatch(sources, routes)
    selectors = Selectors(sources)
    registry_index = defaultdict(list)
    for entry in ordered:
        for command in command_prefixes(entry.syntax):
            registry_index[command].append(f"{entry.identifier} ({entry.refs[0]})")
    special = special_cli(sources, routes, registry_index)
    special.update({command.replace("noko gql ", "noko graphql "): value
                    for command, value in tuple(special.items()) if command.startswith("noko gql ")})
    worker = select_route(routes, "workerhost . process_main", ("worker",))
    for command in ("noko worker", "noko worker status"):
        special[command] = (worker.ref, [witness(sources, WITNESSES["worker-parse"])], [], [], [],
                            "Root dispatch exists but this spelling reaches usage. Compare inspect with the "
                            "legacy action and verify remote-only placement, lease loss and no local fallback.")
    exact, parent = cli_join(ledgers["capabilities"], ledgers["cli-differences"])
    hist_cli = {capability_cli(identifier) for identifier in items if identifier.startswith("cli:")}
    hist_cli.update(command for _, command in rust_diff)
    dispatch_paths = {path for route in routes for path in route.paths}

    groups = defaultdict(list)
    for identifier, (name, gate, _) in owners.items():
        groups[name, gate].append(identifier)
    obligations = [
        dict(ledger=name, gate=gate, members=sorted(members), source=ref,
             prerequisite=prerequisite.strip(), scenario=scenario.strip())
        for (name, gate), members in sorted(groups.items())
        for ref, prerequisite, scenario in (owners[members[0]][2],)
    ]
    for gate, (ref, scenario) in sorted(gates.items()):
        members = sorted(row.key for row in ledgers["service"].values() if row.values[-1] == gate)
        obligations.append(dict(ledger="service", gate=gate, members=members, source=ref, scenario=scenario))

    operations = [
        dict(ordinal=i, id=entry.identifier, enum=entry.symbol, group=entry.group, syntax=entry.syntax, source=entry.refs,
             prefixes=[dict(spelling=path, historical=path in hist_cli, literal_branch=path in dispatch_paths)
                       for path in command_prefixes(entry.syntax)])
        for i, entry in enumerate(ordered)
    ]
    branches = [
        dict(order=i, line=route.line, source=route.ref, conditions=route.predicates, exit=route.exit,
             prefixes=[dict(spelling=path, discovery=path in registry_index, historical=path in hist_cli)
                       for path in route.paths])
        for i, route in enumerate(routes, 1)
    ]
    for key in ("hook_main", "hookcli . process_main"):
        route = select_route(routes, key, ("hook",))
        # Record both branches even when the legacy vendor leaf only uses one.
        branches[routes.index(route)]["hook_path"] = "intake" if key == "hook_main" else "vendor"

    records = {}
    for name, rows in ledgers.items():
        records[name] = []
        for key, row in sorted(rows.items()):
            if name == "capabilities":
                identifier, = key
                ref, item = items[identifier]
                targets, plan, tests = rust_refs(tree, item, definitions)
                owner = owners.get(identifier)
                hint = assignments.get((name, identifier))
                current = capability_consumer(identifier, owner, sources, registry_index, routes, special, selectors)
                include = ref.rsplit(":", 1)[0].removeprefix(AUDIT)
                original_scenarios = [dict(rust_scenario(tree, definitions, test), include=include, index=index)
                                      for index, test in enumerate(item["test_evidence"])]
                for scenario in original_scenarios:
                    scenario["consumer"] = {
                        "branch": current.get("branch"),
                        "assertion_candidates": [*current.get("positive", []), *current.get("refusal", [])],
                        "reason_open": current.get("next_check"),
                    }
                evidence = dict(pinned_trace=ref, pinned_targets=targets, pinned_plan=plan, pinned_tests=tests,
                                original_targets=item["rust_targets"], scenarios=original_scenarios,
                                required_routes=row.values[4].split(","),
                                scenario=owner, triage=hint.values[2] if hint else None, current=current)
            elif name in ("replacements", "deferred"):
                identifier, = key
                _, gate, (ref, _, _) = owners[identifier]
                pending = "Run the scenario for this exact historical obligation with success, failure and resulting state."
                if name == "deferred":
                    pending += " Record results from the installed client."
                if identifier == "cli:ask":
                    pending += " Race confirm and dismiss. A changed proposal or target must refuse before effect."
                if identifier == "subsystem:RielaApp":
                    pending += " Exercise installed window activation, run cancellation, reopen, focus, Japanese input and quit."
                evidence = dict(gate=gate, scenario=ref, missing=["consumer parity"], next_check=pending)
            elif name == "service":
                path, line = key
                gate = row.values[-1]
                original, continuation, later, note = historical_service(tree, sources, path, line)
                candidates = []
                if line == 903 and path.endswith("/p6-server-http-graphql.md"):
                    candidates.append(witness(sources, WITNESSES["worker-drain"]))
                if line == 1162 and path.endswith("/p6-plugin-host-catalog.md"):
                    candidates.extend(witness(sources, WITNESSES[key]) for key in ("gather-case", "gather-unit"))
                evidence = dict(scenario=gates[gate][0], original=original, continuation=continuation,
                                later=later, candidates=candidates,
                                missing=["checkbox parity"], next_check=note)
            else:
                _, command = key
                identifier = exact.get(key) or parent.get(key)
                relation = "exact" if key in exact else "parent only" if key in parent else "absent"
                capability_line = ledgers["capabilities"][(identifier,)].line if identifier else None
                refs = [rust_diff[key], *difference_refs(tree, command)]
                if command == CURSOR:
                    refs.append(items[identifier][0])
                hint = assignments.get((name, command))
                evidence = dict(pinned=refs, link=dict(relation=relation, id=identifier, line=capability_line),
                                triage=hint.values[2] if hint else None,
                                current=current_cli(command, registry_index, routes, special, owners.get(identifier), selectors))
                if command == CURSOR:
                    evidence["pinned_cursor_scenario"] = rust_scenario(
                        tree, definitions, "noko::integration cli_workflow_versions::workflow_versions_paging_and_usage")
            records[name].append(record(row, **evidence))

    report = {
        "schema": 1,
        "pin": PIN,
        "design_base": DESIGN_BASE,
        "ledgers": records,
        "obligations": obligations,
        "parity": parity_populations(sources, ledgers, exact, items),
        "triage": triage,
        "reverse": index_reverse(records, operations, branches, scenario_relation),
        "witnesses": task_witnesses(sources),
        "frozen": {"ids": frozen["ids"], "surface_cli": frozen["surface_cli"], "addons": frozen["addons"],
                   "additions": sorted(items.keys() - set(frozen["ids"]))},
        "operator": operations,
        "dispatch": branches,
        "inputs": {
            "checkout": {path: digest(content) for path, content in sorted(sources.inputs.items())},
            "rust": {path: digest(content) for path, content in sorted(tree.sources.items())},
        },
        "counts": dict(frozen_ids=len(frozen["ids"]), frozen_cli=len(frozen["surface_cli"]),
                       operator_table=table_count, projections=len(operations) - table_count,
                       exact_cli_difference=len(exact), parent_cli_difference=len(parent),
                       unmapped_cli_difference=len(rust_diff) - len(exact) - len(parent)),
    }
    data = encode(report)
    decoded = json.loads(data)
    check_round_trip(decoded, ledgers)
    return decoded


def difference_refs(tree, command):
    refs = {
        CURSOR: {"src/commands/workflow/versions.rs": (), "tests/integration/cli_workflow_versions.rs": (7, 45, 101)},
        PROVIDER_SAVE: {"src/cli/mod.rs": (190, 409), "src/commands/catalog.rs": (95, 128, 247)},
        "noko model show": {"src/cli/mod.rs": (190, 403), "src/commands/catalog.rs": (87, 195)},
        "noko hook gemini": {"src/commands/hook.rs": (23, 28, 46, 67)},
    }.get(command, {})
    if command.startswith("noko gql "):
        refs = {"src/commands/services/graphql.rs": (50, 57, 78, 131, 142)}
    tree.load(refs)
    return [tree.locate(ref) for path, lines in refs.items()
            for ref in ([f"{path}:{line}" for line in lines] if lines else [path])]


def capability_consumer(identifier, owner, sources, registry_index, routes, special, selectors):
    if identifier.startswith("cli:"):
        return current_cli(capability_cli(identifier), registry_index, routes, special, owner, selectors)
    current = dict(interface="unresolved", missing=["specific consumer", "positive", "refusal"],
                   next_check="Identify the specific consumer from the pinned target and scenario. "
                              "Require evidence at its service or installed-client boundary.")
    if identifier == "subsystem:RielaGraphQL":
        return dict(interface="HTTP service library candidate", handlers=[
                        sources.span("odin/webdispatch/registry.odin", 205, 241),
                        sources.span("odin/webdispatch/dispatch.odin", 168, 192)],
                    positive=[sources.span("odin/webdispatch/dispatch_test.odin", 122, 137)],
                    refusal=[sources.span("odin/webdispatch/dispatch_test.odin", 162, 180)],
                    missing=["server grant", "linked launch refusal", "consumer parity"],
                    next_check="Compare exact server grants and linked launch refusal. "
                               "Run verify:graphql-public-dispatch and the consuming server fixture.")
    if owner:
        current["next_check"] = f"Run the {owner[0]}/{owner[1]} scenario for the original behavior and failure."
    if identifier == "subsystem:RielaApp":
        current.update(interface="installed client", missing=["installed lifecycle", "installed input"],
                       next_check=current["next_check"] + " Verify installed shell, lifecycle and input.")
    return current


def baseline(report):
    groups = {**report["ledgers"], **{name: report[name] for name in
              ("operator", "dispatch", "obligations", "parity", "triage", "reverse", "witnesses", "frozen", "inputs", "counts")}}
    # The source hashes in the artifact include the current task file. Its
    # unrelated tasks can grow independently of this reviewed record set.
    groups["inputs"] = {**groups["inputs"], "checkout": {
        key: value for key, value in groups["inputs"]["checkout"].items() if key != "mise.toml"}}
    return {name: digest(encode(value)) for name, value in groups.items()}


def compare_report(report, path=REPORT):
    require(path.is_file(), f"report.missing: report is missing: {path}")
    document = path.read_text(encoding="utf-8")
    findings, marker, table = document.partition("\n| Group | SHA-256 |\n")
    require(marker, "report.stale: report differs: missing digest table")
    entries = re.findall(r"(?m)^\| ([a-z-]+) \| `([0-9a-f]{64})` \|$", table)
    reviewed = dict(entries)
    require(len(entries) == len(reviewed), "duplicate report digest group")
    current = {**baseline(report), "findings": digest(findings)}
    changed = sorted(name for name in reviewed.keys() | current.keys() if reviewed.get(name) != current.get(name))
    require(not changed, f"report.stale: report differs in groups: {', '.join(changed)}")


def validate_results(report):
    ledgers = report["ledgers"]
    for name, rows in ledgers.items():
        for row in rows:
            require(row["status"] == "open" and row.get("current", {}).get("status", "open") == "open",
                    f"result.unwitnessed: {name} {row['key']!r}")
    capabilities = {row["key"][0]: row for row in ledgers["capabilities"]}
    for row in ledgers["cli-differences"]:
        gap, command = row["key"]
        require(command.startswith("noko "), f"difference.command: {command}")
        require(gap in {"missing_catalog_paths", "uncatalogued_live_leaves"}, f"difference.gap: {command}")
        projected = "cli:" + command.removeprefix("noko ")
        expected = "exact" if projected in capabilities else "parent only" if command == CURSOR else "absent"
        identifier = projected if expected == "exact" else "cli:workflow versions" if command == CURSOR else None
        line = capabilities[identifier]["line"] if identifier else None
        require(row["link"] == {"relation": expected, "id": identifier, "line": line},
                f"difference.join: {(gap, command)!r}")
        if command == PROVIDER_SAVE:
            require(not row["current"]["positive"], f"result.unwitnessed: {command}")
    gates = defaultdict(set)
    for name in ("replacements", "deferred", "service"):
        for row in ledgers[name]:
            gate = row["values"][0 if name == "deferred" else -1]
            keys = row["key"]
            gates[name, gate].add(tuple(keys) if name == "service" else keys[0])
    for group in report["obligations"]:
        key = group["ledger"], group["gate"]
        actual = [tuple(value) for value in group["members"]] if key[0] == "service" else group["members"]
        require(key in gates and len(actual) == len(set(actual)) and set(actual) == gates[key],
                f"reverse.missing: obligation {key!r}")
        del gates[key]
    require(not gates, f"reverse.missing: obligation {min(gates) if gates else ''!r}")
    require(set(report["parity"]) == {"authority", "cli", "clients", "integrations", "plans", "runtime", "service", "topics"},
            "report.coverage: parity partitions")
    reverse = report["reverse"]["scenarios"]
    edges = sorted(edge for found in reverse.values() for edge in found)
    if digest(encode(edges).removesuffix("\n")) != SCENARIO_RELATION:
        expected = sorted([scenario["include"], row["key"][0], scenario["index"], scenario["reference"]]
                          for row in report["ledgers"]["capabilities"] for scenario in row["scenarios"])
        missing = sorted(set(map(tuple, edges)) ^ set(map(tuple, expected)))
        raise ValueError(f"reverse.missing: {missing[0] if missing else 'original scenario relation'}")


def main():
    try:
        os.umask(0o077)
        report = reconcile()
        validate_results(report)
        compare_report(report)
        require(encode(report) == encode(reconcile()), "repeat.changed: independent ledger reads")
        # Use the commit object reader for the checked head as well. The object
        # header yields the commit identity without executing Git configuration.
        header = git("cat-file", "--batch-check", stdin=b"HEAD\n").split()
        require(len(header) == 3 and header[1] == b"commit", "pin.mismatch: HEAD")
        report["commit"] = header[0].decode("ascii")
        report["audit_inputs"] = {
            name: digest((ROOT / name).read_bytes())
            for name in ("mise.toml", "scripts/migration/audit_ledger.py", "scripts/migration/test_audit_ledger.py",
                         "scripts/migration_inventory.py", "docs/migration/noko-p3-ledger-discrepancies.md",
                         "docs/migration/noko-p3-evidence.md")
        }
        data = encode(report).encode("utf-8")
        folder = Path(tempfile.mkdtemp(prefix="ledger.", dir=(ROOT / ".raven").resolve(strict=True)))
        path = folder / "audit.json"
        temporary = path.with_suffix(".part")
        with temporary.open("xb") as output:
            output.write(data)
        temporary.replace(path)
        print(f"Ledger audit: {path}  SHA-256 {digest(data)}", flush=True)
        for name, rows in report["ledgers"].items():
            print(f"{name}: {len(rows)} accounted for, {sum(row['status'] == 'open' for row in rows)} open")
        print(f"Total: {sum(map(len, report['ledgers'].values()))} records")
        print("Open findings include cursor paging parity, the provider save spelling gap, ask decision races, "
              "installed RielaApp, server shutdown and Gather recovery.")
    except (ValueError, OSError, KeyError, IndexError, TypeError, subprocess.SubprocessError) as error:
        print(f"migration ledger: {error}", file=sys.stderr)
        if isinstance(error, subprocess.CalledProcessError) and error.stderr:
            print(error.stderr.decode("utf-8", errors="replace").strip(), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
