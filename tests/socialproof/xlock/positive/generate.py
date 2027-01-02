#!/usr/bin/env python3
"""Emit the standalone local acquisition certificate. This producer is untrusted."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[3] / "scripts"))
import check_modes  # noqa: E402
SOURCE = HERE.parent / "x_submission.qnt"
PIN = "579ff9fb13d56b0bb446d62220c496de4549a25e278c88bf6cc5904d52165bb4"
# Keep an independent, reviewable inventory for this fragment. Other declarations
# remain literal bytes and are deliberately outside the local grammar check.
SPANS = {
    "module": (5, 5),
    "Result": (6, 6), "Caller": (7, 9), "State": (10, 14), "Input": (15, 15),
    "outcome": (17, 18), "u0": (19, 19), "u1": (20, 20), "d0": (21, 21),
    "unsent0": (22, 22), "idle": (24, 26), "initial": (27, 31),
    "roles": (32, 32), "callers": (33, 33),
    "state": (36, 36), "input": (37, 37),
    "event": (39, 40), "record": (41, 45), "init": (46, 46),
    "caller": (48, 49), "update": (50, 51), "journal": (52, 53),
    "row": (54, 55), "at": (56, 56), "advance": (61, 62),
    "finish": (63, 64), "openFd": (67, 68), "inode": (69, 70),
    "fixture": (79, 82), "enterAt": (85, 95), "enter": (96, 96),
    "preview": (104, 109), "seen": (118, 122), "readSynced": (123, 124),
    "read": (125, 153), "directory": (172, 177), "exclusive": (178, 189),
    "lookup": (198, 207), "cleanup": (208, 209), "validate": (210, 217),
    "opposing": (218, 219), "flock": (220, 229),
    "closeRejected": (230, 238), "acquisition": (456, 469),
}
SCHEMA = {
    "Result": dict(category="str", phase="int", durable="bool", selected="bool"),
    "Caller": dict(stage="str", dir="int", fd="int", hold="str", cause="str",
                   result="Result", again="bool"),
    "State": dict(callers="List[Caller]", leaf="str", creator="int", nestedParent="int",
                  records="List[str]", consumer="int", sender="int", attempts="int",
                  reply="str", peer="str", host="bool", hostPublished="bool"),
    "Input": dict(op="str", actor="int", value="str", slot="int", wall="int",
                  tick="int", ok="bool"),
}
# A mutant keeps line anchors and changes the actual emitted expression.
CONTROLS = {
    "drop-child": (33, "Set(1, 2, 3)", "Set(1, 2)"),
    "clear-advance": (62, 'cause: ""', 'cause: "EWOULDBLOCK"'),
    "lose-opponent": (219, "a != b", "a == b"),
    "mutate-event": (227, 'event("flock", a, value, -1)', 'event("flock", a, "held", -1)'),
    "drop-acquisition-clause": (465, 'who.cause == "EWOULDBLOCK"', 'who.cause == "Busy"'),
    "wrong-update-index": (51, "a - 1", "a - 0"),
    "wrong-field-type": (226, 'hold: "live"', 'hold: 1'),
}
TOKEN = re.compile(r'//[^\n]*|\s+|"[^"\\\n]*"|[A-Za-z_][A-Za-z_0-9]*|[0-9]+|'
                   r'\.\.\.|=>|==|!=|<=|>=|[{}()[\]:,.=+\-<>\']')
BINARY = {"implies": 10, "or": 20, "and": 30, "==": 40, "!=": 40,
          "<=": 50, "<": 50, ">=": 50, ">": 50, "-": 60}
GLOBALS = [("state", "State"), ("input", "Input")]


def quote(value):
    return json.dumps(value, ensure_ascii=True)


def lexer(raw):
    tokens = []
    at = 0
    while at < len(raw):
        match = TOKEN.match(raw, at)
        if not match:
            raise ValueError(f"unsupported token at {at}: {raw[at:at + 20]!r}")
        token = match.group()
        if not token.isspace() and not token.startswith("//"):
            tokens.append(token)
        at = match.end()
    return tokens


class Parser:
    def __init__(self, tokens):
        self.tokens = tokens
        self.index = 0

    def peek(self):
        return self.tokens[self.index] if self.index < len(self.tokens) else None

    def take(self, token=None):
        actual = self.peek()
        if actual is None or (token is not None and actual != token):
            raise ValueError(f"expected {token!r}, got {actual!r} at token {self.index}")
        self.index += 1
        return actual

    def eat(self, token):
        if self.peek() == token:
            self.take()
            return True
        return False

    def name(self):
        token = self.take()
        if not re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*", token):
            raise ValueError(f"expected identifier, got {token!r}")
        return token

    def type(self):
        name = self.name()
        if self.eat("["):
            child = self.type()
            self.take("]")
            return f"{name}[{child}]"
        return name

    def separated(self, end, item):
        children = []
        trailing = False
        while self.peek() != end:
            children.append(item())
            if not self.eat(","):
                break
            if self.peek() == end:
                trailing = True
        self.take(end)
        return children, trailing

    def args(self):
        self.take("(")
        values, trailing = self.separated(")", self.expr)
        if trailing:
            raise ValueError("unexpected trailing argument comma")
        return values

    def expr(self, minimum=0):
        token = self.take()
        if token == "if":
            self.take("(")
            cond = self.expr()
            self.take(")")
            yes = self.expr()
            self.take("else")
            left = ("if", cond, yes, self.expr())
        elif token == "(":
            left = ("group", self.expr())
            self.take(")")
        elif token in ("and", "all") and self.eat("{"):
            children, trailing = self.separated("}", self.expr)
            left = (token, children, trailing)
        elif token == "[":
            children, trailing = self.separated("]", self.expr)
            if trailing:
                raise ValueError("unexpected trailing list comma")
            left = ("list", children)
        elif token == "{":
            if self.peek() == "val":
                bindings = []
                while self.eat("val"):
                    name = self.name()
                    self.take("=")
                    bindings.append((name, self.expr()))
                left = ("block", bindings, self.expr())
                self.take("}")
            else:
                base = None
                if self.eat("..."):
                    base = self.expr()
                    self.take(",")

                def field():
                    name = self.name()
                    self.take(":")
                    return name, self.expr()

                fields, trailing = self.separated("}", field)
                left = ("rec", base, fields, trailing)
        elif token.startswith('"'):
            left = ("str", json.loads(token))
        elif token in ("true", "false"):
            left = ("bool", token)
        elif token == "-" or token.isdigit():
            number = self.take() if token == "-" else token
            if not number.isdigit():
                raise ValueError("expected a signed integer literal")
            left = ("int", int(("-" if token == "-" else "") + number))
        elif token in ("state", "input") and self.eat("'"):
            self.take("=")
            left = ("assign", token, self.expr())
        elif re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*", token):
            left = ("call", token, self.args(), True) if self.peek() == "(" else ("ref", token)
        else:
            raise ValueError(f"unsupported expression token {token!r}")

        while True:
            token = self.peek()
            if token == "." and minimum <= 90:
                self.take()
                name = self.name()
                if name in ("forall", "exists"):
                    self.take("(")
                    param = self.name()
                    self.take("=>")
                    left = ("quant", left, name, param, self.expr())
                    self.take(")")
                elif self.peek() == "(":
                    left = ("method", left, name, self.args())
                else:
                    left = ("field", left, name)
            elif (token in BINARY and BINARY[token] >= minimum
                  and not (token == "and" and self.tokens[self.index + 1:self.index + 2] == ["{"])):
                self.take()
                left = ("bin", token, left, self.expr(BINARY[token] + 1))
            else:
                return left

    def decl(self):
        pure = self.eat("pure")
        keyword = self.take()
        kind = {("def", True): "pureDef", ("val", True): "pureVal",
                ("def", False): "stateDef", ("val", False): "stateVal",
                ("action", False): "action"}[keyword, pure]
        name = self.name()

        def param():
            param_name = self.name()
            self.take(":")
            return param_name, self.type()

        parameters = self.eat("(")
        params, trailing = self.separated(")", param) if parameters else ([], False)
        annotation = self.type() if self.eat(":") else None
        self.take("=")
        expression = self.expr()
        if trailing or self.peek() is not None or (kind == "action" and annotation not in (None, "bool")):
            raise ValueError(f"unsupported declaration {name}")
        return name, kind, params, parameters, annotation, expression


def lean_type(kind):
    if "[" in kind:
        base, arg = kind[:-1].split("[", 1)
        return f"(.{base.lower()} {lean_type(arg)})"
    return f".{kind.lower()}"


def is_collection(kind, base):
    return kind is not None and kind.startswith(base + "[")


def element(kind):
    return kind.split("[", 1)[1][:-1]


def truth(value):
    return "true" if value else "false"


def lean_list(values):
    return "[" + ", ".join(values) + "]"


def ctor(name, *args):
    return "(" + " ".join([name, *args]) + ")"


def binding(item):
    name, kind = item
    return f"({quote(name)}, {lean_type(kind)})"


def context(items):
    return lean_list(map(binding, items))


def slot(constructor, ctx, index):
    name, kind = ctx[index]
    return ctor(constructor, context(ctx[:index]), quote(name), lean_type(kind), context(ctx[index + 1:]))


def resolve(context, name):
    for index, (bound, kind) in enumerate(context):
        if bound == name:
            return index, kind
    raise ValueError(f"unresolved variable {name}")


def cons(items):
    output = ".nil"
    for item in reversed(items):
        output = ctor(".cons", item, output)
    return output


class Elaborator:
    def __init__(self, control):
        self.decls = {}
        self.control = control

    def expr(self, node, ctx, want=None):
        kind, code = self.lower(node, ctx, want)
        if want is not None and kind != want:
            raise ValueError(f"expected {want}, got {kind} in {node!r}")
        return kind, code

    def lower(self, node, ctx, want):
        op, *args = node

        def lower(term, expected=None):
            return self.expr(term, ctx, expected)[1]

        if op == "str":
            return "str", ctor("Expr.str", quote(args[0]))
        if op in ("int", "bool"):
            return op, ctor(f"Expr.{op}", f"({args[0]})")
        if op == "group":
            kind, code = self.expr(args[0], ctx, want)
            return kind, ctor("Expr.group", code)
        if op == "ref" and any(name == args[0] for name, _ in ctx):
            index, kind = resolve(ctx, args[0])
            return kind, slot("Expr.slot", ctx, index)
        if op in ("call", "ref"):
            name, values, parens = args if op == "call" else (args[0], [], False)
            if name == "not" and len(values) == 1:
                return "bool", ctor("Expr.not", lower(values[0], "bool"))
            if name == "Set" and values:
                ty, first = self.expr(values[0], ctx, element(want) if is_collection(want, "Set") else None)
                values = [first] + [lower(term, ty) for term in values[1:]]
                return f"Set[{ty}]", ctor("Expr.set", lean_list(values))
            out, params, ambient = self.decls[name]
            if len(values) != len(params):
                raise ValueError(f"wrong arity for {name}")
            actual = cons([lower(arg, ty) for arg, (_, ty) in zip(values, params)])
            globals_ = cons([slot("Ref.slot", ctx, resolve(ctx, n)[0]) for n, _ in ambient])
            return out, ctor("Expr.call", f"q_{name}", globals_, actual, truth(parens))
        if op == "if":
            yes_type, yes = self.expr(args[1], ctx, want)
            return yes_type, ctor("Expr.ite", lower(args[0], "bool"), yes, lower(args[2], yes_type))
        if op == "field":
            base, name = args
            r, code = self.expr(base, ctx)
            return SCHEMA[r][name], ctor("Expr.field", f"Fields.{r.lower()}_{name}", code)
        if op == "bin":
            token, left_node, right_node = args
            lhs_type, left = self.expr(left_node, ctx)
            right = lower(right_node, lhs_type)
            operator = {"==": f"{lhs_type}Eq", "!=": f"{lhs_type}Ne", "<=": "le",
                        "<": "lt", ">=": "ge", ">": "gt", "-": "sub", "and": "conj",
                        "or": "disj", "implies": "implies"}[token]
            return ("int" if token == "-" else "bool"), ctor("Expr.bin", f".{operator}", left, right)
        if op == "list":
            nodes, = args
            ty, first = self.expr(nodes[0], ctx, element(want) if is_collection(want, "List") else None)
            return f"List[{ty}]", ctor("Expr.list", lean_list([first] + [lower(x, ty) for x in nodes[1:]]))
        if op == "method":
            base, name, values = args
            kind, code = self.expr(base, ctx)
            if name == "length" and not values:
                return "int", ctor("Expr.length", code)
            if name == "nth" and len(values) == 1:
                return element(kind), ctor("Expr.nth", code, lower(values[0], "int"))
            if name == "replaceAt" and len(values) == 2:
                return kind, ctor("Expr.replaceAt", code, lower(values[0], "int"), lower(values[1], element(kind)))
            if name == "contains" and len(values) == 1:
                ty = element(kind)
                return "bool", ctor("Expr.contains", lean_type(ty), code, lower(values[0], ty))
            raise ValueError(f"unsupported method {name}")
        if op == "quant":
            base, method, binder, body = args
            collection, code = self.expr(base, ctx)
            _, result = self.expr(body, [(binder, element(collection))] + ctx, "bool")
            return "bool", ctor("Expr.quant", truth(method == "forall"), quote(binder), code, result)
        if op == "rec":
            base, entries, trailing = args
            if base is None:
                r, base_code = want, "none"
            else:
                r, code = self.expr(base, ctx, want)
                base_code = ctor("some", code)
            fields = SCHEMA[r]
            rendered = []
            for name, x in entries:
                expected = fields[name]
                if self.control == "wrong-field-type" and r == "Caller" and name == "hold" and x == ("int", 1):
                    expected = None
                rendered.append(ctor("Entry.make", f"Fields.{r.lower()}_{name}", lower(x, expected)))
            return r, ctor("Expr.record", f"Fields.{r.lower()}_names", base_code,
                           lean_list(rendered), truth(trailing))
        if op == "block":
            binds, body = args
            bindings = []
            for name, term in binds:
                ty, code = self.expr(term, ctx)
                bindings.append((name, code))
                ctx = [(name, ty)] + ctx
            ty, result = self.expr(body, ctx, want)
            result = ctor("Block.body", result)
            for name, code in reversed(bindings):
                result = ctor("Block.bind", quote(name), code, result)
            return ty, ctor("Expr.block", result)
        if op in ("all", "and"):
            terms, trailing = args
            out = "action" if op == "all" else "bool"
            rendered = []
            for term in terms:
                ty, code = self.expr(term, ctx)
                if op == "all" and ty == "bool":
                    ty, code = "action", ctor("Expr.guard", code)
                if ty != out:
                    raise ValueError(f"unexpected {ty} in {op} block")
                rendered.append(code)
            return out, ctor("Expr.allBlock" if op == "all" else "Expr.andBlock",
                             lean_list(rendered), truth(trailing))
        if op == "assign":
            name, term = args
            return "action", ctor(f"Expr.assign{name.title()}", lower(term, name.title()))
        raise ValueError(f"unsupported AST {node!r}")

    def decl(self, expected, tokens):
        name, kind, params, parameters, annotation, node = Parser(tokens).decl()
        if name != expected or name in self.decls:
            raise ValueError(f"unexpected declaration {name!r}, wanted {expected!r}")
        ambient = [] if kind.startswith("pure") else GLOBALS
        want = "action" if kind == "action" else annotation
        ctx = params + ambient
        parts = []
        if name in ("validate", "flock"):
            # Give the proof a reduction boundary at the final source binding.
            # Both terms still come from this declaration's parsed tokens.
            if node[0] != "block" or not node[1] or node[1][-1][0] != "value":
                raise ValueError(f"missing final value binding in {name}")
            _, binds, body = node
            prefix = []
            for binder, rhs in binds[:-1]:
                ty, term = self.expr(rhs, ctx)
                prefix.append((binder, term))
                ctx = [(binder, ty)] + ctx
            value = f"part_{name}_value"
            rest = f"part_{name}_rest"
            _, rhs = self.expr(binds[-1][1], ctx, "str")
            parts.append(f"def {value} : Expr {context(ctx)} .str :=\n  {rhs}")
            ctx = [("value", "str")] + ctx
            ty, term = self.expr(body, ctx, want)
            parts.append(f"def {rest} : Block {context(ctx)} {lean_type(ty)} :=\n"
                         f"  {ctor('Block.body', term)}")
            block = ctor("Block.bind", quote("value"), value, rest)
            for binder, term in reversed(prefix):
                block = ctor("Block.bind", quote(binder), term, block)
            code = ctor("Expr.block", block)
        else:
            ty, code = self.expr(node, ctx, want)
        self.decls[name] = ty, params, ambient
        signature = context(params)
        decl = f'def q_{name} : Decl .{kind} {signature} {lean_type(ty)} :=\n  ⟨{quote(name)}, {code}⟩'
        return "\n\n".join([*parts, decl]), f"(q_{name}.code {truth(parameters)} {truth(annotation is not None)})"


def layout(lines):
    chunks = []
    selected = {}
    at = 0
    owners = {line: name for name, (first, last) in SPANS.items()
              for line in range(first, last + 1)}
    owner = None
    current = ""
    for line, raw in enumerate(lines, 1):
        next_owner = owners.get(line)
        if len(raw) > 256:
            raise ValueError(f"line {line} exceeds chunk budget")
        if current and (next_owner != owner or len(current) + len(raw) > 256):
            if owner:
                selected.setdefault(owner, []).append(len(chunks))
            chunks.append((at, current))
            at += len(current)
            current = ""
        owner = next_owner
        current += raw
    if current:
        if owner:
            selected.setdefault(owner, []).append(len(chunks))
        chunks.append((at, current))
    if selected.keys() != SPANS.keys():
        raise ValueError("missing declaration span")
    return chunks, selected


def balanced(names):
    if len(names) == 1:
        return f"ByteTree.leaf {names[0]}"
    mid = len(names) // 2
    return f"ByteTree.join ({balanced(names[:mid])}) ({balanced(names[mid:])})"


def join_text(parts):
    if len(parts) == 1:
        return parts[0]
    mid = len(parts) // 2
    return f"({join_text(parts[:mid])} ++ {join_text(parts[mid:])})"


def generate(raw, control):
    lines = raw.decode("ascii").splitlines(keepends=True)
    chunks, owners = layout(lines)
    out = [(HERE / "Kernel.lean.in").read_text(), "namespace XAcquisition",
           (HERE / "Source.lean.in").read_text(), "-- BEGIN GENERATED DERIVATIONS"]
    rows = {}
    for i, (at, chunk) in enumerate(chunks):
        out.append(f"def bytes_{i} : String := {quote(chunk)}")
    out.append("def sourceBytes : ByteTree :=\n  " + balanced([f"bytes_{i}" for i in range(len(chunks))]))
    compiler = Elaborator(control)
    for name, indices in owners.items():
        start = chunks[indices[0]][0]
        end = chunks[indices[-1]][0] + len(chunks[indices[-1]][1])
        tokens = []
        fragments = []
        for i in indices:
            fragment = lexer(chunks[i][1])
            tokens.extend(fragment)
            token_list = lean_list(map(quote, fragment))
            out.append(f"def tokens_{i} : List String := {token_list}\n"
                       f"theorem lex_{i} : LocalLex bytes_{i} tokens_{i} := by decide")
            offset, payload = chunks[i]
            fragments.append(f"(LexSpan.one (start := {offset}) lex_{i} "
                             f"(show bytes_{i}.length = {len(payload)} from rfl))")
        if len(fragments) > 1:
            def join(parts):
                if len(parts) == 1:
                    return parts[0]
                midpoint = len(parts) // 2
                return ctor("LexSpan.join", join(parts[:midpoint]), join(parts[midpoint:]))
            derivation = join(fragments)
        else:
            derivation = fragments[0]
        fragment_tokens = join_text([f"tokens_{i}" for i in indices])
        fragment_bytes = join_text([f"bytes_{i}" for i in indices])
        out.append(f"theorem span_{name} : LexSpan {start} {end} "
                   f"({fragment_bytes}) ({fragment_tokens}) :=\n  {derivation}")
        if name in SCHEMA:
            expected = f"(recordHeader {quote(name)} Fields.{name.lower()}_types {truth(name in ('Caller', 'State'))})"
        elif name == "module":
            expected = '⟨["module", "x_submission", "{"], 0, true⟩'
        elif name in ("state", "input"):
            expected = f'(varHeader {quote(name)} {lean_type(name.title())})'
        else:
            decl, expected = compiler.decl(name, tokens)
            out.append(decl)
        out.append(f"theorem checked_{name} : Checked {expected} {start} {end} ({fragment_bytes}) :=\n"
                   f"  Checked.ofSpan _ span_{name} (by rfl) (by rfl)")
        rows[name] = {"lines": list(SPANS[name]), "bytes": [start, end],
                      "chunks": indices, "tokens": len(tokens),
                      "references": sorted(set(re.findall(r"\bq_([a-zA-Z_0-9]+)\b", decl)) - {name}
                                           if name in compiler.decls else []),
                      "judgment": f"XAcquisition.checked_{name}"}
    inventory = lean_list(quote(n) for n in rows if n != "module")
    out.append(f"theorem uniqueSelectedNames : distinctNames {inventory} = true := by rfl")
    out.extend(f"#print axioms checked_{name}" for name in rows)
    out.append("-- END GENERATED DERIVATIONS")
    out.append("end XAcquisition")
    out.append((HERE / "Proofs.lean.in").read_text())
    return "\n\n".join(out) + "\n", {
        "bytes": len(raw),
        "chunks": len(chunks),
        "spans": rows,
        "obligations": {
            "init": "initial_acquisition",
            "caller/update": ["caller_slots", "update_slots"],
            "advance/validate": ["advance_clears_cause", "validate_edge", "validate_clears_cause"],
            "opposing/cleanup": ["opposing_slots", "cleanup_frame", "cleanup_preserves_opposing"],
            "flock": {
                "actors": [1, 2, 3],
                "io": [False, True],
                "theorems": ["flock_edge", "flock_event_acquisition", "flock_event_conflict",
                             "flock_held_or_conflict", "flock_acquisition"],
            },
            "acquisitionClauses": [
                {"lines": [461, 462], "control": "stepArbitraryFallback"},
                {"lines": [463, 464], "controls": ["stepIOAsBusy", "stepBusyCloseIO"]},
                {"lines": [465, 466], "theorem": "flock_event_acquisition",
                 "control": "stale_cause_rejected"},
            ],
        },
    }


def emit_control(options, raw, parser):
    if not check_modes.controls():
        raise SystemExit("--control requires controls")
    line, before, after = CONTROLS[options.control]
    lines = raw.splitlines(keepends=True)
    if lines[line - 1].count(before.encode()) != 1:
        parser.error("control anchor did not match exactly once")
    lines[line - 1] = lines[line - 1].replace(before.encode(), after.encode())
    mutated = b"".join(lines)
    if options.control_source:
        options.control_source.write_bytes(mutated)
    certificate, coverage = generate(mutated, options.control)
    options.output.write_text(certificate)
    if options.coverage:
        coverage["sourceSha256"] = hashlib.sha256(mutated).hexdigest()
        coverage["control"] = options.control
        options.coverage.write_text(json.dumps(coverage, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=HERE / "Acquisition.lean")
    parser.add_argument("--coverage", type=Path)
    parser.add_argument("--control", choices=CONTROLS)
    parser.add_argument("--control-source", type=Path, help="write the changed Quint bytes for the byte audit")
    options = parser.parse_args()
    if options.control and options.output.resolve() == (HERE / "Acquisition.lean"):
        parser.error("write a control to the coordinator's private run directory")
    if options.control_source and not options.control:
        parser.error("--control-source requires --control")
    if options.control_source and options.control_source.resolve() == SOURCE.resolve():
        parser.error("write changed Quint bytes to a separate private path")
    raw = SOURCE.read_bytes()
    if hashlib.sha256(raw).hexdigest() != PIN:
        parser.error("reviewed source digest differs")
    if options.control:
        emit_control(options, raw, parser)
        return
    certificate, coverage = generate(raw, None)
    options.output.write_text(certificate)
    if options.coverage:
        coverage["sourceSha256"] = hashlib.sha256(raw).hexdigest()
        coverage["control"] = None
        options.coverage.write_text(json.dumps(coverage, indent=2) + "\n")


if __name__ == "__main__":
    main()
