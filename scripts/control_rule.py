"""R8: every place that builds or runs a mutant asks whether controls are wanted.

A mutant is our own program, model or proof with a deliberate fault. The rule
finds the places by what they do, so no list of files is kept:

  define   a string that names a `#config` switch of a tracked Odin file whose
           name contains MUTANT, MUTATION or DEFECT
  table    a use of a module name that contains MUTANT, or of a module table
           from which the rows of fault_controls.defines/wanted/anchors are made,
           whatever its name is
  edit     a write of text that was read from a .odin, .qnt or .lean file and
           changed by replace() or re.sub(), or to which a theorem is added
  adapt    fault_controls.adapt(), the editor for real tests, called from a
           function or file that is named after a mutant, control or fault

A place is fine when it runs only after the question was asked: inside an
`if`, a conditional expression, or after an early exit, that tests
fault_controls.wanted(...) or check_modes.controls() or a name that holds its
result. A function that holds a place passes the question on to every caller,
also in another file. A function marked @fault_controls.rehearsal needs no
question: it tries the judgements of a check on scripted output, and the mark
makes every start of a process in it an error. In shell, a command with a mutant switch or a `sed` that
writes a changed model or proof stands inside `if [ -n "$check_controls" ]`.
"""
import ast
from pathlib import Path
import re
import subprocess

SWITCH = re.compile(r"#config\(\s*([A-Z_]*(?:MUTANT|MUTATION|DEFECT)[A-Z_]*)")
CODE = re.compile(r"\.(odin|qnt|lean)\b")
HELPER = "scripts/fault_controls.py"
FAULTY = re.compile(r"mutant|mutation|control|fault|defect", re.I)
GATES = {("fault_controls", "wanted"), ("check_modes", "controls")}
ROWS = ("fault_controls.wanted", "fault_controls.anchors", "fault_controls.defines")
REHEARSAL = "fault_controls.rehearsal"
EXITS = (ast.Return, ast.Raise, ast.Continue)
DEFS = (ast.FunctionDef, ast.AsyncFunctionDef)


def switches(root, files):
    found = set()
    for file in files:
        if file.endswith(".odin"):
            found.update(SWITCH.findall((root / file).read_text(errors="replace")))
    return found


def is_gate(node):
    return (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
            and isinstance(node.func.value, ast.Name) and (node.func.value.id, node.func.attr) in GATES)


def key(node):
    """The name by which a variable, attribute or function is used."""
    return node.id if isinstance(node, ast.Name) else node.attr if isinstance(node, ast.Attribute) else None


class File:
    def __init__(self, where, text, names):
        self.where, self.tree = where, ast.parse(text)
        self.lines = text.splitlines()
        self.switch = re.compile(r"\b(" + "|".join(sorted(names)) + r")\b") if names else re.compile(r"(?!)")
        self.parents, self.skip, self.gates, self.tables, self.constants = {}, set(), set(), {}, {}
        self.nodes, stack = [], [self.tree]
        while stack:
            node = stack.pop()
            self.nodes.append(node)
            for child in ast.iter_child_nodes(node):
                self.parents[child] = node
                stack.append(child)
        self.imports, self.uses, self.assigned = {}, {}, {}
        for node in self.nodes:
            if isinstance(node, (ast.Name, ast.Attribute)):
                if isinstance(node.ctx, ast.Load):
                    self.uses.setdefault(key(node), []).append(node)
            elif isinstance(node, ast.Expr):
                if isinstance(node.value, ast.Constant):
                    self.skip.add(node.value)
            elif isinstance(node, ast.Assign):
                if any(is_gate(item) for item in ast.walk(node.value)):
                    self.gates.update(filter(None, map(key, node.targets)))
                for target in node.targets:
                    for item in target.elts if isinstance(target, ast.Tuple) else [target]:
                        item = item.value if isinstance(item, ast.Subscript) else item
                        self.assigned.setdefault((self.owner(node), key(item)), []).append(node.value)
            elif isinstance(node, (ast.For, ast.comprehension)):
                for item in ast.walk(node.target):
                    self.assigned.setdefault((self.owner(node), key(item)), []).append(node.iter)
            elif isinstance(node, ast.Lambda) and isinstance(self.parents[node], ast.Call):
                for item in node.args.args:  # pool.map(lambda name: ..., names)
                    self.assigned.setdefault((self.owner(node), item.arg), []).extend(
                        other for other in self.parents[node].args if other is not node)
            elif isinstance(node, ast.Import):
                for item in node.names:
                    self.imports[item.asname or item.name.split(".")[0]] = (item.name.split(".")[-1], None)
            elif isinstance(node, ast.ImportFrom) and node.module:
                for item in node.names:
                    self.imports[item.asname or item.name] = (node.module.split(".")[-1], item.name)
        rows = self.row_tables()
        for node in self.tree.body:
            if isinstance(node, ast.Assign):
                for target in node.targets:
                    if isinstance(target, ast.Name):
                        self.constants[target.id] = node.value
                        if target.id not in self.gates and ("MUTANT" in target.id or target.id in rows or any(self.names_switch(item) for item in ast.walk(node.value))):
                            self.tables[target.id] = node

    def row_tables(self):
        """Names of the collections from which rows are made: the second argument of
        defines() and what a comprehension inside a row call iterates over."""
        made = []
        for call in self.nodes:
            if isinstance(call, ast.Call) and ast.unparse(call.func) in ROWS:
                if call.func.attr == "defines" and len(call.args) > 1:
                    made.append(call.args[1])
                made += [item.iter for item in ast.walk(call) if isinstance(item, ast.comprehension)]
        return {item.id for source in made for item in ast.walk(source)
                if isinstance(item, ast.Name) and isinstance(item.ctx, ast.Load)}

    def names_switch(self, node):
        return (isinstance(node, ast.Constant) and isinstance(node.value, str) and node not in self.skip
                and bool(self.switch.search(node.value)))

    def owner(self, node):
        """The nearest function around the node, or None for module code."""
        node = self.parents.get(node)
        while node is not None and not isinstance(node, DEFS):
            node = self.parents.get(node)
        return node

    def shadowed(self, use, function):
        """Whether a plain name means another function, defined inside a function around the use."""
        scope = self.owner(use) if isinstance(use, ast.Name) else None
        while scope is not None:
            inner = [item for item in ast.walk(scope) if isinstance(item, DEFS)
                     and item.name == function.name and self.owner(item) is scope]
            if inner:
                return function not in inner
            scope = self.owner(scope)
        return False

    def unit_test(self, function, direct):
        """A unittest method that starts no compiler: it tests a check, and is cheap.
        The whole file counts when the method only calls the place."""
        home = self.parents.get(function)
        text = ast.unparse(function) if direct else "\n".join(self.lines)
        return (isinstance(home, ast.ClassDef) and "TestCase" in "".join(map(ast.unparse, home.bases))
                and not re.search(r"[\"']odin[\"'], [\"'](build|test|run)", text))

    def asks(self, test, positive=True):
        """Whether a true (or false) test proves that controls are wanted."""
        if is_gate(test) or key(test) in self.gates:
            return positive
        if isinstance(test, ast.UnaryOp) and isinstance(test.op, ast.Not):
            return self.asks(test.operand, not positive)
        if isinstance(test, ast.BoolOp):
            return isinstance(test.op, ast.And if positive else ast.Or) and \
                any(self.asks(item, positive) for item in test.values)
        return False

    def guarded(self, node):
        """Whether the node runs only when controls are wanted, seen from its function."""
        child, parent = node, self.parents.get(node)
        while parent is not None:
            if isinstance(parent, ast.Call) and isinstance(parent.func, ast.Attribute) \
                    and ast.unparse(parent.func) in ROWS:
                return True  # a row of the table that is asked about
            if isinstance(parent, ast.IfExp) or isinstance(parent, ast.If):
                body = parent.body if isinstance(parent.body, list) else [parent.body]
                other = parent.orelse if isinstance(parent.orelse, list) else [parent.orelse]
                if child in body and self.asks(parent.test) or child in other and self.asks(parent.test, False):
                    return True
            if isinstance(parent, (ast.For, ast.AsyncFor)) and child in parent.body:
                iterator = parent.iter
                if isinstance(iterator, ast.IfExp):
                    for empty, positive in ((iterator.orelse, True), (iterator.body, False)):
                        if isinstance(empty, (ast.List, ast.Tuple)) and not empty.elts and self.asks(
                                iterator.test, positive):
                            return True
            if isinstance(parent, ast.BoolOp):
                # Reaching a later operand proves the earlier ones all took
                # the branch that allows evaluation to continue.
                if any(self.asks(before, isinstance(parent.op, ast.And))
                       for before in parent.values[:parent.values.index(child)]):
                    return True
            if isinstance(parent, ast.comprehension) is False and hasattr(parent, "generators"):
                if any(self.asks(test) for item in parent.generators for test in item.ifs):
                    return True
            for block in (getattr(parent, name, None) for name in ("body", "orelse", "finalbody")):
                if isinstance(block, list) and child in block:
                    for before in block[:block.index(child)]:
                        if isinstance(before, ast.If) and self.asks(before.test, False) and self.leaves(before.body):
                            return True
            if isinstance(parent, DEFS):
                return any(ast.unparse(mark) == REHEARSAL for mark in parent.decorator_list)
            child, parent = parent, self.parents.get(parent)
        return False

    @staticmethod
    def leaves(block):
        last = block[-1]
        return isinstance(last, EXITS) or (isinstance(last, ast.Expr) and isinstance(last.value, ast.Call)
                                           and ast.unparse(last.value.func) in ("sys.exit", "exit"))

    # The three kinds of places

    def places(self):
        table_nodes = {item for node in self.tables.values() for item in ast.walk(node)}
        for node in self.nodes:
            if node in table_nodes:
                continue
            if self.names_switch(node):
                yield node, "define"
            elif isinstance(node, ast.Name) and isinstance(node.ctx, ast.Load) and node.id in self.tables:
                yield node, "table"
            elif (isinstance(node, ast.Call) and key(node.func) == "adapt"
                  and FAULTY.search(Path(self.where).stem + " " + getattr(self.owner(node), "name", ""))):
                yield node, "adapt"
            elif (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
                  and node.func.attr in ("write_text", "write_bytes", "write") and node.args
                  and self.edited(node)):
                yield node, "edit"

    def reach(self, scope, node, seen=None):
        """Every expression that the value of `node` is made from."""
        seen = set() if seen is None else seen
        for item in ast.walk(node):
            yield item
            name = key(item)
            if name is None or name in seen or not isinstance(item.ctx, ast.Load):
                continue
            seen.add(name)
            values = self.assigned.get((scope, name), ()) if scope else ()
            if not values and name in self.constants:
                values = (self.constants[name],)
            for value in values:
                yield from self.reach(scope, value, seen)

    def edited(self, call):
        """Whether the call writes program text that was read and then changed."""
        if isinstance(call.args[0], ast.Call) and ast.unparse(call.args[0].func) == "json.dumps":
            return False  # a trace or a record: bad input, never a program
        scope = self.owner(call)
        made = list(self.reach(scope, call.args[0]))
        calls = [item for item in made if isinstance(item, ast.Call) and isinstance(item.func, ast.Attribute)]
        edits = [item for item in calls if item.func.attr in ("replace", "sub", "subn") and len(item.args) >= 2
                 and not self.template(item.args[0])]
        reads = [item for item in calls if item.func.attr in ("read_text", "read_bytes", "read")]
        claims = [item for item in made if isinstance(item, ast.Constant)
                  and re.search(r"(?m)^(example|theorem|lemma)\b", str(item.value))]
        if not reads or not edits and not claims:
            return False
        paths = list(self.reach(scope, call.func.value))
        for item in reads:
            paths += self.reach(scope, item.func.value)
        names = [item.value for item in paths if isinstance(item, ast.Constant) and isinstance(item.value, str)]
        if any(CODE.search(name) for name in names):
            return True
        # A general editor: it changes one given text to another in a given file.
        return (not any(re.search(r"\.(json|jsonl|txt|toml|log|db|sqlite|img|md)$", name) for name in names)
                and any(all(isinstance(text, (ast.Name, ast.Subscript, ast.Attribute)) for text in item.args[:2])
                        for item in edits))

    def chosen(self, function, node):
        """The parameter that alone decides whether `node` runs in `function`, or None."""
        names = [item.arg for item in function.args.args + function.args.kwonlyargs]
        child, parent = node, self.parents.get(node)
        while parent is not function:
            if isinstance(parent, (ast.If, ast.IfExp)) and key(parent.test) in names and (
                    child is parent.body or isinstance(parent.body, list) and child in parent.body):
                return key(parent.test)
            child, parent = parent, self.parents.get(parent)
        return None

    def passes(self, use, function, name):
        """Whether the use of `function` may hand it a mutant as `name` without asking."""
        call = self.parents.get(use)
        if not isinstance(call, ast.Call) or call.func is not use:
            return True
        names = [item.arg for item in function.args.args]
        given = [item.value for item in call.keywords if item.arg == name]
        if name in names and names.index(name) < len(call.args):
            given.append(call.args[names.index(name)])
        if not given:
            return any(item.arg is None for item in call.keywords) or \
                any(isinstance(item, ast.Starred) for item in call.args)
        if isinstance(given[0], ast.Constant):
            return bool(given[0].value)
        return not any(is_gate(item) or key(item) in self.gates for item in self.reach(self.owner(use), given[0]))

    @staticmethod
    def template(node):
        """A placeholder, or the end of a proof file to which text is appended."""
        return isinstance(node, ast.Constant) and bool(
            re.fullmatch(r"__\w+__|@\w*@?|\{\w+\}|end \w+\n?", str(node.value)))


def scan(root, files, names=None):
    """[(file, line, kind, text, entry)] of the places that do not ask."""
    names = switches(root, files) if names is None else names
    texts = {file: (root / file).read_text(errors="replace") for file in files if file.endswith(".py")}
    switch = re.compile("MUTANT|" + "|".join(sorted(names)))
    parsed = {}

    def load(file):
        if file not in parsed:
            parsed[file] = File(file, texts[file], names)
        return parsed[file]

    suspects = [file for file, text in texts.items() if file != HELPER and (
        switch.search(text) or "fault_controls." in text
        or CODE.search(text) and re.search(r"\.(replace|subn?)\(", text) and ".write" in text)]
    modules = {}
    importers = {}  # module name -> files that import it
    for file, text in texts.items():
        modules.setdefault(Path(file).stem, []).append(file)
        for line in re.findall(r"^[ \t]*(?:import|from)[ \t]([^\n]*)", text, re.M):
            for word in re.findall(r"\w+", line):
                importers.setdefault(word, set()).add(file)
    def callers(file, function):
        source = parsed[file]
        inside = set(ast.walk(function))
        method = isinstance(source.parents[function], ast.ClassDef)
        for node in source.uses.get(function.name, ()):
            if isinstance(node, ast.Attribute) and not method:
                continue
            if node not in inside and not source.shadowed(node, function):
                yield file, node
        if source.owner(function) is not None or isinstance(source.parents[function], ast.ClassDef):
            return
        for other in sorted(importers.get(Path(file).stem, set()) - {file}):
            if function.name not in texts[other]:
                continue
            near = [item for item in modules[Path(file).stem] if Path(other).parent in Path(item).parents]
            if near and file not in near:
                continue
            user, home = load(other), Path(file)
            whole = {(home.stem, None), (home.parent.name, home.stem)}
            for node in user.uses.get(function.name, ()):
                if isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name) \
                        and user.imports.get(node.value.id) in whole:
                    yield other, node
            for name, origin in user.imports.items():
                if origin == (home.stem, function.name):
                    for node in user.uses.get(name, ()):
                        if isinstance(node, ast.Name):
                            yield other, node

    known = {}

    def entry(file, node, direct=False):
        """Where a run reaches the node without asking: (file, line), or None."""
        source = load(file)
        if source.guarded(node):
            return None
        owner = source.owner(node)
        if owner is None:
            return file, node.lineno
        if source.unit_test(owner, direct):
            return None
        return reached(file, owner, source.chosen(owner, node))

    def reached(file, function, chosen):
        identity = (file, function, chosen)
        if identity not in known:
            known[identity] = None  # a recursive call adds no way in
            used = False
            for other, use in callers(file, function):
                used = True
                if chosen is None or load(other).passes(use, function, chosen):
                    known[identity] = entry(other, use)
                    if known[identity]:
                        break
            if not used:
                known[identity] = (file, function.lineno)
        return known[identity]

    findings = []
    for file in suspects:
        source = load(file)
        for node, kind in source.places():
            way = entry(file, node, direct=kind == "edit")
            if way:
                findings.append((file, node.lineno, kind, source.lines[node.lineno - 1].strip(), "%s:%d" % way))
    return sorted(set(findings)), parsed


SED = re.compile(r"\bsed\b.*>\s*\"?[^\s\"]*(mutant|broken|false)")


def scan_shell(where, text, names):
    """The same rule for one shell body."""
    switch = re.compile(r"\b(" + "|".join(sorted(names)) + r")=") if names else re.compile(r"(?!)")
    guards, found = [], []
    for number, line in enumerate(text.splitlines(), 1):
        words = line.strip()
        if words.startswith("#"):
            continue
        if re.match(r"(if|elif|else|fi)\b", words):
            if words.startswith("if "):
                guards.append(bool(re.match(r'if \[ -n "\$check_controls" \]; then', words)))
            elif guards and words.startswith("fi"):
                guards.pop()
            elif guards:
                guards[-1] = False
        if (switch.search(words) or SED.search(words)) and not any(guards):
            found.append((where, number, "shell", words, where))
    return found


START = re.compile(r"(?<![\w./-])(odin (build|test|check|run)|(\S*/)?raven(-\w+)?|python3?|sh|mise|\"?\$\w+/[^\s\"]+\"?)(?=\s|$)")
FAULT_SCRIPT = re.compile(r"[\w/]*(mutant|mutation|control)\w*\.(py|sh)\b")
NON_FAULT_CONTROL_SCRIPTS = ("tests/native_completion/controls.py",)


def real_commands(text):
    """Commands of a shell body that run with controls off and are no fault script."""
    count, guards = 0, []
    for line in text.splitlines():
        words = line.strip()
        if words.startswith("if "):
            guards.append(bool(re.match(r'if \[ -n "\$check_controls" \]; then', words)))
        elif guards and re.match(r"fi\b", words):
            guards.pop()
        elif guards and re.match(r"(elif|else)\b", words):
            guards[-1] = False
        is_fault = FAULT_SCRIPT.search(words) and not any(s in words for s in NON_FAULT_CONTROL_SCRIPTS)
        if not words.startswith("#") and not any(guards) and START.search(words) and not is_fault:
            count += 1
    return count


def find(root, files, tasks):
    """(R8 places, R9 tasks): `files` are .py, .sh and .odin below root, `tasks` the table of mise.toml."""
    names = switches(root, files)
    found, _ = scan(root, files, names)
    for file in files:
        if file.endswith(".sh"):
            found += scan_shell(file, (root / file).read_text(), names)
    idle = []
    for task, entry in tasks.items():
        run = entry.get("run", "")
        run = "\n".join(run) if isinstance(run, list) else run
        found += scan_shell("mise:" + task, run, names)
        if run.strip() and task.startswith(("test:", "verify:")) and not real_commands(run):
            idle.append(task)
    return found, idle


def problems(root, files, tasks):
    """One line for every violation, for scripts/verify_check_modes.py."""
    found, idle = find(root, files, tasks)
    return [f"{where}:{line}: R8: a fault ({kind}) runs without asking controls(), reached from {way}: {text}"
            for where, line, kind, text, way in found] + \
        [f"{task}: R9: runs nothing but faults, so a run without controls tests nothing" for task in idle]


if __name__ == "__main__":  # control_rule.py ROOT [--json]: the list of places
    import json
    import sys
    import tomllib
    top = Path(sys.argv[1])
    listed = subprocess.run(["git", "ls-files", "--cached", "--others", "--exclude-standard"], cwd=top,
                            capture_output=True, text=True, check=True).stdout.splitlines()
    chosen = [f for f in listed if f.split("/")[0] not in ("vendor", "docs", ".riela", ".agents", ".claude", ".codex")
              and f.endswith((".py", ".odin", ".sh"))]
    table = tomllib.loads((top / "mise.toml").read_text())["tasks"]
    if "--json" in sys.argv:
        print(json.dumps(find(top, chosen, table)[0]))
    else:
        lines = problems(top, chosen, table)
        print("\n".join(lines))
        print(len(lines), "problems")
