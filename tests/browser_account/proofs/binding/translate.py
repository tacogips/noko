"""Translate the pinned Quint declaration closure into a standalone Lean target."""

import argparse
import hashlib
import json
import re
from pathlib import Path


PIN = "6cb7a4d89a15a09b356968b693e62fc6e24b0e3999e49d83f5497206d51ebba9"
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
SOURCE = ROOT / "odin/webauth/account_binding.qnt"
TOKEN = re.compile(
    r'(?P<skip>\s+|//[^\n]*)|(?P<string>"[A-Za-z0-9_/-]*")|'
    r'(?P<word>[A-Za-z_][A-Za-z_0-9]*)|(?P<int>0|[1-9][0-9]*)|'
    r"(?P<symbol>==|!=|>=|<=|[{}\[\]():,.'=+<>-])"
)
WORD = re.compile(r"[A-Za-z_][A-Za-z_0-9]*")
PRECEDENCE = {"implies": 1, "or": 2, "and": 3, "==": 4, "!=": 4,
              ">": 5, ">=": 5, "<": 5, "<=": 5, "+": 6}


class Rejected(ValueError):
    pass


class Parser:
    def __init__(self, source):
        self.source = source
        self.offset = 0
        self.token = ""
        self.advance()

    def reject(self, message):
        line = self.source.count("\n", 0, self.offset) + 1
        raise Rejected(f"line {line}: {message}")

    def advance(self):
        while self.offset < len(self.source):
            match = TOKEN.match(self.source, self.offset)
            if match is None:
                self.reject("unsupported token")
            self.offset = match.end()
            if match.lastgroup != "skip":
                self.token = match[0]
                return
        self.token = ""

    def accept(self, token):
        if self.token != token:
            return False
        self.advance()
        return True

    def require(self, token):
        if not self.accept(token):
            self.reject(f"expected {token!r}, got {self.token!r}")

    def name(self):
        name = self.token
        if WORD.fullmatch(name) is None:
            self.reject(f"expected identifier, got {name!r}")
        self.advance()
        return name

    def items(self, end, parse):
        items = []
        while self.token != end:
            items.append(parse())
            if not self.accept(","):
                break
        self.require(end)
        return items

    def annotation(self):
        name = self.name()
        if name == "Set":
            self.require("[")
            element = self.annotation()
            self.require("]")
            return ["set", element]
        return name

    def field(self, value):
        name = self.name()
        self.require(":")
        return [name, value()]

    def declaration(self):
        kind = self.name()
        if kind == "pure":
            kind += " " + self.name()
        name = self.name()
        if kind == "type":
            self.require("=")
            self.require("{")
            return [kind, name, self.items("}", lambda: self.field(self.annotation))]
        if kind == "var":
            self.require(":")
            return [kind, name, self.annotation()]
        if kind not in {"pure def", "pure val", "val", "action"}:
            self.reject(f"unsupported declaration {kind!r}")
        params = []
        if kind == "pure def":
            self.require("(")
            params = self.items(")", lambda: self.field(self.annotation))
        elif kind == "action" and self.accept("("):
            params = self.items(")", lambda: self.field(self.annotation))
        annotation = self.annotation() if self.accept(":") else None
        self.require("=")
        return [kind, name, params, annotation, self.block_body()]

    def block_body(self):
        bindings = []
        while self.token in {"val", "nondet"}:
            kind = self.name()
            name = self.name()
            self.require("=")
            bindings.append([kind, name, self.expression()])
        body = self.expression()
        return ["block", bindings, body] if bindings else body

    def atom(self):
        if self.accept("("):
            body = self.expression()
            self.require(")")
            return ["group", body]
        if self.accept("if"):
            self.require("(")
            condition = self.expression()
            self.require(")")
            yes = self.expression()
            self.require("else")
            return ["if", condition, yes, self.expression()]
        if self.token in {"all", "any", "and"}:
            op = self.name()
            self.require("{")
            return [op, self.items("}", self.expression)]
        if self.accept("{"):
            if self.token in {"val", "nondet"}:
                body = self.block_body()
                self.require("}")
                return ["scoped", body]
            return ["record", self.items("}", lambda: self.field(self.expression))]
        if self.token.startswith('"'):
            literal = json.loads(self.token)
            self.advance()
            return ["str", literal]
        negative = self.accept("-")
        if negative or self.token.isdecimal():
            if not self.token.isdecimal():
                self.reject("expected an integer literal")
            value = int(self.token)
            self.advance()
            return ["int", -value if negative else value]
        if self.token in {"true", "false"}:
            return ["bool", self.name() == "true"]
        name = self.name()
        if self.accept("'"):
            self.require("=")
            return ["assign", name, self.expression()]
        if self.accept("("):
            return ["call", name, self.items(")", self.expression)]
        return ["name", name]

    def expression(self, minimum=1):
        left = self.atom()
        while self.accept("."):
            field = self.name()
            if self.accept("("):
                left = ["method", left, field, self.items(")", self.expression)]
            else:
                left = ["field", left, field]
        while (precedence := PRECEDENCE.get(self.token, 0)) >= minimum:
            op = self.name() if self.token.isalpha() else self.token
            if op not in {"implies", "or", "and"}:
                self.advance()
            right = self.expression(precedence if op == "implies" else precedence + 1)
            left = ["binary", op, left, right]
        return left

    def module(self):
        self.require("module")
        self.require("account_binding")
        self.require("{")
        declarations = []
        while True:
            declaration = self.declaration()
            declarations.append(declaration)
            if declaration[:2] == ["val", "safe"]:
                break
        # The rest of this byte-pinned module contains the directed actions
        # and runs. No name in the proved closure may resolve into that suffix.
        if self.token != "action":
            self.reject("expected the directed-action suffix")
        return declarations


def parse(data):
    return Parser(data.decode("ascii")).module()


def parse_pinned(data):
    if hashlib.sha256(data).hexdigest() != PIN:
        raise Rejected("Quint source does not match the reviewed byte pin")
    return parse(data)


def structurally_check(parsed, embedded, path="$"):
    if type(parsed) is not type(embedded):
        raise Rejected(f"structural mismatch at {path}: node type")
    if isinstance(parsed, list):
        if len(parsed) != len(embedded):
            raise Rejected(f"structural mismatch at {path}: node length")
        for index, (expected, actual) in enumerate(zip(parsed, embedded)):
            structurally_check(expected, actual, f"{path}[{index}]")
    elif parsed != embedded:
        raise Rejected(f"structural mismatch at {path}: {parsed!r} != {embedded!r}")


def identifier(name):
    return f"«{name}»"


def application(function, args):
    return "(" + " ".join([function, *args]) + ")" if args else function


def conjunction(op, terms, identity):
    return "(" + f" {op} ".join(terms) + ")" if terms else identity


def set_of(element):
    return ("set", element)


def annotation_type(annotation):
    if isinstance(annotation, list):
        return set_of(annotation_type(annotation[1]))
    return annotation


def lean_type(typ):
    if isinstance(typ, tuple):
        return f"(QSet {lean_type(typ[1])})"
    return {"int": "Int", "bool": "Prop", "str": "String", "action": "Action"}.get(
        typ, identifier(typ)
    )


def unique(items):
    found = dict(items)
    if len(found) != len(items):
        raise Rejected("duplicate declaration, binder, or field")
    return found


class Compiler:
    def __init__(self, declarations):
        self.declarations = unique([(d[1], d) for d in declarations])
        self.records = {}
        self.variables = {}
        self.definitions = {}
        self.active = set()
        self.output = []
        for kind, name, *args in declarations:
            if kind == "type":
                fields = unique([(f, annotation_type(t)) for f, t in args[0]])
                self.add_record(name, fields)
            elif kind == "var":
                self.variables[name] = annotation_type(args[0])
                self.check_type(self.variables[name])
        self.add_record("Valuation", self.variables)

    def check_type(self, typ):
        if isinstance(typ, tuple):
            self.check_type(typ[1])
        elif typ not in {"int", "bool", "str"} and typ not in self.records:
            raise Rejected(f"unknown value type {typ!r}")

    def add_record(self, name, fields):
        for typ in fields.values():
            self.check_type(typ)
        if name in self.records:
            raise Rejected(f"duplicate record {name}")
        self.records[name] = fields
        lines = [f"structure {identifier(name)} where"]
        lines += [f"  {identifier(f)} : {lean_type(t)}" for f, t in fields.items()]
        self.output.append("\n".join(lines))

    def require_type(self, actual, expected):
        if expected is not None and actual != expected:
            raise Rejected(f"expected {expected!r}, got {actual!r}")

    def value(self, node, env, expected=None):
        actual, term = self.expression(node, env, expected)
        self.require_type(actual, expected)
        return actual, term

    def term(self, node, env, expected):
        return self.value(node, env, expected)[1]

    def new_local(self, env, name, typ):
        # Prefix each local by its scope depth so a binder never captures an
        # already compiled argument or one of the generated state parameters.
        term = identifier(f"local_{len(env)}_{name}")
        return dict(env, **{name: (typ, term)}), term

    def definition(self, name):
        if name in self.definitions:
            return self.definitions[name]
        if name not in self.declarations or name in self.active:
            raise Rejected(f"unresolved or recursive declaration {name!r}")
        self.active.add(name)
        kind, _, *args = self.declarations[name]
        if kind not in {"action", "val", "pure def", "pure val"}:
            raise Rejected(f"{name!r} is not callable")
        params, annotation, body = args
        unique(params)
        expected = annotation_type(annotation)
        env = {}
        binders = []
        context = None
        if kind == "action":
            self.require_type(expected, "bool" if expected is not None else None)
            expected = "action"
            if name != "init":
                context = "step"
                env["s"] = (self.variables["s"], "previous")
                binders.append("(previous : «State»)")
        elif kind == "val":
            context = "safe"
            env = {field: (typ, f"valuation.{identifier(field)}")
                   for field, typ in self.variables.items()}
            binders.append("(valuation : «Valuation»)")
        if expected is not None and expected != "action":
            self.check_type(expected)
        arguments = []
        for parameter, annotation in params:
            typ = annotation_type(annotation)
            self.check_type(typ)
            env, local = self.new_local(env, parameter, typ)
            arguments.append(typ)
            binders.append(f"({local} : {lean_type(typ)})")
        try:
            typ, term = self.value(body, env, expected)
        except Rejected as error:
            raise Rejected(f"{name}: {error}") from error
        signature = " ".join([identifier(name), *binders])
        self.output.append(f"def {signature} : {lean_type(typ)} :=\n  {term}")
        self.active.remove(name)
        self.definitions[name] = (context, arguments, typ)
        return self.definitions[name]

    def call(self, name, args, env):
        if name in env:
            if args:
                raise Rejected(f"local {name!r} is not callable")
            return env[name]
        context, params, typ = self.definition(name)
        if len(args) != len(params):
            raise Rejected(f"wrong arity for {name!r}")
        terms = [self.term(arg, env, t) for arg, t in zip(args, params)]
        if context == "step":
            if env.get("s") != ("State", "previous"):
                raise Rejected(f"step call {name!r} outside prior state scope")
            terms.insert(0, "previous")
        elif context == "safe":
            if env.get("s") != ("State", "valuation.«s»"):
                raise Rejected(f"valuation read {name!r} outside safe scope")
            terms.insert(0, "valuation")
        return typ, application(identifier(name), terms)

    def expression(self, node, env, expected):
        tag, *args = node
        if tag in {"group", "scoped"}:
            return self.value(args[0], env, expected)
        if tag in {"str", "bool", "int"}:
            spelling = json.dumps(args[0])
            if tag == "bool":
                return tag, "True" if args[0] else "False"
            return tag, f"({spelling} : Int)" if tag == "int" else spelling
        if tag == "name":
            return self.call(args[0], [], env)
        if tag == "call":
            name, operands = args
            if name == "Set":
                return self.set_literal(operands, env, expected)
            if name == "not":
                if len(operands) != 1:
                    raise Rejected("not expects one operand")
                return "bool", f"(¬ {self.term(operands[0], env, 'bool')})"
            return self.call(name, operands, env)
        if tag == "record":
            return self.record(args[0], env, expected)
        if tag in {"method", "field"}:
            typ, base = self.value(args[0], env)
            if tag == "field":
                return self.field_type(typ, args[1]), f"({base}).{identifier(args[1])}"
            return self.method(typ, base, args[1], args[2], env)
        if tag == "if":
            condition = self.term(args[0], env, "bool")
            typ, yes = self.value(args[1], env, expected)
            no = self.term(args[2], env, typ)
            return typ, f"(if {condition} then {yes} else {no})"
        if tag == "binary":
            return self.binary(*args, env)
        if tag == "and":
            return "bool", conjunction("∧", [self.term(x, env, "bool") for x in args[0]], "True")
        if tag in {"all", "any"}:
            identity = "(.test True)" if tag == "all" else "(.test False)"
            terms = [self.action(child, env) for child in args[0]]
            if not terms:
                return "action", identity
            result = terms[-1]
            for term in reversed(terms[:-1]):
                result = f"(.{tag} {term} {result})"
            return "action", result
        if tag == "assign":
            name, rhs = args
            typ = self.field_type("Valuation", name)
            return "action", f"(.write (fun post => post.{identifier(name)} = {self.term(rhs, env, typ)}))"
        if tag == "block":
            return self.block(*args, env, expected)
        raise Rejected(f"unsupported syntax {tag!r}")

    def block(self, bindings, body, env, expected):
        if not bindings:
            return self.value(body, env, expected)
        (kind, name, expression), *remaining = bindings
        if kind == "nondet":
            if expression[0] != "method" or expression[2:] != ["oneOf", []]:
                raise Rejected("nondet requires a single oneOf domain")
            domain_type, domain = self.value(expression[1], env)
            if not isinstance(domain_type, tuple):
                raise Rejected("oneOf requires a set")
            inner_env, local = self.new_local(env, name, domain_type[1])
            _, action = self.block(remaining, body, inner_env, "action")
            return "action", f"(.choose {domain} (fun {local} => {action}))"
        if kind != "val":
            raise Rejected(f"unsupported binding {kind!r}")
        typ, value = self.value(expression, env)
        self.check_type(typ)
        inner_env, local = self.new_local(env, name, typ)
        result, term = self.block(remaining, body, inner_env, expected)
        return result, f"(let {local} : {lean_type(typ)} := {value}; {term})"

    def action(self, node, env):
        typ, expression = self.value(node, env)
        if typ == "bool":
            return f"(.test {expression})"
        self.require_type(typ, "action")
        return expression

    def set_literal(self, operands, env, expected):
        if expected is not None and not isinstance(expected, tuple):
            raise Rejected("Set literal requires a set type")
        element = expected[1] if expected else None
        values = []
        for operand in operands:
            element, term = self.value(operand, env, element)
            values.append(term)
        if element is None:
            raise Rejected("empty Set requires an element type")
        typ = set_of(element)
        self.check_type(typ)
        return typ, "(setOfList [" + ", ".join(values) + f"] : {lean_type(typ)})"

    def field_type(self, typ, name):
        if name not in self.records.get(typ, {}):
            raise Rejected(f"unknown field {name!r} for {typ!r}")
        return self.records[typ][name]

    def record(self, fields, env, expected):
        values = unique(fields)
        if expected is None:
            matching = [name for name, shape in self.records.items() if shape.keys() == values.keys()]
            if len(matching) > 1:
                raise Rejected("ambiguous record shape")
            if matching:
                expected = matching[0]
            else:
                types = {name: self.value(node, env)[0] for name, node in fields}
                expected = "AnonymousRecord" + str(len(self.records))
                self.add_record(expected, types)
        if self.records.get(expected, {}).keys() != values.keys():
            raise Rejected(f"incomplete or unexpected fields for {expected!r}")
        terms = [f"{identifier(name)} := {self.term(node, env, self.field_type(expected, name))}"
                 for name, node in fields]
        return expected, "({ " + ", ".join(terms) + f" }} : {lean_type(expected)})"

    def method(self, typ, base, name, args, env):
        if name == "with" and len(args) == 2 and args[0][0] == "str":
            field = args[0][1]
            value = self.term(args[1], env, self.field_type(typ, field))
            return typ, f"({{ {base} with {identifier(field)} := {value} }} : {lean_type(typ)})"
        if not isinstance(typ, tuple) or len(args) != 1:
            raise Rejected(f"unsupported method {name!r} for {typ!r}")
        if name == "contains":
            return "bool", f"({base} {self.term(args[0], env, typ[1])})"
        operand = self.term(args[0], env, typ)
        if name == "union":
            return typ, f"(setUnion {base} {operand})"
        if name == "exclude":
            return typ, f"(setExclude {base} {operand})"
        if name == "subseteq":
            return "bool", f"(setSubset {base} {operand})"
        raise Rejected(f"unsupported set method {name!r}")

    def binary(self, op, left, right, env):
        if op in {"==", "!="}:
            typ, lhs = self.value(left, env)
            rhs = self.term(right, env, typ)
            return "bool", f"({lhs} {'=' if op == '==' else '≠'} {rhs})"
        if op in {"and", "or", "implies"}:
            lhs, rhs = [self.term(x, env, "bool") for x in (left, right)]
            if op == "implies":
                return "bool", f"({lhs} → {rhs})"
            return "bool", conjunction({"and": "∧", "or": "∨"}[op], [lhs, rhs], "True")
        lhs, rhs = [self.term(x, env, "int") for x in (left, right)]
        if op == "+":
            return "int", f"({lhs} + {rhs})"
        if op in {"<", "<=", ">", ">="}:
            symbol = {"<": "<", "<=": "≤", ">": ">", ">=": "≥"}[op]
            return "bool", f"({lhs} {symbol} {rhs})"
        raise Rejected(f"unsupported operator {op!r}")

    def generate(self):
        for name, signature in [
            ("init", (None, [], "action")),
            ("step", ("step", [], "action")),
            ("safe", ("safe", [], "bool")),
        ]:
            if self.definition(name) != signature:
                raise Rejected(f"unexpected signature for {name}")
        expected = set(self.records) | set(self.variables) | set(self.definitions)
        if set(self.declarations) - expected:
            raise Rejected(f"unused declarations before safe: {sorted(set(self.declarations) - expected)}")
        return "\n\n".join(self.output)


def lean_target(parsed, embedded):
    structurally_check(parsed, embedded)
    declarations = Compiler(embedded).generate()
    target = (HERE / "Semantics.lean.in").read_text(encoding="utf-8")
    marker = "-- QUINT DECLARATIONS"
    if target.count(marker) != 1:
        raise Rejected("expected one declaration insertion point")
    # Records must precede Action, which refers to the generated Valuation.
    # Emit Action and its lemmas immediately after Valuation, before any action.
    records, definitions = declarations.split("\n\nstructure «Valuation» where\n", 1)
    valuation, remainder = definitions.split("\n\n", 1)
    target = target.replace("-- QUINT VALUATION", records + "\n\nstructure «Valuation» where\n" + valuation)
    return target.replace(marker, remainder)


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--syntax", type=Path, required=True, help="structural JSON tree")
    mode = cli.add_mutually_exclusive_group(required=True)
    mode.add_argument("--extract", action="store_true", help="write the canonical syntax tree")
    mode.add_argument("--lean", type=Path, help="check the embedded tree and write Lean")
    args = cli.parse_args()
    try:
        parsed = parse_pinned(SOURCE.read_bytes())
        if args.extract:
            args.syntax.write_text(json.dumps(parsed, indent=2) + "\n", encoding="utf-8")
        else:
            embedded = json.loads(args.syntax.read_text(encoding="utf-8"))
            args.lean.write_text(lean_target(parsed, embedded), encoding="utf-8")
    except (ValueError, OSError) as error:
        cli.exit(1, f"binding translation: {error}\n")


if __name__ == "__main__":
    main()
