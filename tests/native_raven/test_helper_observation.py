"""Synthetic controls for the independent E reader. No helper is executed."""

import base64
from copy import deepcopy
from dataclasses import replace
import hashlib
import json
import os
from pathlib import Path
import signal
import tempfile
import unittest

from helper_observation import (
    CountSeal, Entry, FILENAME, ObservationError, RowPlan, SealedPlan, open_launch,
)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encoded(data):
    return {"base64": base64.b64encode(data).decode("ascii"), "length": len(data)}


def wire(value):
    return json.dumps(value, ensure_ascii=True, sort_keys=True, separators=(",", ":")).encode("ascii")


class HelperObservationTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        parent = Path(temporary.name).resolve()
        self.root = parent / "staged checkout"
        self.binary = self.root / "bin/raven"
        self.binary.parent.mkdir(parents=True)
        self.binary.write_bytes(b"synthetic installed executable\n")
        self.binary.chmod(0o755)
        self.slot = self.root / ".raven"
        self.slot.mkdir()
        self.sink = parent / "unique observation token"
        self.sink.mkdir(mode=0o700)
        self.path = self.sink / FILENAME

        counts = CountSeal(9, 4, sha(b"synthetic independent count evidence"))
        self.plan = self.make_plan(counts)
        self.payload = self.make_payload()

    def make_plan(self, counts):
        # Match the real cardinalities and ordinal offset semantics with
        # synthetic independent inputs, including the E-specific required IDs.
        quint = ["real-quint/specs/program_store.qnt",
                 *(f"real-quint/example-{i}" for i in range(30))]
        reuse = "real-lean/proofs/extracted/ReuseRule.lean/"
        negatives = [f"real-lean/tests/lean_negative/{source}.lean/{mode}"
                     for source in ("FalseTheorem", "Unfinished")
                     for mode in ("axioms", "defs", "exports")]
        lean = [reuse + mode for mode in ("axioms", "defs", "exports")] + negatives
        lean.extend(f"real-lean/example-{i}" for i in range(90))
        rows = []
        for index, name in enumerate(quint + lean):
            item = RowPlan(name, index + 17, sha(name.encode()), ("quint", "check-codegen", "space path.json"),
                           "<ROOT>", ("p",), (), (), 0, b"", b"")
            if index == 0:
                item = replace(item, exit_code=1, stderr=b"codegen: action var op must have a named sum type\n")
            elif index == 1:
                item = replace(item, exit_code=-signal.SIGTERM)
            elif index == 2:
                item = replace(item, exit_code=124)
            elif index >= len(quint):
                item = replace(item, argv=("lean", "audit-file", "axioms", "Input.lean"), cwd="p",
                               inputs=(("p", Entry("dir", "0o755")), ("p/.raven", Entry("dir", "0o755")),
                                       ("p/Input.lean", Entry("file", "0o644", 4, sha(b"in\xff\n")))),
                               outputs=(("p/.raven/audit", Entry("dir", "0o755")),))
                if name == reuse + "axioms":
                    item = replace(item, stdout=b"axiom audit ok: Input.lean (9 declarations, 4 theorems, "
                                                b"only propext/Classical.choice/Quot.sound)\n")
                elif name == reuse + "defs":
                    item = replace(item, stdout=b"definition audit ok: Input.lean (9 declarations, "
                                                b"only propext/Classical.choice/Quot.sound)\n")
                elif name == reuse + "exports":
                    item = replace(item, outputs=(*item.outputs,
                                                  ("p/out.json", Entry("file", "0o644", 3, sha(b"[]\n")))))
                elif name in negatives:
                    item = replace(item, exit_code=1, stderr=b"Lean rejected input\n"
                                   b"<W>/p/.raven/audit/run.<R>/RavenAudited.lean:4:8: error\n")
                else:
                    # Exercise the before side of a removal and the raw bytes
                    # of a link without consulting the work filesystem.
                    item = replace(item, outputs=(*item.outputs, ("p/Input.lean", None),
                                                  ("p/input-link", Entry("link", "Input.lean"))))
            rows.append(item)
        return SealedPlan(tuple(rows), 17, "/synthetic tools/lean", "/synthetic tools/quint",
                          counts, 2_000_000)

    def make_payload(self, output=None):
        info = self.binary.stat()
        identity = dict(path=str(self.binary), device=info.st_dev, inode=info.st_ino, mode=info.st_mode,
                        links=info.st_nlink, length=info.st_size, mtime_ns=info.st_mtime_ns,
                        ctime_ns=info.st_ctime_ns, sha256=sha(self.binary.read_bytes()))
        scratch = (self.slot if output is None else output) / "native helpers abcdef01"
        rows = []
        for index, item in enumerate(self.plan.rows):
            work = scratch / f"w.{index:08d}"
            tool_paths = {"PATH": f"{scratch}/tools/forbidden:/synthetic tools:/usr/bin:/bin",
                          "RAVEN_TOOL_LEAN": None, "quint_lookup": "/synthetic tools/quint"}
            if item.cwd != "<ROOT>":
                tool_paths = {"PATH": f"{scratch}/tools/forbidden:{scratch}/tools:/usr/bin:/bin",
                              "RAVEN_TOOL_LEAN": "/synthetic tools/lean", "quint_lookup": None}
            inputs, raw_files, files = {}, {}, {}
            for name, node in item.inputs:
                inputs[name] = {"dir": node.value} if node.kind == "dir" else {
                    "mode": node.value, "length": node.length, "sha256": node.sha256,
                }
            for name, node in item.outputs:
                if node is None:
                    before, after, result = {"mode": "0o644", "data": encoded(b"in\xff\n")}, None, None
                elif node.kind == "file":
                    before = None
                    after = {"mode": "0o644", "data": encoded(b"[]\n")}
                    result = {"mode": "0o644", "text": "[]\n"}
                else:
                    before, after = None, {node.kind: node.value}
                    result = after.copy()
                raw_files[name] = {"before": before, "after": after}
                files[name] = result
            stderr = item.stderr.replace(b"<W>", os.fsencode(work)).replace(b"<R>", b"ab12cd_e")
            rows.append(dict(case_id=item.case_id, ordinal=item.ordinal, input_digest=item.input_digest,
                             argv=[str(self.binary), *item.argv], cwd=str(work / "p" if item.cwd == "p" else self.root),
                             work=str(work), base=str(scratch / "base"),
                             projects=[["p", sha(os.fsencode(work / "p"))[:16]]], tool_paths=tool_paths, inputs=inputs,
                             raw_files=raw_files, exit=item.exit_code, stdout=encoded(item.stdout), stderr=encoded(stderr),
                             result=dict(exit=item.exit_code, stdout=item.stdout.decode(), stderr=item.stderr.decode(),
                                         files=files)))
        return dict(token=self.sink.name, binary=identity, row_count=len(rows), rows=rows)

    def document(self, payload=None):
        if payload is None:
            payload = self.payload
        return wire(dict(version=1, sha256=sha(wire(payload)), payload=payload)) + b"\n"

    def put(self, data):
        self.path.write_bytes(data)
        self.path.chmod(0o600)
        self.addCleanup(self.path.unlink, missing_ok=True)

    def prepare_linked_output(self):
        build_root = self.root.parent / "outputs"
        output = build_root / f"staged-checkout-{sha(os.fsencode(self.root))[:16]}"
        output.mkdir(parents=True)
        self.slot.rmdir()
        self.slot.symlink_to(output, target_is_directory=True)
        return build_root, output

    def test_accepts_document_and_preserves_exact_raw_bytes_and_signed_exits(self):
        document = self.document()
        with open_launch(self.sink, root=self.root, plan=self.plan) as launch:
            self.put(document)
            observed = launch.read()
            self.assertEqual(observed.document, document)
            self.assertEqual(len(observed.rows), 130)
            self.assertEqual(observed.rows[1]["exit"], -signal.SIGTERM)
            self.assertEqual(observed.rows[2]["exit"], 124)
            self.assertEqual(observed.rows[34]["stderr"], base64.b64decode(self.payload["rows"][34]["stderr"]["base64"]))
            self.assertEqual(observed.rows[-1]["raw_files"]["p/Input.lean"]["before"]["data"], b"in\xff\n")
        with self.assertRaisesRegex(ObservationError, "closed"):
            launch.read()

    def test_rejects_envelope_mutations(self):
        original = self.document()
        mutations = {
            "no trailing LF": original[:-1],
            "extra LF": original + b"\n",
            "truncated JSON": original[:-20],
            "leading space": b" " + original,
            "duplicate escaped key": original.replace(b'"version":1', br'"version":1,"\u0076ersion":1'),
            "Boolean version": original.replace(b'"version":1', b'"version":true'),
            "nonfinite extension": original.replace(b'"version":1', b'"version":NaN'),
            "stale digest": original.replace(b'"row_count":130', b'"row_count":129'),
        }
        with open_launch(self.sink, root=self.root, plan=self.plan) as launch:
            self.put(original)
            for name, document in mutations.items():
                with self.subTest(name=name), self.assertRaises(ObservationError):
                    self.path.write_bytes(document)
                    launch.read()

    def test_rejects_rehashed_payload_mutations(self):
        def row(payload, index=0):
            return payload["rows"][index]

        def swap(payload):
            rows = payload["rows"]
            rows[0], rows[1] = rows[1], rows[0]

        mutations = {
            "token": lambda p: p.update(token="other launch"),
            "binary inode": lambda p: p["binary"].update(inode=-1),
            "binary extra field": lambda p: p["binary"].update(alias=str(self.binary)),
            "count": lambda p: p.update(row_count=True),
            "missing row": lambda p: p["rows"].pop(),
            "extra row": lambda p: p["rows"].append(deepcopy(row(p))),
            "swapped rows": swap,
            "case ID": lambda p: row(p).update(case_id="real-quint/extra"),
            "ordinal": lambda p: row(p).update(ordinal=0),
            "input digest": lambda p: row(p).update(input_digest="0" * 64),
            "base": lambda p: row(p).update(base=None),
            "cwd": lambda p: row(p).update(cwd=str(self.root) + "/."),
            "work": lambda p: row(p).update(work=str(self.root / ".raven/other/w.12345678")),
            "shared work": lambda p: row(p, 1).update(work=row(p)["work"], projects=row(p)["projects"]),
            "argv": lambda p: row(p)["argv"].append("--extra"),
            "mark": lambda p: row(p)["projects"][0].__setitem__(1, "0" * 16),
            "tool": lambda p: row(p)["tool_paths"].update(quint_lookup="/alias/quint"),
            "signed exit": lambda p: row(p, 1).update(exit=signal.SIGTERM),
            "Boolean result exit": lambda p: row(p)["result"].update(exit=True),
            "program stdout": lambda p: row(p).update(stdout=encoded(b"extra\n")),
            "program stderr": lambda p: row(p).update(stderr=encoded(b"altered\n")),
            "reported program stderr": lambda p: row(p)["result"].update(stderr="altered\n"),
            "stream length": lambda p: row(p)["stderr"].update(length=0),
            "nonzero pad bits": lambda p: row(p).update(stdout={"base64": "Zh==", "length": 1}),
            "extra audit diagnostic": lambda p: row(p, 34).update(stderr=encoded(
                base64.b64decode(row(p, 34)["stderr"]["base64"]) + b"\n")),
            "audit path slot": lambda p: row(p, 34).update(stderr=encoded(
                base64.b64decode(row(p, 34)["stderr"]["base64"]).replace(b"run.ab12cd_e", b"run.WRONG123"))),
            "raw declaration count": lambda p: row(p, 31).update(stdout=encoded(
                self.plan.rows[31].stdout.replace(b"9 declarations", b"8 declarations"))),
            "reported theorem count": lambda p: row(p, 31)["result"].update(stdout=
                self.plan.rows[31].stdout.decode().replace("4 theorems", "3 theorems")),
            "input mode": lambda p: row(p, 31)["inputs"]["p/Input.lean"].update(mode="0o600"),
            "input alias": lambda p: row(p, 31)["inputs"].update({"p/input.lean": {}}),
            "raw index": lambda p: row(p, 33)["raw_files"].pop("p/out.json"),
            "raw altered file": lambda p: row(p, 33)["raw_files"]["p/out.json"]["after"].update(data=encoded(b"{}\n")),
            "raw before bytes lost": lambda p: row(p, 129)["raw_files"]["p/Input.lean"].update(before=None),
            "raw link": lambda p: row(p, 129)["raw_files"]["p/input-link"]["after"].update(link="elsewhere"),
            "reported extra file": lambda p: row(p, 33)["result"]["files"].update({"p/./out.json": {}}),
            "reported mode": lambda p: row(p, 33)["result"]["files"]["p/out.json"].update(mode="0o600"),
        }
        with open_launch(self.sink, root=self.root, plan=self.plan) as launch:
            self.put(self.document())
            for name, mutate in mutations.items():
                with self.subTest(name=name), self.assertRaises(ObservationError):
                    payload = deepcopy(self.payload)
                    mutate(payload)
                    self.path.write_bytes(self.document(payload))
                    launch.read()

    def test_refuses_missing_or_inconsistent_plan_before_readback(self):
        first = self.plan.rows[31]
        variants = {
            "missing plan": None,
            "missing count seal": replace(self.plan, reuse_counts=None),
            "wrong declarations": replace(self.plan, reuse_counts=replace(self.plan.reuse_counts, declarations=10)),
            "absent rows": replace(self.plan, rows=()),
            "offset": replace(self.plan, fixture_count=18),
            "aliased plan index": replace(self.plan, rows=(*self.plan.rows[:31], replace(
                first, inputs=(*first.inputs, ("P/Other", Entry("dir", "0o755")))), *self.plan.rows[32:])),
        }
        for name, plan in variants.items():
            with self.subTest(name=name), self.assertRaises(ObservationError):
                with open_launch(self.sink, root=self.root, plan=plan):
                    self.fail("invalid plan bound to launch")

    def test_rejects_missing_extra_nonregular_mode_and_alias_entries(self):
        with open_launch(self.sink, root=self.root, plan=self.plan) as launch:
            with self.assertRaisesRegex(ObservationError, "sole"):
                launch.read()
            self.put(self.document())
            other = self.sink / "extra"
            other.touch()
            with self.assertRaisesRegex(ObservationError, "sole"):
                launch.read()
            other.unlink()
            self.path.chmod(0o644)
            with self.assertRaisesRegex(ObservationError, "mode or size"):
                launch.read()
            self.path.chmod(0o600)
            copy = self.sink.parent / "copy"
            os.link(self.path, copy)
            with self.assertRaisesRegex(ObservationError, "one link"):
                launch.read()
            self.path.unlink()
            self.path.symlink_to(copy)
            with self.assertRaises(ObservationError):
                launch.read()
            self.path.unlink()
            os.mkfifo(self.path, 0o600)
            with self.assertRaisesRegex(ObservationError, "regular file"):
                launch.read()

    def test_refuses_replaced_sink_or_binary(self):
        with open_launch(self.sink, root=self.root, plan=self.plan) as launch:
            old = self.sink.with_name("original sink")
            self.sink.rename(old)
            self.sink.mkdir(mode=0o700)
            self.put(self.document())
            with self.assertRaisesRegex(ObservationError, "directory changed"):
                launch.read()
        self.path.unlink()
        with open_launch(self.sink, root=self.root, plan=self.plan) as launch:
            self.put(self.document())
            self.binary.write_bytes(b"replacement synthetic executable\n")
            with self.assertRaisesRegex(ObservationError, "binary changed"):
                launch.read()

    def test_refuses_symlinked_ancestor_and_document_over_budget(self):
        alias = self.sink.with_name("alias")
        alias.symlink_to(self.sink.parent, target_is_directory=True)
        with self.assertRaises(OSError):
            with open_launch(alias / self.sink.name, root=self.root, plan=self.plan):
                self.fail("followed a symlink ancestor")
        with open_launch(self.sink, root=self.root, plan=replace(self.plan, max_document_bytes=64)) as launch:
            self.put(self.document())
            with self.assertRaisesRegex(ObservationError, "mode or size"):
                launch.read()

    def test_accepts_physical_rows_from_declared_linked_output(self):
        build_root, output = self.prepare_linked_output()
        scratch = self.slot / "native helpers abcdef01"
        with open_launch(self.sink, root=self.root, plan=self.plan, build_root=build_root) as launch:
            scratch.mkdir()
            self.assertEqual(scratch.resolve().parent, output)
            document = self.document(self.make_payload(scratch.resolve().parent))
            self.put(document)
            scratch.rmdir()
            observed = launch.read()
            self.assertEqual(observed.document, document)
            self.assertEqual(observed.rows[0]["work"], str(output / scratch.name / "w.00000000"))

    def test_refuses_unattested_aliases_and_escapes_in_rows(self):
        build_root, output = self.prepare_linked_output()
        paths = {
            "logical slot alias": self.slot,
            "simulated case alias": output.with_name(output.name.upper()),
            "different output for same build root": build_root / "staged-checkout-0000000000000000",
            "outside the explicit build root": self.root.parent / output.name,
            "traversal within the explicit build root": build_root / ".." / "outputs" / output.name,
        }
        with open_launch(self.sink, root=self.root, plan=self.plan, build_root=build_root) as launch:
            for name, wrong_output in paths.items():
                with self.subTest(name=name), self.assertRaisesRegex(ObservationError, "scratch or work|canonical"):
                    self.put(self.document(self.make_payload(wrong_output)))
                    launch.read()

    def test_refuses_wrong_link_target_before_launch(self):
        build_root, output = self.prepare_linked_output()
        with self.assertRaises(OSError):
            with open_launch(self.sink, root=self.root, plan=self.plan):
                self.fail("bound linked output without an explicit plan")
        alias = build_root / "alias"
        alias.symlink_to(output, target_is_directory=True)
        wrong = build_root / "different-output"
        wrong.mkdir()
        for target in (alias, wrong, Path(os.path.relpath(output, self.root))):
            with self.subTest(target=target):
                self.slot.unlink()
                self.slot.symlink_to(target, target_is_directory=True)
                with self.assertRaisesRegex(ObservationError, "output symlink target differs"):
                    with open_launch(self.sink, root=self.root, plan=self.plan, build_root=build_root):
                        self.fail("bound a link with a different target")
        self.slot.unlink()
        self.slot.mkdir()
        with self.assertRaisesRegex(ObservationError, "output symlink changed or is invalid"):
            with open_launch(self.sink, root=self.root, plan=self.plan, build_root=build_root):
                self.fail("bound a local slot with an explicit build root")

    def test_refuses_invalid_build_root_and_sink_overlap(self):
        build_root, output = self.prepare_linked_output()
        nested_sink = output / "sink"
        nested_sink.mkdir(mode=0o700)
        for sink in (nested_sink, output, build_root):
            with self.subTest(sink=sink), self.assertRaisesRegex(ObservationError, "physical output"):
                with open_launch(sink, root=self.root, plan=self.plan, build_root=build_root):
                    self.fail("bound an overlapping sink")
        with self.assertRaisesRegex(ObservationError, "private staging"):
            with open_launch(self.sink, root=self.root, plan=self.plan, build_root=self.root.parent.parent):
                self.fail("bound an output plan outside private staging")
        alias = build_root.with_name("outputs alias")
        alias.symlink_to(build_root, target_is_directory=True)
        with self.assertRaises(OSError):
            with open_launch(self.sink, root=self.root, plan=self.plan, build_root=alias):
                self.fail("bound an aliased explicit build root")
        self.root.parent.chmod(0o755)
        with self.assertRaisesRegex(ObservationError, "owned 0700 staging"):
            with open_launch(self.sink, root=self.root, plan=self.plan, build_root=build_root):
                self.fail("bound output in a nonprivate staging directory")

    def test_refuses_retargeted_or_replaced_slot_during_readback(self):
        build_root, output = self.prepare_linked_output()
        other = build_root / "other"
        other.mkdir()
        document = self.document(self.make_payload(output))
        for target in (other, output):
            with self.subTest(target=target):
                with open_launch(self.sink, root=self.root, plan=self.plan, build_root=build_root) as launch:
                    self.put(document)
                    original = self.slot.with_name(".raven original")
                    self.slot.rename(original)
                    self.slot.symlink_to(target, target_is_directory=True)
                    with self.assertRaisesRegex(ObservationError, "output symlink changed"):
                        launch.read()
                    self.slot.unlink()
                    original.rename(self.slot)
                self.path.unlink()

    def test_refuses_replaced_physical_output_during_readback(self):
        build_root, output = self.prepare_linked_output()
        with open_launch(self.sink, root=self.root, plan=self.plan, build_root=build_root) as launch:
            self.put(self.document(self.make_payload(output)))
            output.rename(output.with_name("original output"))
            output.mkdir()
            with self.assertRaisesRegex(ObservationError, "physical output directory changed"):
                launch.read()


if __name__ == "__main__":
    unittest.main()
