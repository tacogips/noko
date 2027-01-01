"""Run the owner protocol with private evidence and in-process child doubles."""
from copy import deepcopy
from dataclasses import replace
import json
import os
from pathlib import Path
import subprocess
import tempfile
import tomllib
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import alias_capture
from alias_evidence import INIT, REQUIRED, VARS
import check
from derive_inventory import canonical, digest
from held import Archive, read
import inventory
from inventory import HERE, MODEL, ROOT, Entry, Input, Inventory, Rejected
import probes
import review_schema_v1 as schema
from test_corpus_compare import wire


dispatch = check.dispatch
FORMAL = (
    "image-check", "image-directed", "image-random", "image-safe",
    "outerFirst", "skipAppTicket", "reuseAppAcceptance", "hashBeforeStaple",
    "acceptForeignManifest", "publishAfterFailure",
)
BUILDS_AND_TESTS = (
    "build-replay", "build-desktopimageTests", "test-desktopimageTests",
    "build-replayTests", "test-replayTests",
)
LANES = (("directed", "directed"), ("random", "sim"))
REVISION = "1" * 40
RAVEN = "2" * 40
METADATA = {"format": "ITF", "status": "ok", "source": MODEL}


def pin(path, raw=None):
    return {"path": str(path), "sha256": digest(path.read_bytes() if raw is None else raw)}


class OwnerDispatchTest(unittest.TestCase):
    def setup_owner(self, *, release=False, full=False):
        scratch = tempfile.TemporaryDirectory(prefix="image-owner-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.run = self.root / "run"
        self.archive_root = self.root / "archive"
        self.history_root = self.root / "original"
        self.mutations = self.root / "mutations"
        self.modes = ("none", "speed") if release else ("none",)
        self.enterContext(patch.dict(os.environ, ODIN_CHECK_RELEASE="1" if release else ""))
        self.children = []
        self.origins = {}
        self.fault = None
        self.fixture = probes.fixture((HERE / "replay_test.odin").read_text())
        self.controls = {row[0]: row for row in schema.CONTROLS}
        self.refusals = {site: f"synthetic refusal for {site}" for site in check.REFUSALS}
        for path in (self.run, self.archive_root, self.mutations):
            dispatch._mkdir(path)

        self.prepare_corpora(full)
        self.review = self.review_builds()
        self.plan = check.owner_plan(self.run, self.inventory, self.modes, self.review, self.mutations)
        self.producers = iter(self.plan.producers)
        bound = read(HERE / "replay_test.odin", cap=check.LOG_LIMIT)[0]
        self.enterContext(patch.object(check, "read_checkout", return_value=((bound,), self.fixture)))
        origin = SimpleNamespace(__file__=__file__, run=self.formal_child, revalidate=self.revalidate_origin)
        self.enterContext(patch.object(dispatch, "_origin", return_value=origin))
        self.enterContext(patch.object(subprocess, "Popen", side_effect=self.child))
        self.owner = check.OrderedDispatch(
            self.run, revision=REVISION, inputs=(HERE / "inventory-v1.tsv",), plan=self.plan,
            review=self.review, mutations_root=self.mutations,
        )

    def prepare_corpora(self, full):
        frozen = inventory.expected_inventory()
        entries = {}
        lanes = {}
        self.payloads = {}
        self.operands = {}
        for lane, physical in LANES:
            entries[lane] = []
            self.payloads[lane] = {}
            archive_dir = self.archive_root / physical
            dispatch._mkdir(archive_dir)
            for index, entry in enumerate(getattr(frozen, lane)):
                if index and not full:
                    break
                case = entry.case if full else replace(entry.case, rows=2)
                # Give each file distinct decoded rows, with unchanged metadata.
                first_input = dict(INIT["input"], observed=index % 22, binding=index // 22 % 22,
                                   effect=index // (22 * 22), attempt=int(lane == "random"))
                rows = [dict(INIT, input=first_input), *([INIT] * (case.rows - 1))]
                document = {"#meta": METADATA, "vars": VARS, "states": [
                    {**wire(row), "#meta": {"index": position}} for position, row in enumerate(rows)
                ]}
                held_raw = canonical(document)
                current_raw = held_raw + b"\n"
                name = case.name
                held = archive_dir / name
                dispatch._write(held, held_raw)
                current = self.run / "current" / "products" / lane / name
                self.payloads[lane][name] = current_raw
                self.operands[current] = (case.rows, digest(current_raw))
                for mode in self.modes:
                    snapshot = self.run / mode / "snapshots" / lane / name
                    self.operands[snapshot] = (case.rows, digest(held_raw))
                entries[lane].append(Entry(case, digest(held_raw), digest(canonical(rows))))
                if index == 0:
                    sample = self.root / f"{lane}-sample" / name
                    dispatch._mkdir(sample.parent)
                    dispatch._write(sample, current_raw)
                    lanes[lane] = {
                        "metadata": METADATA, "generated": {},
                        "heldSample": pin(held, held_raw), "currentSample": pin(sample, current_raw),
                    }

        self.inventory = Inventory(tuple(entries["directed"]), tuple(entries["random"]))
        self.archive = Archive(self.archive_root, self.inventory)
        sources = dict.fromkeys(entries, MODEL)
        for mode in self.modes:
            check.prepare_mode(self.run, mode, self.mutations, self.fixture)
            self.archive.copy(self.run / mode / "snapshots", self.run / mode / "staging", sources)
        for module in (check, inventory, alias_capture):
            self.enterContext(patch.object(module, "expected_inventory", return_value=self.inventory))

        if not full:
            # Only local fault cases use a one-file lane. Feed the producer
            # adapter a matching synthetic recipe and comparison inventory.
            directed, random = inventory.producers(self.inventory)
            args = list(random.argv)
            args[args.index("--n-traces") + 1] = "1"
            random = replace(random, argv=tuple(args))
            self.enterContext(patch.object(check, "producers", return_value=(directed, random)))
            self.enterContext(patch.object(alias_capture, "TOTALS", dict.fromkeys(entries, (1, 2))))

        profile = self.root / "profile.json"
        profile_raw = canonical({
            "version": 1, "revision": REVISION, "raven": RAVEN, "variables": VARS, "lanes": lanes,
            "versions": {"held": {"raven": "held", "quint": None, "evaluator": None},
                         "current": {"raven": "live", "quint": "synthetic", "evaluator": "synthetic"}},
        })
        dispatch._write(profile, profile_raw)
        historical = self.root / "historical.json"
        historical_raw = canonical(self.alias_report(self.history_root, live=False))
        dispatch._write(historical, historical_raw)
        self.enterContext(patch.dict(alias_capture.PINS, {"imgalias3.json": digest(historical_raw)}))
        interpreter = self.root / "python"
        dispatch._write(interpreter, b"inert interpreter fixture")
        interpreter.chmod(0o700)
        self.alias_args = {
            "archive": self.archive, "profile": Input(profile, digest(profile_raw)),
            "raven": RAVEN, "sources": sources, "historical_root": self.history_root,
            "historical": Input(historical, digest(historical_raw)),
            "interpreter": Input(interpreter, digest(interpreter.read_bytes())),
            "script": Input(alias_capture.SCRIPT, digest(alias_capture.SCRIPT.read_bytes())),
        }

    def review_builds(self):
        self.compiler = self.root / "odin"
        linker, loaded = self.root / "ld", self.root / "linked-input"
        for path in (self.compiler, linker, loaded):
            dispatch._write(path, f"inert {path.name}\n".encode())
        self.compiler.chmod(0o700)
        probe_fixture = self.root / "reviewed-probe.json"
        dispatch._write(probe_fixture, self.fixture)
        self.version = tomllib.loads((ROOT / "mise.toml").read_text())["tools"]["odin"]
        sources = {
            "replay": (HERE / "main.odin", HERE / "wire.odin", HERE / "compare.odin"),
            "desktopimageTests": tuple(ROOT / "odin/desktopimage" / file
                                       for file in ("mutants_test.odin", "transition.odin", "types.odin")),
            "replayTests": (HERE / "main.odin", HERE / "wire.odin", HERE / "compare.odin", HERE / "replay_test.odin"),
        }
        builds = {
            target: {
                "dependencies": {
                    "source_files": {str(path): digest(path.read_bytes()) for path in paths},
                    "load_files": {str(loaded): digest(loaded.read_bytes())},
                },
                "link": {"linker": pin(linker), "sdkAliases": {str(self.root / "SDK"): str(self.root / "SDK.v1")},
                         "librarySearch": [str(self.root)], "absent": [], "objects": ["target.o"],
                         "inputs": [pin(loaded)]},
            }
            for target, paths in sources.items()
        }
        return {
            "builds": {"compiler": pin(self.compiler), "toolchain": [pin(self.compiler), pin(linker)],
                       "compilerVersion": self.version, "byMode": dict.fromkeys(self.modes, builds)},
            "rosters": {
                "probeSource": pin(HERE / "probes.py"), "probeFixture": pin(probe_fixture),
                "controls": [dict(zip(("name", "count", "exit", "site", "row", "field"), row, strict=True))
                             for row in schema.CONTROLS],
                "guards": [dict(zip(("effect", "observation", "afterFailure", "admit", "match", "claim"),
                                    row, strict=True)) for row in schema.GUARDS],
                "byMode": {mode: {"desktopimage": list(check.IMAGE_TESTS), "replay": list(schema.REPLAY_TESTS)}
                           for mode in self.modes},
            },
            "diagnostic": {"refusal": self.refusals},
        }

    def formal_child(self, argv, *, outputs, reason):
        producer = next(self.producers)
        label = producer.label
        self.children.append(label)
        work = self.run / "current" / "restore" / label
        self.assertEqual(argv, [arg.replace("{output}", str(work)) for arg in producer.argv])
        self.assertEqual(reason, producer.reason)
        recipe = [arg.replace(str(work) + "/", "{traces}/") for arg in argv]
        products = []
        if producer.traces is not None:
            self.assertEqual(outputs, work)
            lane = label.removeprefix("image-")
            for name, raw in self.payloads[lane].items():
                products.append(dispatch._write(work / name, raw))
        else:
            self.assertIsNone(outputs)
        receipt = {"inputs": {"argv": recipe, "files": {
            MODEL: {"resolved": MODEL, "sha256": digest((ROOT / MODEL).read_bytes())},
        }}, "products": products}
        self.origins[tuple(recipe)] = deepcopy(receipt)
        return receipt

    def revalidate_origin(self, receipt):
        self.assertEqual(receipt, self.origins[tuple(receipt["inputs"]["argv"])])
        for product in receipt["products"]:
            dispatch._intact(product, private=True)

    def alias_report(self, root, *, live):
        report = {"scope": "synthetic", "limitations": [], "corpora": {}, "errors": [],
                  "counts": dict.fromkeys(REQUIRED, 2), "gaps": []}
        for lane, physical in LANES:
            entries = getattr(self.inventory, lane)
            files = {entry.case.name: {
                "rows": entry.case.rows, "rowsSha256": entry.rows_sha256,
                "fileSha256": digest(self.payloads[lane][entry.case.name]) if live else entry.file_sha256,
            } for entry in entries}
            witness = {"file": entries[0].case.name, "predecessorIndex": 0, "successorIndex": 1,
                       "predecessor": INIT, "successor": INIT, "expectedSuccessor": INIT,
                       "predicates": {"synthetic": True}}
            witnesses = {name: dict(witness, appSubmission=1) if name.startswith("tickets_") else witness
                         for name in REQUIRED}
            rows = sum(item.case.rows for item in entries)
            corpus = {"directory": str(root / physical), "traceCount": len(entries), "validatedTraces": len(entries),
                      "rows": rows, "edges": rows - len(entries), "files": files, "gaps": [],
                      "counts": dict.fromkeys(REQUIRED, 1), "witnesses": witnesses}
            for field in ("fileSha256", "rowsSha256"):
                corpus[field] = digest(canonical({name: member[field] for name, member in files.items()}))
            report["corpora"][physical] = corpus
        return report

    def child(self, argv, *, cwd, env, stdin, stdout, stderr, process_group):
        """Emit child bytes and files while both real foreground loggers run."""
        self.assertEqual(cwd, ROOT)
        self.assertEqual(stdin, subprocess.DEVNULL)
        self.assertEqual(process_group, 0)
        mode_dir = Path(env["HOME"]).parent
        mode = mode_dir.name
        self.assertIn(mode, self.modes)
        self.assertEqual(env, dict(check.environment(mode_dir)))
        binary = Path(argv[0])
        status, out, err = 0, b"", b""
        if binary == self.compiler:
            if argv[1:] == ("version",):
                version = "dev-0000-00" if self.fault == "version" else self.version
                self.children.append(f"{mode}-version")
                out = os.fsencode(binary) + f" version {version}-nightly:123abcd\n".encode()
            else:
                self.build_child(argv, mode)
        elif binary == self.alias_args["interpreter"].path:
            root = Path(argv[4]).parent
            self.assertEqual(argv[1:], ("-B", str(alias_capture.SCRIPT), "--root", str(root / "directed"), "--sim"))
            live = root != self.archive_root
            self.assertEqual(root, mode_dir / "aliases/current-view" if live else self.archive_root)
            self.children.append("alias-current" if live else "alias-held")
            out = (json.dumps(self.alias_report(root, live=live), indent=2, sort_keys=True) + "\n").encode()
        elif binary.name in ("desktopimage-tests", "desktop-image-replay-tests"):
            image = binary.name == "desktopimage-tests"
            self.children.append(f"{mode}-test-{'desktopimageTests' if image else 'replayTests'}")
            self.assertEqual(argv, (str(binary),))
            names = check.IMAGE_TESTS if image else schema.REPLAY_TESTS
            if self.fault == "native-roster":
                names = (*names[:-1], "other.test")
            lines = [f"Test #{i} {name} changed state to Successful." for i, name in enumerate(names)]
            out = ("\n".join([*lines, f"Finished {len(names)} tests in 1ms. All tests were successful."]) + "\n").encode()
        else:
            self.assertEqual(binary, mode_dir / "desktop-image-replay")
            status, out, err = self.replay_child(mode, argv)
        separate = (argv[1:] == ("version",) or binary == self.alias_args["interpreter"].path
                    or Path(argv[-1]).parent.name == "probes")
        self.assertEqual(stderr == subprocess.STDOUT, not separate)
        if stderr == subprocess.STDOUT:
            stdout.write(out + err)
        else:
            stdout.write(out)
            stderr.write(err)

        def wait(*, timeout):
            self.assertEqual(timeout, 30 if argv[1:] == ("version",) else 180)
            return status

        return SimpleNamespace(wait=wait, returncode=status)

    def build_child(self, argv, mode):
        compiler, action, package, optimize, *flags = argv
        out, export, graph = flags[-3:]
        binary = Path(out.removeprefix("-out:"))
        dependencies = Path(graph.removeprefix("-export-dependencies-file:"))
        target, expected_package, graph_name = {
            "desktop-image-replay": ("replay", HERE, "dependencies.json"),
            "desktopimage-tests": ("desktopimageTests", ROOT / "odin/desktopimage", "desktopimageTests-dependencies.json"),
            "desktop-image-replay-tests": ("replayTests", HERE, "replayTests-dependencies.json"),
        }[binary.name]
        self.children.append(f"{mode}-build-{target}")
        test_flags = [] if target == "replay" else [
            "-build-mode:test", "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
            dispatch.native_tests.STATE_LOG,
        ]
        mode_dir = self.run / mode
        self.assertEqual((compiler, action, package, optimize),
                         (str(self.compiler), "build", str(expected_package), f"-o:{mode}"))
        self.assertEqual(flags[:-3], ["-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access", *test_flags])
        self.assertEqual((out, export, graph), (f"-out:{mode_dir / binary.name}", "-export-dependencies:json",
                                               f"-export-dependencies-file:{mode_dir / graph_name}"))
        closure = self.review["builds"]["byMode"][mode][target]["dependencies"]
        graph_body = {key: list(paths) for key, paths in closure.items()}
        if self.fault == "dependencies":
            graph_body["load_files"].clear()
        dispatch._write(binary, f"inert {mode} {target}\n".encode())
        binary.chmod(0o700)
        dispatch._write(dependencies, canonical(graph_body))

    def replay_child(self, mode, argv):
        path = Path(argv[-1])
        expected = self.operands.get(path)
        head = json.dumps(str(path), ensure_ascii=False)
        if expected is not None:
            rows, sha = expected
            self.children.append((mode, path))
            self.assertEqual(argv[1:], (str(rows), str(path)))
            self.assertEqual(digest(path.read_bytes()), sha)
            return 0, f"Replayed 1 traces and {rows} rows\n".encode(), b""
        if path.parent.name == "probes":
            name = path.name.removesuffix(".itf.json")
            self.children.append(f"{mode}-probe-{name}")
            _, count, status, site, row, field = self.controls[name]
            self.assertEqual(argv[1], count)
            if row is not None:
                head += f" row {row}"
            if status == 2:
                return status, b"", f"{head}: {self.refusals.get(site, site)}\n".encode()
            if status == 1:
                return status, b"", f"{head}: divergence at {field}\nexpected 1\nactual   0\n".encode()
            return 0, b"Replayed 1 traces and 4 rows\n", b""

        self.assertEqual(path, self.mutations / mode / "fixture.itf.json")
        self.assertEqual(argv[1], "4")
        seen = self.children.count(f"{mode}-mutation")
        self.children.append(f"{mode}-mutation")
        clean = self.fixture
        anchor = b'"reply":"refused","requested":{"#bigint":"1"}'
        self.assertEqual(clean.count(anchor), 1)
        mutant = clean.replace(anchor, anchor.replace(b'"1"', b'"0"'), 1)
        self.assertEqual(path.read_bytes(), mutant if seen == 1 else clean)
        if seen == 1:
            detail = "" if self.fault == "mutant-log" else "expected 1\nactual   0\n"
            return 1, b"", f"{head} row 2: divergence at requested\n{detail}".encode()
        return 0, b"Replayed 1 traces and 4 rows\n", b""

    def produce(self):
        for label in FORMAL:
            self.owner.produce(label)

    def build_mode(self, mode):
        self.owner.preflight(mode)
        for label in BUILDS_AND_TESTS:
            self.owner.invoke(f"{mode}-{label}")

    def compare(self, mode):
        if mode == "none":
            return self.owner.capture_aliases(**self.alias_args)
        return self.owner.compare_mode(mode)

    def replay(self, mode):
        for generation in ("held", "image"):
            for lane, _ in LANES:
                for ordinal, _ in enumerate(getattr(self.inventory, lane)):
                    self.owner.invoke(f"{mode}-{generation}-{lane}-{ordinal}")

    def run_mode(self, mode):
        self.build_mode(mode)
        self.compare(mode)
        self.replay(mode)
        self.owner.probe_mode(mode)
        self.owner.mutate(f"{mode}-fixture")

    def record(self, descriptor):
        return json.loads(dispatch._intact(descriptor, private=True, data=True))

    def check_probe_links(self, mode, records):
        mode_dir = self.run / mode
        cases = probes.probes(self.fixture)
        self.assertEqual(len(records), 21)
        self.assertEqual([case.exit for case in cases].count(0), 1)
        self.assertEqual([case.exit for case in cases].count(1), 6)
        self.assertEqual([case.exit for case in cases].count(2), 14)
        for case, record in zip(cases, records, strict=True):
            label = f"{mode}-probe-{case.name}"
            folder = mode_dir / "logs" / label
            outcome = self.record(record["outcome"])
            self.assertEqual(record["outcome"]["path"], str(folder / "outcome.json"))
            self.assertEqual(outcome["command"]["label"], label)
            self.assertEqual((outcome["state"], outcome["complete"], outcome["exit"]), ("exited", True, case.exit))
            self.assertEqual(record["streams"], [outcome["stdout"], outcome["stderr"]])
            self.assertEqual([item["path"] for item in record["streams"]],
                             [str(folder / key) for key in ("stdout", "stderr")])
            fixture = mode_dir / "probes" / f"{case.name}.itf.json"
            self.assertEqual(record["fixture"], {"path": str(fixture), "sha256": digest(case.raw), "length": len(case.raw)})
            self.assertEqual(outcome["command"]["inputs"], [pin(fixture, case.raw)])
            self.assertEqual(outcome["command"]["argv"], [str(mode_dir / "desktop-image-replay"), case.count, str(fixture)])
            self.assertEqual(dispatch._intact(record["fixture"], private=True, data=True), case.raw)

    def check_mode_links(self, mode, journal, commands, mutation):
        mode_dir = self.run / mode
        version = journal[0]["record"]
        outcome = self.record(version["outcome"])
        self.assertEqual(outcome["command"]["argv"], [str(self.compiler), "version"])
        self.assertEqual((outcome["state"], outcome["complete"], outcome["exit"]), ("exited", True, 0))
        compiler_pin = self.review["builds"]["compiler"]
        self.assertEqual(version["inputs"], [{"operand": compiler_pin["path"], "pinned": True,
                                              "file": {**compiler_pin, "length": self.compiler.stat().st_size}}])
        self.assertEqual(version["streams"], [outcome["stdout"], outcome["stderr"]])
        self.assertEqual(version["outcome"]["path"], str(mode_dir / "version/outcome.json"))

        builds = [commands[f"{mode}-build-{target}"] for target in schema.BUILD_TARGETS]
        for target, build in zip(schema.BUILD_TARGETS, builds, strict=True):
            graph = self.record(build["outputs"][1])
            reviewed = self.review["builds"]["byMode"][mode][target]
            self.assertEqual(graph, {key: list(paths) for key, paths in reviewed["dependencies"].items()})
            linked = {entry["operand"]: entry["file"]["sha256"] for entry in build["inputs"][1:]}
            self.assertEqual(linked[reviewed["link"]["linker"]["path"]], reviewed["link"]["linker"]["sha256"])
            for closure in reviewed["dependencies"].values():
                self.assertEqual({path: linked[path] for path in closure}, closure)

        for target, count in (("desktopimageTests", 27), ("replayTests", 3)):
            native = commands[f"{mode}-test-{target}"]
            self.assertTrue(native["unfiltered"])
            self.assertEqual(len(native["tests"]), count)
            self.assertEqual(native["inputs"][0]["file"], commands[f"{mode}-build-{target}"]["outputs"][0])

        boundary = journal[6]["record"]
        if mode == "none":
            alias = self.record(boundary)
            for name in ("held", "current"):
                child = alias["runs"][name]
                self.assertEqual(child["exit"], 0)
                self.assertEqual(child["stderr"]["length"], 0)
                self.assertEqual(child["report"], child["stdout"])
            boundary = {key: alias["comparison"][key] for key in ("path", "length", "sha256")}
        comparison = self.record(boundary)
        self.assertIs(comparison["equal"], True)
        self.assertEqual(comparison["mode"], mode)
        self.assertEqual(len(comparison["files"]), 1107)
        self.assertEqual(sum(item["rows"] for item in comparison["files"]), 84620)
        for item in comparison["files"]:
            lane, name = item["lane"], item["file"]
            self.assertEqual(item["held"]["path"], str(mode_dir / "snapshots" / lane / name))
            self.assertEqual(item["current"]["path"], str(self.run / "current/products" / lane / name))
            self.assertNotEqual(item["held"]["sha256"], item["current"]["sha256"])

        replay = [commands[entry["record"]["label"]] for entry in journal[7:-5]]
        self.assertEqual(len(replay), 2214)
        for record in replay:
            self.assertEqual(record["inputs"][0]["file"], commands[f"{mode}-build-replay"]["outputs"][0])
            self.assertEqual(record["exit"], 0)
        for generation in (replay[:1107], replay[1107:]):
            self.assertEqual(sum(int(record["argv"][1]) for record in generation), 84620)

        self.check_probe_links(mode, journal[-5]["record"])
        self.assertEqual(journal[-1]["record"], mutation)
        phases = [commands[mutation[phase][0]] for phase in ("baseline", "mutant", "restored")]
        self.assertEqual([record["exit"] for record in phases], [0, 1, 0])
        self.assertTrue(all(record["argv"] == phases[0]["argv"] and record["environment"] == phases[0]["environment"]
                            and record["inputs"][0] == phases[0]["inputs"][0] for record in phases))
        clean, changed = mutation["source"], mutation["changed"]
        self.assertEqual([record["inputs"][-1]["file"] for record in phases], [clean, changed, clean])
        self.assertEqual(dispatch._intact(clean, private=True, data=True), self.fixture)
        self.assertEqual(changed["length"], clean["length"])
        self.assertNotEqual(changed["sha256"], clean["sha256"])

    def assert_complete(self, *, release):
        self.setup_owner(release=release, full=True)
        self.produce()
        for mode in self.modes:
            self.run_mode(mode)
        descriptor = self.owner.finish()
        manifest = dispatch.revalidate(descriptor, checkout=ROOT, owner="verify:desktop-image-replay", revision=REVISION)
        self.assertEqual(manifest["policy"]["modes"], list(self.modes))
        self.assertEqual(manifest["plan"]["producers"], list(FORMAL))
        self.assertEqual(len(manifest["commands"]), 2222 * len(self.modes))
        self.assertEqual(len(manifest["mutations"]), len(self.modes))
        commands = {record["label"]: record for record in manifest["commands"]}

        journal_dir = self.run / "current/journal"
        total = 10 + 2226 * len(self.modes)
        self.assertEqual({path.name for path in journal_dir.iterdir()}, {f"{i}.json" for i in range(total)})
        journal = [json.loads((journal_dir / f"{i}.json").read_bytes()) for i in range(total)]
        self.assertEqual([entry["ordinal"] for entry in journal], list(range(total)))
        self.assertEqual([entry["record"] for entry in journal[:10]], manifest["producers"])
        self.assertTrue(all(entry["phase"] == "producers" for entry in journal[:10]))
        expected_children = list(FORMAL)
        for index, mode in enumerate(self.modes):
            first = 10 + index * 2226
            section = journal[first:first + 2226]
            self.assertEqual([entry["phase"] for entry in section], [
                "version", *(["commands"] * 5), "aliases" if index == 0 else "comparison",
                *(["commands"] * 2214), "probes", *(["commands"] * 3), "mutations",
            ])
            expected_labels = [
                *(f"{mode}-{label}" for label in BUILDS_AND_TESTS),
                *(f"{mode}-{generation}-{lane}-{ordinal}"
                  for generation in ("held", "image")
                  for lane, _ in LANES for ordinal in range(len(getattr(self.inventory, lane)))),
                *(f"{mode}-fixture-{phase}" for phase in ("baseline", "mutant", "restored")),
            ]
            self.assertEqual([entry["record"]["label"] for entry in section if entry["phase"] == "commands"], expected_labels)
            self.assertEqual([entry["record"] for entry in section if entry["phase"] == "commands"],
                             [commands[label] for label in expected_labels])
            self.check_mode_links(mode, section, commands, manifest["mutations"][index])
            expected_children.extend((f"{mode}-version", *(f"{mode}-{label}" for label in BUILDS_AND_TESTS)))
            if index == 0:
                expected_children.extend(("alias-held", "alias-current"))
            expected_children.extend((mode, Path(commands[label]["argv"][-1])) for label in expected_labels[5:-3])
            expected_children.extend(f"{mode}-probe-{name}" for name in self.controls)
            expected_children.extend([f"{mode}-mutation"] * 3)
        self.assertEqual(self.children, expected_children)
        with self.assertRaisesRegex(Rejected, "closed dispatch"):
            self.owner.finish()
        self.assertEqual(self.record(descriptor), manifest)

    def test_full_default_owner_finishes(self):
        self.assert_complete(release=False)

    def test_full_release_owner_finishes_with_a_comparison_per_mode(self):
        self.assert_complete(release=True)

    def assert_latched(self, action, label):
        count = len(self.children)
        with self.assertRaisesRegex(Rejected, "unexpected ordered dispatch"):
            action(label)
        self.assertEqual(len(self.children), count)
        with self.assertRaisesRegex(Rejected, "incomplete ordered dispatch"):
            self.owner.finish()
        self.assertFalse((self.run / "current/completion.json").exists())

    def test_wrong_version_retains_streams_and_blocks_build(self):
        self.setup_owner()
        self.produce()
        self.fault = "version"
        with self.assertRaisesRegex(Rejected, "compiler version differs"):
            self.owner.preflight("none")
        folder = self.run / "none/version"
        outcome = json.loads((folder / "outcome.json").read_bytes())
        self.assertTrue(outcome["complete"])
        self.assertEqual(outcome["exit"], 0)
        self.assertIn(b"version dev-0000-00", check.stream(outcome, "stdout"))
        self.assertEqual(check.stream(outcome, "stderr"), b"")
        self.assert_latched(self.owner.invoke, "none-build-replay")

    def test_hardlinked_compiler_refuses_preflight_before_child(self):
        self.setup_owner()
        self.produce()
        (self.root / "odin-other").hardlink_to(self.compiler)
        with self.assertRaisesRegex(Rejected, "invalid evidence file"):
            self.owner.preflight("none")
        self.assertEqual(self.children, list(FORMAL))
        self.assert_latched(self.owner.preflight, "none")

    def test_changed_dependency_export_blocks_the_next_build(self):
        self.setup_owner()
        self.produce()
        self.owner.preflight("none")
        self.fault = "dependencies"
        with self.assertRaisesRegex(Rejected, "compiled dependency closure differs from review: load_files"):
            self.owner.invoke("none-build-replay")
        graph = self.run / "none/dependencies.json"
        self.assertEqual(json.loads(graph.read_bytes())["load_files"], [])
        self.assert_latched(self.owner.invoke, "none-build-desktopimageTests")

    def test_same_byte_replacement_of_built_binary_refuses_before_native_child(self):
        self.setup_owner()
        self.produce()
        self.owner.preflight("none")
        self.owner.invoke("none-build-replay")
        self.owner.invoke("none-build-desktopimageTests")
        path = self.run / "none/desktopimage-tests"
        replacement = path.with_suffix(".replacement")
        dispatch._write(replacement, path.read_bytes())
        replacement.chmod(0o700)
        replacement.replace(path)
        count = len(self.children)
        with self.assertRaisesRegex(Rejected, "built executable identity changed"):
            self.owner.invoke("none-test-desktopimageTests")
        self.assertEqual(len(self.children), count)
        self.assert_latched(self.owner.invoke, "none-test-desktopimageTests")

    def test_native_exit_zero_with_substituted_name_stops_dispatch(self):
        self.setup_owner()
        self.produce()
        self.owner.preflight("none")
        self.owner.invoke("none-build-replay")
        self.owner.invoke("none-build-desktopimageTests")
        self.fault = "native-roster"
        with self.assertRaisesRegex(Rejected, "did not run exactly"):
            self.owner.invoke("none-test-desktopimageTests")
        self.assert_latched(self.owner.invoke, "none-build-replayTests")

    def test_release_replay_before_its_comparison_latches(self):
        self.setup_owner(release=True)
        self.produce()
        self.run_mode("none")
        self.build_mode("speed")
        self.assert_latched(self.owner.invoke, "speed-held-directed-0")
        self.assert_latched(self.owner.compare_mode, "speed")

    def ready_for_probes(self):
        self.setup_owner()
        self.produce()
        self.build_mode("none")
        self.compare("none")
        self.replay("none")

    def test_missing_probe_record_blocks_mutation(self):
        self.ready_for_probes()

        def omit_final_record(fixture, checkout, binary, mode, directory, diagnostics, records):
            run_probes(fixture, checkout, binary, mode, directory, diagnostics, records)
            records.pop()

        run_probes = check.run_probes
        with patch.object(check, "run_probes", side_effect=omit_final_record):
            with self.assertRaisesRegex(Rejected, "incomplete auxiliary probe set"):
                self.owner.probe_mode("none")
        self.assertEqual(self.children[-1], "none-probe-first-of-two")
        self.assert_latched(self.owner.mutate, "none-fixture")

    def test_closure_refuses_changed_probe_preflight_build_and_journal_evidence(self):
        self.ready_for_probes()
        self.owner.probe_mode("none")
        self.owner.mutate("none-fixture")
        mode_dir = self.run / "none"
        journal = self.run / "current/journal"
        for path in (
            mode_dir / "probes/first-of-two.itf.json",
            *(mode_dir / "logs/none-probe-first-of-two" / name for name in ("outcome.json", "stdout", "stderr")),
            mode_dir / "version/stdout",
            mode_dir / "dependencies.json",
            journal / "0.json",
        ):
            with self.subTest(path=path):
                original = path.read_bytes()
                try:
                    path.write_bytes(original + b"changed")
                    with self.assertRaisesRegex(Rejected, "evidence changed"):
                        self.owner.finish()
                    self.assertFalse((self.run / "current/completion.json").exists())
                finally:
                    path.write_bytes(original)
        self.owner.finish()

    def test_failed_mutant_transcript_restores_private_fixture(self):
        self.ready_for_probes()
        self.owner.probe_mode("none")
        self.fault = "mutant-log"
        with self.assertRaisesRegex(Rejected, "wrong divergence output: refused-request"):
            self.owner.mutate("none-fixture")
        self.assertEqual((self.mutations / "none/fixture.itf.json").read_bytes(), self.fixture)
        self.assertEqual(self.children.count("none-mutation"), 2)
        self.assert_latched(self.owner.mutate, "none-fixture")
