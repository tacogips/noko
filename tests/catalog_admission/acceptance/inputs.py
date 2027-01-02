"""Acceptance 2. Identity, limits, refusals, isolation, batches and launch denial.

Every refusal is checked for a failing exit, empty stdout, redacted stderr, an
unchanged catalog and an empty launch log. GraphQL refusals are typed failures
with no data and the same catalog and launch checks. A refusal case only counts
when the same request without its defect is accepted, so each group ends with
or starts from a positive baseline.
"""
import json
import sqlite3
from contextlib import contextmanager

from . import plans
from .harness import b64, flags, inline, lit, read_query, write_query

P1, Q1 = "héllo=wörld=3", "日本語=ß"
NOTE = ", request: %s, reason: \"t\""


def shown(fx, ident, snapshot, supplied, deps=()):
    args = ["show", ident] + ([snapshot] if snapshot else [])
    return json.loads(fx.read_only(*args, *flags(supplied, deps)))


def register(fx, ident, source, supplied, deps=()):
    path = fx.write(ident + ".json", source)
    return fx.change("import", ident, path, inputs=flags(supplied, deps))["snapshots"][0]


def identity(fx):
    fx.secret(P1, Q1, "second=value")
    declared = [("p", P1), ("q", Q1)]
    source = plans.typed("typed", [("p", None), ("q", "dflt")])
    path = fx.write("typed.json", source)
    key = fx.next_key()
    s1 = fx.change("import", "typed", path, inputs=flags(list(reversed(declared))), request=key)["snapshots"][0]
    first = shown(fx, "typed", s1, declared)
    assert (first["revision"], first["instance"]) == plans.digests(source, declared), "golden in declaration order"
    assert shown(fx, "typed", s1, list(reversed(declared))) == first, "input order changes no digest"
    assert fx.change("import", "typed", path, inputs=flags(declared), request=key)["snapshots"] == [s1], "retry ignores input order"

    # An explicit value equal to the default is the same instance. An override is not.
    default_source = plans.typed("dflt", [("p", None), ("q", "dflt")])
    ds = register(fx, "dflt", default_source, [("p", P1)])
    defaulted = shown(fx, "dflt", ds, [("p", P1)])
    assert defaulted["instance"] == plans.digests(default_source, [("p", P1), ("q", "dflt")])[1]
    assert shown(fx, "dflt", ds, [("p", P1), ("q", "dflt")]) == defaulted
    fx.refused("show", "dflt", *flags(declared))
    override_source = plans.typed("over", [("p", None), ("q", "dflt")])
    overridden = register(fx, "over", override_source, declared)
    assert shown(fx, "over", overridden, declared)["instance"] == plans.digests(override_source, declared)[1]

    # Only an update registers another instance of the same revision.
    changed = [("p", "second=value"), ("q", Q1)]
    s2 = fx.change("update", "typed", path, "--expected", s1, inputs=flags(changed))["snapshots"][0]
    second = shown(fx, "typed", s2, changed)
    assert second["revision"] == first["revision"] and second["instance"] != first["instance"]
    assert second["instance"] == plans.digests(source, changed)[1]
    # Only the live head carries its origin and activation state; the rest of an old row never changes.
    head_only = ("originId", "activationState")
    assert first["activationState"] == second["activationState"] == "ACTIVE", "the live head is active"
    assert first["originId"] == second["originId"] and first["originId"].endswith("/typed"), "one origin per workflow"
    old = shown(fx, "typed", s1, declared)
    assert not any(k in old for k in head_only), "an old row has no present state"
    assert old == {k: v for k, v in first.items() if k not in head_only}, "old rows stay readable"
    fx.refused("show", "typed", *flags(declared))
    fx.refused("show", "typed", s1, *flags(changed))
    assert fx.read_only("export", "typed", *flags(changed)) == source
    return source, s2, changed


def limits(fx):
    names = [f"p{i:03d}".ljust(128, "x") for i in range(64)]
    values = [f"{i:03d}".ljust(4096, "v") for i in range(64)]
    full = list(zip(names, values))
    assert sum(len(n) + len(v) for n, v in full) == 270336
    source = plans.typed("limit64", [(n, None) for n in names], used=1)
    fx.secret(values[0])
    # The exact limits register in any supplied order and hash in declaration order.
    s1 = register(fx, "limit64", source, list(reversed(full)))
    assert shown(fx, "limit64", s1, full)["instance"] == plans.digests(source, full)[1]
    for bad in ([*full[:-1], (names[-1], values[-1] + "v")], [*full, ("extra", "x")], [*full[:-1], ("n" * 129, "x")],
                [*full[:-1], (names[-1], " ")], full[:-1]):
        fx.refused("update", "limit64", "limit64.json", "--expected", s1, *flags(bad), "--request", fx.next_key(), "--reason", "limit")
        fx.refused("show", "limit64", *flags(bad))

    deps = [f"d{i:02d}" for i in range(64)]
    ok = register(fx, "limitdeps", plans.typed("limitdeps", [("p", None)], deps), [("p", "x")], deps)
    assert shown(fx, "limitdeps", ok, [("p", "x")], deps)["snapshot"] == ok
    fx.refused("show", "limitdeps", *flags([("p", "x")], [*deps, "d64"]))
    wide = [f"w{i:02d}" for i in range(65)]
    wide_path = fx.write("wide.json", plans.typed("wide", [("p", None)], wide))
    for grant in (wide[:64], wide):
        fx.refused("import", "wide", wide_path, *flags([("p", "x")], grant), "--request", fx.next_key(), "--reason", "wide")
    exact = "i" * 128
    held = register(fx, "idlimit", plans.typed("idlimit", [("p", None)], [exact]), [("p", "x")], [exact])
    assert shown(fx, "idlimit", held, [("p", "x")], [exact])["snapshot"] == held
    fx.refused("show", "idlimit", *flags([("p", "x")], ["i" * 129]))


def refusals(fx, typed_head):
    deps = ["d1", "d2"]
    source = plans.typed("deps", [("p", None)], deps)
    path = fx.write("deps.json", source)
    note = ("--request", fx.next_key(), "--reason", "deny")
    for grant in ([], ["d1"], ["d2"], ["d1", "d2", "d3"], ["d1", "d1", "d2"], ["d1", "d2", ""], ["d1", "d2", "bad id"], ["d1", "d2", "x" * 129]):
        fx.refused("import", "deps", path, *flags([("p", "x")], grant), *note)
    snapshot = register(fx, "deps", source, [("p", "x")], list(reversed(deps)))
    for verb in ("show", "inspect", "validate", "export"):
        fx.refused(verb, "deps", *flags([("p", "x")], ["d1"]))
        fx.refused(verb, "deps", *flags([("p", "x")], [*deps, "d3"]))
        fx.read_only(verb, "deps", *flags([("p", "x")], deps))

    # One parameter plan. Each defect is the only thing wrong with its request.
    single = plans.typed("badin", [("p", None)])
    single_path = fx.write("badin.json", single)
    tail = ("--request", fx.next_key(), "--reason", "bad")
    for supplied in ([], [("q", "a")], [("p", "a"), ("p", "b")], [("p", "a"), ("z", "b")], [("p", " ")], [("p", "x" * 4097)]):
        fx.refused("import", "badin", single_path, *flags(supplied), *tail)
    for token in ("p", "=a", ""):
        fx.refused("import", "badin", single_path, "--param", "p=x", "--param", token, *tail)
    fx.refused("import", "badin", single_path, "--param", b"p=\xff", *tail)
    fx.refused("import", "badin", single_path, *tail, "--param", code=2)
    # The typed head also refuses bad updates. The expected head is current.
    for supplied in ([], [("p", "a"), ("p", "b")], [("p", "a"), ("z", "b")], [("p", "a"), ("q", "\t")]):
        fx.refused("update", "typed", "typed.json", "--expected", typed_head, *flags(supplied), "--request", fx.next_key(), "--reason", "bad")
    bad_type = plans.typed("number", [("p", None)]).replace(b'"type":"text"', b'"type":"number"')
    fx.refused("import", "number", fx.write("number.json", bad_type), "--param", "p=1", *tail)
    for flag in ("--params", "--binding", "--bindings", "--dependency", "--permission", "--env", "--var"):
        fx.refused("import", "badin", single_path, "--param", "p=x", flag, "x", *tail, code=2)
    for args in (("list", "--param", "p=a"), ("versions", "deps", "--allow-dependency", "d1"), ("receipt", fx.next_key(), "--param", "p=a"),
                 ("init", "--allow-dependency", "d1"),
                 ("delete", "deps", "--expected", snapshot, "--param", "p=x", "--request", fx.next_key(), "--reason", "r"),
                 ("show", "deps", "--left-param", "p=a"), ("compare", "deps", snapshot, snapshot, "--param", "p=a"),
                 ("compare", "deps", snapshot, snapshot, "--left-allow-dependency")):
        fx.refused(*args, code=2)
    assert register(fx, "badin", single, [("p", "x")]), "the plan itself is acceptable"


def listed(fx, srv, value, snapshot):
    """Request shapes that must be refused, beside a positive baseline for the same field."""
    pair = "{name: \"p\", value: %s}" % lit(value)
    show = lambda extra: "{ catalogShow(id: \"shape\"%s) { bytes } }" % extra
    base = fx.ok(srv, show(inline([("p", value)], ["d1"])), "catalogShow")
    assert json.loads(base)["snapshot"] == snapshot
    typed = 'query($p: [CatalogParam!], $d: [String!]) { catalogShow(id: "shape", params: $p, dependencies: $d) { bytes } }'
    assert fx.ok(srv, typed, "catalogShow", {"p": [{"name": "p", "value": value}], "d": ["d1"]}) == base
    refused = [", params: null", ", dependencies: null", ", params: [null]", ", dependencies: [null]",
               # A single value must never become a list of one.
               f", params: {pair}", ", dependencies: \"d1\"", ", params: \"p=x\"", ", params: 1", ", dependencies: 1", ", dependencies: [1]",
               ", params: [{name: \"p\"}]", f", params: [{{value: {lit(value)}}}]", ", params: [{name: \"p\", value: 1}]",
               ", params: [{name: null, value: \"x\"}]", f", params: [[{pair}]]", f", params: [{{name: \"p\", value: {lit(value)}, extra: \"y\"}}]",
               f", params: [{{name: \"p\", name: \"p\", value: {lit(value)}}}]", f", params: [{pair}, {pair}]", f", params: [{pair}], params: [{pair}]",
               ", dependencies: [\"d1\", \"d1\"]", ", dependencies: [\"d1\"], dependencies: [\"d1\"]",
               f", params: [{{name: \"z\", value: \"1\"}}, {pair}]", f", params: [{pair}], leftParams: [{pair}]"]
    for extra in refused:
        fx.denied(srv, show(extra))
    for extra in (", params: null, dependencies: [\"d1\"]", f", params: [{pair}], dependencies: null", f", params: {pair}, dependencies: [\"d1\"]",
                  f", params: [{pair}], dependencies: \"d1\""):
        fx.denied(srv, show(extra))
    return base, typed


def variables(fx, srv, value, base, typed):
    good = [{"name": "p", "value": value}]
    optional = 'query($p: [CatalogParam!]) { catalogShow(id: "plain", params: $p) { bytes } }'
    cases = [({"p": None, "d": ["d1"]}, typed), ({"p": good, "d": None}, typed), ({"p": good[0], "d": ["d1"]}, typed),
             ({"p": good, "d": "d1"}, typed), ({"p": [None], "d": ["d1"]}, typed), ({"p": [{"name": "p"}], "d": ["d1"]}, typed),
             ({"p": [{"name": "p", "value": 1}], "d": ["d1"]}, typed), ({"p": good, "d": [1]}, typed), ({"p": [good], "d": ["d1"]}, typed),
             ({"p": good * 2, "d": ["d1"]}, typed), ({"p": good, "d": ["d1", "d1"]}, typed),
             ({"p": good, "d": ["d1"]}, typed.replace("$p: [CatalogParam!]", "$p: CatalogParam")),
             ({"p": good, "d": ["d1"]}, typed.replace("$d: [String!]", "$d: String")), ({"p": None}, optional)]
    for values, query in cases:
        fx.denied(srv, query, values)
    assert fx.ok(srv, typed, "catalogShow", {"p": good, "d": ["d1"]}) == base


def guarded_fields(fx, srv, value, snapshot, base):
    pair = "{name: \"p\", value: %s}" % lit(value)
    source = plans.typed("shape", [("p", None)], ["d1"])
    update = lambda extra: write_query("catalogUpdate", extra + NOTE % lit(fx.next_key()), id="shape", expected=snapshot, bytes=b64(source))
    for extra in (", params: null", f", params: {pair}, dependencies: [\"d1\"]", f", params: [{pair}], dependencies: \"d1\"",
                  f", params: [{pair}], leftParams: [{pair}]", f", params: [{pair}]"):
        fx.denied(srv, update(extra))
    fresh = b64(plans.typed("b0", [("p", None)]))
    item = lambda extra: "mutation { catalogImport(items: [{id: \"b0\", bytes: %s%s}], request: %s, reason: \"t\") { bytes } }" % (
        lit(fresh), extra, lit(fx.next_key()))
    for extra in (", params: null", f", params: {pair}", f", params: [{pair}], params: [{pair}]", ", dependencies: \"d1\"", ", leftParams: []"):
        fx.denied(srv, item(extra))
    fx.denied(srv, write_query("catalogDelete", f", params: [{pair}]" + NOTE % lit(fx.next_key()), id="shape", expected=snapshot))
    for field, args in (("catalogList", {}), ("catalogReceipt", {"request": fx.next_key()}), ("catalogVersions", {"id": "shape"})):
        fx.denied(srv, read_query(field, f", params: [{pair}]", **args))
        fx.denied(srv, read_query(field, ", dependencies: [\"d1\"]", **args))
    fx.denied(srv, read_query("catalogCompare", f", params: [{pair}]", id="shape", left=snapshot, right=snapshot))
    fx.denied(srv, read_query("catalogShow", f", leftParams: [{pair}]", id="shape"))
    fx.denied(srv, read_query("catalogRun", id="shape"))
    fx.denied(srv, write_query("catalogRun", id="shape"))
    # Cross-request isolation. Nothing from one request reaches the next.
    show = lambda extra: read_query("catalogShow", extra, id="shape")
    for _ in range(2):
        assert fx.ok(srv, show(inline([("p", value)], ["d1"])), "catalogShow") == base
        fx.denied(srv, show(""))
        fx.denied(srv, show(inline([("p", value)])))
        fx.denied(srv, show(inline(None, ["d1"])))
        fx.denied(srv, show(inline([("p", "other")], ["d1"])))


def shapes(fx):
    """Typed variables, inline arguments, explicit null and no implicit list coercion over GraphQL."""
    value = "shape=ü"
    fx.secret(value)
    plain = register(fx, "plain", plans.local("plain"), [])
    snapshot = register(fx, "shape", plans.typed("shape", [("p", None)], ["d1"]), [("p", value)], ["d1"])
    serve = ("--read", "--source", "--author", "--delete", "--allow-dependency", "d1", "--allow-dependency", "d2")
    with fx.server("shapes-a", *serve) as srv:
        # Omission and an explicit empty list both mean empty. An omitted variable is omission.
        assert json.loads(fx.ok(srv, read_query("catalogShow", id="plain"), "catalogShow"))["snapshot"] == plain
        assert json.loads(fx.ok(srv, read_query("catalogShow", ", params: [], dependencies: []", id="plain"), "catalogShow"))["snapshot"] == plain
        optional = 'query($p: [CatalogParam!]) { catalogShow(id: "plain", params: $p) { bytes } }'
        assert json.loads(fx.ok(srv, optional, "catalogShow", {}))["snapshot"] == plain
        base, typed = listed(fx, srv, value, snapshot)
    with fx.server("shapes-b", *serve) as srv:
        variables(fx, srv, value, base, typed)
        guarded_fields(fx, srv, value, snapshot, base)

    # The ceiling bounds each request and never grants one.
    two = ["d1", "d2"]
    two_snapshot = fx.json("show", "deps", *flags([("p", "x")], two))["snapshot"]
    query = lambda grant: read_query("catalogShow", inline([("p", "x")], grant), id="deps")
    for ceiling in (two, ["d1"], ["d2"], []):
        with fx.server("ceiling", "--read", *flags(deps=ceiling)) as srv:
            for grant in (["d1"], ["d2"], [], [*two, "d3"], ["d1", "d1", "d2"]):
                fx.denied(srv, query(grant))
            if ceiling == two:
                assert json.loads(fx.ok(srv, query(two), "catalogShow"))["snapshot"] == two_snapshot
                assert json.loads(fx.ok(srv, query(two[::-1]), "catalogShow"))["snapshot"] == two_snapshot
            else:
                fx.denied(srv, query(two))
    # Fields a grant does not carry are absent, even with valid inputs.
    source = b64(plans.typed("deps", [("p", None)], two))
    with fx.server("read-only", "--read", *flags(deps=two)) as srv:
        for field in ("catalogExport", "catalogInspect", "catalogValidate"):
            fx.denied(srv, read_query(field, inline([("p", "x")], two), id="deps"))
        sides = inline([("p", "x")], two, "left") + inline([("p", "x")], two, "right")
        fx.denied(srv, read_query("catalogCompare", sides, id="deps", left=two_snapshot, right=two_snapshot))
        fx.denied(srv, write_query("catalogUpdate", inline([("p", "x")], two) + NOTE % lit(fx.next_key()), id="deps", expected=two_snapshot, bytes=source))
    # The GraphQL engine mounts only a schema with a query root, so a server without --read serves nothing.
    with fx.server("author-only", "--author", *flags(deps=two)) as srv:
        fx.denied(srv, read_query("catalogShow", inline([("p", "x")], two), id="deps"))
        fx.denied(srv, write_query("catalogDelete", NOTE % lit(fx.next_key()), id="deps", expected=two_snapshot))
        fx.denied(srv, write_query("catalogUpdate", inline([("p", "x")], two) + NOTE % lit(fx.next_key()), id="deps", expected=two_snapshot, bytes=source))
    # Authoring needs a readable schema. Delete stays absent without its own grant.
    with fx.server("read-author", "--read", "--author", *flags(deps=two)) as srv:
        fx.denied(srv, write_query("catalogDelete", NOTE % lit(fx.next_key()), id="deps", expected=two_snapshot))
        changed = b64(plans.typed("deps", [("p", None)], two) + b" ")
        update = lambda extra, expected: write_query("catalogUpdate", extra + NOTE % lit(fx.next_key()), id="deps", expected=expected, bytes=changed)
        fx.ok(srv, update(inline([("p", "x")], two), two_snapshot), "catalogUpdate")
        head = fx.json("show", "deps", *flags([("p", "x")], two))["snapshot"]
        # The accepted update leaves nothing behind for the next one.
        fx.denied(srv, update("", head))
        fx.denied(srv, update(inline([("p", "x")], []), head))


def batches(fx):
    plan = lambda ident: plans.typed(ident, [("p", None)])
    fx.secret("one=1", "two=2", "three=3")
    for ident in ("b1", "b2", "b3", "b4", "b5"):
        fx.write(ident + ".json", plan(ident))
    # Each pair carries the options that follow it.
    first, second = fx.json("import", "b1", "b1.json", "--param", "p=one=1", "b2", "b2.json", "--param", "p=two=2",
                            "--request", fx.next_key(), "--reason", "batch")["snapshots"]
    assert shown(fx, "b1", first, [("p", "one=1")])["instance"] == plans.digests(plan("b1"), [("p", "one=1")])[1]
    assert shown(fx, "b2", second, [("p", "two=2")])["instance"] == plans.digests(plan("b2"), [("p", "two=2")])[1]
    fx.refused("show", "b1", *flags([("p", "two=2")]))
    # Leading options serve one item only.
    leading = fx.json("import", "--param", "p=three=3", "b3", "b3.json", "--request", fx.next_key(), "--reason", "leading")["snapshots"][0]
    assert shown(fx, "b3", leading, [("p", "three=3")])["snapshot"] == leading
    fx.refused("import", "--param", "p=one=1", "b4", "b4.json", "b5", "b5.json", "--request", fx.next_key(), "--reason", "leading", code=2)
    # A mixed batch rolls back whole, including the item that was valid.
    fx.refused("import", "b4", "b4.json", "--param", "p=one=1", "b5", "b5.json", "--request", fx.next_key(), "--reason", "mixed")
    fx.refused("show", "b4", *flags([("p", "one=1")]))
    with fx.server("batch", "--read", "--author") as srv:
        def import_items(items, request):
            body = ", ".join("{id: %s, bytes: %s%s}" % (lit(i), lit(b64(plan(i))), extra) for i, extra in items)
            return f"mutation {{ catalogImport(items: [{body}], request: {lit(request)}, reason: \"batch\") {{ bytes }} }}"
        good = lambda ident, value: (ident, inline([("p", value)]))
        fx.denied(srv, import_items([good("g1", "one=1"), ("g2", "")], fx.next_key()))
        fx.denied(srv, import_items([good("g1", "one=1"), ("g2", ", params: null")], fx.next_key()))
        fx.denied(srv, import_items([good("g1", "one=1"), ("g2", inline([("p", "x")], ["undeclared"]))], fx.next_key()))
        fx.denied(srv, import_items([good("g1", "one=1"), good("g1", "two=2")], fx.next_key()))
        fx.refused("show", "g1", *flags([("p", "one=1")]))
        key = fx.next_key()
        done = json.loads(fx.ok(srv, import_items([good("g1", "one=1"), good("g2", "two=2")], key), "catalogImport"))
        assert len(done["snapshots"]) == 2 and done == fx.json("receipt", key)
        for ident, snapshot, value in (("g1", done["snapshots"][0], "one=1"), ("g2", done["snapshots"][1], "two=2")):
            assert shown(fx, ident, snapshot, [("p", value)])["instance"] == plans.digests(plan(ident), [("p", value)])[1]
        settled = fx.state()
        assert json.loads(fx.ok(srv, import_items([good("g1", "one=1"), good("g2", "two=2")], key), "catalogImport")) == done
        fx.denied(srv, import_items([good("g1", "two=2"), good("g2", "two=2")], key))
        assert fx.state() == settled


def launches(fx):
    """Registration admits agent syntax. Running one stays denied without a grant."""
    branches = {"assist": plans.agent_branch("assist", "agent"), "rev": plans.agent_branch("rev", "agent", "reviewer"),
                "passed": plans.agent_branch("passed", "pass")}
    heads = {ident: register(fx, ident, source, []) for ident, source in branches.items()}
    fx.no_launch("registration")
    for ident in ("assist", "rev"):
        fx.read_only("show", ident)
        assert fx.read_only("export", ident) == branches[ident]
        assert fx.read_only("validate", ident).strip() == b"valid"
        fx.read_only("inspect", ident)
    assert b"a" in fx.cli("run", "passed", "--expected", heads["passed"])
    fx.no_launch("ordinary run")
    # The agent sits off the taken branch and the Assistant case has no Reviewer to mask the grant denial.
    for ident in ("assist", "rev"):
        fx.refused("run", ident)
        fx.refused("run", ident, "--expected", heads[ident])
    fx.env["NOKO_CATALOG_TEST_DRIVER"] = "private-fanout-v1"
    try:
        fx.refused("run", "assist")
        fx.refused("run", "rev")
    finally:
        del fx.env["NOKO_CATALOG_TEST_DRIVER"]
    with fx.server("run-field", "--read", "--source", "--author", "--delete") as srv:
        fx.denied(srv, write_query("catalogRun", id="assist"))
        fx.denied(srv, read_query("catalogRun", id="assist"))
    fx.no_launch("denied runs")


def locate(db, needles):
    """Every table, rowid and column whose value contains one of the needles."""
    found = []
    for (table,) in db.execute("SELECT name FROM sqlite_master WHERE type = 'table'").fetchall():
        columns = [row[1] for row in db.execute(f'PRAGMA table_info("{table}")')]
        for row in db.execute(f'SELECT rowid, * FROM "{table}"').fetchall():
            for column, cell in zip(columns, row[1:]):
                data = cell.encode() if isinstance(cell, str) else cell
                if isinstance(data, bytes) and any(n in data for n in needles):
                    found.append((table, row[0], column, cell))
    return found


def damaged(cell, needles):
    data = bytearray(cell.encode() if isinstance(cell, str) else cell)
    needle = next(n for n in needles if n in data)
    data[data.find(needle) + len(needle) // 2] ^= 1
    return bytes(data).decode() if isinstance(cell, str) else bytes(data)


@contextmanager
def writable(path):
    db = sqlite3.connect(path)
    try:
        with db:
            yield db
    finally:
        db.close()


def tamper(fx, source, snapshot, supplied):
    """Damage stored bytes and digests in turn. Reads fail closed. Run last, with no server alive."""
    inputs = flags(supplied)
    fx.read_only("show", "typed", snapshot, *inputs)
    revision, instance = plans.revision(source), plans.instance(source, supplied)
    path = next(p for p in fx.store.iterdir() if p.is_file() and p.read_bytes()[:16] == b"SQLite format 3\x00")
    for label, needles in (("source", [source]), ("revision", [revision, revision.hex().encode()]),
                           ("instance", [instance, instance.hex().encode()])):
        with writable(path) as db:
            for (trigger,) in db.execute("SELECT name FROM sqlite_master WHERE type = 'trigger'").fetchall():
                db.execute(f'DROP TRIGGER "{trigger}"')
            cells = locate(db, needles)
            assert cells, f"stored {label} not found in any catalog row"
            for table, rowid, column, cell in cells:
                db.execute(f'UPDATE "{table}" SET "{column}" = ? WHERE rowid = ?', (damaged(cell, needles), rowid))
        try:
            fx.refused("show", "typed", snapshot, *inputs)
            for verb in ("show", "export", "validate", "inspect", "run"):
                fx.refused(verb, "typed", *inputs)
        finally:
            with writable(path) as db:
                for table, rowid, column, cell in cells:
                    db.execute(f'UPDATE "{table}" SET "{column}" = ? WHERE rowid = ?', (cell, rowid))
        fx.read_only("show", "typed", snapshot, *inputs)


def run(fx):
    source, head, supplied = identity(fx)
    limits(fx)
    refusals(fx, head)
    shapes(fx)
    batches(fx)
    launches(fx)
    tamper(fx, source, head, supplied)
    fx.no_launch("acceptance 2")
