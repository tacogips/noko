"""Acceptance 1. Register, read, update, compare and restore a review gate through the CLI and GraphQL.

The same gate runs with a required text parameter in the entry literal, with
Reviewer on judge, plain and with inherited and node requirements. Each client
is a separate process that reopens the real SQLite catalog. Every digest pair is
compared with a golden computed here from the exact exported bytes and bindings.
"""
import base64
import json
import os
import shutil

from . import plans
from .harness import b64, flags, inline, lit, read_query, write_query


def check_digests(fx, ident, snapshot, source, params, deps, where):
    """show prints the independently computed pair for the snapshot."""
    inputs = flags(params, deps)
    shown = json.loads(fx.read_only("show", ident, snapshot, *inputs))
    revision, instance = plans.digests(source, params)
    assert shown["snapshot"] == snapshot and shown["id"] == ident, (where, shown["snapshot"])
    assert (shown["revision"], shown["instance"]) == (revision, instance), (where, "digest pair differs from the golden")
    return shown


def check_compare(fx, ident, left, right, left_source, right_source, params, deps):
    both = [*flags(params, deps, "left-"), *flags(params, deps, "right-")]
    comparison = json.loads(fx.read_only("compare", ident, left, right, *both))
    prefix, suffix = comparison["prefix"], comparison["suffix"]
    removed = base64.b64decode(comparison["removed"], validate=True)
    inserted = base64.b64decode(comparison["inserted"], validate=True)
    assert left_source[:prefix] == right_source[:prefix]
    assert removed == left_source[prefix:len(left_source) - suffix]
    assert left_source[:prefix] + inserted + (left_source[-suffix:] if suffix else b"") == right_source
    # Each side needs its own inputs. One side alone never compares.
    fx.refused("compare", ident, left, right, *flags(params, deps, "left-"))
    fx.refused("compare", ident, left, right, *flags(params, deps, "right-"))
    fx.refused("compare", ident, left, right, *flags(params, deps, "left-"), *flags(params, [], "right-"))
    return comparison


def implicit_singletons(fx, srv, ident, left, right, source, params, deps, mutation):
    """A single value never stands for a list. Each form is refused and the store is unchanged.

    The otherwise valid inputs are paired with one bare value, written as a
    literal, passed by variable, defaulted by a variable and merged with an
    explicit list in a repeated field. Explicit lists were accepted above.
    """
    before = fx.state()
    one_pair = "{name: %s, value: %s}" % (lit(params[0][0]), lit(params[0][1]))
    bare_dep = lit(deps[0])
    good_params = inline(params, None)
    good_deps = inline(None, deps)
    # Literals on single reads and updates, with the other kind explicit.
    for kind, bare, rest in (("params", one_pair, good_deps), ("dependencies", bare_dep, good_params)):
        text = rest + ", %s: %s" % (kind, bare)
        fx.denied(srv, read_query("catalogShow", text, id=ident))
        fx.denied(srv, mutation(source, right, text, fx.next_key()))
    # Literals on each compare side, with the other side and the other kind explicit.
    for side, other in (("left", "right"), ("right", "left")):
        for kind, bare, rest in (("params", one_pair, inline(None, deps, side)), ("dependencies", bare_dep, inline(params, None, side))):
            text = inline(params, deps, other) + rest + ", %s%s: %s" % (side, kind.capitalize(), bare)
            fx.denied(srv, read_query("catalogCompare", text, id=ident, left=left, right=right))
    # Variables, a variable default, and a bare value inside a merged field.
    pair_value = {"name": params[0][0], "value": params[0][1]}
    show = "query($p: [CatalogParam!], $d: [String!]) { catalogShow(id: %s, params: $p, dependencies: $d) { bytes } }" % lit(ident)
    fx.denied(srv, show, {"p": pair_value, "d": deps})
    fx.denied(srv, show, {"p": [pair_value], "d": deps[0]})
    defaulted = ("query($p: [CatalogParam!] = %s, $d: [String!] = %s) { catalogShow(id: %s, params: $p, dependencies: $d) { bytes } }"
                 % (one_pair, bare_dep, lit(ident)))
    fx.denied(srv, defaulted)
    merged = "{ catalogShow(id: %s%s%s) { bytes } catalogShow(id: %s, params: %s%s) { bytes } }" % (
        lit(ident), good_params, good_deps, lit(ident), one_pair, good_deps)
    fx.denied(srv, merged)
    # A bare value reaching an input object through a variable or its default, beside an explicit item.
    item = "{id: %s, bytes: %s, params: %s, dependencies: %s}"
    nested = ("mutation($p: [CatalogParam!], $d: [String!]) { catalogImport(items: [%s], request: %s, reason: \"implicit\") { bytes } }")
    explicit = item % (lit(ident), lit(b64(source)), "[%s]" % one_pair, "[%s]" % bare_dep)
    variable = item % (lit(ident + "-v"), lit(b64(source)), "$p", "$d")
    for variables in ({"p": pair_value, "d": deps}, {"p": [pair_value], "d": deps[0]}):
        fx.denied(srv, nested % (", ".join([explicit, variable]), lit(fx.next_key())), variables)
    nested_default = ("mutation($p: [CatalogParam!] = %s, $d: [String!] = [%s]) { catalogImport(items: [%s], request: %s, reason: \"implicit\") { bytes } }"
                      % (one_pair, bare_dep, ", ".join([explicit, variable]), lit(fx.next_key())))
    fx.denied(srv, nested_default)
    assert fx.state() == before, "refused inputs left the store unchanged"


def gate_flow(fx, inherited, topic):
    ident = "gate2" if inherited else "gate1"
    source = {}
    for n, limit in enumerate((12, 13, 14, 15), 1):
        source[n], deps = plans.gate(ident, limit, inherited)
    params = [("topic", topic)]
    inputs = flags(params, deps)
    fx.secret(topic)
    path = fx.write(ident + ".json", source[1])

    # Registration needs both the binding and the whole effective permission set.
    fx.refused("import", ident, path, "--request", fx.next_key(), "--reason", "no inputs")
    fx.refused("import", ident, path, *flags(params), "--request", fx.next_key(), "--reason", "no permissions")
    fx.refused("import", ident, path, *flags(params, deps[:-1]), "--request", fx.next_key(), "--reason", "missing permission")
    fx.refused("import", ident, path, *flags(params, [*deps, "obsolete"]), "--request", fx.next_key(), "--reason", "surplus permission")
    first_key = fx.next_key()
    receipt = fx.change("import", ident, path, inputs=inputs, request=first_key)
    s1 = receipt["snapshots"][0]
    snapshots = {s1: (source[1], params)}
    fx.no_launch("registration")
    check_digests(fx, ident, s1, source[1], params, deps, "import")
    assert fx.json("receipt", first_key) == receipt, "receipts need no inputs"

    # Reads. Each one needs its inputs again and leaves the catalog as it was.
    assert fx.read_only("export", ident, *inputs) == source[1]
    valid = fx.read_only("validate", ident, *inputs)
    assert valid.strip() == b"valid"
    inspected = fx.read_only("inspect", ident, *inputs)
    assert inspected.startswith(b"nodes=")
    for verb in ("show", "export", "validate", "inspect"):
        fx.refused(verb, ident)
        fx.refused(verb, ident, *flags(params))
        fx.refused(verb, ident, *flags([("topic", "other")], deps))
    assert any(e["id"] == ident for e in fx.json("list")["entries"]), "metadata listing needs no inputs"
    fx.json("versions", ident)

    # Expected-head update through the CLI. The stale head and a missing input never commit.
    fx.write(ident + "-2.json", source[2])
    fx.refused("update", ident, ident + "-2.json", "--expected", s1, "--request", fx.next_key(), "--reason", "no inputs")
    update_key = fx.next_key()
    update = fx.change("update", ident, ident + "-2.json", "--expected", s1, inputs=inputs, request=update_key)
    s2 = update["snapshots"][0]
    snapshots[s2] = (source[2], params)
    fx.refused("update", ident, ident + "-2.json", "--expected", s1, *inputs, "--request", fx.next_key(), "--reason", "stale")
    check_digests(fx, ident, s2, source[2], params, deps, "update")
    assert fx.read_only("export", ident, *inputs) == source[2]
    assert fx.read_only("validate", ident, *inputs) == valid, "validate output is unchanged"
    exact = fx.change("update", ident, ident + "-2.json", "--expected", s1, inputs=inputs, request=update_key)
    assert exact == update, "an exact retry returns the old receipt"
    fx.refused("update", ident, ident + "-2.json", "--expected", s1, *flags([("topic", "changed")], deps),
               "--request", update_key, "--reason", "accept")

    # A fresh process serves the same data over authenticated loopback.
    with fx.server(ident + "-a", "--read", "--source", "--author", *flags(deps=deps)) as srv:
        shown = json.loads(fx.ok(srv, read_query("catalogShow", inline(params, deps), id=ident), "catalogShow"))
        assert shown == json.loads(fx.read_only("show", ident, *inputs)) and shown["snapshot"] == s2
        variables = {"p": [{"name": n, "value": v} for n, v in params], "d": deps}
        typed = ("query($p: [CatalogParam!], $d: [String!]) { catalogShow(id: %s, snapshot: %s, params: $p, dependencies: $d) { bytes } }"
                 % (lit(ident), lit(s1)))
        by_variable = json.loads(fx.ok(srv, typed, "catalogShow", variables))
        assert (by_variable["revision"], by_variable["instance"]) == plans.digests(source[1], params)
        assert fx.ok(srv, read_query("catalogValidate", inline(params, deps), id=ident), "catalogValidate") == "valid"
        assert fx.ok(srv, read_query("catalogInspect", inline(params, deps), id=ident), "catalogInspect") == inspected.decode().strip()
        for snapshot, (data, _) in snapshots.items():
            exported = fx.ok(srv, read_query("catalogExport", inline(params, deps), id=ident, snapshot=snapshot), "catalogExport")
            assert base64.b64decode(exported, validate=True) == data
        exported = fx.ok(srv, read_query("catalogExport", inline(params, deps), id=ident), "catalogExport")
        assert base64.b64decode(exported, validate=True) == fx.cli("export", ident, *inputs) == source[2]

        # Stale heads, retries and changed inputs over GraphQL.
        def mutation(data, expected, extra, request, reason="gql update"):
            return write_query("catalogUpdate", extra + ", request: %s, reason: %s" % (lit(request), lit(reason)),
                               id=ident, expected=expected, bytes=b64(data))
        fx.denied(srv, mutation(source[3], s1, inline(params, deps), fx.next_key()))
        fx.denied(srv, mutation(source[3], s2, inline(), fx.next_key()))
        fx.denied(srv, mutation(source[3], s2, inline(params, []), fx.next_key()))
        fx.denied(srv, mutation(source[3], s2, inline(params, [*deps, "outside-ceiling"]), fx.next_key()))
        fx.denied(srv, mutation(source[3], s2, inline([("topic", "")], deps), fx.next_key()))
        gql_key = fx.next_key()
        body = mutation(source[3], s2, inline(params, deps), gql_key)
        committed = json.loads(fx.ok(srv, body, "catalogUpdate"))
        s3 = committed["snapshots"][0]
        snapshots[s3] = (source[3], params)
        assert committed == fx.json("receipt", gql_key)
        settled = fx.state()
        assert json.loads(fx.ok(srv, body, "catalogUpdate")) == committed and fx.state() == settled
        reordered = mutation(source[3], s2, inline(list(reversed(params)), list(reversed(deps))), gql_key)
        assert json.loads(fx.ok(srv, reordered, "catalogUpdate")) == committed, "input order is not part of the retry"
        fx.denied(srv, mutation(source[3], s2, inline([("topic", topic + "x")], deps), gql_key))
        assert fx.state() == settled

        # Compare takes independent left and right inputs.
        both = inline(params, deps, "left") + inline(params, deps, "right")
        compared = json.loads(fx.ok(srv, read_query("catalogCompare", both, id=ident, left=s1, right=s3), "catalogCompare"))
        assert compared == check_compare(fx, ident, s1, s3, source[1], source[3], params, deps)
        for partial in (inline(params, deps, "left"), inline(params, deps, "right"), inline(params, deps, "left") + inline(params, [], "right"),
                        inline(params, deps), inline(params, deps) + both):
            fx.denied(srv, read_query("catalogCompare", partial, id=ident, left=s1, right=s3))
        implicit_singletons(fx, srv, ident, s1, s3, source[3], params, deps, mutation)

    # Restore validates against its target, and only a head named by expected commits.
    fx.refused("restore", ident, s1, "--expected", s3, "--request", fx.next_key(), "--reason", "no inputs")
    fx.refused("restore", ident, s1, "--expected", s2, *inputs, "--request", fx.next_key(), "--reason", "stale")
    restored = fx.change("restore", ident, s1, "--expected", s3, inputs=inputs)["snapshots"][0]
    snapshots[restored] = (source[1], params)
    assert fx.read_only("export", ident, *inputs) == source[1]

    # Every receipt snapshot still matches its golden after a restart of every client.
    with fx.server(ident + "-b", "--read", "--source", *flags(deps=deps)) as srv:
        for snapshot, (data, bound) in snapshots.items():
            check_digests(fx, ident, snapshot, data, bound, deps, "reopen")
            shown = json.loads(fx.ok(srv, read_query("catalogShow", inline(bound, deps), id=ident, snapshot=snapshot), "catalogShow"))
            assert (shown["revision"], shown["instance"]) == plans.digests(data, bound)
        head = json.loads(fx.ok(srv, read_query("catalogShow", inline(params, deps), id=ident), "catalogShow"))
        assert head["snapshot"] == restored
    fx.no_launch("gate flow")
    return ident, deps, snapshots


def bundle_flow(fx):
    tree = fx.project / "command-tree"
    for path in (tree, tree / "bin", tree / "context", tree / "nodes"):
        path.mkdir(mode=0o700)
    ident = "bundle"
    node = {"id": "n", "kind": "command", "command": {"argv": ["/usr/bin/true"], "output": "status"},
            "executable": "bin/tool", "contextPath": "context"}
    document = {"format": "noko-plan-2", "id": ident, "entryStepId": "s",
                "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "n", "nodeFile": "nodes/n.json"}],
                "steps": [{"id": "s", "nodeId": "seed"}, {"id": "c", "nodeId": "n"}],
                "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "c"}}]}
    root = tree / "workflow.json"
    root.write_text(json.dumps(document))
    payload = tree / "nodes/n.json"
    payload.write_text(json.dumps(node))
    tool = tree / "bin/tool"
    tool.write_bytes(b"\x00fixture\xff")
    tool.chmod(0o700)
    path = tree.name

    def reject():
        fx.refused("import", ident, path, "--request", fx.next_key(), "--reason", "bundle refused")

    # Each mutation independently fails before publishing a row or running a provider.
    for altered in (dict(node, id="other"), dict(node, contextPath="bin/tool"),
                    dict(node, scriptPath="../outside"), dict(node, executable="/outside"),
                    dict(node, executable="bin//tool"), dict(node, scriptPath="missing"),
                    dict(node, command={"argv": ["relative"], "output": "status"})):
        payload.write_text(json.dumps(altered))
        reject()
    for raw in ('{"id":"n","kind":"command",', '{"id":"n","i\\u0064":"n","kind":"literal","text":"x"}',
                '{"id":"n","kind":"literal","promptTemplateFile":"missing"}',
                '{"id":"n","nodeFile":"nodes/n.json"}'):
        payload.write_text(raw)
        reject()
    payload.unlink()
    reject()
    payload.write_text(json.dumps(node))
    tool.chmod(0o600)
    reject()
    tool.chmod(0o700)
    directory_link = fx.project / "directory-link"
    directory_link.symlink_to(tree)
    fx.refused("import", ident, directory_link.name, "--request", fx.next_key(), "--reason", "symlink root")
    fx.refused("import", ident, directory_link.name + "/workflow.json", "--request", fx.next_key(), "--reason", "symlink component")
    outside = fx.project / "outside"
    outside.write_bytes(b"outside-sentinel")
    fx.secret("outside-sentinel")
    link = tree / "link"
    link.symlink_to(outside)
    reject()
    link.unlink()
    link.symlink_to(tree / "context")
    reject()
    link.unlink()
    os.link(outside, link)
    reject()
    link.unlink()
    os.mkfifo(link)
    reject()
    link.unlink()
    for name in range(509):
        (tree / ("extra-%03d" % name)).touch()
    reject()
    for child in tree.glob("extra-*"):
        child.unlink()
    current = tree
    for _ in range(33):
        current = current / "d"
        current.mkdir()
    reject()
    shutil.rmtree(tree / "d")
    oversize = tree / "oversize"
    with oversize.open("wb") as f:
        f.truncate(1024 * 1024)
    reject()
    oversize.unlink()

    import_key = fx.next_key()
    first = fx.change("import", ident, path, request=import_key)
    assert fx.change("import", ident, path, request=import_key) == first
    s1 = first["snapshots"][0]
    shown = json.loads(fx.read_only("show", ident, s1))
    tool.write_bytes(b"\x00changed\xff")
    fx.refused("import", ident, path, "--request", import_key, "--reason", "accept")
    s2 = fx.change("update", ident, path, "--expected", s1)["snapshots"][0]
    updated = json.loads(fx.read_only("show", ident, s2))
    assert updated["revision"] != shown["revision"] and updated["instance"] != shown["instance"]
    shutil.rmtree(tree)
    assert json.loads(fx.read_only("show", ident, s1))["revision"] == shown["revision"]
    fx.refused("export", ident, s1)
    s3 = fx.change("restore", ident, s1, "--expected", s2)["snapshots"][0]
    restored = json.loads(fx.read_only("show", ident, s3))
    assert (restored["revision"], restored["instance"]) == (shown["revision"], shown["instance"])
    refusal = fx.refused("run", ident, "--expected", s3, code=1)
    assert b"Unsupported" in refusal.stderr
    catalog_before = fx.state()
    target = fx.cwd / "scoped-copy"
    denied = fx.run("checkout", target.name, "--source", ident, "--scope", "user")
    assert denied.returncode == 1 and denied.stdout == b"" and b"unsupported scope 'user'" in denied.stderr, denied
    assert not target.exists()
    copied = fx.run("checkout", target.name, "--source", ident, "--scope", "project")
    assert (copied.returncode, copied.stdout, copied.stderr) == (0, f"{target}\n".encode(), b""), copied
    assert (target / "workflow.json").read_text() == json.dumps(document)
    assert (target / "nodes/n.json").read_text() == json.dumps(node)
    assert (target / "bin/tool").read_bytes() == b"\x00fixture\xff"
    assert fx.state() == catalog_before
    fx.no_launch("bundle command")



def run(fx):
    fx.cli("init")
    fx.refused("init")
    bundle_flow(fx)
    flows = [gate_flow(fx, False, "tópic=ünï=1"), gate_flow(fx, True, "inherited=ß日本語=2")]
    return flows
