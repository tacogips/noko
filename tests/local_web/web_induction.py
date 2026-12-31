#!/usr/bin/env python3
"""Read-only correspondence gate for the frozen web.qnt and WebInduction.lean."""

import argparse
from dataclasses import dataclass
import hashlib
import itertools
import json
from pathlib import Path
import re
import sys


ROOT = Path(__file__).resolve().parents[2]
WEB = ROOT / "odin/localweb/web.qnt"
LEAN = ROOT / "odin/localweb/proofs/WebInduction.lean"
DIGEST = "2579955f8050a55355e1e2445e52a71f935afad19b7db86af73e8dc3cb5d41cd"
BEGIN = "-- BEGIN generated from web.qnt\n"
END = "-- END generated from web.qnt\n"
ID = r"[A-Za-z_][A-Za-z_0-9]*"
STRING = r'"[^"\\\x00-\x1f]*"'
LEX = re.compile(rf'\s+|//[^\n]*|{STRING}|{ID}|[0-9]+|==|!=|<=|>=|[{{}}(),.:=+<>\x27-]')
INFIX = {
    "implies": 1, "or": 2, "and": 3, "==": 4, "!=": 4,
    "<": 5, ">": 5, "<=": 5, ">=": 5, "+": 6,
}
TYPES = {"int": "Int", "str": "String", "bool": "Bool", "State": "State", "Input": "Input"}
KEYWORDS = set(INFIX) | {
    "all", "any", "action", "def", "else", "false", "if", "module", "nondet",
    "not", "pure", "run", "Set", "true", "type", "val", "var",
}


class Discrepancy(ValueError):
    def __init__(self, subject, detail):
        super().__init__(f"{subject}: {detail}")
        self.subject = subject


def require(condition, subject, detail):
    if not condition:
        raise Discrepancy(subject, detail)


def lex(source):
    pos = 0
    while pos < len(source):
        match = LEX.match(source, pos)
        require(match is not None, "syntax", f"unsupported token at offset {pos}")
        token = match[0]
        if not token.isspace() and not token.startswith("//"):
            yield token
        pos = match.end()


@dataclass(frozen=True)
class Definition:
    kind: str
    parameters: tuple
    annotation: object
    body: object


class Parser:
    def __init__(self, source):
        self.tokens = list(lex(source))
        self.pos = 0

    def peek(self):
        return self.tokens[self.pos] if self.pos < len(self.tokens) else "<EOF>"

    def accept(self, value):
        if self.peek() == value:
            self.pos += 1
            return True
        return False

    def take(self):
        token = self.peek()
        require(token != "<EOF>", "syntax", "unexpected end of file")
        self.pos += 1
        return token

    def need(self, value):
        require(self.accept(value), "syntax", f"expected {value}, found {self.peek()} (token {self.pos})")

    def name(self):
        token = self.take()
        require(re.fullmatch(ID, token) and token not in KEYWORDS, "syntax", f"invalid name {token}")
        return token

    def unique(self, pairs):
        names = [name for name, _ in pairs]
        require(len(set(names)) == len(names), "shadowing", f"duplicate names: {names}")
        return tuple(pairs)

    def sequence(self, close, item, *, trailing=False):
        values = []
        while not self.accept(close):
            values.append(item())
            if not self.accept(","):
                self.need(close)
                break
            require(trailing or self.peek() != close, "syntax", f"unexpected comma before {close}")
        return tuple(values)

    def pair(self, value):
        key = self.name()
        self.need(":")
        return key, value()

    def type(self):
        if self.accept("{"):
            return self.unique(self.sequence("}", lambda: self.pair(self.type), trailing=True))
        name = self.name()
        require(name in TYPES, "syntax", f"unsupported type {name}")
        return name

    def block(self, kind):
        self.need("{")
        items = []
        while not self.accept("}"):
            if self.accept("val"):
                require(kind == "all", "syntax", "val outside all")
                name = self.name()
                self.need("=")
                items.append(("let", name, self.expression()))
                continue
            if self.accept("nondet"):
                require(kind == "any", "syntax", "nondet outside any")
                name = self.name()
                self.need("=")
                self.need("Set")
                self.need("(")
                choices = self.sequence(")", self.expression)
                self.need(".")
                self.need("oneOf")
                self.need("(")
                self.need(")")
                items.append(("choice", name, choices))
                continue
            items.append(self.expression())
            if not self.accept(","):
                self.need("}")
                break
        return (kind, tuple(items))

    def atom(self):
        token = self.take()
        if token == "(":
            value = self.expression()
            self.need(")")
            return value
        if token in ("all", "any"):
            return self.block(token)
        if token == "{":
            return ("record", self.unique(self.sequence("}", lambda: self.pair(self.expression), trailing=True)))
        if token == "if":
            self.need("(")
            cond = self.expression()
            self.need(")")
            yes = self.expression()
            self.need("else")
            return ("if", cond, yes, self.expression())
        if token == "not":
            self.need("(")
            value = self.expression()
            self.need(")")
            return ("not", value)
        if token.startswith('"'):
            return ("literal", json.loads(token))
        if token == "-":
            number = self.take()
            require(number.isascii() and number.isdigit(), "syntax", "expected digits after minus")
            return ("literal", -int(number))
        if token.isascii() and token.isdigit():
            return ("literal", int(token))
        if token in ("true", "false"):
            return ("literal", token == "true")
        require(re.fullmatch(ID, token) and token not in KEYWORDS, "syntax", f"unexpected {token}")
        if self.accept("'"):
            self.need("=")
            return ("assign", token, self.expression())
        if self.accept("("):
            return ("call", token, self.sequence(")", self.expression))
        return ("name", token)

    def expression(self, minimum=1):
        left = self.atom()
        while self.accept("."):
            member = self.name()
            if self.accept("("):
                require(member in ("with", "then", "expect"), "syntax", f"unsupported member call {member}")
                left = (member, left, self.sequence(")", self.expression))
            else:
                left = ("field", left, member)
        while INFIX.get(self.peek(), 0) >= minimum:
            operator = self.take()
            priority = INFIX[operator]
            left = (operator, left, self.expression(priority + (operator != "implies")))
        return left

    def module(self):
        self.need("module")
        self.need("web")
        self.need("{")
        definitions = []
        while not self.accept("}"):
            kind = self.take()
            if kind == "pure":
                kind += " " + self.take()
            require(kind in {"type", "var", "pure val", "pure def", "action", "val", "run"},
                    "syntax", f"unsupported declaration {kind}")
            name = self.name()
            parameters = ()
            if kind in {"action", "pure def"} and self.accept("("):
                parameters = self.unique(self.sequence(")", lambda: self.pair(self.type)))
            if kind == "type":
                self.need("=")
            annotation = self.type() if kind == "type" or self.accept(":") else None
            body = None
            if kind not in {"type", "var"}:
                self.need("=")
                body = self.expression()
            definitions.append((name, Definition(kind, parameters, annotation, body)))
        require(self.pos == len(self.tokens), "syntax", "unconsumed source tokens")
        return dict(self.unique(definitions))


# Separate reviewed inventory. The AST is never used to construct these domains.
ORDINARY = ("/healthz", "/overview", "/api/v1/bootstrap", "/api/v1/auth/status", "/api/v1/x")
ROOT_PATHS = ("/", "/?x", "/nope")
INVENTORIES = ("empty", "present", "unreadable")
BOOLEANS = (False, True)
GENERATIONS = (1, 2, 3, 98, 99, 100)
PHASES = ("stopped", "bound", "published", "replaced", "stopping")
AXES = {
    "bind": (("wanted", (0, 8787)), ("ok", BOOLEANS)),
    "publish": (("ok", BOOLEANS),),
    "send": (("method", ("GET", "POST")), ("path", ORDINARY), ("offset", (0, 1)),
             ("token", (-1, 1, 2)), ("announced", (0, 1, 65536, 65537, 2097152, 2097153))),
    "stream": (("accumulated", (0, 65535, 65536)), ("incoming", (0, 1, 2))),
    "send_root": (("method", ("GET", "HEAD", "POST")), ("path", ROOT_PATHS), ("offset", (0, 1)),
                  ("announced", (0, 1)), ("mounted", BOOLEANS), ("navigation", BOOLEANS)),
    "stream_root": (("incoming", (0, 1)),),
    "expire": (("elapsed", (0, 14999, 15000)),),
    "change": (("found", INVENTORIES),),
    "probe": (), "replace": (), "stop": (), "exit_host": (),
}
ARITIES = (3, 1, 5, 3, 6, 1, 1, 1, 0, 0, 0, 0)
COUNTS = (4, 2, 360, 9, 144, 2, 3, 3, 1, 1, 1, 1)
RUNS = (
    "bindFailure_run", "publicationRollback_run", "repeatedReads_run", "inventoryChange_run",
    "badAuthority_run", "oversizedInput_run", "expiry_run", "staleCsrf_run", "refusedProbe_run",
    "successorPreservation_run", "consoleEntry_run", "consoleRefusal_run", "consoleRestart_run",
)
ENABLED_PHASES = {
    "bind": ("stopped",), "publish": ("bound",), "stream": ("published",),
    "stream_root": ("published",), "expire": ("published",), "change": PHASES,
    "probe": PHASES, "replace": ("published",), "stop": ("published", "replaced"),
    "exit_host": ("stopping",),
}
ARGUMENTS = {
    "bind": ("wanted", 4100, "ok"),
    "publish": ("ok",),
    "send": ("method", "path", ("port", "offset"), "token", "announced"),
    "stream": (("literal", "/api/v1/auth/status"), "accumulated", "incoming"),
    "send_root": ("method", "path", ("port", "offset"), "announced", "mounted", "navigation"),
    "stream_root": ("incoming",), "expire": ("elapsed",), "change": ("found",),
    "probe": (), "replace": (), "stop": (), "exit_host": (),
}


def call(node):
    if node[0] == "name":
        return node[1], ()
    require(node[0] == "call", "syntax", f"expected action call, found {node}")
    return node[1:]


def step_alternatives(module):
    kind, items = module["step"].body
    require(kind == "any", "step", "missing any")
    alternatives = {}
    choices = {}
    for node in items:
        if node[0] == "choice":
            _, name, values = node
            require(name not in choices and name not in module, "shadowing", f"choice {name}")
            require(all(value[0] == "literal" for value in values), "step", "nonliteral choice")
            choices[name] = tuple(value[1] for value in values)
        else:
            action, arguments = call(node)
            require(action not in alternatives, "step", f"duplicate alternative {action}")
            alternatives[action] = (tuple(choices.items()), arguments)
            choices = {}
    require(not choices, "step", "choices without an action")
    return alternatives


def expected_operand(spec):
    if isinstance(spec, tuple):
        if spec[0] == "literal":
            return spec
        return ("+", ("field", ("name", "s"), "port"), ("name", "offset"))
    return ("name" if isinstance(spec, str) else "literal", spec)


def tuples(axes):
    return itertools.product(*(domain for _, domain in axes))


def typed_tuple(row):
    return tuple((type(value).__name__, value) for value in row)


def check_inventory(module, alternatives):
    kinds = {
        "State": "type", "Input": "type", "s": "var", "inp": "var", "successor": "pure val",
        "noInput": "pure val", "rootRequestPath": "pure def", "capOf": "pure def",
        "expected": "pure def", "init": "action", "step": "action", "safe": "val", "up": "action",
        **dict.fromkeys(AXES, "action"), **dict.fromkeys(RUNS, "run"),
    }
    require({name: decl.kind for name, decl in module.items()} == kinds,
            "inventory", "unexpected definition names or kinds")
    require(module["s"] == Definition("var", (), "State", None)
            and module["inp"] == Definition("var", (), "Input", None), "inventory", "state variables")
    require(tuple(alternatives) == tuple(AXES), "step", "unexpected alternatives or order")
    for name, arity, count in zip(AXES, ARITIES, COUNTS, strict=True):
        axes, args = alternatives[name]
        expected_axes = AXES[name]
        actual = list(tuples(axes))
        require(tuple(key for key, _ in axes) == tuple(key for key, _ in expected_axes)
                and len(actual) == count
                and {typed_tuple(row) for row in actual} == {typed_tuple(row) for row in tuples(expected_axes)},
                f"choices:{name}", "Cartesian choice tuples")
        require(len(args) == len(module[name].parameters) == arity
                and args == tuple(map(expected_operand, ARGUMENTS[name])),
                f"operands:{name}", "action arity or operand tree")


def lit(value):
    if isinstance(value, bool):
        return str(value).lower()
    if isinstance(value, str):
        return json.dumps(value, ensure_ascii=False)
    return f"({value})" if value < 0 else str(value)


def declaration_args(parameters):
    return "".join(f" ({name} : {TYPES[ty]})" for name, ty in parameters)


class Translation:
    """Only the expressions parsed by this gate; no Quint type coercions beyond Bool to Prop."""

    def __init__(self, module, alternatives):
        self.module = module
        self.alternatives = alternatives
        self.records = {name: dict(module[name].annotation) for name in ("State", "Input")}
        self.records["Reply"] = dict(module["expected"].annotation)
        self.values = {"successor": "int", "noInput": "Input"}
        self.functions = {"rootRequestPath": "prop", "capOf": "int", "expected": "Reply"}
        self.sections = {}

    def parameters(self, name, env):
        for param, ty in self.module[name].parameters:
            require(param not in self.module and param not in env, "shadowing", f"{name}.{param}")
            env[param] = ty
        return env

    def expr(self, node, env, wanted=None):
        kind, *args = node
        if kind == "literal":
            value, = args
            ty = {bool: "bool", int: "int", str: "str"}[type(value)]
            result = lit(value)
        elif kind == "name":
            name, = args
            ty = env.get(name, self.values.get(name))
            require(ty is not None, "binding", f"unbound value {name}")
            result = name
        elif kind == "field":
            record, field = args
            base, record_ty = self.expr(record, env)
            possible = self.records.get(record_ty, {})
            require(field in possible, "field", f"{record_ty}.{field}")
            ty = possible[field]
            result = f"{base}.{field}"
        elif kind == "call":
            name, operands = args
            require(name in self.functions, "call", f"unsupported value call {name}")
            params = self.module[name].parameters
            require(len(params) == len(operands), "call", f"arity of {name}")
            rendered = [self.expr(op, env, ty)[0] for op, (_, ty) in zip(operands, params)]
            ty = self.functions[name]
            result = f"({' '.join([name, *rendered])})"
        elif kind == "record":
            fields, = args
            require(wanted in self.records, "record", "unknown record type")
            require(set(dict(fields)) == set(self.records[wanted]), f"fields:{wanted}", "record fields")
            rendered = [f"{field} := {self.expr(value, env, self.records[wanted][field])[0]}"
                        for field, value in fields]
            ty = wanted
            result = "{ " + ", ".join(rendered) + " }"
        elif kind == "with":
            cursor = node
            updates = []
            while cursor[0] == "with":
                _, cursor, fields = cursor
                require(len(fields) == 2 and fields[0][0] == "literal" and isinstance(fields[0][1], str),
                        "update", "expected literal field key")
                updates.append((fields[0][1], fields[1]))
            base, ty = self.expr(cursor, env, wanted)
            record_fields = self.records.get(ty, {})
            for field, value in reversed(updates):
                require(field in record_fields, "update", f"unknown field {ty}.{field}")
                rendered, _ = self.expr(value, env, record_fields[field])
                base = f"{{ {base} with {field} := {rendered} }}"
            result = base
        elif kind == "if":
            cond, yes, no = args
            condition, _ = self.expr(cond, env, "prop")
            left, ty = self.expr(yes, env, wanted)
            right, _ = self.expr(no, env, ty)
            result = f"(if {condition} then {left} else {right})"
        elif kind == "all":
            parts, = args
            result, ty = self.conjoin(parts, env), "prop"
        elif kind == "not":
            result, ty = f"(¬ {self.expr(args[0], env, 'prop')[0]})", "prop"
        elif kind in INFIX:
            result, ty = self.binary(kind, *args, env)
        else:
            raise Discrepancy("syntax", f"unsupported expression {kind}")
        if wanted == "prop" and ty == "bool":
            return f"({result} = true)", "prop"
        require(wanted is None or ty == wanted, "type", f"expected {wanted}, got {ty}: {node}")
        return result, ty

    def binary(self, kind, left, right, env):
        if kind in {"and", "or", "implies"}:
            operand = "prop"
            out = "prop"
            symbol = {"and": "∧", "or": "∨", "implies": "→"}[kind]
        elif kind in {"==", "!="}:
            _, left_ty = self.expr(left, env)
            _, right_ty = self.expr(right, env)
            operand = "prop" if "prop" in (left_ty, right_ty) else left_ty
            require(operand in ("prop", "bool", "int", "str"), "type", "non-scalar equality")
            require(operand != "prop" or kind == "==", "type", "unsupported propositional inequality")
            out = "prop"
            symbol = {"==": "↔" if operand == "prop" else "=", "!=": "≠"}[kind]
        else:
            operand = "int"
            out = "int" if kind == "+" else "prop"
            symbol = {"<=": "≤", ">=": "≥"}.get(kind, kind)
        a, _ = self.expr(left, env, operand)
        b, _ = self.expr(right, env, operand)
        return f"({a} {symbol} {b})", out

    def conjoin(self, clauses, env):
        out = [self.expr(clause, env, "prop")[0] for clause in clauses]
        return " ∧\n  ".join(out) if out else "True"

    def action(self, name):
        declaration = self.module[name]
        is_init = name == "init"
        require(declaration.annotation == "bool" and declaration.body[0] == "all",
                f"action:{name}", "expected an all action")
        env = self.parameters(name, {} if is_init else {"s": "State", "inp": "Input"})
        assigned = {}
        guards = []

        def visit(nodes, environment, bindings):
            for node in nodes:
                kind, *args = node
                if kind == "all":
                    visit(args[0], environment.copy(), bindings.copy())
                elif kind == "let":
                    key, value = args
                    require(key not in environment and key not in self.module, "shadowing", key)
                    result, ty = self.expr(value, environment)
                    environment[key] = ty
                    bindings.append((key, result, ty))
                elif kind == "assign":
                    variable, value = args
                    require(variable in ("s", "inp") and variable not in assigned,
                            f"action:{name}", f"invalid simultaneous assignment {variable}")
                    ty = "State" if variable == "s" else "Input"
                    result, _ = self.expr(value, environment, ty)
                    assigned[variable] = self.with_lets(bindings, result)
                else:
                    guards.append(self.with_lets(bindings, self.expr(node, environment, "prop")[0]))

        visit(declaration.body[1], env, [])
        require(set(assigned) == {"s", "inp"}, f"action:{name}", "missing primed assignment")
        if is_init:
            require(not guards, "action:init", "unexpected init guard")
            return f"def initial : PairState :=\n  {{ s := {assigned['s']}, inp := {assigned['inp']} }}\n"
        parameters = declaration_args(declaration.parameters)
        operands = "".join(" " + key for key, _ in declaration.parameters)
        guard = " ∧\n  ".join(f"({clause})" for clause in guards) or "True"
        return (
            f"def guard_{name} (s : State) (inp : Input){parameters} : Prop :=\n  {guard}\n\n"
            f"def input_{name} (s : State) (inp : Input){parameters} : Input :=\n"
            f"  {assigned['inp']}\n\n"
            f"def action_{name} (s : State) (inp : Input){parameters} : PairState :=\n"
            f"  {{ s := ({assigned['s']}), inp := input_{name} s inp{operands} }}\n"
        )

    @staticmethod
    def with_lets(bindings, value):
        clauses = []
        for name, term, ty in bindings:
            clauses.append(f"let {name} := {term}; ")
            if ty == "prop":
                clauses.append(f"letI : Decidable {name} := inferInstanceAs (Decidable {term}); ")
        return "".join([*clauses, value])

    def run_chain(self, name, node):
        kind = node[0]
        if kind == "then" or kind == "expect":
            require(len(node[2]) == 1, f"run:{name}", f"{kind} arity")
            self.run_chain(name, node[1])
            if kind == "then":
                operand = self.run_chain(name, node[2][0])
                require(operand[0] == "action" and operand[1] != "init", f"run:{name}", "expected an action")
            else:
                self.expr(node[2][0], {"s": "State", "inp": "Input"}, "prop")
            return node
        action, args = call(node)
        require(action in {*AXES, "init", "up"}, f"run:{name}", f"unexpected action {action}")
        parameters = self.module[action].parameters
        require(len(args) == len(parameters), f"run:{name}", "action arity")
        for operand, (_, ty) in zip(args, parameters):
            self.expr(operand, {}, ty)
        return ("action", action, args)

    def edges(self):
        labels = []
        domains = []
        guards = []
        actions = []
        constructors = []
        for label, (axes, arguments) in self.alternatives.items():
            params = tuple((key, {int: "int", bool: "bool", str: "str"}[type(values[0])])
                           for key, values in axes)
            variables = "".join(" " + key for key, _ in params)
            pattern = f".{label}{variables}"
            types = " → ".join([*(TYPES[ty] for _, ty in params), "Label"])
            labels.append(f"  | {label} : {types}")
            domain = " ∧ ".join("(" + " ∨ ".join(f"{key} = {lit(v)}" for v in values) + ")"
                                for key, values in axes) or "True"
            domains.append(f"  | {pattern} => {domain}")
            env = {"s": "State", "inp": "Input", **dict(params)}
            operands = [self.expr(arg, env, ty)[0]
                        for arg, (_, ty) in zip(arguments, self.module[label].parameters)]
            suffix = "".join(" " + operand for operand in operands)
            guards.append(f"  | {pattern} => guard_{label} s inp{suffix}")
            actions.append(f"  | {pattern} => action_{label} s inp{suffix}")
            applied = f"({pattern})" if variables else pattern
            edge_args = "".join(f" {{{key} : {TYPES[ty]}}}" for key, ty in params)
            constructors.append(
                f"  | {label}{edge_args} {{y : PairState}} : Choices {applied} → enabled x {applied} →\n"
                f"      y = advance x {applied} → Edge x {applied} y"
            )
        return "\n".join([
            "inductive Label where", *labels, "",
            "def Choices : Label → Prop", *domains, "",
            "def enabled (x : PairState) : Label → Prop :=",
            "  let s := x.s; let inp := x.inp", "  fun", *["  " + line for line in guards], "",
            "def advance (x : PairState) : Label → PairState :=",
            "  let s := x.s; let inp := x.inp", "  fun", *["  " + line for line in actions], "",
            "inductive Edge (x : PairState) : Label → PairState → Prop where",
            *constructors, "",
            "def Step (x y : PairState) : Prop := ∃ label, Edge x label y", "",
            "inductive Reach : PairState → Prop where",
            "  | init : Reach initial",
            "  | next {x y : PairState} : Reach x → Step x y → Reach y", "",
        ])

    def emit(self):
        module = self.module
        for ty, fields in self.records.items():
            self.sections[ty] = "\n".join([f"structure {ty} where",
                                           *(f"  {key} : {TYPES[value]}" for key, value in fields.items())]) + "\n"
        self.sections["PairState"] = "structure PairState where\n  s : State\n  inp : Input\n"
        for name, ty in {**self.values, **self.functions}.items():
            decl = module[name]
            expected_ty = "bool" if ty == "prop" else ty
            annotated = self.records[ty] if ty == "Reply" else expected_ty
            valid = (dict(decl.annotation) == annotated if ty == "Reply"
                     else decl.annotation == annotated or (name == "successor" and decl.annotation is None))
            require(valid, f"signature:{name}", "unexpected result type")
            env = self.parameters(name, {})
            value, _ = self.expr(decl.body, env, ty)
            lean_ty = {"prop": "Prop", "Reply": "Reply"}.get(ty, TYPES.get(ty))
            # This helper is used inside a decision. Keep its predicate visibly decidable.
            prefix = "abbrev" if name == "rootRequestPath" else "def"
            self.sections[name] = f"{prefix} {name}{declaration_args(decl.parameters)} : {lean_ty} :=\n  {value}\n"
        for name in ("init", *AXES):
            self.sections[name] = self.action(name)
        self.sections["step"] = self.edges()
        safe, _ = self.expr(module["safe"].body, {"s": "State", "inp": "Input"}, "prop")
        self.sections["safe"] = ("def Safe (x : PairState) : Prop :=\n"
                                 f"  let s := x.s; let inp := x.inp\n  {safe}\n")
        # Run-only chains are inventory, not extra reachable edges. Preserve every
        # chain and expectation in a generated block of inert Lean comments.
        runs = {}
        for name in ("up", *RUNS):
            runs[name] = module[name].body
            self.run_chain(name, runs[name])
        self.sections["runs"] = "\n".join(
            f"-- {name} {json.dumps(chain, separators=(',', ':'), ensure_ascii=False)}"
            for name, chain in runs.items()
        ) + "\n"
        return self.sections

    def region(self):
        return "\n".join(self.sections.values())


def finite_schema():
    lifecycle = " ∨ ".join(f"g = {g}" for g in GENERATIONS)
    ordinary = " ∨ ".join(f"g = {g}" for g in (1, 2, 3))
    return f'''def LifecycleGeneration (g : Int) : Prop := {lifecycle}

def OrdinaryGeneration (g : Int) : Prop := {ordinary}

def canonicalPair (phase : String) (g record : Int) (inventory : String) : PairState :=
  {{ s := {{ phase := phase, requested := 0, port := if phase = "stopped" then 0 else 4100,
            generation := g, record := record, inventory := inventory, profile := "default",
            status := 0, code := "" }},
    inp := noInput }}

def LifecycleBase (r : PairState) : Prop :=
  r = canonicalPair r.s.phase r.s.generation r.s.record "empty" ∧
    LifecycleGeneration r.s.generation ∧ PhaseRecord r.s.phase r.s.generation r.s.record

def FiniteRow (r : PairState) (label : Label) : Prop :=
  Choices label ∧ enabled r label ∧
    match label with
    | .send _ path _ _ _ =>
      r = canonicalPair "published" r.s.generation r.s.generation r.s.inventory ∧
        OrdinaryGeneration r.s.generation ∧
        (if path = "/overview" then Inventory r.s.inventory else r.s.inventory = "empty")
    | .send_root _ _ _ _ _ _ => r = canonicalPair "published" 1 1 "empty"
    | _ => LifecycleBase r
'''


SCHEMA_BEGIN = "-- BEGIN finite row schema\n"
SCHEMA_END = "-- END finite row schema\n"


def lifecycle_rows(axes=AXES):
    for g, phase in itertools.product(GENERATIONS, PHASES):
        records = {"published": (g,), "replaced": (99,)}.get(phase, (0, 99))
        for record in records:
            for label, enabled in ENABLED_PHASES.items():
                if phase in enabled:
                    for row in tuples(axes[label]):
                        yield label, row, phase, g, record, "empty"


def request_rows(axes=AXES):
    for choices in tuples(axes["send"]):
        inventories = INVENTORIES if choices[1] == "/overview" else ("empty",)
        for g, inventory in itertools.product((1, 2, 3), inventories):
            yield "send", choices, "published", g, g, inventory
    for choices in tuples(axes["send_root"]):
        yield "send_root", choices, "published", 1, 1, "empty"


def check_rows(rows):
    expected = set(itertools.chain(lifecycle_rows(), request_rows()))
    actual = set(rows)
    require(len(rows) == len(actual) and actual == expected, "finite:rows",
            f"Cartesian row set (missing {len(expected - actual)}, extra {len(actual - expected)}, "
            f"duplicates {len(rows) - len(actual)})")
    counts = (sum(row[0] not in ("send", "send_root") for row in rows),
              sum(row[0] == "send" for row in rows), sum(row[0] == "send_root" for row in rows))
    require(counts == (378, 1512, 144), "finite:rows", f"unexpected family counts {counts}")


def exported_rows(module, alternatives, rows):
    fields = {name: value[1] for name, value in module["noInput"].body[1]}
    for label, row, phase, g, record, inventory in rows:
        keys = [name for name, _ in AXES[label]]
        bindings = dict(zip(keys, row, strict=True))
        port = 0 if phase == "stopped" else 4100

        def operand(node):
            if node[0] == "literal":
                return node[1]
            if node[0] == "name":
                return bindings[node[1]]
            require(node == ("+", ("field", ("name", "s"), "port"), ("name", "offset")),
                    f"operands:{label}", f"unexpected state-dependent operand {node}")
            return port + bindings["offset"]

        yield {
            "label": label, "choices": bindings,
            "operands": dict(zip((key for key, _ in module[label].parameters),
                                 map(operand, alternatives[label][1]), strict=True)),
            "pre": {
                "s": {"phase": phase, "requested": 0, "port": port, "generation": g, "record": record,
                      "inventory": inventory, "profile": "default", "status": 0, "code": ""},
                "inp": fields,
            },
        }


# Pin the proof interface separately from the generated semantics.
# The central kernel axiom audit is mandatory in addition to this source check.
TARGET_TYPES = {
    "initial_inv": ": Inv initial",
    "preserve": "(x y : PairState) (h : Inv x) (e : Step x y) : Inv y",
    "web_safe": "(x : PairState) (h : Reach x) : Safe x",
    "finite_row": "(x : PairState) (label : Label) (h : Inv x) (domain : Choices label) "
                  "(guard : enabled x label) : FiniteRow (representative x label) label",
    "row_lifting": "(x : PairState) (label : Label) (h : Inv x) (domain : Choices label) "
                   "(guard : enabled x label) (rowPreserved : Inv (advance (representative x label) label)) "
                   ": Inv (advance x label)",
    "coverage": "(x y : PairState) (label : Label) (h : Inv x) (edge : Edge x label y) : "
                "∃ row, FiniteRow row label ∧ (enabled x label ↔ enabled row label) ∧ "
                "replyOf y = replyOf (advance row label) ∧ "
                "y.s = frameState x.s label (replyOf (advance row label)) ∧ "
                "y.inp = recorded x.s.port label ∧ (Inv (advance row label) → Inv y)",
}
INVARIANT = (
    'def Inventory (v : String) : Prop := v = "empty" ∨ v = "present" ∨ v = "unreadable"',
    'def LivePort (port : Int) : Prop := port = 4100 ∨ port = 8787',
    'def Ports (phase : String) (port : Int) : Prop := '
    '(phase = "stopped" → port = 0) ∧ (phase ≠ "stopped" → LivePort port)',
    'def PhaseRecord (phase : String) (g record : Int) : Prop := '
    '(phase = "published" ∧ record = g) ∨ (phase = "replaced" ∧ record = 99) ∨ '
    '((phase = "stopped" ∨ phase = "bound" ∨ phase = "stopping") ∧ (record = 0 ∨ record = 99))',
    'def Shape (s : State) : Prop := 0 < s.generation ∧ Inventory s.inventory ∧ '
    'Ports s.phase s.port ∧ PhaseRecord s.phase s.generation s.record',
    'def Inv (x : PairState) : Prop := Safe x ∧ Shape x.s',
)
AUDITS = (
    "initial_inv", "ordinary_exact", "root_exact", "root_necessity", "root_sufficiency",
    "edge_equations", "preserve", "web_safe", "successful_cycles", "collision_99",
    "survives_98_and_100", "successorPreservation_witness", "finite_row", "row_initial",
    "row_guard", "request_host_guard", "ordinary_token_guard", "root_guard_tests",
    "row_reply", "step_decision", "previous_reply_irrelevant",
    "lifecycle_tests", "exit_arithmetic", "row_frame", "row_lifting", "coverage",
)
# Strip comments and strings before screening commands. Reject block comments
# in the hand-written proof rather than guessing their nesting and termination.
LEAN_TOKEN = re.compile(r'--[^\n]*|"(?:[^"\\]|\\.)*"|/\-|[^"]')


def check_proof(prefix, suffix, sections):
    declarations = re.split(r"\n(?=\S)", suffix.lstrip())
    invariant = tuple(" ".join(declaration.split())
                      for declaration in declarations if declaration.startswith("def "))[:len(INVARIANT)]
    require(invariant == INVARIANT, "lean:invariant", "invariant definition differs")
    commands = []
    for part in (prefix, suffix):
        cursor = 0
        rest = []
        for match in LEAN_TOKEN.finditer(part):
            require(match.start() == cursor and match[0] != "/-", "lean:scope", "unsupported proof token")
            cursor = match.end()
            if match[0].startswith("--"):
                continue
            rest.append('""' if match[0].startswith('"') else match[0])
        require(cursor == len(part), "lean:scope", "unconsumed proof source")
        commands.append("".join(rest))
    pre, proof = commands
    require(pre.split() == ["import", "Lean", "namespace", "WebInduction"],
            "lean:scope", "expected only the pinned import and namespace")
    require(proof.rstrip().endswith("\nend WebInduction"), "lean:scope", "namespace ending")
    forbidden = r"\b(?:import|namespace|section|end|open|axiom|axioms|opaque|constant|unsafe|partial|noncomputable|sorry|sorryAx|admit|native_decide|nativeDecide|run_tac|elab|macro|syntax|set_option|attribute|initialize|builtin_initialize|include|omit|where|notation|scoped|mutual|export|alias|run_meta|compile_inductive)\b"
    clean = re.sub(r"^#print axioms [A-Za-z_][A-Za-z_0-9]*$|^end WebInduction$", "",
                   proof, flags=re.MULTILINE)
    require(re.search(forbidden, clean) is None, "lean:scope", "unapproved proof command or term")
    require(not re.search(r"\b(?:Classical|Lean|ofReduceBool|ofReduceNat)\s*\.", clean),
            "lean:scope", "unapproved dependency")
    audits = tuple(re.findall(r"^#print axioms (\w+)$", proof, flags=re.MULTILINE))
    require(audits == AUDITS, "lean:audit", "missing or unexpected kernel dependency audit")
    generated = "\n".join(sections.values())
    names = set(re.findall(r"^(?:abbrev|def|structure|inductive) (\w+)", generated, flags=re.MULTILINE))
    declarations = list(re.finditer(r"^(?:private )?(?:theorem|def) ([A-Za-z_][A-Za-z_0-9]*)\b",
                                    clean, flags=re.MULTILINE))
    proof_names = [decl[1] for decl in declarations]
    require(len(proof_names) == len(set(proof_names)) and not names.intersection(proof_names),
            "lean:scope", "duplicate or replacement declaration")
    line_commands = [line for line in clean.splitlines() if line and not line[0].isspace()]
    require(all(re.match(r"(?:private )?(?:theorem|def) ", line) for line in line_commands),
            "lean:scope", "unexpected top-level proof command")
    for name, expected in TARGET_TYPES.items():
        signature = re.search(rf"^theorem {name}\b(.*?):=", clean, flags=re.MULTILINE | re.DOTALL)
        found = " ".join(signature[1].split()) if signature else None
        require(found == expected, f"lean:type:{name}", "target theorem signature")


def split_once(source, marker, subject):
    require(source.count(marker) == 1, subject, f"expected exactly one {marker.strip()}")
    return source.split(marker, 1)


def compare(quint, lean):
    module = Parser(quint).module()
    require("step" in module, "inventory", "missing step definition")
    alternatives = step_alternatives(module)
    check_inventory(module, alternatives)
    sections = Translation(module, alternatives).emit()
    prefix, rest = split_once(lean, BEGIN, "lean:region")
    region, suffix = split_once(rest, END, "lean:region")
    expected = "\n".join(sections.values())
    if region != expected:
        offset = next((i for i, (a, b) in enumerate(zip(region, expected)) if a != b),
                      min(len(region), len(expected)))
        for section, value in sections.items():
            if offset < len(value) + 1:
                raise Discrepancy(f"lean:translation:{section}", "canonical declaration bytes differ")
            offset -= len(value) + 1
        raise Discrepancy("lean:region", "extra generated region bytes")
    before, rest = split_once(suffix, SCHEMA_BEGIN, "finite:schema")
    schema, after = split_once(rest, SCHEMA_END, "finite:schema")
    require(schema == finite_schema(), "finite:schema", "canonical Lean finite schema differs")
    check_proof(prefix, before + after, sections | {"schema": schema})
    return module, alternatives, sections


def replace_once(source, old, new):
    require(source.count(old) == 1, "control:setup", f"expected unique mutation site {old!r}")
    return source.replace(old, new, 1)


def expect_discrepancy(subject, function, *args):
    try:
        function(*args)
    except Discrepancy as exc:
        require(exc.subject == subject, "control:diagnosis", f"expected {subject}, got {exc}")
    else:
        raise Discrepancy("control:missed", subject)


def weaken_safe(source, equality, lhs, rhs, reverse):
    replacement = f"({rhs} implies {lhs})" if reverse else f"({lhs} implies {rhs})"
    return replace_once(source, equality, replacement)


def controls(quint, lean, sections, rows):
    """Mutate independent in-memory copies, after checking the clean baseline digest."""
    host = 'if (input.hostPort != state.port) { status: 403, code: "invalid_host" }'
    old_method = ('if (input.method != "GET" and (input.path == "/healthz" or input.path == "/overview"))\n'
                  '      { status: 405, code: "method_not_allowed" }')
    q_precedence = replace_once(quint, host + "\n    else " + old_method, old_method + "\n    else " + host)
    send = "send(method, path, s.port + offset, token, announced)"
    root_send = "send_root(method, path, s.port + offset, announced, mounted, navigation)"
    temporary = "change(method)"
    q_swapped = replace_once(
        replace_once(replace_once(quint, send, temporary), root_send, send), temporary, root_send)
    lhs = '(s.status == 200 and s.code == "console_html")'
    rhs = ('(inp.path == "/" and inp.method == "GET" and inp.hostPort == s.port and inp.announced == 0\n'
           '          and inp.mounted and inp.navigation)')
    for subject, copy in (
        ("choices:send", replace_once(quint, "Set(-1, 1, 2)", "Set(-1, 1)")),
        ("lean:translation:expected", q_precedence),
        ("lean:translation:noInput", replace_once(quint, "assigned: 0, ok: true", "assigned: 1, ok: true")),
        ("lean:translation:send_root", replace_once(quint, '.with("mounted", mounted).with("navigation", navigation)',
                                                     '.with("mounted", mounted)')),
        ("lean:translation:publish", replace_once(quint, 'else s.record)', 'else 0)')),
        ("step", q_swapped),
        ("lean:translation:stop", replace_once(quint, 'if (s.record == s.generation) 0', 'if (s.record != s.generation) 0')),
        ("lean:translation:exit_host", replace_once(quint, 's.generation + 1', 's.generation + 2')),
        ("lean:translation:safe", weaken_safe(quint, lhs + " ==\n        " + rhs, lhs, rhs, False)),
        ("lean:translation:safe", weaken_safe(quint, lhs + " ==\n        " + rhs, lhs, rhs, True)),
    ):
        expect_discrepancy(subject, compare, copy, lean)

    def mutate_section(name, old, new, subject=None):
        original = sections[name]
        replacement = replace_once(original, old, new)
        expect_discrepancy(subject or f"lean:translation:{name}", compare,
                           quint, replace_once(lean, original, replacement))

    mutate_section("step", "token = (-1) ∨ token = 1 ∨ token = 2", "token = (-1) ∨ token = 1")
    mutate_section("noInput", "assigned := 0", "assigned := 1")
    mutate_section("publish", "else s.record", "else 0")
    # Keep the update syntactically valid while dropping the recorded navigation choice.
    root_source = sections["send_root"]
    flag = " with navigation := navigation }"
    require(root_source.count(flag) == 2, "control:setup", "recorded navigation writes")
    no_flag = root_source.replace(flag, " with navigation := noInput.navigation }")
    expect_discrepancy("lean:translation:send_root", compare, quint, replace_once(lean, root_source, no_flag))
    mutate_section("stop", "s.record = s.generation", "s.record ≠ s.generation")
    mutate_section("exit_host", "s.generation + 1", "s.generation + 2")
    mutate_section("safe", '((s.status = 200) ∧ (s.code = "console_html")) ↔',
                   '((s.status = 200) ∧ (s.code = "console_html")) →')
    safe = sections["safe"]
    equality = re.search(r'(\(\(s\.status = 200\) ∧ \(s\.code = "console_html"\)\)) ↔ (.*)\)\)\n$', safe)
    require(equality is not None, "control:setup", "Lean root biconditional")
    mutate_section("safe", equality[0], f"{equality[2]} → {equality[1]}))\n")
    first = '(if (input.hostPort ≠ state.port) then { status := 403, code := "invalid_host" } else '
    second = ('(if ((input.method ≠ "GET") ∧ ((input.path = "/healthz") ∨ (input.path = "/overview"))) '
              'then { status := 405, code := "method_not_allowed" } else ')
    mutate_section("expected", first + second, second + first)
    step_source = sections["step"]
    swap = replace_once(step_source, "=> action_send s inp method path (s.port + offset) token announced",
                        "=> action_send_root s inp method path (s.port + offset) announced false false")
    swap = replace_once(swap, "=> action_send_root s inp method path (s.port + offset) announced mounted navigation",
                        "=> action_send s inp method path (s.port + offset) (-1) announced")
    expect_discrepancy("lean:translation:step", compare, quint, replace_once(lean, step_source, swap))
    expect_discrepancy("finite:schema", compare, quint, replace_once(lean, "g = 98 ∨ g = 99", "g = 99"))
    expect_discrepancy("finite:rows", check_rows, [row for row in rows if row[3] != 98])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    output = parser.add_mutually_exclusive_group()
    output.add_argument("--negative", action="store_true", help="run isolated post-digest mutations")
    output.add_argument("--rows", action="store_true", help="emit canonical rows and operands as JSON")
    output.add_argument("--inventory", action="store_true", help="emit the whole parsed source inventory as JSON")
    args = parser.parse_args()
    try:
        source = WEB.read_bytes()
        require(hashlib.sha256(source).hexdigest() == DIGEST, "digest", str(WEB))
        quint = source.decode("utf-8")
        lean = LEAN.read_bytes().decode("utf-8")
        module, alternatives, sections = compare(quint, lean)
        axes = {label: domains for label, (domains, _) in alternatives.items()}
        rows = list(itertools.chain(lifecycle_rows(axes), request_rows(axes)))
        check_rows(rows)
        if args.negative:
            controls(quint, lean, sections, rows)
        if args.rows:
            json.dump(list(exported_rows(module, alternatives, rows)), sys.stdout, indent=2)
            print()
        elif args.inventory:
            json.dump({name: vars(decl) for name, decl in module.items()}, sys.stdout, indent=2)
            print()
        else:
            print(f"web.qnt correspondence: {len(alternatives)} alternatives, {len(RUNS)} runs, "
                  f"{len(rows)} canonical non-sentinel rows"
                  + ("; isolated negative controls rejected" if args.negative else ""))
    except (Discrepancy, OSError, UnicodeError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()
