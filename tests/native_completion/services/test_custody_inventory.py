"""Local clones exercise held input checks without access to original evidence."""

from contextlib import ExitStack
from dataclasses import replace
from hashlib import sha256
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from custody_inventory import (
    CORE_HASH, CASES_HASH, _Inventory, _description, _directed_stdout, _file, _managed_fd,
    _names, _products, _root, _sample_pin, inventory, read_trace,
)
from custody_itf import (
    CASES, CONTROL_SCRIPTS, DISPOSITION, EDGE, INITIAL, Entry, Expected, InvalidEvidence, label,
)
from custody_types import Stimulus


CONTROL_PAIRS = {
    "origin": ("origin_effect_control.itf.json", "origin_twin_run.itf.json", 32, 33, 65),
    "cloexec": ("cloexec_effect_control.itf.json", "cloexec_twin_run.itf.json", 13, 14, 46),
    "wait": ("wait_effect_control.itf.json", "wait_twin_run.itf.json", 29, 30, 62),
    "veto": ("veto_effect_control.itf.json", "veto_twin_run.itf.json", 61, 62, 94),
    "eof": ("eof_publication_control.itf.json", "eof_twin_run.itf.json", 34, 37, 67),
}


def _pair_traces():
    # Stand in for authenticated, decoded products at the preflight boundary.
    terminal = tuple((tag, ("refused", "none", "none") if tag == DISPOSITION else cell)
                     for tag, cell in INITIAL)
    idle = Stimulus("idle", 0, *label("idle", site="terminal")[2:])
    traces = {}
    for family, (control, twin, first, _, twin_size) in CONTROL_PAIRS.items():
        rows = tuple(Expected(i, INITIAL, Stimulus(op, EDGE[edge], *rest),
                              "ok" if i else "skipped", frozenset(), False)
                     for i, (op, edge, *rest) in enumerate(CONTROL_SCRIPTS[family]))
        traces[control] = rows
        tail = tuple(Expected(i, terminal, idle, "skipped", frozenset(), False)
                     for i in range(first + 1, twin_size))
        traces[twin] = rows[:first] + (replace(rows[first], result="refused"),) + tail
    return traces


class CustodyInventoryTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        # The scratch base can have an OS-provided alias. Only the physical
        # directory is passed as an inventory root.
        self.root = Path(directory.name).resolve()

    def test_held_exact_file_and_listing(self):
        payload = b"independent fixture bytes"
        leaf = self.root / "example.itf.json"
        leaf.write_bytes(payload)
        with ExitStack() as stack:
            held, _ = _root(stack, self.root)
            held.listing((leaf.name,))
            raw, stamp = _file(held, leaf.name, length=len(payload), digest=sha256(payload).digest())
            self.assertEqual(raw, payload)
            self.assertEqual(stamp[1], leaf.stat().st_ino)
            with self.assertRaisesRegex(InvalidEvidence, "digest"):
                _file(held, leaf.name, length=len(payload), digest=b"\0" * 32)
            with self.assertRaisesRegex(InvalidEvidence, "length"):
                _file(held, leaf.name, length=len(payload) + 1)

    def test_extra_missing_and_swapped_names(self):
        first = self.root / "a"
        second = self.root / "b"
        first.write_bytes(b"1")
        second.write_bytes(b"2")
        with ExitStack() as stack:
            held, _ = _root(stack, self.root)
            with self.assertRaisesRegex(InvalidEvidence, "listing"):
                held.listing(("a",))
            with self.assertRaisesRegex(InvalidEvidence, "listing"):
                held.listing(("a", "b", "c"))
            with self.assertRaisesRegex(InvalidEvidence, "digest"):
                _file(held, "b", length=1, digest=sha256(b"1").digest())

    def test_symlinks_hardlinks_and_traversal(self):
        original = self.root / "original"
        original.write_bytes(b"payload")
        (self.root / "symlink").symlink_to(original)
        os.link(original, self.root / "hardlink")
        with ExitStack() as stack:
            held, _ = _root(stack, self.root)
            for leaf in ("symlink", "hardlink", "original", "../original"):
                with self.subTest(leaf=leaf), self.assertRaises(InvalidEvidence):
                    _file(held, leaf, length=7)
        alias = self.root / "alias"
        alias.symlink_to(self.root, target_is_directory=True)
        with ExitStack() as stack, self.assertRaises(OSError):
            _root(stack, alias)

    def test_mutating_open_file_invalidates_read(self):
        leaf = self.root / "trace"
        leaf.write_bytes(b"original")
        real_read = os.read

        def mutate(fd, size):
            data = real_read(fd, size)
            if data:
                leaf.write_bytes(b"tampered")
            return data

        with ExitStack() as stack:
            held, _ = _root(stack, self.root)
            with patch("custody_inventory.os.read", side_effect=mutate), self.assertRaisesRegex(
                InvalidEvidence, "held file drift"
            ):
                _file(held, leaf.name, length=8, digest=sha256(b"original").digest())

    def test_short_read_and_eof_probe(self):
        leaf = self.root / "trace"
        leaf.write_bytes(b"abc")
        real_read = os.read
        with ExitStack() as stack:
            held, _ = _root(stack, self.root)
            with patch("custody_inventory.os.read", side_effect=lambda fd, n: real_read(fd, min(n, 1))):
                self.assertEqual(_file(held, leaf.name, length=3)[0], b"abc")
            with patch("custody_inventory.os.read", side_effect=(b"ab", b"")), self.assertRaisesRegex(
                InvalidEvidence, "ended early"
            ):
                _file(held, leaf.name, length=3)
            with patch("custody_inventory.os.read", side_effect=(b"abc", b"d")), self.assertRaisesRegex(
                InvalidEvidence, "overrun"
            ):
                _file(held, leaf.name, length=3)

    def test_close_error_preserves_primary(self):
        with patch("custody_inventory.os.close", side_effect=OSError("close")) as close:
            with self.assertRaises(ExceptionGroup) as caught:
                with _managed_fd(9000):
                    raise InvalidEvidence("primary")
            self.assertEqual(tuple(type(e) for e in caught.exception.exceptions), (InvalidEvidence, OSError))
            close.assert_called_once_with(9000)

    def test_original_products_order_identity_and_verdict_cardinality(self):
        a = {"path": "/authority/attempt/a.itf.json", "length": 1, "sha256": "ab" * 32}
        b = dict(a, path="/authority/attempt/b.itf.json")
        names = {"a.itf.json", "b.itf.json"}
        parent = _description(a)[0]
        self.assertEqual(list(_products([a, b], names, parent)), ["a.itf.json", "b.itf.json"])
        for items in ([b, a], [a], [a, b, b], [a, a], [a, dict(b, path="/elsewhere/b.itf.json")]):
            with self.subTest(items=items), self.assertRaises(InvalidEvidence):
                _products(items, names, parent)
        transcript = b"  ok a passed 1 test(s)\n  ok b passed 1 test(s)\n"
        _directed_stdout(transcript, ("a", "b"))
        for bad in (transcript[:-1], transcript + transcript, transcript.replace(b"ok b", b"ok c")):
            with self.assertRaises(InvalidEvidence):
                _directed_stdout(bad, ("a", "b"))

    def test_sample_joins_new_digest_in_numeric_order(self):
        old, new, tail = "11" * 32, "22" * 32, "33" * 32
        entry = _sample_pin([20, old, new, tail, 97], 20, "out_20.itf.json", (391, bytes.fromhex(new)))
        self.assertEqual(entry.entry.sha256, bytes.fromhex(new))
        self.assertEqual(entry.tail, bytes.fromhex(tail))
        for row, product in (([20, old, new, tail, 97], old), ([21, old, new, tail, 97], new),
                             ([20, old, new, tail, 96], new)):
            with self.assertRaisesRegex(InvalidEvidence, "new digest/index/count"):
                _sample_pin(row, 20, "out_20.itf.json", (391, bytes.fromhex(product)))

    def test_independent_model_pins_and_partition(self):
        service = Path(__file__).parent
        core = (service / "delivery_custody.qnt").read_bytes()
        cases = (service / "delivery_custody_cases.qnt").read_bytes()
        self.assertEqual(sha256(core).hexdigest(), CORE_HASH)
        self.assertEqual(sha256(cases).hexdigest(), CASES_HASH)
        runs, parts = _names(core, cases)
        self.assertEqual(runs[:4], ("nominal_run", "legacy_run", "uncontrolled_run", "origin_twin_run"))
        self.assertEqual(len(parts["part00"]), 55)
        self.assertEqual(parts["part01"][0], "legacy_run")
        self.assertEqual(tuple(name + ".itf.json" for name in parts["controls"]),
                         tuple(pair[0] for pair in CONTROL_PAIRS.values()))
        self.assertEqual({name + ".itf.json" for name in runs if name.endswith("_twin_run")},
                         {pair[1] for pair in CONTROL_PAIRS.values()})
        with self.assertRaisesRegex(InvalidEvidence, "import closure"):
            _names(core, cases.replace(b'"./delivery_custody"', b'"elsewhere"'))

    def _preflight_pairs(self, traces):
        held = object.__new__(_Inventory)
        held.ready = False
        held.listings = []
        # The corpus encounters ordinary twins before the matching controls.
        names = sorted(traces, key=lambda name: name.endswith("_control.itf.json"))
        entries = []
        for i, name in enumerate(names):
            control = name.endswith("_control.itf.json")
            entries.append(Entry("control" if control else "directed", i, "controls" if control else "part00",
                                 name, 1, b"\0" * 32, len(traces[name]), CASES))
        held.entries = tuple(entries)
        with (patch.object(held, "_read", side_effect=lambda entry: traces[entry.name]) as read,
              patch.object(held, "recheck") as recheck):
            held._preflight()
        self.assertEqual([call.args[0] for call in read.call_args_list], list(held.entries))
        recheck.assert_called_once_with()
        self.assertTrue(held.ready)

    def test_preflight_pairs_exact_control_and_twin_names_at_first_effect(self):
        traces = _pair_traces()
        self._preflight_pairs(traces)
        for control, twin, first, control_size, twin_size in CONTROL_PAIRS.values():
            with self.subTest(twin=twin):
                self.assertEqual((len(traces[control]), len(traces[twin])), (control_size, twin_size))
                rows = traces[twin]
                # The preceding row cannot be substituted for the challenge, even
                # when the replacement is still a valid stimulus.
                altered = replace(rows[first], last=rows[first - 1].last)
                with self.assertRaisesRegex(InvalidEvidence, "twin prefixes"):
                    self._preflight_pairs(traces | {twin: rows[:first] + (altered,) + rows[first + 1:]})

    def test_preflight_rejects_near_name_and_mismatched_eof_twin(self):
        traces = _pair_traces()
        _, twin, first, _, _ = CONTROL_PAIRS["eof"]
        rows = traces[twin]
        renamed = dict(traces)
        renamed["eof_publication_twin_run.itf.json"] = renamed.pop(twin)
        with self.assertRaisesRegex(InvalidEvidence, "twin prefixes"):
            self._preflight_pairs(renamed)
        altered = replace(rows[first - 1], result="unavailable")
        with self.assertRaisesRegex(InvalidEvidence, "twin prefixes"):
            self._preflight_pairs(traces | {twin: rows[:first - 1] + (altered,) + rows[first:]})
        for fault, bad in (
            ("short tail", rows[:-1]),
            ("successful challenge", rows[:first] + (replace(rows[first], result="ok"),) + rows[first + 1:]),
            ("unsealed terminal", rows[:-1] + (replace(rows[-1], state=INITIAL),)),
        ):
            with self.subTest(fault=fault):
                with self.assertRaisesRegex(InvalidEvidence, "twin cleanup/refusal"):
                    self._preflight_pairs(traces | {twin: bad})

    def test_missing_pins_leave_inventory_unavailable(self):
        trace_root = self.root / "traces"
        evidence = self.root / "evidence"
        trace_root.mkdir()
        evidence.mkdir()
        with self.assertRaises((InvalidEvidence, FileNotFoundError)):
            inventory(trace_root, evidence)
        with self.assertRaisesRegex(InvalidEvidence, "no live preflight"):
            read_trace(trace_root, object())


if __name__ == "__main__":
    unittest.main()
