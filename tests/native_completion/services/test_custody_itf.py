"""Repinned small decoder inputs that reach the inner schema checks."""

from copy import deepcopy
from dataclasses import replace
from hashlib import sha256
import json
import unittest

from custody_itf import CASES, SAMPLED_SOURCE, Entry, InvalidEvidence, check_twin, decode, strict_json


def pair(tag, value="none"):
    cell = [value, "none", "none"] if type(value) is str else value
    return [{"#tup": list(tag)}, {"#tup": cell}]


def raw_store():
    # Init authored independently of the decoder dictionary.
    g = "after approval cleanupError containment disposition entry60 entry61 exitChecks exportRoots finishY " \
        "firstFailure forwarded log logDrain manifest matches measurement outer pins reader receipt removedL " \
        "removedX retained retention route stack unavailable veto"
    edges = "adopted adoptParent adoptSample childBirth childState creator decoded decodedSource drained drainDebt " \
        "eof execProtected frameGate fullWrite groupBirth ioObserved joined joinedSource kernelStatus onwardAttempt " \
        "parentSample pending pipe popen readProgress readShape ready receiveObject receiveSource setup spawnPass " \
        "spawnSample status stopSent stray stream streamAccepted streamSource transferDebt waitDebt waited writerOrigin " \
        "readerReleased"
    store = [pair(("global", "none", name),
                  {"disposition": "pending", "containment": "pending", "matches": "0"}.get(name, "none"))
             for name in g.split()]
    for actor in "LXY":
        for name in "cancelled cut dead failed inputs stopping".split():
            store.append(pair((actor, "none", name), "select" if name == "cut" and actor == "L" else "none"))
    for edge in "ED":
        store.extend(pair((edge, "none", name)) for name in edges.split())
        for name in "joinCount reapCount receiveCount sendCount spawnCount".split():
            store.append(pair((edge, "none", name), "0"))
        for handle in "RWTC":
            for name in "attempted closePhase cloexec life nonblocking number".split():
                store.append(pair((edge, handle, name), "free" if name == "number" else "none"))
            if handle != "C":
                store.append(pair((edge, handle, "landing")))
    return store


def last(op="init", edge="none", actor="none", **values):
    return dict({
        "op": op, "edge": edge, "actor": actor, "handle": "none", "source": "none", "cause": "none",
        "shape": "none", "site": "none" if op == "init" else op, "selection": "none",
        "progress": "none", "target": "none",
    }, **values)


def state(index, stimulus, *, sampled=False, result="skipped"):
    meta = {"index": index}
    if sampled:
        meta["diagnostics"] = "[]"
    return {"#meta": meta, "machine": {"tag": "Full", "value": {
        "state": {"#map": raw_store()}, "last": stimulus, "result": result,
        "violations": {"#set": []}, "dispatchError": False,
    }}}


def envelope(*steps, sampled=False):
    root = {"#meta": {
        "format": "ITF", "format-description": "https://apalache-mc.org/docs/adr/015adr-trace.html",
        "source": SAMPLED_SOURCE if sampled else CASES,
        "description": "Created by Quint (Rust version) on specimen" if sampled else "Created by Quint on specimen",
        "timestamp": 1, "status": "ok",
    }, "vars": ["machine"], "states": [state(0, last(), sampled=sampled)]}
    root["states"].extend(state(i, stimulus, sampled=sampled, result=result)
                          for i, (stimulus, result) in enumerate(steps, 1))
    if sampled:
        root.update(params=[], loop=None)
    return root


def encoded(root):
    return json.dumps(root, separators=(",", ":")).encode()


def entry_for(raw, rows, *, sampled=False, control=None):
    return Entry(
        "sampled" if sampled else "directed" if control is None else "control",
        0, "sampled" if sampled else "part00" if control is None else "controls",
        "out_0.itf.json" if sampled else (control or "test_run") + ".itf.json",
        len(raw), sha256(raw).digest(), rows, SAMPLED_SOURCE if sampled else CASES,
    )


def repinned(root, *, sampled=False, control=None):
    raw = encoded(root)
    return decode(raw, entry_for(raw, len(root["states"]), sampled=sampled, control=control))


def full(root, index=0):
    return root["states"][index]["machine"]["value"]


def put(root, index, tag, value):
    cells = full(root, index)["state"]["#map"]
    i = next(i for i, p in enumerate(cells) if p[0]["#tup"] == list(tag))
    cells[i] = pair(tag, value)


def _select():
    return last("select", actor="L", selection="armed")


def _setup(edge, parent, child, slot):
    return [
        last("setupProbe", edge, parent, target=slot), last("allocate", edge, parent),
        last("configure", edge, parent), last("lift", edge, parent, handle="T"),
        last("dropW", edge, parent, handle="W"), last("spawn", edge, parent, handle="T", source="A"),
        last("dropT", edge, parent, handle="T"), last("adopt", edge, child, handle="C", source="A"),
        last("execCheck", edge, child, handle="C"),
    ]


def eof_control():
    labels = [
        _select(), last("entryProbe", actor="L", site="entry60", target="slot60"),
        last("entryProbe", actor="L", site="entry61", target="slot61"), last("freezeL", actor="L", source="A"),
        *_setup("E", "L", "X", "slot60"), last("freezeX", actor="X", source="A"),
        *_setup("D", "X", "Y", "slot61"), last("measure", actor="Y", source="A"),
        last("finishY", actor="Y", source="A"), last("parentCheck", "D", "Y", handle="C", source="A"),
        last("send", "D", "Y", handle="C", source="A", shape="one"),
        last("leak", "D", "Y", handle="C", site="dropC", source="B", cause="strayOpen", target="writer"),
        last("dropC", "D", "Y", handle="C"), last("exit", "D", "Y", source="A", target="zero"),
        last("wait", "D", "X", source="A", target="zero"),
        last("group", "D", "X", source="A", target="zero/assured"),
        last("read", "D", "X", handle="R", source="A", shape="one", progress="complete"),
        last("eof", "D", "X", handle="R", cause="wouldBlock", target="positiveRead"),
        last("decode", "D", "X", handle="R", shape="one"), last("dropR", "D", "X", handle="R"),
    ]
    root = envelope(*((stimulus, "ok") for stimulus in labels))
    for index in (34, 35, 36):
        for field, atom in (("frameGate", "withoutEOF"), ("streamAccepted", "yes"), ("stray", "open")):
            put(root, index, ("D", "none", field), atom)
        full(root, index)["violations"]["#set"] = [{"#tup": ["D", "publicationWithoutCertificate"]}]
    put(root, 35, ("D", "none", "decoded"), "yes")
    put(root, 36, ("D", "none", "decoded"), "yes")
    put(root, 36, ("D", "none", "pending"), "A")
    put(root, 36, ("D", "none", "readerReleased"), "yes")
    return root


class CustodyItfTest(unittest.TestCase):
    def test_directed_and_sampled_envelopes_and_map_order(self):
        root = envelope((_select(), "ok"))
        expected = repinned(root)
        full(root, 1)["state"]["#map"].reverse()
        self.assertEqual(repinned(root), expected)
        rust = envelope(*((_select(), "ok") for _ in range(96)), sampled=True)
        self.assertEqual(len(repinned(rust, sampled=True)), 97)

    def test_strict_json_rejections_before_conversion(self):
        for bad in (b'{"k":{"x":0,"x":1}}', b'{"a":0,"\\u0061":1}', b'"\xff"', b'"\\ud800"',
                    b'"\\udfff"', b'[] null', b'{"x":', b'NaN', b'Infinity', b'-Infinity', b'-0',
                    b'1.0', b'1e0', b'18446744073709551616', b'[' * 33 + b']' * 33):
            with self.subTest(raw=bad), self.assertRaises(InvalidEvidence):
                strict_json(bad)
        self.assertEqual(strict_json(b'["\\ud834\\udd1e", "[]", 18446744073709551615]'),
                         ["\U0001d11e", "[]", 2**64 - 1])

    def test_pinned_raw_bytes_and_length(self):
        raw = encoded(envelope())
        entry = entry_for(raw, 1)
        for changed in (raw + b" ", raw[:-1], raw.replace(b'"timestamp":1', b'"timestamp":2')):
            with self.assertRaisesRegex(InvalidEvidence, "length/digest"):
                decode(changed, entry)
        with self.assertRaisesRegex(InvalidEvidence, "state count"):
            decode(raw, replace(entry, rows=2))

    def test_envelope_and_full_row_faults(self):
        cases = (
            ("variables", lambda r: r["vars"].append("other")),
            (r"\AJSON members format format-description source description status timestamp\Z",
             lambda r: r["#meta"].update(pending_diagnostics="")),
            (r"\Atrace header\Z", lambda r: r["#meta"].update(source=CASES + ".old")),
            (r"\Atrace header\Z", lambda r: r["#meta"].update(timestamp=True)),
            ("state index", lambda r: r["states"][1]["#meta"].update(index=True)),
            ("members", lambda r: r["states"][1]["#meta"].update(diagnostics="[]")),
            ("machine variant", lambda r: r["states"][1]["machine"].update(tag="Local")),
            ("dispatch", lambda r: full(r, 1).update(dispatchError=True)),
            ("initial", lambda r: full(r).update(last=_select())),
            ("repeated init", lambda r: full(r, 1).update(last=last())),
            ("result", lambda r: full(r, 1).update(result="unknown")),
        )
        for message, mutate in cases:
            root = envelope((_select(), "ok"))
            mutate(root)
            with self.subTest(message=message), self.assertRaisesRegex(InvalidEvidence, message):
                repinned(root)

    def test_sampled_exact_diagnostics_params_and_loop(self):
        root = envelope(*((_select(), "ok") for _ in range(96)), sampled=True)
        for mutate in (
            lambda r: r.update(params=False),
            lambda r: r.update(loop=0),
            lambda r: r["states"][0]["#meta"].update(diagnostics=[]),
            lambda r: r["states"][0]["#meta"].pop("diagnostics"),
            lambda r: r["#meta"].update(varTypes={"machine": "wrong"}),
        ):
            bad = deepcopy(root)
            mutate(bad)
            with self.assertRaises(InvalidEvidence):
                repinned(bad, sampled=True)

    def test_tag_dictionary_and_failure_pair(self):
        cases = (
            ("duplicate map", lambda cells: cells.__setitem__(2, deepcopy(cells[1]))),
            ("store tag", lambda cells: cells.__setitem__(2, pair(("D", "C", "landing")))),
            ("store tag", lambda cells: cells[2][0]["#tup"].reverse()),
            ("padding", lambda cells: cells[2][1]["#tup"].__setitem__(1, "A")),
        )
        for message, mutate in cases:
            root = envelope((_select(), "ok"))
            mutate(full(root, 1)["state"]["#map"])
            with self.subTest(message=message), self.assertRaisesRegex(InvalidEvidence, message):
                repinned(root)
        root = envelope((_select(), "ok"))
        put(root, 1, ("D", "none", "sendCount"), "2")
        with self.assertRaisesRegex(InvalidEvidence, "cell atom"):
            repinned(root)
        root = envelope((last("setupProbe", "D", "X", cause="probeError", target="slot61"), "refused"))
        put(root, 1, ("global", "none", "firstFailure"), ["failed", "setupProbe", "probeError"])
        repinned(root)
        put(root, 1, ("global", "none", "firstFailure"), ["failed", "setupProbe", "wrongObject"])
        with self.assertRaisesRegex(InvalidEvidence, "failure pair"):
            repinned(root)
        put(root, 1, ("global", "none", "firstFailure"), ["failed", "setupProbe", "occupied61"])
        with self.assertRaisesRegex(InvalidEvidence, "failure stimulus"):
            repinned(root)

    def test_cross_product_of_valid_atoms_is_not_a_request(self):
        for bad in (
            last("setupProbe", "D", "L", target="slot61"),
            last("setupProbe", "D", "X", target="slot60"),
            last("read", "D", "X", handle="R", source="B", shape="one", progress="complete"),
            last("read", "D", "X", handle="R", source="A", shape="one", progress="partial", site="readContinuation"),
            last("freezeX", actor="X", source="B", cause="mismatch", target="approvalBytes"),
            last("group", "E", "L", source="A", target="publish/zero"),
        ):
            with self.subTest(stimulus=bad), self.assertRaisesRegex(InvalidEvidence, "stimulus tuple"):
                repinned(envelope((bad, "refused")))

    def test_eof_control_order_effect_extension_and_ordinary_rejection(self):
        stem = "eof_publication_control"
        root = eof_control()
        control = repinned(root, control=stem)
        self.assertEqual(len(control), 37)
        for mutation in ("shift", "drop", "duplicate", "rename", "extension", "label", "effect"):
            bad = deepcopy(root)
            if mutation == "shift":
                full(bad, 33)["violations"] = full(bad, 34)["violations"]
            elif mutation == "drop":
                full(bad, 36)["violations"]["#set"].clear()
            elif mutation == "duplicate":
                full(bad, 34)["violations"]["#set"] *= 2
            elif mutation == "rename":
                full(bad, 34)["violations"]["#set"][0]["#tup"] = ["E", "unsafeExec"]
            elif mutation == "extension":
                bad["states"].pop()
            elif mutation == "label":
                full(bad, 28)["last"]["cause"] = "strayGone"
            else:
                put(bad, 36, ("D", "none", "pending"), "none")
            with self.subTest(mutation=mutation), self.assertRaises(InvalidEvidence):
                repinned(bad, control=stem)
        with self.assertRaises(InvalidEvidence):
            repinned(root)

        twin = deepcopy(root)
        twin["states"] = twin["states"][:35]
        full(twin, 34)["result"] = "refused"
        full(twin, 34)["violations"]["#set"].clear()
        put(twin, 34, ("D", "none", "frameGate"), "none")
        for i in range(35, 67):
            twin["states"].append(state(i, last("idle", site="terminal")))
            put(twin, i, ("global", "none", "disposition"), "refused")
        rows = repinned(twin)
        check_twin(control, rows, stem)
        put(twin, 1, ("global", "none", "route"), "legacy")
        with self.assertRaisesRegex(InvalidEvidence, "twin prefix"):
            check_twin(control, repinned(twin), stem)


if __name__ == "__main__":
    unittest.main()
