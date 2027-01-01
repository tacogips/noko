"""verify:check-modes: only the release run compiles optimized code.

It compiles nothing. It tests the mode helper in both forms, scans every check
script and mise task, and runs built-in bad and clean controls through the same
scan. Rules (see docs/migration/noko-check-modes.md):

R1 no optimized flag outside the helper or a release guard
R2 no `speed` label outside the helper, a release guard or a len(...) > 1 guard
R3 every compile command names a mode. A shell command that passes "$@" and names
   none is accepted only inside a function, and then every call of that function,
   also from a file that sources it, names one. A wrapper that is never called fails
R4 no check uses the product build .raven/bin/noko or depends on build:noko
R5 a file that uses the helper imports or sources it
R6 no command names its mode twice (odin refuses a repeated flag): two of -o:,
   $check_plain or a variable holding one in shell, two of -o:, plain() or tool()
   in one Python argv. -debug with one -o: is valid
R7 no fixed count of builds: a collection filled from select() or given() is not
   compared with 2, not indexed with 1 outside a len(...) > 1 or release guard,
   and not indexed modulo 2
R8 deliberate faults are guarded by the shared controls switch
R9 each test or verify task retains a real command with controls off

R7 does not see argument positions between a parent script and its child; only
running the default mode proves those.
"""

import ast
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import tomllib

import control_rule

ROOT = Path(__file__).resolve().parents[1]
SKIPPED = ("vendor", "docs", ".riela", ".agents", ".claude", ".codex")
MINIMUM_COMMANDS = 500
OPTIMIZED = re.compile(r"-o:(speed|size|aggressive|minimal)")
SPEED_WORD = re.compile(r"(?<![A-Za-z0-9_])speed(?![A-Za-z0-9_])")
NOKO = ".raven/bin/noko"
FLAGGED = re.compile(r"-o:|(?<![\w-])-debug\b|\$\{?check_plain\b")
OPTIMIZATION = re.compile(r"-o:|\$\{?check_plain\b")
ALL_ARGUMENTS = re.compile(r"\$@|\$\{@")
FUNCTION = re.compile(r"^(\s*)([A-Za-z_]\w*)\s*\(\)\s*[({]")
COMPILE_LINE = re.compile(r"(?<![\w./-])odin (build|run|test)(?![\w-])")
FLAG_NAMES = re.compile(r"mode(?!l)|flag|opt|extra", re.I)
PRODUCT_TASKS = ("build:noko", "build:noko-storage", "build:noko-app")

# (file or task, rule, reason). Every entry must match something.
def exempt(where, rules, reason):
    return [(where, rule, reason) for rule in rules.split()]


EXEMPTIONS = [
    *exempt("build:noko", "R1 R4", "the product build that users start"),
    *exempt("build:noko-storage", "R1 R4", "the product build that users start"),
    *exempt("release:cli", "R1 R4", "the release build that users install"),
    *exempt("build:noko-app", "R1 R4", "the product build that users start"),
    *exempt("scripts/check-modes.sh", "R1 R2 R4", "the shell helper itself decides the modes"),
    *exempt("scripts/check_modes.py", "R1 R2 R4", "the helper itself decides the modes"),
    *exempt("scripts/verify_check_modes.py", "R1 R2 R4", "the checker names what it forbids, and its bad controls"),
    *exempt("scripts/noko_artifact.py", "R1 R2", "it parses the flag of the command it receives"),
    *exempt("tests/noko_artifact/check.py", "R1", "fake compiler: -o:speed is test data"),
    *exempt("tests/cli_verification/check.py", "R1 R2", "it tests command lists and compiles nothing"),
    *exempt("tests/parallel/check.py", "R1 R2", "it tests command lists and compiles nothing"),
    *exempt("tests/cli_verification/matrix.py", "R2", "a plan of names; the modes come from the helper"),
    *exempt("tests/window_verification/check.py", "R1 R2", "it tests command lists and compiles nothing"),
    *exempt("tests/window_verification/plan.py", "R1 R2", "builds a plan for the modes it is given"),
    *exempt("tests/native_parity/builds.py", "R1 R2 R3 R4", "release build ownership data; callers pass its mode table"),
    *exempt("scripts/check-workflow-roles.py", "R2", "speed is a provider key there"),
]


def optimized_label(text):
    return text in ("speed", "-o:speed") or text.endswith("-speed")


class Scan:
    def __init__(self):
        self.problems = []
        self.commands = 0
        self.wrappers = []  # (where, line, name, names its own mode, text)
        self.calls = []  # (where, line, name, sourced files, mode count, names a mode, text)

    def report(self, where, line, rule, text):
        self.problems.append((where, line, rule, text.strip()[:120]))

    def sourced_names(self, sources):
        return {item[2] for item in self.wrappers if item[0] in sources}

    def finish(self):
        """Match every call of a shell function with the wrapper it runs."""
        used = set()
        for where, line, name, sources, count, named, text in self.calls:
            found = [item for item in self.wrappers if item[2] == name and item[0] == where] or \
                [item for item in self.wrappers if item[2] == name and item[0] in sources]
            for item in found:
                used.add(item[:3])
                if not item[3] and not named:
                    self.report(where, line, "R3", text)
                elif count > 1 or (item[3] and count):
                    self.report(where, line, "R6", text)
        for where, line, name, own, text in self.wrappers:
            if not own and (where, line, name) not in used:
                self.report(where, line, "R3", f"wrapper {name} is never called: {text}")


# Python

def is_helper(node, name=None):
    return (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
            and isinstance(node.func.value, ast.Name) and node.func.value.id == "check_modes"
            and (name is None or node.func.attr == name))


def is_many_guard(test):
    return (isinstance(test, ast.Compare) and isinstance(test.left, ast.Call)
            and isinstance(test.left.func, ast.Name) and test.left.func.id == "len"
            and len(test.ops) == 1 and isinstance(test.ops[0], ast.Gt)
            and isinstance(test.comparators[0], ast.Constant) and test.comparators[0].value == 1)


def docstrings(tree):
    found = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            body = node.body
            if body and isinstance(body[0], ast.Expr) and isinstance(body[0].value, ast.Constant):
                found.add(id(body[0].value))
    return found


def constants(tree):
    """Module level names bound once to a string or a list or tuple of strings."""
    found = {}
    for node in tree.body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            found[node.targets[0].id] = node.value
    # A name assigned anywhere else counts only when every value it gets names a mode.
    local = {}
    for node in ast.walk(tree):
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            local.setdefault(node.targets[0].id, []).append(node.value)
    for name, values in local.items():
        if name not in found and all(names_mode(value, {}) for value in values):
            found[name] = values[0]
    return found


def names_mode(node, module, seen=()):
    """Whether this argv element can carry the mode of the command."""
    if isinstance(node, ast.Constant):
        return isinstance(node.value, str) and (node.value.startswith("-o:") or node.value == "-debug")
    if isinstance(node, ast.JoinedStr):
        first = node.values[0] if node.values else None
        return isinstance(first, ast.Constant) and str(first.value).startswith("-o:")
    if isinstance(node, ast.Starred):
        return names_mode(node.value, module, seen)
    if is_helper(node, "plain") or is_helper(node, "tool"):
        return True
    if isinstance(node, (ast.List, ast.Tuple)):
        return any(names_mode(item, module, seen) for item in node.elts)
    if isinstance(node, ast.Name):
        if node.id in module and node.id not in seen:
            return names_mode(module[node.id], module, (*seen, node.id))
        return bool(FLAG_NAMES.search(node.id))
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
        return False  # a path, whatever its parts are called
    if isinstance(node, (ast.Subscript, ast.Attribute, ast.IfExp, ast.BinOp, ast.Call)):
        return bool(FLAG_NAMES.search(ast.unparse(node)))
    return False


def names_odin(node):
    """The compiler: the word, or a variable or lookup named for it."""
    if isinstance(node, ast.Constant):
        return node.value == "odin"
    return isinstance(node, ast.Name) and node.id.lower() in ("odin", "odin_bin", "compiler")


def strings_in(node):
    return [item.value for item in ast.walk(node)
            if isinstance(item, ast.Constant) and isinstance(item.value, str)]


def checked_entry_names_mode(node):
    return (any(value in ("-o:none", "-debug") for value in strings_in(node))
            or any(is_helper(item, "plain") or is_helper(item, "tool") for item in ast.walk(node)))


def table_problems(table):
    """A table passed to select: the checked entries of a flag table need a flag."""
    if isinstance(table, ast.Dict):
        entries = [(key.value, value) for key, value in zip(table.keys, table.values)
                   if isinstance(key, ast.Constant)]
    elif isinstance(table, (ast.Tuple, ast.List)):
        entries = [(item.elts[0].value, item) for item in table.elts
                   if isinstance(item, (ast.Tuple, ast.List)) and item.elts
                   and isinstance(item.elts[0], ast.Constant)]
    else:
        return []
    flag_table = any(isinstance(label, str) and optimized_label(label)
                     and any(value.startswith("-o:") for value in strings_in(value_node))
                     for label, value_node in entries)
    if not flag_table:
        return []
    return [(value_node, label) for label, value_node in entries
            if not optimized_label(str(label)) and not checked_entry_names_mode(value_node)]


def assignments(tree):
    found = {}
    for node in ast.walk(tree):
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            found.setdefault(node.targets[0].id, []).append(node.value)
    return found


def elements(node, names, seen=()):
    """The argv elements an expression expands to, with splatted names resolved."""
    if isinstance(node, (ast.List, ast.Tuple)):
        return [item for element in node.elts for item in elements(element, names, seen)]
    if isinstance(node, ast.Starred):
        return elements(node.value, names, seen)
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
        return elements(node.left, names, seen) + elements(node.right, names, seen)
    if isinstance(node, ast.Name) and node.id in names and node.id not in seen:
        values = [elements(value, names, (*seen, node.id)) for value in names[node.id]]
        return min(values, key=mode_count)
    return [node]


def mode_count(items):
    total = 0
    for item in items:
        first = item.values[0] if isinstance(item, ast.JoinedStr) and item.values else item
        if isinstance(first, ast.Constant) and str(first.value).startswith("-o:"):
            total += 1
        elif is_helper(item, "plain") or is_helper(item, "tool"):
            total += 1
    return total


def compiles(items):
    return any(names_odin(items[index]) and isinstance(items[index + 1], ast.Constant)
               and items[index + 1].value in ("build", "run", "test") for index in range(len(items) - 1))


def dotted(node):
    if isinstance(node, ast.Name):
        return node.id
    if isinstance(node, ast.Attribute):
        base = dotted(node.value)
        return f"{base}.{node.attr}" if base else None
    return None


def mode_collections(tree):
    """Names whose length follows the number of selected modes."""
    found = set()

    def selected(node):
        return any(is_helper(item, "select") or is_helper(item, "given") or dotted(item) in found
                   for item in ast.walk(node))

    def whole(node):
        if is_helper(node, "select") or is_helper(node, "given"):
            return True
        if isinstance(node, (ast.ListComp, ast.DictComp, ast.SetComp, ast.GeneratorExp)):
            return selected(node.generators[0].iter)
        return (isinstance(node, ast.Call) and dotted(node.func) in ("list", "tuple", "dict", "sorted")
                and bool(node.args) and selected(node.args[0]))

    for _ in range(4):
        for node in ast.walk(tree):
            if isinstance(node, ast.Assign) and whole(node.value):
                found.update(filter(None, map(dotted, node.targets)))
            if isinstance(node, ast.For) and selected(node.iter):
                for item in ast.walk(node):
                    if (isinstance(item, ast.Call) and isinstance(item.func, ast.Attribute)
                            and item.func.attr in ("append", "add", "extend")):
                        found.add(dotted(item.func.value))
                    if isinstance(item, ast.Assign):
                        found.update(dotted(target.value) for target in item.targets
                                     if isinstance(target, ast.Subscript))
        found.discard(None)
    return found


def fixed_count(node, collections, guarded):
    """R7: this node assumes that two builds exist."""
    if isinstance(node, ast.Compare) and isinstance(node.ops[0], (ast.Eq, ast.NotEq)):
        left, right = node.left, node.comparators[0]
        return (isinstance(left, ast.Call) and dotted(left.func) == "len" and bool(left.args)
                and dotted(left.args[0]) in collections
                and isinstance(right, ast.Constant) and right.value == 2)
    if isinstance(node, ast.Subscript) and dotted(node.value) in collections:
        index = node.slice
        if isinstance(index, ast.BinOp) and isinstance(index.op, ast.Mod):
            return isinstance(index.right, ast.Constant) and index.right.value == 2
        return (isinstance(index, ast.Constant) and type(index.value) is int and index.value == 1
                and dotted(node.value) not in guarded)
    return False


def scan_python(scan, where, text):
    tree = ast.parse(text)
    skip = docstrings(tree)
    module = constants(tree)
    lines = text.splitlines()
    names = assignments(tree)
    collections = mode_collections(tree)
    imported = any(isinstance(node, ast.Import) and any(a.name == "check_modes" for a in node.names)
                   for node in ast.walk(tree))

    def line_of(node):
        return lines[node.lineno - 1]

    def visit(node, helper, release, many, guarded_names=frozenset()):
        if not (helper or release) and fixed_count(node, collections, guarded_names):
            scan.report(where, node.lineno, "R7", line_of(node))
        if isinstance(node, (ast.List, ast.Tuple)) or \
                (isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add)):
            expanded = elements(node, names)
            if compiles(expanded) and mode_count(expanded) > 1:
                scan.report(where, node.lineno, "R6", line_of(node))
        if isinstance(node, ast.Constant) and isinstance(node.value, str) and id(node) not in skip:
            if OPTIMIZED.search(node.value) and not (helper or release):
                scan.report(where, node.lineno, "R1", line_of(node))
            elif optimized_label(node.value) and not node.value.startswith("--") and not (helper or release or many):
                scan.report(where, node.lineno, "R2", line_of(node))
            if NOKO in node.value:
                scan.report(where, node.lineno, "R4", line_of(node))
        items = node.elts if isinstance(node, (ast.List, ast.Tuple)) else \
            node.args if isinstance(node, ast.Call) else []
        for index in range(len(items) - 1):
            second = items[index + 1]
            if (names_odin(items[index]) and isinstance(second, ast.Constant)
                    and second.value in ("build", "run", "test") and len(items) > index + 2):
                scan.commands += 1
                if not any(names_mode(item, module) for item in items[index + 2:]):
                    scan.report(where, node.lineno, "R3", line_of(node))
        if is_helper(node, "select") and node.args:
            table = node.args[0]
            if isinstance(table, ast.Name):
                table = module.get(table.id, table)
            for value_node, label in table_problems(table):
                scan.report(where, value_node.lineno, "R3", f"entry {label!r} of a select table names no mode")
        if isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name) \
                and node.value.id == "check_modes" and not imported:
            scan.report(where, node.lineno, "R5", line_of(node))
        if isinstance(node, ast.If):
            guarded = release or is_helper(node.test, "release")
            counted = many or is_many_guard(node.test)
            visit(node.test, helper, release, many, guarded_names)
            inner = guarded_names
            if is_many_guard(node.test) and node.test.left.args:
                inner = guarded_names | {dotted(node.test.left.args[0])}
            for child in node.body:
                visit(child, helper, guarded, counted, inner)
            for child in node.orelse:
                visit(child, helper, release, many, guarded_names)
            return
        inside = helper or is_helper(node)
        for child in ast.iter_child_nodes(node):
            visit(child, inside, release, many, guarded_names)

    visit(tree, False, False, False)


# Shell and mise.toml

def logical_lines(text):
    pending, start = "", 0
    for number, line in enumerate(text.splitlines(), 1):
        if not pending:
            start = number
        if line.endswith("\\") and not line.lstrip().startswith("#"):
            pending += line[:-1]
            continue
        yield start, pending + line
        pending = ""
    if pending:
        yield start, pending


def strip_release_expansions(text):
    while (start := text.find("${check_release:+")) >= 0:
        depth, index = 1, start + 2
        while index < len(text) and depth:
            depth += {"{": 1, "}": -1}.get(text[index], 0)
            index += 1
        text = text[:start] + text[index:]
    return text


def strip_comment(text):
    quote = ""
    for index, char in enumerate(text):
        if quote:
            quote = "" if char == quote else quote
        elif char in "'\"":
            quote = char
        elif char == "#" and (index == 0 or text[index - 1] in " \t;"):
            return text[:index]
    return text


def statements(line):
    """Split at unquoted semicolons."""
    quote, current = "", ""
    for char in line:
        if quote:
            quote = "" if char == quote else quote
        elif char in "'\"":
            quote = char
        elif char == ";":
            yield current
            current = ""
            continue
        current += char
    yield current


def scan_shell(scan, where, text, offset=0, task=False):
    lines = [(number, strip_comment(line)) for number, line in logical_lines(text)]
    flag_variables = set()
    for _, line in lines:
        for name, value in re.findall(r"(?<![\w-])([A-Za-z_]\w*)=(\"[^\"]*\"|'[^']*'|[^\s;]*)", line):
            if FLAGGED.search(value) or "$check_flags" in value:
                flag_variables.add(name)
        for name, values in re.findall(r"\bfor ([A-Za-z_]\w*) in ([^;]*)", line):
            if FLAGGED.search(values) or "$check_flags" in values:
                flag_variables.add(name)
    optimized_variables = set()
    for _ in range(3):
        for _, line in lines:
            pairs = re.findall(r"(?<![\w-])([A-Za-z_]\w*)=(\"[^\"]*\"|'[^']*'|[^\s;]*)", line)
            pairs += re.findall(r"\bfor ([A-Za-z_]\w*) in ([^;]*)", line)
            for name, value in pairs:
                value = strip_release_expansions(value)
                if set(re.findall(r"\$\{?([A-Za-z_]\w*)", value)) & flag_variables:
                    flag_variables.add(name)
                if OPTIMIZATION.search(value) or set(re.findall(r"\$\{?([A-Za-z_]\w*)", value)) & optimized_variables:
                    optimized_variables.add(name)

    def mode_count_of(command):
        visible = strip_release_expansions(command)
        return len(OPTIMIZATION.findall(visible)) + sum(
            name in optimized_variables for name in re.findall(r"\$\{?([A-Za-z_]\w*)", visible))

    def names_a_mode(command):
        return bool(FLAGGED.search(command) or set(re.findall(r"\$\{?([A-Za-z_]\w*)", command)) & flag_variables)

    sources = set(re.findall(r"(?:^|[\s;&(])\.\s+([\w./-]+\.sh)", "\n".join(line for _, line in lines), re.M))
    defined = set(re.findall(r"^\s*([A-Za-z_]\w*)\s*\(\)", "\n".join(line for _, line in lines), re.M))
    # Functions of sourced files are called here too; finish() matches them by name.
    for path in sources:
        source = ROOT / path
        if source.is_file():
            defined |= set(re.findall(r"^\s*([A-Za-z_]\w*)\s*\(\)", source.read_text(), re.M))
    defined |= scan.sourced_names(sources)
    function, guards, sourced = None, [], False
    for number, line in lines:
        position = number + offset
        speed, optimized, unnamed, doubled = False, False, False, False
        opened = FUNCTION.match(line)
        if opened:
            function = (opened.group(2), opened.group(1))
        elif function and line.rstrip() in (function[1] + "}", function[1] + ")"):
            function = None
        for statement in statements(line):
            words = statement.strip()
            while words.split(" ", 1)[0] in ("then", "else", "do", "{"):
                keyword, _, words = words.partition(" ")
                words = words.strip()
                if keyword == "else" and guards:
                    guards[-1] = False
            if words == "fi" or words.startswith(("fi ", "fi)")):
                if guards:
                    guards.pop()
                continue
            if words.startswith("elif ") and guards:
                guards[-1] = False
            if words.startswith("if "):
                guards.append(bool(re.match(r'if \[ -n "\$check_release" \]$', words)))
            released = any(guards)
            if re.match(r"\. +scripts/check-modes\.sh", words):
                sourced = True
            if re.search(r"\$\{?check_(release|controls|modes|flags|tool|plain|noko)\b", words) and not sourced:
                scan.report(where, position, "R5", statement)
            if NOKO in words:
                scan.report(where, position, "R4", statement)
            visible = strip_release_expansions(statement)
            if not released:
                optimized = optimized or bool(OPTIMIZED.search(visible))
                label_free = re.sub(r"(^|\bin |\n)\s*speed\)", " ", visible.strip())
                speed = speed or bool(SPEED_WORD.search(label_free))
            for command in re.split(r"&&|\|\||(?<![>|])\|(?![|])", words):
                if COMPILE_LINE.search(command):
                    scan.commands += 1
                    named = names_a_mode(command)
                    if mode_count_of(command) > 1:
                        doubled = True
                    if function and ALL_ARGUMENTS.search(command):
                        scan.wrappers.append((where, position, function[0], named, command.strip()))
                    elif not named:
                        unnamed = True
                for name in defined:
                    if re.search(rf"(?:^|[(!{{]|\bif\b)\s*{name}(?=\s|$)", command.strip()):
                        scan.calls.append((where, position, name, sources, mode_count_of(command),
                                           names_a_mode(command), command.strip()))
        if optimized:
            scan.report(where, position, "R1", line)
        elif speed:
            scan.report(where, position, "R2", line)
        if unnamed:
            scan.report(where, position, "R3", line)
        if doubled:
            scan.report(where, position, "R6", line)
        if opened and line.rstrip().endswith(("}", ")")):
            function = None


def is_check(name):
    return name == "test" or name.startswith(("test:", "verify"))


def scan_mise(scan, text):
    tasks = tomllib.loads(text).get("tasks", {})
    for name, task in tasks.items():
        run = task.get("run", "")
        for body in run if isinstance(run, list) else [run]:
            scan_shell(scan, name, body, task=True)
        if is_check(name):
            for dependency in task.get("depends", []):
                if dependency in PRODUCT_TASKS:
                    scan.report(name, 0, "R4", f"depends on {dependency}")


def scan_tree(root, files):
    scan = Scan()
    for relative in files:
        path = root / relative
        if not path.is_file():
            continue
        text = path.read_text(errors="replace")
        if relative == "mise.toml":
            scan_mise(scan, text)
        elif relative.endswith(".py"):
            scan_python(scan, relative, text)
        elif relative.endswith(".sh"):
            scan_shell(scan, relative, text)
    scan.finish()
    return scan


def tracked_files(endings=(".py", ".sh", "mise.toml")):
    listed = subprocess.run(["git", "ls-files", "--cached", "--others", "--exclude-standard"],
                            cwd=ROOT, capture_output=True, text=True, check=True).stdout.splitlines()
    return sorted({item for item in listed
                   if item.split("/")[0] not in SKIPPED
                   and item.endswith(endings)})


# Whole tree properties

def vet_packages(run):
    return sorted(set(re.findall(r"odin/cmd/noko -vet -vet-packages:(\S+)", run)))


def task_problems(tasks, environment):
    problems = []
    reached, pending = set(), ["test"]
    while pending:
        name = pending.pop()
        if name in reached or name not in tasks:
            continue
        reached.add(name)
        task = tasks[name]
        pending += task.get("depends", [])
        run = task.get("run", "")
        pending += re.findall(r"mise run (?:--\S+ )*([\w:-]+)", "\n".join(run) if isinstance(run, list) else run)
    if "verify:check-modes" not in tasks.get("test", {}).get("depends", []):
        problems.append("test does not depend on verify:check-modes")
    if "test:controls" in reached:
        problems.append("test reaches test:controls")
    if tasks.get("test:controls", {}).get("env", {}) != {"ODIN_CHECK_CONTROLS": "1"}:
        problems.append("test:controls must set exactly ODIN_CHECK_CONTROLS=1")
    if "ODIN_CHECK_CONTROLS" in environment:
        problems.append("[env] sets ODIN_CHECK_CONTROLS")
    if "test:release" in reached:
        problems.append("test reaches test:release")
    if tasks.get("test:release", {}).get("env", {}).get("ODIN_CHECK_RELEASE") != "1":
        problems.append("test:release does not set ODIN_CHECK_RELEASE to 1")
    if "ODIN_CHECK_RELEASE" in environment:
        problems.append("[env] sets ODIN_CHECK_RELEASE")
    for name, task in tasks.items():
        run = task.get("run", "")
        run = "\n".join(run) if isinstance(run, list) else run
        if name != "test:controls" and ("ODIN_CHECK_CONTROLS" in task.get("env", {})
                                        or re.search(r"ODIN_CHECK_CONTROLS=", run)):
            problems.append(f"{name} sets ODIN_CHECK_CONTROLS")
        if name != "test:release" and ("ODIN_CHECK_RELEASE" in task.get("env", {})
                                       or re.search(r"ODIN_CHECK_RELEASE=", run)):
            problems.append(f"{name} sets ODIN_CHECK_RELEASE")
    product = vet_packages(str(tasks.get("build:noko", {}).get("run", "")))
    checked = vet_packages(str(tasks.get("build:noko-check", {}).get("run", "")))
    if not product or product != checked:
        problems.append("build:noko-check and build:noko have different -vet-packages lists")
    return problems


# A1: the helper contract, expected values written by hand.

def helper_contract():
    failures = []
    python = ("import sys; sys.path.insert(0, 'scripts'); import check_modes; "
              "print(' '.join(check_modes.select(('none', 'speed'))))")
    shell = ". scripts/check-modes.sh; for mode in $check_modes; do echo \"$mode\"; done"
    forms = {"python": [sys.executable, "-B", "-c", python], "shell": ["/bin/sh", "-eu", "-c", shell]}
    cases = {None: "none", "": "none", "1": "none speed", "0": None, "true": None,
             "yes": None, "11": None, " 1": None}
    for form, argv in forms.items():
        for value, expected in cases.items():
            environment = {key: item for key, item in os.environ.items() if key not in ("ODIN_CHECK_RELEASE", "ODIN_CHECK_CONTROLS")}
            if value is not None:
                environment["ODIN_CHECK_RELEASE"] = value
            result = subprocess.run(argv, cwd=ROOT, env=environment, capture_output=True, text=True, timeout=1800)
            if expected is None:
                message = f"ODIN_CHECK_RELEASE must be 1, or unset or empty, got '{value}'"
                good = result.returncode == 2 and message in result.stderr and not result.stdout
            else:
                good = result.returncode == 0 and result.stdout.split() == expected.split()
            if not good:
                failures.append(f"{form} with {value!r}: exit {result.returncode}, "
                                f"out {result.stdout!r}, err {result.stderr!r}")
    faults = {
        "python": [sys.executable, "-B", "-c", "import check_modes; print(int(check_modes.controls()))"],
        "shell": ["/bin/sh", "-eu", "-c", '. scripts/check-modes.sh; echo "${check_controls:-0}"'],
    }
    pairs = (
        ("", "", "0"), ("", "1", "1"), ("1", "", "1"), ("1", "1", "1"),
        ("0", "", None), ("0", "1", None), ("0", "0", None), ("", "0", None), ("1", "0", None),
        ("true", "", None), ("11", "", None), (" 1", "", None),
    )
    for form, argv in faults.items():
        for enabled, release, expected in pairs:
            env = dict(os.environ, ODIN_CHECK_CONTROLS=enabled, ODIN_CHECK_RELEASE=release,
                       PYTHONPATH=str(ROOT / "scripts"))
            result = subprocess.run(argv, cwd=ROOT, env=env, capture_output=True, text=True, timeout=1800)
            if expected is None:
                name, value = (("ODIN_CHECK_RELEASE", release) if release not in ("", "1")
                               else ("ODIN_CHECK_CONTROLS", enabled))
                message = f"{name} must be 1, or unset or empty, got '{value}'"
                good = result.returncode == 2 and message in result.stderr and not result.stdout
            else:
                good = result.returncode == 0 and result.stdout.strip() == expected
            if not good:
                failures.append(f"{form} controls with {(enabled, release)!r}: exit {result.returncode}, "
                                f"out {result.stdout!r}, err {result.stderr!r}")
    sys.path.insert(0, str(ROOT / "scripts"))
    import check_modes
    for name, call in (("select", lambda: check_modes.select(("none",))),
                       ("given", lambda: check_modes.given((("debug", ""),)))):
        try:
            call()
        except ValueError:
            continue
        failures.append(f"{name} did not raise on a list that would run nothing")
    for entries in ((Path("/a"), ""), (Path("/a"), Path("/b"))):
        expected = tuple(item for item in entries if item != "")
        try:
            kept = check_modes.given(entries)
        except Exception as error:  # reported, so the other cases still run
            failures.append(f"given({entries!r}) raised {error!r}")
            continue
        if kept != expected:
            failures.append(f"given({entries!r}) kept {kept!r}")
    return failures, len(forms) * len(cases) + len(faults) * len(pairs)


# A2: one bad file for each rule and form, and clean files.

BAD = {
    "r5_controls.sh": 'if [ -n "$check_controls" ]; then\n  true\nfi\n',
    "r1.py": 'argv = ["odin", "build", "x", "-o:speed"]\n',
    "r1_size.py": 'FLAG = "-o:size"\n',
    "r1_else.py": 'import check_modes\nif check_modes.release():\n    pass\nelse:\n    FLAG = "-o:speed"\n',
    "r1.sh": "odin build x -o:speed\n",
    "r1_fi.sh": '. scripts/check-modes.sh\nif [ -n "$check_release" ]; then\n  true\nfi\nodin build x -o:speed\n',
    "r1_else.sh": '. scripts/check-modes.sh\nif [ -n "$check_release" ]; then\n  true\nelse\n  odin build x -o:aggressive\nfi\n',
    "r2.py": 'for mode in ("none", "speed"):\n    pass\n',
    "r2_suffix.py": 'name = "noko-speed"\n',
    "r2.sh": "for build in debug speed fault; do\n  true\ndone\n",
    "r3.py": 'argv = ["odin", "build", "x", "-vet"]\n',
    "r3_table.py": 'import check_modes\nrows = check_modes.select((("debug", []), ("speed", ["-o:speed"])))\n',
    "r3_empty.py": 'import check_modes\nrows = check_modes.select((("debug", ()), ("speed", ["-o:speed"])))\n',
    "r3_path.py": 'argv = ["odin", "build", tree / "modelconfig" / "replay", "-vet"]\n',
    "r3_splat.py": 'def build(*defines):\n    argv = ["odin", "build", "x", *defines]\n',
    "r3_call.py": 'run("label", "odin", "build", "x", "-vet")\n',
    "r3_variable.py": 'argv = [ODIN, "test", "x", "-vet"]\n',
    "r3.sh": "odin test x -vet\n",
    "r4.py": 'binary = ".raven/bin/noko"\n',
    "r4.sh": "test -x .raven/bin/noko\n",
    "r5.py": "value = check_modes.tool()\n",
    "r5.sh": 'for mode in $check_modes; do\n  true\ndone\n',
    "r3_wrapper.sh": 'go() {\n  odin test "$@" -vet\n}\ngo x\n',
    "r3_uncalled.sh": 'go() {\n  odin test "$@" -vet\n}\n',
    "r6.sh": '. scripts/check-modes.sh\nodin test x $check_plain -o:none\n',
    "r6_variable.sh": '. scripts/check-modes.sh\nflags="-o:none -vet"\nodin test x $check_plain $flags\n',
    "r6_wrapper.sh": '. scripts/check-modes.sh\ngo() {\n  odin test "$@" $check_plain -vet\n}\n'
                     'for mode in $check_modes; do\n  go x -o:"$mode"\ndone\n',
    "r6.py": 'import check_modes\nargv = ["odin", "build", "x", *check_modes.plain(), "-o:none"]\n',
    "r6_splat.py": 'import check_modes\nbuild = ["odin", "build", "x", *check_modes.plain()]\n'
                   'argv = [*build, check_modes.tool()]\n',
    "r7.py": 'import check_modes\nbuilt = []\nfor mode in check_modes.select(("none", "speed")):\n'
             '    built.append(mode)\nok = len(built) == 2\n',
    "r7_index.py": 'import check_modes\nbuilt = []\nfor mode in check_modes.select(("none", "speed")):\n'
                   '    built.append(mode)\nsame = built[0] == built[1]\n',
    "r7_modulo.py": 'import check_modes\nclass Store:\n    def next(self):\n'
                    '        self.order = check_modes.select(["none", "speed"])\n'
                    '        return self.order[self.turn % 2]\n',
    "mise.toml": '[tasks."verify:x"]\ndepends = ["build:noko"]\nrun = "true"\n',
}
BAD_EXPECTED = {
    ("r5_controls.sh", "R5"),
    ("r1.py", "R1"), ("r1_size.py", "R1"), ("r1_else.py", "R1"), ("r1.sh", "R1"), ("r1_fi.sh", "R1"),
    ("r1_else.sh", "R1"), ("r2.py", "R2"), ("r2_suffix.py", "R2"), ("r2.sh", "R2"), ("r3.py", "R3"),
    ("r3_table.py", "R3"), ("r3_empty.py", "R3"), ("r3_path.py", "R3"), ("r3_splat.py", "R3"), ("r3_call.py", "R3"), ("r3_variable.py", "R3"), ("r3.sh", "R3"), ("r4.py", "R4"), ("r4.sh", "R4"),
    ("r5.py", "R5"), ("r5.sh", "R5"), ("verify:x", "R4"),
    ("r3_wrapper.sh", "R3"), ("r3_uncalled.sh", "R3"), ("r6.sh", "R6"), ("r6_variable.sh", "R6"),
    ("r6_wrapper.sh", "R6"), ("r6.py", "R6"), ("r6_splat.py", "R6"), ("r7.py", "R7"), ("r7_index.py", "R7"),
    ("r7_modulo.py", "R7"),
}
CLEAN = {
    "clean.py": '''import check_modes
rows = check_modes.select((("debug", check_modes.plain()), ("speed", ["-o:speed"])))
argv = ["odin", "build", "x", *check_modes.plain()]
tool = ["odin", "build", "x", check_modes.tool()]
if check_modes.release():
    argv = ["odin", "build", "x", "-o:speed", "-out:noko-speed"]
''',
    "clean.sh": '''. scripts/check-modes.sh
if [ -n "$check_release" ]; then
  odin build x -o:speed -out:"$work/noko-speed"
fi
odin build x $check_plain
for build in debug ${check_release:+speed} fault; do
  case "$build" in
    speed) flags="-o:$check_tool" ;;
    *) flags="-o:none" ;;
  esac
  odin build x $flags
done
''',
    "wrapper.sh": '''. scripts/check-modes.sh
go() {
  odin test "$@" -vet
}
for mode in $check_modes; do
  optimized="-o:$mode"
  go x -o:"$mode"
  linked="$optimized -extra-linker-flags:x"
  (cd . && go y $linked)
done
for flags in $check_flags; do
  odin build x $flags $check_plain
done
odin build x -debug -o:none && odin build y -o:none
''',
    "guarded.py": '''import check_modes
built = []
for mode in check_modes.select(("none", "speed")):
    built.append(mode)
if len(built) > 1:
    same = built[0] == built[1]
if check_modes.release():
    both = len(built) == 2
complete = len(built) == len(check_modes.select(("none", "speed")))
''',
}


def controls():
    failures = []
    with tempfile.TemporaryDirectory() as temporary:
        tree = Path(temporary)
        for name, text in {**BAD, **CLEAN}.items():
            (tree / name).write_text(text)
        found = {(where, rule) for where, _, rule, _ in scan_tree(tree, [*BAD, *CLEAN]).problems}
        for item in sorted(BAD_EXPECTED - found):
            failures.append(f"control not reported: {item}")
        for item in sorted(found - BAD_EXPECTED):
            failures.append(f"control reported without cause: {item}")
    with tempfile.TemporaryDirectory() as temporary:
        if scan_tree(Path(temporary), []).commands >= MINIMUM_COMMANDS:
            failures.append("an empty tree passed the command count")
    return failures


def main():
    failures, contract = helper_contract()
    failures += controls()
    files = tracked_files()
    scan = scan_tree(ROOT, files)
    used = set()
    for where, line, rule, text in scan.problems:
        entry = next(((path, code) for path, code, _ in EXEMPTIONS if path == where and code == rule), None)
        if entry:
            used.add(entry)
            continue
        failures.append(f"{where}:{line}: {rule}: {text}" if line else f"{where}: {rule}: {text}")
    failures += [f"exemption matches nothing: {path} {code}" for path, code, _ in EXEMPTIONS
                 if (path, code) not in used]
    if scan.commands < MINIMUM_COMMANDS:
        failures.append(f"only {scan.commands} compile commands found, expected at least {MINIMUM_COMMANDS}")
    mise = tomllib.loads((ROOT / "mise.toml").read_text())
    failures += task_problems(mise["tasks"], mise.get("env", {}))
    failures += control_rule.problems(ROOT, tracked_files((".py", ".sh", ".odin")), mise["tasks"])
    if failures:
        print("\n".join(failures))
        print(f"check modes FAILED: {len(failures)} problems", file=sys.stderr)
        return 1
    print(f"check modes passed: {contract} helper contract cases, {len(BAD_EXPECTED)} bad controls, "
          f"{len(files)} files, {scan.commands} compile commands, {len(used)} exemptions")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
