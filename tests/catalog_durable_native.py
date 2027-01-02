"""Select and judge the native runs inside verify:catalog-durable.

usage: catalog_durable_native.py selection PREFIX MINIMUM_CSV FILE...
       catalog_durable_native.py verdict QUALIFIED_CSV EXIT LOG
       catalog_durable_native.py controls
"""

import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path

import native_tests
from runhost_native import source_names


def main(argv):
    try:
        if len(argv) >= 4 and argv[0] == "selection":
            _, prefix, minimum, *paths = argv
            names = native_tests.selection(source_names(paths, prefix))
            required = native_tests.selection(f"{prefix}.{name}" for name in minimum.split(","))
            missing = sorted(set(required) - set(names))
            if missing:
                raise native_tests.Rejected(f"required tests missing from {paths}: {missing}")
            print(",".join(names))
            return 0
        if len(argv) == 4 and argv[0] == "verdict":
            _, qualified, status, log = argv
            native_tests.clean(qualified.split(","), int(status), Path(log).read_text(encoding="utf-8"))
            return 0
    except (native_tests.Rejected, OSError, ValueError) as error:
        print(f"catalog-durable-native: {str(error).splitlines()[0]}", file=sys.stderr)
        return 1
    print(__doc__, file=sys.stderr)
    return 2


class Controls(unittest.TestCase):
    def invoke(self, *argv, status=0):
        output, errors = StringIO(), StringIO()
        with redirect_stdout(output), redirect_stderr(errors):
            result = main(argv)
        self.assertEqual(result, status, errors.getvalue())
        if status:
            self.assertTrue(errors.getvalue())
            self.assertEqual(output.getvalue(), "")
        else:
            self.assertEqual(errors.getvalue(), "")
        return output.getvalue().strip()

    def test_selection_owns_only_direct_files(self):
        one = "@(test)\n// fixture\n@(private)\nfirst :: proc() {}\n"
        two = "@(test)\nsecond :: proc() {}\n"
        added = "@(test)\nnew_case :: proc() {}\n"
        helper = "helper :: proc() {}\n"
        for prefix in ("catalog", "runhost", "main"):
            with self.subTest(prefix=prefix), tempfile.TemporaryDirectory() as work:
                first, second, adjacent = (Path(work) / f"{name}.odin" for name in ("a", "b", "c"))
                first.write_text(one + helper)
                second.write_text(two)
                adjacent.write_text(added)
                args = ("selection", prefix, "first,second", first, second)
                expected = f"{prefix}.first,{prefix}.second"
                self.assertEqual(self.invoke(*args), expected)
                second.write_text(two + added)
                self.assertEqual(self.invoke(*args), f"{expected},{prefix}.new_case")

                self.invoke("selection", prefix, "first", first, Path(work) / "missing.odin", status=1)
                self.invoke("selection", prefix, "", first, status=1)
                first.write_text(helper)
                self.invoke("selection", prefix, "first", first, status=1)
                first.write_text(added)
                second.write_text(two)
                self.invoke(*args, status=1)
                first.write_text(one + helper)
                for invalid in ("", added, two + "@(test)\n", two + one):
                    with self.subTest(invalid=invalid):
                        second.write_text(invalid)
                        self.invoke(*args, status=1)

    def test_verdict_requires_each_success(self):
        def report(names):
            states = [f"Test #{i} {name} changed state to Successful." for i, name in enumerate(names)]
            return "\n".join([*states, f"Finished {len(names)} tests in 1ms. All tests were successful.", ""])

        groups = {
            prefix: [f"{prefix}.case_{i}" for i in range(count)]
            for prefix, count in (("catalog", 7), ("runhost", 21), ("main", 11))
        }
        with tempfile.TemporaryDirectory() as work:
            log = Path(work) / "suite.log"
            for prefix, names in groups.items():
                with self.subTest(prefix=prefix):
                    native_tests.clean_controls(names)
                    args = ("verdict", ",".join(names))
                    good = report(list(reversed(names)))
                    log.write_text(good)
                    self.invoke(*args, "0", log)
                    self.invoke(*args, "23", log, status=1)
                    wrong_group = groups["runhost" if prefix == "catalog" else "catalog"][0]
                    corrupt = {
                        "unknown": good + "No test found for the name: unknown.test\n",
                        "duplicate": good + good.splitlines()[0] + "\n",
                        "substitution": report([*names[:-1], f"{prefix}.unrelated"]),
                        "wrong group": report([*names[:-1], wrong_group]),
                    }
                    if prefix == "runhost":
                        corrupt.update({
                            "old roster": report(names[:-2]),
                            "missing first addition": report([*names[:-2], names[-1]]),
                            "missing second addition": report(names[:-1]),
                        })
                    if prefix == "main":
                        corrupt["wrong prefix"] = good.replace("main.", "cmd.")
                    for label, output in corrupt.items():
                        with self.subTest(report=label):
                            log.write_text(output)
                            self.invoke(*args, "0", log, status=1)
                    self.invoke(*args, "0", Path(work) / "missing.log", status=1)


if __name__ == "__main__":
    if sys.argv[1:] == ["controls"]:
        unittest.main(argv=sys.argv[:1])
    sys.exit(main(sys.argv[1:]))
