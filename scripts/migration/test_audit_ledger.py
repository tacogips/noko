"""In-memory negative controls for the ledger comparison."""
from copy import deepcopy
from dataclasses import replace
import json
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import audit_ledger as audit


class AuditControls(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sources = audit.Sources()
        cls.ledgers = {
            name: audit.parse_rows(name, cls.sources.read(f"docs/migration/{name}.tsv"), schema)
            for name, schema in audit.SCHEMAS.items()
        }
        cls.tree = audit.RustTree()
        cls.capabilities = cls.ledgers["capabilities"]
        cls.differences = cls.ledgers["cli-differences"]
        cls.refs = audit.parse_rows("references", cls.sources.read("docs/migration/references.tsv"), audit.REFERENCES)
        cls.report = audit.reconcile()

    def edit(self, path, old, new):
        source = self.sources.read(path)
        self.assertIn(old, source)
        return audit.Sources({path: source.replace(old, new, 1)})

    def test_repeat_and_complete_report(self):
        self.assertEqual(self.report, audit.reconcile())
        audit.check_round_trip(json.loads(audit.encode(self.report)), self.ledgers)
        for name, records in self.report["ledgers"].items():
            self.assertTrue(all(row["status"] == "open" for row in records), name)
        self.assertEqual(len(self.report["ledgers"]["cli-differences"]), 58)

    def test_audit_reads_files_and_local_git_objects_only(self):
        open_file = Path.open
        run = audit.subprocess.run

        def readonly_open(path, mode="r", *args, **kwargs):
            self.assertIn(mode, ("r", "rb"), str(path))
            return open_file(path, mode, *args, **kwargs)

        def readonly_git(argv, **kwargs):
            self.assertEqual(argv[0], "git")
            self.assertIn(argv[5], ("cat-file", "ls-tree"))
            self.assertEqual(argv[4], "protocol.allow=never")
            self.assertEqual(kwargs["env"]["GIT_NO_LAZY_FETCH"], "1")
            self.assertEqual(kwargs["env"]["GIT_NO_REPLACE_OBJECTS"], "1")
            return run(argv, **kwargs)

        with patch.object(Path, "open", readonly_open), patch.object(audit.subprocess, "run", readonly_git):
            self.assertEqual(self.report, audit.reconcile())

    def test_grouped_argv_syntax_keeps_variants_separate(self):
        syntax = "noko memory (get | snapshot (capture | list) | snapshot-get) --store DIR"
        self.assertEqual(audit.command_prefixes(syntax),
                         ("noko memory get", "noko memory snapshot capture", "noko memory snapshot list", "noko memory snapshot-get"))
        self.assertEqual(audit.command_prefixes("noko --version | noko version [--output text|json]"),
                         ("noko --version", "noko version"))

    def test_tsv_width_header_and_exact_json_round_trip(self):
        key = ("cli:`[]` | カタログ <&>",)
        row = audit.Row(2, key, (*key, "turn"))
        report = {"ledgers": {"replacements": [audit.record(row, next_check="try\r\nagain")]}}
        audit.check_round_trip(json.loads(audit.encode(report)), {"replacements": {key: row}})
        for text in ("legacy_id\twrong\ncli:ask\tturn\n", "legacy_id\tgate\ncli:ask\tturn\textra\n"):
            with self.assertRaises(ValueError):
                audit.parse_rows("replacements", text, audit.SCHEMAS["replacements"])

    def test_lossy_join_and_omitted_rows(self):
        exact, parent = audit.cli_join(self.capabilities, self.differences)
        self.assertEqual((len(exact), len(parent), len(self.differences) - len(exact)), (46, 1, 12))
        for name, key in (("cli-differences", ("uncatalogued_live_leaves", "noko provider save")),
                          ("service", ("impl-plans/active/p6-server-http-graphql.md", 903)),
                          ("service", ("impl-plans/active/p6-plugin-host-catalog.md", 1162))):
            altered = deepcopy(self.report)
            records = altered["ledgers"][name]
            records.remove(next(row for row in records if tuple(row["key"]) == key))
            with self.assertRaisesRegex(ValueError, f"{name}: missing, extra or changed serialized keys"):
                audit.check_round_trip(altered, self.ledgers)

        for name, field in (("capabilities", "values"), ("service", "line")):
            altered = deepcopy(self.report)
            altered["ledgers"][name][0][field] = 999 if field == "line" else ["changed value"]
            with self.assertRaisesRegex(ValueError, f"{name}: missing, extra or changed serialized keys"):
                audit.check_round_trip(altered, self.ledgers)

    def test_equal_count_substitution(self):
        rows = dict(self.capabilities)
        original = rows.pop(("cli:ask",))
        rows[("cli:ask unknown",)] = replace(original, key=("cli:ask unknown",))
        self.assertEqual(len(rows), len(self.capabilities))
        with self.assertRaisesRegex(ValueError, "cli:ask unknown"):
            audit.pinned_capabilities(self.tree, rows)

    def test_wrong_pinned_target_or_test_preserves_counts(self):
        rows = self.capabilities
        for field, key in (("rust_targets", ["src/commands/never.rs"]),
                           ("test_evidence", ["noko::integration cli_workflow_versions::wrong_test"])):
            with self.subTest(field=field):
                tree = audit.RustTree()
                path = audit.AUDIT + "traceability/cli.toml"
                tree.load([path])
                original = tree.sources[path]
                start = original.index('id = "cli:workflow versions"')
                changed = re.sub(rf'(?m)^{field} = .*$', f"{field} = {json.dumps(key)}", original[start:], count=1)
                tree.sources[path] = original[:start] + changed
                # Target text feeds routing; some wrong targets change route
                # projection too. The raw citations must differ regardless.
                try:
                    items, _ = audit.pinned_capabilities(tree, rows)
                except ValueError as error:
                    self.assertIn("cli:workflow versions", str(error))
                else:
                    _, item = items["cli:workflow versions"]
                    self.assertEqual(len(item[field]), 1)
                    with self.assertRaises(ValueError) as error:
                        audit.pinned_scenarios(items)
                    self.assertEqual(str(error.exception), "target.changed: pinned target relation" if field == "rust_targets"
                                     else "scenario.binding: pinned occurrence relation")

    def test_missing_pin(self):
        with patch.object(audit, "git", return_value=b"tag\n"), self.assertRaisesRegex(ValueError, "missing commit"):
            audit.RustTree()
        absent = subprocess.CalledProcessError(128, ["git", "cat-file"])
        with patch.object(audit, "git", side_effect=absent), self.assertRaises(ValueError) as error:
            audit.RustTree()
        self.assertEqual(str(error.exception), f"pin.missing: {audit.PIN}")

    def test_duplicate_include_and_equal_count_wrong_cli_spelling(self):
        tree = audit.RustTree()
        path = audit.AUDIT + "traceability.toml"
        manifest = tree.toml(path)
        first = manifest["include"][0]
        old = json.dumps(first)
        tree.sources[path] = tree.sources[path].replace(old, old + ", " + old, 1)
        with self.assertRaises(ValueError) as error:
            audit.pinned_capabilities(tree, self.capabilities)
        self.assertEqual(str(error.exception), "include.duplicate: testdata/audit/traceability.toml")

        path = "docs/migration/cli-differences.tsv"
        faulty = self.edit(path, "noko provider save", "noko provider synth")
        with self.assertRaises(ValueError) as error:
            audit.reconcile(faulty)
        self.assertEqual(str(error.exception),
                         "key.changed: cli-differences ('uncatalogued_live_leaves', 'noko provider save')")

    def test_changed_p6_text(self):
        tree = audit.RustTree()
        path = "impl-plans/active/p6-server-http-graphql.md"
        tree.load([path])
        tree.sources[path] += "\n"
        with self.assertRaisesRegex(ValueError, "P6 plan hash mismatch"):
            audit.require_p6(tree, [path], self.refs)

    def test_duplicate_swapped_and_changed_assignments(self):
        path = "docs/migration/deferred.tsv"
        source = self.sources.read(path)
        with self.assertRaisesRegex(ValueError, "duplicate"):
            audit.parse_rows("deferred", source + "shell\tsubsystem:RielaApp\n", audit.SCHEMAS["deferred"])
        ledgers = {**self.ledgers, "deferred": dict(self.ledgers["deferred"]),
                   "replacements": dict(self.ledgers["replacements"])}
        app = ledgers["deferred"].pop(("subsystem:RielaApp",))
        ask = ledgers["replacements"].pop(("cli:ask",))
        ledgers["deferred"][ask.key] = replace(ask, values=("shell", ask.key[0]))
        ledgers["replacements"][app.key] = replace(app, values=(app.key[0], "turn"))
        with self.assertRaisesRegex(ValueError, "wrong exclusion owner"):
            audit.plans(self.sources, ledgers, self.tree, self.refs)
        changed = self.edit(path, "shell\tsubsystem:RielaApp", "bundle\tsubsystem:RielaApp")
        with self.assertRaisesRegex(ValueError, r"^owner.binding: deferred \('subsystem:RielaApp',\)$"):
            audit.reconcile(changed)
        plan = "docs/migration/deferred.md"
        missing = self.edit(plan, "| shell |", "| deleted |")
        with self.assertRaisesRegex(ValueError, r"^owner.binding: docs/migration/deferred.md$"):
            audit.reconcile(missing)

    def test_reverse_scenario_and_false_pass(self):
        expected = self.report
        audit.validate_results(expected)
        changed = deepcopy(expected)
        scenarios = changed["reverse"]["scenarios"]
        key = "noko::integration cli_session_loop::session_paths_match_catalog"
        self.assertEqual(len(scenarios[key]), 23)
        lost = tuple(scenarios[key].pop())
        with self.assertRaises(ValueError) as error:
            audit.validate_results(changed)
        self.assertEqual(str(error.exception), f"reverse.missing: {lost!r}")
        changed = deepcopy(expected)
        row = changed["ledgers"]["capabilities"][0]
        row["status"] = "passed"
        with self.assertRaises(ValueError) as error:
            audit.validate_results(changed)
        self.assertEqual(str(error.exception), f"result.unwitnessed: capabilities {row['key']!r}")
        changed = deepcopy(expected)
        dropped = changed["obligations"].pop()
        with self.assertRaises(ValueError) as error:
            audit.validate_results(changed)
        self.assertEqual(str(error.exception),
                         f"reverse.missing: obligation {(dropped['ledger'], dropped['gate'])!r}")
        changed = deepcopy(expected)
        changed["parity"].pop("clients")
        with self.assertRaises(ValueError) as error:
            audit.validate_results(changed)
        self.assertEqual(str(error.exception), "report.coverage: parity partitions")
        changed = deepcopy(expected)
        cursor = next(row for row in changed["ledgers"]["cli-differences"] if row["key"][1] == audit.CURSOR)
        cursor["link"]["relation"] = "exact"
        with self.assertRaises(ValueError) as error:
            audit.validate_results(changed)
        self.assertEqual(str(error.exception), f"difference.join: {tuple(cursor['key'])!r}")
        audit.validate_results(expected)

    def test_wrong_module_keeps_candidate_but_cannot_bind_same_name(self):
        reference = "noko::integration cli_workflow_versions::workflow_versions_paging_and_usage"
        altered = reference.replace("cli_workflow_versions::", "cli_workflow_renamed::")
        definitions = self.tree.index_tests()
        clean = audit.rust_scenario(self.tree, definitions, reference)
        self.assertEqual(clean["path"], "tests/integration/cli_workflow_versions.rs")
        self.assertEqual(clean["first"], 7)
        self.assertTrue(clean["direct_assertions"])
        candidate = audit.rust_scenario(self.tree, definitions, altered)
        self.assertNotIn("path", candidate)
        self.assertEqual(candidate["candidates"], ["tests/integration/cli_workflow_versions.rs:7"])
        self.assertEqual(clean, audit.rust_scenario(self.tree, definitions, reference))

    def test_literal_scan_loses_named_and_projected_operations(self):
        source = self.sources.read(audit.OPERATOR)
        self.assertLess(len(re.findall(r"(?m)^\s*\.[A-Za-z_]+ = \{", source)), 149)
        ordered, count = audit.registry(self.sources)
        self.assertEqual((len(ordered), count), (151, 149))
        self.assertIn("noko.document.convert", {entry.identifier for entry in ordered})
        self.assertIn("noko.work.tree", {entry.identifier for entry in ordered})

    def test_registry_removal_and_duplicate_id(self):
        source = self.edit(audit.OPERATOR, "op <= .Document_Convert", "op <= .Document_Detect")
        with self.assertRaisesRegex(ValueError, "projection"):
            audit.registry(source)
        source = self.edit(audit.OPERATOR, 'id = "noko.workflow.inspect"', 'id = "noko.cli.version"')
        with self.assertRaisesRegex(ValueError, "duplicate operator ID"):
            audit.registry(source)

    def test_direct_cursor_evidence_does_not_use_catalog_or_serve(self):
        source = self.edit(audit.MAIN, "os.exit(lifecycle_main(args[2:]))", "// os.exit(lifecycle_main(args[2:]))")
        self.assertIn("workflow", audit.registry(source)[0][1].syntax)
        with self.assertRaisesRegex(ValueError, "missing or ambiguous main route lifecycle_main"):
            audit.special_cli(source, audit.dispatch(source), {})

    def test_gql_alias_and_dispatch_order(self):
        path = audit.MAIN
        without_alias = self.edit(path, ' || args[1] == "gql"', "")
        with self.assertRaisesRegex(ValueError, "graphql_session_report_main"):
            audit.special_cli(without_alias, audit.dispatch(without_alias), {})
        original = self.sources.read(path)
        start = original.index('if len(args) >= 3 && (args[1] == "graphql"')
        mid = original.index('if len(args) >= 2 && (args[1] == "graphql"', start)
        end = original.index("// The default run store", mid)
        altered = audit.Sources({path: original[:start] + original[mid:end] + original[start:mid] + original[end:]})
        with self.assertRaisesRegex(ValueError, "dispatch priority"):
            audit.special_cli(altered, audit.dispatch(altered), {})

    def test_provider_save_cannot_assume_equivalent_spelling(self):
        routes = audit.dispatch(self.sources)
        with self.assertRaisesRegex(ValueError, "provider save now has discovery"):
            audit.special_cli(self.sources, routes, {audit.PROVIDER_SAVE: ["forced match"]})
        path = "odin/cmd/noko/providers_cli_darwin.odin"
        source = self.edit(path, 'case "add": a.verb = .Add', 'case "save", "add": a.verb = .Add')
        with self.assertRaisesRegex(ValueError, "stale witness"):
            audit.special_cli(source, routes, {})

    def test_refusal_cannot_substitute_for_success(self):
        path = "tests/session_activity/check.py"
        source = self.edit(path, 'check(code == 0 and err == "" and out.endswith',
                           'check(code == 2 and err == "" and out.endswith')
        with self.assertRaisesRegex(ValueError, "stale witness.*typed health"):
            audit.special_cli(source, audit.dispatch(source), {})

    def test_missing_stale_and_omitted_report(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "report.md"
            with self.assertRaisesRegex(ValueError, "report is missing"):
                audit.compare_report(self.report, path)
            document = audit.REPORT.read_text(encoding="utf-8")
            path.write_text(document, encoding="utf-8")
            audit.compare_report(self.report, path)
            path.write_text(re.sub(r"(?m)^\| service \| .*\n", "", document), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "report differs.*service"):
                audit.compare_report(self.report, path)
            path.write_text(document.replace("Exercise queue custody", "Exercise"), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "report differs.*findings"):
                audit.compare_report(self.report, path)

    def test_review_catches_unresolved_and_reverse_record_mutations(self):
        for group in ("capabilities", "operator", "dispatch"):
            with self.subTest(group=group):
                altered = deepcopy(self.report)
                if group == "capabilities":
                    records = altered["ledgers"][group]
                    record = next(row for row in records if row["key"] == ["subsystem:RielaApp"])
                    record["current"]["missing"].remove("installed input")
                else:
                    records = altered[group]
                    records[-1]["prefixes"].append({"spelling": "noko invented"})
                with self.assertRaisesRegex(ValueError, "report differs.*" + group):
                    audit.compare_report(altered)
        altered = deepcopy(self.report)
        entry = next(row for row in altered["ledgers"]["cli-differences"] if row["key"][1] == audit.CURSOR)
        entry["link"]["relation"] = "exact"
        with self.assertRaisesRegex(ValueError, "report differs.*cli-differences"):
            audit.compare_report(altered)
        entry["link"]["relation"] = "parent only"
        provider = next(row for row in altered["ledgers"]["cli-differences"] if row["key"][1] == audit.PROVIDER_SAVE)
        provider["current"]["positive"] = ["tests/graphql_public_config/cli.py:117"]
        with self.assertRaisesRegex(ValueError, "report differs.*cli-differences"):
            audit.compare_report(altered)


if __name__ == "__main__":
    unittest.main()
