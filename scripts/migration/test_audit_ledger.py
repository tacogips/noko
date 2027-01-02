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
        literal_count = len(re.findall(r"(?m)^\s*\.[A-Za-z_]+ = \{", source))
        self.assertLess(literal_count, 149)
        self.assertEqual(literal_count, 140)
        ordered, count = audit.registry(self.sources)
        self.assertEqual((len(ordered), count), (181, 157))
        self.assertIn("noko.document.convert", {entry.identifier for entry in ordered})
        self.assertIn("noko.work.tree", {entry.identifier for entry in ordered})
        self.assertEqual([entry.symbol for entry in ordered[67:71]],
                         ["Search", "Document_Detect", "Document_Convert", "Serve_Runtime"])
        old = self.report["operator"][:151]
        self.assertEqual((len(old), sum(row["group"] != "Document" for row in old)), (151, 149))
        prefix = [[row[key] for key in ("ordinal", "enum", "id", "group", "syntax", "prefixes")] for row in old]
        self.assertEqual(audit.digest(audit.encode(prefix)),
                         "152ba401820ff438bf4fd1b2ef3062af7ec1c99b303310ea1694c5c3eaa293d9")
        self.assertEqual([(entry.symbol, entry.identifier, entry.group) for entry in ordered[151:159]], [
            ("Service_Key_List", "noko.service.key.list", "Managed"),
            ("Serve_Client_Enroll", "noko.serve.client.enroll", "Managed"),
            ("Serve_Client_Save", "noko.serve.client.save", "Managed"),
            ("Serve_Client_List", "noko.serve.client.list", "Managed"),
            ("Serve_Client_Show", "noko.serve.client.show", "Managed"),
            ("Serve_Client_Use", "noko.serve.client.use", "Managed"),
            ("Serve_Client_Remove", "noko.serve.client.remove", "Managed"),
            ("Serve_Client_Status", "noko.serve.client.status", "Managed"),
        ])
        join = self.sources.read("odin/cmd/noko/production_registry_join_test.odin")
        first = int(re.search(r"(?m)^JOIN_FIRST :: (\d+)$", join)[1])
        join_body = re.search(r"(?ms)^JOIN_ROWS := \[\?\]Join_Row \{\n(.*?)^\}", join)[1]
        rows = re.findall(r'\{"([^"]+)", \.(\w+)\}', join_body)
        self.assertEqual((first, len(rows)), (119, 40))
        self.assertEqual(rows, [(entry.identifier, entry.group) for entry in ordered[119:159]])

    def edited_sources(self, edits):
        overrides = {}
        for path, old, new in edits:
            source = overrides.get(path, self.sources.read(path))
            self.assertEqual(source.count(old), 1, old)
            self.assertNotEqual(old, new)
            overrides[path] = source.replace(old, new, 1)
        return audit.Sources(overrides)

    def test_registry_population_and_join_are_fixed(self):
        audit.registry(self.sources)
        path = audit.OPERATOR
        join = "odin/cmd/noko/production_registry_join_test.odin"
        text = self.sources.read(path)
        start = text.index("\t.Serve_Client_Status = {")
        row = text[start:text.index("\n\t},\n", start) + len("\n\t},\n")]
        status_join = '\t{"noko.serve.client.status", .Managed},\n'
        cases = (
            ("omit table row", [(path, row, "")], "registry.population"),
            ("omit operation", [(path, row, ""), (path, "\tServe_Client_Status,\n", ""),
                                (join, status_join, "")], "registry.population"),
            ("insert operation", [(path, "\tServe_Client_Status,\n", "\tServe_Client_Status,\n\tExtra_Status,\n"),
                                  (path, row, row + row.replace("Serve_Client_Status", "Extra_Status")
                                   .replace('id = "noko.serve.client.status"', 'id = "noko.extra.status"'))],
             "registry.population"),
            ("truncate join", [(join, status_join, "")], "registry join test requires JOIN_FIRST 119 and 40 rows"),
            ("advance join", [(join, "JOIN_FIRST :: 119", "JOIN_FIRST :: 120"),
                              (join, '{"noko.storage.put", .Storage}, ', "")],
             "registry join test requires JOIN_FIRST 119 and 40 rows"),
            ("swap historical ordinals", [(path, "\tWorkflow_Inspect,\n\tWorkflow_Validate,",
                                           "\tWorkflow_Validate,\n\tWorkflow_Inspect,")], "registry.prefix"),
            ("swap client ordinals and join", [
                (path, "\tServe_Client_List,\n\tServe_Client_Show,", "\tServe_Client_Show,\n\tServe_Client_List,"),
                (join, '\t{"noko.serve.client.list", .Managed},\n\t{"noko.serve.client.show", .Managed},',
                 '\t{"noko.serve.client.show", .Managed},\n\t{"noko.serve.client.list", .Managed},')],
             "registry.suffix: expected Serve_Client_List at ordinal 154"),
            ("rename keyed operation", [(path, row, row.replace("Serve_Client_Status", "Extra_Status")),
                                       (path, "\tServe_Client_Status,\n", "\tExtra_Status,\n")],
             "registry.suffix: expected Serve_Client_Status at ordinal 158"),
        )
        for name, edits, failure in cases:
            with self.subTest(name=name):
                source = self.edited_sources(edits)
                with self.assertRaisesRegex(ValueError, failure):
                    audit.registry(source)

    def test_projection_and_suffix_descriptor_mutations(self):
        audit.registry(self.sources)
        path = audit.OPERATOR
        connector = self.sources.read(audit.CATALOG)
        start = connector.index("{", connector.index("TABLE := [?]Descriptor")) + 1
        end = connector.index("\n}", start)
        table = connector[start:end]
        detect, convert = table.split("\n\t},\n", 1)
        cases = (
            (audit.CATALOG, table, convert.removesuffix("\n\t},") + "\n\t},\n" + detect + "\n\t},",
             "connector projection changed ordinal for Document_Detect"),
            (path, "e, ok = project(op, index - int(Operation.Document_Detect))",
             "e, ok = project(op, index - int(Operation.Document_Detect) + 1)", "registry.projection"),
            (path, "d.scopes != {.Read_Private_Directory}", "d.scopes != {.Read_Private_Directory} && false",
             "registry.projection: project_descriptor"),
            (path, 'effect = {.Reads_Store, .Writes_Store}, effect_in = "reads all grants',
             'effect = {.Reads_Store}, effect_in = "reads all grants', "registry.suffix: Service_Key_List"),
            (path, 'effect = {.Reads_Profile, .Network}, effect_in = "reads P',
             'effect = {.Reads_Profile}, effect_in = "reads P', "registry.suffix: Serve_Client_Status"),
            (path, 'grant = .None, condition = "private P",',
             'grant = .Profile_Write, condition = "private P",', "registry.suffix: Serve_Client_List"),
            (path, 'syntax = "noko serve client show --profile-dir P NAME"',
             'syntax = "noko serve client show --profile-dir P REF"', "registry.suffix: Serve_Client_Show"),
        )
        for file, old, new, failure in cases:
            with self.subTest(failure=failure):
                source = self.edited_sources([(file, old, new)])
                with self.assertRaisesRegex(ValueError, failure):
                    audit.registry(source)

    def test_typed_connector_projection_has_its_own_authority_and_ordinals(self):
        rows = self.report["operator"][159:]
        self.assertEqual(len(rows), 22)
        for i, (suffix, _, _) in enumerate(audit.GOOGLE_SUFFIX):
            row = rows[i]
            self.assertEqual((row["ordinal"], row["enum"], row["group"]), (159 + i, "Connector", "Connector"))
            self.assertEqual(row["id"], "noko.connector.google-service." + suffix)
            self.assertEqual([item["spelling"] for item in row["prefixes"]], ["noko connector google-service " + suffix])
            self.assertIn(f"--account NAME --grant {suffix}", row["syntax"])
        join = "odin/cmd/noko/production_registry_join_test.odin"
        for path, old, new in (
            (audit.GOOGLE_SPEC, '"billing.get", .Admin', '"billing.get", .Reader'),
            (audit.GOOGLE_SPEC, '"services.enable", .Writer', '"services.get", .Writer'),
            (audit.GOOGLE_DISPLAY, 'services.enable --account NAME', 'services.list --account NAME'),
            (audit.GOOGLE_DISPLAY, 'grant_text = d.grant', 'grant_text = d.help'),
            (audit.CONNECTOR_ROUTES, 'return google_service_at(index)', 'return google_service_at(index + 1)'),
            (join, '{"projects.restore", .Write}', '{"projects.restore", .Read}'),
        ):
            with self.subTest(old=old):
                source = self.edit(path, old, new)
                with self.assertRaisesRegex(ValueError, "registry.connector"):
                    audit.registry(source)

    def test_registry_removal_and_duplicate_id(self):
        source = self.edit(audit.OPERATOR, "op <= .Document_Convert", "op <= .Document_Detect")
        with self.assertRaisesRegex(ValueError, "projection"):
            audit.registry(source)
        source = self.edit(audit.OPERATOR, 'id = "noko.workflow.inspect"', 'id = "noko.cli.version"')
        with self.assertRaisesRegex(ValueError, "duplicate operator ID"):
            audit.registry(source)

    def test_appended_dispatch_rejects_misrouting(self):
        audit.check_appended_dispatch(self.sources, audit.dispatch(self.sources))
        client = "odin/webcli/client_darwin.odin"
        cases = [
            (audit.MAIN, "os.exit(service_child_owner(args[2:]))",
             "os.exit(service_child_owner(args[3:]))", "service child supervisor"),
            (audit.MAIN, "os.exit(storage_s3_serve_main(args[4:]))",
             "os.exit(storage_s3_main(args[4:]))", "noko storage s3 serve"),
            (audit.MAIN, "os.exit(storage_s3_main(args[3:]))",
             "os.exit(storage_s3_main(args[4:]))", "noko storage s3 selection"),
            (audit.MAIN, "os.exit(service_main(args[2:]))", "os.exit(service_main(args[1:]))", "service root"),
            (audit.MAIN, "os.exit(webcli.process_main(args[2:]))", "os.exit(service_main(args[2:]))", "serve root"),
            (audit.MAIN, 'if len(args) >= 2 && args[1] == "worker" {',
             'if len(args) >= 3 && args[1] == "worker" {', "worker root"),
            ("odin/cmd/noko/service_key_darwin.odin", "return key_list(cmd.keys, opts)",
             'return service_key_main({"inspect", "--keys", cmd.keys}) // return key_list(cmd.keys, opts)',
             "service_key_main"),
            ("odin/serviceclient/client_darwin.odin", "return read_status(request, &result, publish = publish_status)",
             "return enroll(request)", "execute"),
            ("odin/serviceclient/client_darwin.odin", "result.facts = confirmed",
             "result.facts = candidate", "read_status"),
            ("odin/serviceclient/client_darwin.odin", "number(&b, entry.generation)",
             "number(&b, result.revision)", "publish_status"),
            ("odin/serviceclient/client_darwin.odin", "p.view.selected = r.name",
             "p.view.selected = entry.direct.instance", "manage"),
            ("odin/workerhost/lease_cli_darwin.odin", 'return lease_command("classify", tail)',
             "return local_classify_command(tail)", "classify_command"),
        ]
        for verb, wrong in (("Enroll", "Save"), ("Save", "List"), ("List", "Show"), ("Show", "Use"),
                            ("Use", "Remove"), ("Remove", "Status"), ("Status", "Enroll")):
            case = f'case "{verb.lower()}": verb = .{verb}'
            cases.append((client, case, f'{case.removesuffix(verb)}{wrong} // {case}', "client_main"))
        for path, old, new, name in cases:
            with self.subTest(path=path, changed=old):
                source = self.edited_sources([(path, old, new)])
                with self.assertRaisesRegex(ValueError, f"registry.dispatch: {name}"):
                    audit.check_appended_dispatch(source, audit.dispatch(source))

    def assert_integrated_routes(self, routes):
        package = 'if len ( args ) >= 3 && args [ 1 ] == "package"'
        workflow_package = 'if len ( args ) >= 4 && args [ 1 ] == "workflow" && args [ 2 ] == "package"'
        package_claim = package + " && pkgcli . claims ( args [ 2 ] )"
        workflow_package_claim = workflow_package + " && pkgcli . claims ( args [ 3 ] )"
        validate = 'if len ( args ) >= 3 && args [ 1 ] == "workflow" && args [ 2 ] == "validate"'
        public_workflow = (
            'if len ( args ) >= 3 && args [ 1 ] == "workflow" && ( args [ 2 ] == "status" || '
            'args [ 2 ] == "cancel" || args [ 2 ] == "resume" || args [ 2 ] == "continue" || '
            'args [ 2 ] == "reconcile" )'
        )
        expected = (
            (3, "274–275 #1f7e123e294f5972", (
                'when ODIN_OS == . Darwin',
                'if len ( args ) >= 2 && args [ 1 ] == "__desktop-job"',
            ), "desktop_job_main ( args [ 2 : ] )"),
            (53, "467–469 #5c5474c511ae61d0", (
                'if len ( args ) >= 2 && args [ 1 ] == "tui"',
                'if args [ 2 ] == "--inspect"',
            ), "inspect_main ( args [ 3 : ] )"),
            (64, "501–509 #d08f3a2e52c5d897", (
                'if len ( args ) >= 2 && ( args [ 1 ] == "specialist" || args [ 1 ] == "drone" )',
                'if len ( args ) >= 3 && args [ 1 ] == "specialist"',
                'if args [ 2 ] == "tracker"',
            ), "specialist_tracker_main ( args [ 3 : ] )"),
            (142, "746–750 #c2ac1f8dbce87088", (
                'if len ( args ) >= 2 && args [ 1 ] == "ai"',
                'if route := subscriptionargs . route ( tail ) ; route != . Other',
            ), "subscription_main ( route , tail )"),
            (4, "274–276 #36e54bf1285df32c", ('when ODIN_OS == . Darwin',
             'if len ( args ) >= 2 && args [ 1 ] == SERVICE_CHILD_SUPERVISOR'),
             "service_child_owner ( args [ 2 : ] )"),
            (10, "292–294 #fdfbbcf436cf81a7", ('when ODIN_OS == . Darwin',
             'if len ( args ) >= 2 && args [ 1 ] == "connector"',
             'if code , handled := connector_family_help ( args [ 2 : ] ) ; handled'), "code"),
            (24, "362–364 #96e6ae99c07fa4a5", (package + " && package_store_claims ( args [ 2 ] )",),
             "package_store_main ( args [ 2 : ] )"),
            (25, "366–368 #7f6cc87211ba33ca", (workflow_package + " && package_store_claims ( args [ 3 ] )",),
             "package_store_main ( args [ 3 : ] )"),
            (26, "372–374 #5f3e46446f1f3e59", (package_claim, "if registry_grant_present ( args [ 2 : ] )"),
             "package_query_main ( args [ 2 : ] )"),
            (27, "372–375 #fd7386cdfe237e5b", (package_claim,), "pkgcli . process_main ( args [ 2 : ] )"),
            (28, "377–379 #d1e2b32d413d1f7b", (workflow_package_claim, "if registry_grant_present ( args [ 3 : ] )"),
             "package_query_main ( args [ 3 : ] )"),
            (29, "377–380 #c4da828fc4a6c5ff", (workflow_package_claim,), "pkgcli . process_main ( args [ 3 : ] )"),
            (32, "391–392 #0e063a2ab9ea4d1b", ('if len ( args ) >= 2 && args [ 1 ] == "research"',),
             "researchcli . process_main ( args [ 2 : ] , research_model , research_read_run )"),
            (37, "414–415 #623c4c4e70b7f5cf", ('if len ( args ) >= 2 && args [ 1 ] == "serve"',),
             "webcli . process_main ( args [ 2 : ] )"),
            (51, "464–465 #a1faebcec568e2ca", ('if len ( args ) >= 2 && args [ 1 ] == "worker"',),
             "workerhost . process_main ( args [ 2 : ] )"),
            (96, "571–573 #18194e4c336f7e65", (
                'if len ( args ) >= 4 && args [ 1 ] == "workflow" && ( args [ 2 ] == "run" || '
                'args [ 2 ] == "resume" ) && args [ 3 ] == "--store" && runhost . media_selected ( args [ 4 : ] )',),
             "run_retention_exit ( media_process_main ( args [ 2 ] , args [ 3 : ] , & completed ) , & completed )"),
            (97, "579–581 #4c738e9ea35abaae", (public_workflow,),
             "run_retention_exit ( public_workflow_process_main ( args [ 2 ] , args [ 3 : ] , & completed ) , & completed )"),
            (106, "616–617 #3c6bfc7e66898488", (validate, "if description . claims_validation ( args [ 3 : ] )"),
             "effective_validation_main ( args [ 2 : ] )"),
            (107, "616–618 #7e92c19008c94cdc", (validate,), "phcli . validate_main ( args [ 3 : ] )"),
            (127, "702–703 #fc7e0675d05df142",
             ('if len ( args ) >= 4 && args [ 1 ] == "storage" && args [ 2 ] == "s3" && args [ 3 ] == "serve"',),
             "storage_s3_serve_main ( args [ 4 : ] )"),
            (128, "705–706 #eba7b39164626263",
             ('if len ( args ) >= 3 && args [ 1 ] == "storage" && args [ 2 ] == "s3"',),
             "storage_s3_main ( args [ 3 : ] )"),
            (136, "726–727 #35163505fc0900d4", ('if len ( args ) >= 2 && args [ 1 ] == "web"',),
             "web_main ( args [ 2 : ] )"),
            (139, "735–737 #2c45b290afe0b52b", ('if len ( args ) >= 2 && args [ 1 ] == "connector"',
             'when ODIN_OS == . Darwin', 'if code , handled := connector_family_run ( args [ 2 : ] ) ; handled'), "code"),
            (140, "735–739 #b5e440356a60c10d", ('if len ( args ) >= 2 && args [ 1 ] == "connector"',),
             "connectorhost . process_main ( args [ 2 : ] )"),
            (141, "742–743 #d804db35f2c6a7da", ('if len ( args ) >= 2 && args [ 1 ] == "service"',),
             "service_main ( args [ 2 : ] )"),
        )
        self.assertEqual(len(routes), 152)
        for order, span, predicates, expression in expected:
            route = routes[order - 1]
            # Check the parsed route before the digest so controls identify the changed behavior.
            self.assertEqual(route.predicates, predicates, f"dispatch predicate at exit {order}")
            self.assertEqual(route.exit, expression, f"dispatch expression at exit {order}")
            self.assertEqual(route.ref, f"{audit.MAIN}:{span}", f"dispatch span at exit {order}")
        for root, order in (("serve", 37), ("worker", 51), ("service", 141)):
            self.assertEqual([i for i, route in enumerate(routes, 1) if f"noko {root}" in route.paths], [order])
        self.assertEqual((routes[-1].line, routes[-1].predicates, routes[-1].exit),
                         (789, (), "aicli . process_main ( args )"))

    def test_integrated_dispatch_and_reverse_links(self):
        self.assert_integrated_routes(audit.dispatch(self.sources))
        reverse = {row["command"]: row for row in self.report["reverse"]["commands"]}
        for command, orders in (
            ("noko package", [24, 26, 27]),
            ("noko workflow package", [25, 28, 29]),
            ("noko workflow validate", [106, 107]),
        ):
            self.assertEqual(reverse[command]["dispatch"], orders, command)
            self.assertEqual(reverse[command]["status"], "open", command)

    def test_integrated_dispatch_rejects_misrouting(self):
        self.assert_integrated_routes(audit.dispatch(self.sources))
        for old, new, diagnostic in (
            ("desktop_job_main(args[2:])", "desktop_job_main(args[3:])", "dispatch expression at exit 3"),
            ("inspect_main(args[3:])", "inspect_main(args[2:])", "dispatch expression at exit 53"),
            ("specialist_tracker_main(args[3:])", "specialist_tracker_main(args[2:])", "dispatch expression at exit 64"),
            ("subscription_main(route, tail)", "subscription_main(route, args[2:])", "dispatch expression at exit 142"),
            ("connector_family_help(args[2:])", "connector_family_run(args[2:])", "dispatch predicate at exit 10"),
            ("media_process_main(args[2], args[3:], &completed)", "media_process_main(args[2], args[4:], &completed)",
             "dispatch expression at exit 96"),
            ("connector_family_run(args[2:])", "connector_family_help(args[2:])", "dispatch predicate at exit 139"),
            ("package_query_main(args[2:])", "package_query_main(args[3:])", "dispatch expression at exit 26"),
            ("if description.claims_validation(args[3:])", "if true", "dispatch predicate at exit 106"),
            ("public_workflow_process_main(args[2], args[3:], &completed)",
             "rh.process_main(args[2], args[3:], state_route_link())", "dispatch expression at exit 97"),
        ):
            with self.subTest(changed=old):
                source = self.edited_sources([(audit.MAIN, old, new)])
                with self.assertRaisesRegex(AssertionError, diagnostic):
                    self.assert_integrated_routes(audit.dispatch(source))

    def test_validate_selector_candidates_do_not_attest_a_route(self):
        capabilities = {row["key"][0]: row["current"] for row in self.report["ledgers"]["capabilities"]}
        for command, spans in (
            ("workflow validate", ("616–617 #3c6bfc7e66898488", "616–618 #7e92c19008c94cdc")),
            ("workflow manifest validate", ("650–652 #a1fae9a1b763df1d",)),
        ):
            with self.subTest(command=command):
                current = capabilities[f"cli:{command}"]
                self.assertEqual(current["selector_candidates"], [
                    "parse case label, source odin/workflowdescription/request.odin:100–100 #75784b152c823661",
                ])
                self.assertEqual([ref for ref in current["branch_candidates"] if ref.endswith("(literal branch)")],
                                 [f"{audit.MAIN}:{span} (literal branch)" for span in spans])
                self.assertIsNone(current["branch"])
                self.assertEqual(current["positive"], [])
                self.assertEqual(current["status"], "open")

    def test_gather_witness_remains_linked_to_open_service_obligation(self):
        path = "tests/data_steps/check.py"
        spec = audit.WITNESSES["gather-case"]
        self.assertEqual((spec.path, spec.first, spec.last, spec.sha), (path, 245, 258, "45da07c10de47662"))
        lines = self.sources.read(path).splitlines(keepends=True)
        self.assertEqual(audit.digest("".join(lines[244:258])),
                         "45da07c10de476621290bda45d3c6bda7b73c3d9d1d22ecb1219b6357936ec7f")
        witness = self.report["witnesses"]["gather-case"]
        self.assertEqual(witness["result"], "open")
        self.assertEqual([(entry["task"], entry["aggregate"], entry["selection"])
                          for entry in witness["task_candidates"]], [("verify:data-steps", True, "literal candidate")])
        checkbox = ["impl-plans/active/p6-plugin-host-catalog.md", 1162]
        service = next(row for row in self.report["ledgers"]["service"] if row["key"] == checkbox)
        self.assertEqual(service["status"], "open")
        self.assertEqual(service["candidates"], [
            f"local Gather orders receipts and rejects a changed item at {path}:245–258 #45da07c10de47662",
            "Gather evaluates runner receipts and rejects inconsistent evidence at "
            "odin/datastep/gather_test.odin:33–60 #70007bcf5f20253d",
        ])
        ordered = """want = '{"context":null,"itemCount":3,"items":[{"id":"a"},{"id":"b"},{"id":"c"}]"""
        for old, new in (
            (ordered, ordered.replace('{"id":"a"},{"id":"b"}', '{"id":"b"},{"id":"a"}')),
            ('"op": "noko/array-gather", "reason": "receipt"', '"op": "noko/array-gather", "reason": "item"'),
        ):
            with self.subTest(changed=old):
                source = self.edited_sources([(path, old, new)])
                with self.assertRaisesRegex(ValueError, r"stale witness: tests/data_steps/check\.py:245–258"):
                    audit.witness(source, spec)

    def test_cursor_refusal_attests_both_serve_paths(self):
        path = "odin/webcli/webcli_darwin.odin"
        routes = audit.dispatch(self.sources)
        audit.special_cli(self.sources, routes, {})
        for old, new, claim in (
            (' || (len(arg) >= 18 && arg[:18] == "--before-snapshot=")', "", "serve refuses the cursor option"),
            ('if message != "" {return report(message, 2)}', 'if message != "" {return report(message, 1)}',
             "serve client and ordinary serve report cursor usage before execution"),
            ("if client_before_snapshot(tail) {return report(BEFORE_SNAPSHOT_ERROR, 2)}\n"
             "\t\treturn client_main(tail[1:])",
             "if false {return report(BEFORE_SNAPSHOT_ERROR, 2)}\n"
             "\t\treturn client_main(tail[1:])",
             "serve client and ordinary serve report cursor usage before execution"),
            ("if client_before_snapshot(tail) {return report(BEFORE_SNAPSHOT_ERROR, 2)}\n"
             "\t\treturn account_main(tail[1:])",
             "if false {return report(BEFORE_SNAPSHOT_ERROR, 2)}\n"
             "\t\treturn account_main(tail[1:])",
             "serve client and ordinary serve report cursor usage before execution"),
        ):
            with self.subTest(changed=old):
                source = self.edited_sources([(path, old, new)])
                with self.assertRaisesRegex(ValueError, "stale witness: .*" + claim):
                    audit.special_cli(source, routes, {})

    def test_append_evidence_does_not_close_historical_commands(self):
        differences = {row["key"][1]: row for row in self.report["ledgers"]["cli-differences"]}
        pairing = differences["noko serve pairing list"]["current"]
        self.assertEqual(pairing["selector_candidates"], [
            "client_main case label, Darwin source odin/webcli/client_darwin.odin:50–50 #e241262ac383859e",
        ])
        self.assertIsNone(pairing["branch"])
        self.assertEqual(pairing["positive"], [])
        self.assertEqual(pairing["status"], "open")
        for command in ("noko worker", "noko worker status"):
            worker = differences[command]["current"]
            self.assertEqual(worker["selectors"], [
                "bare worker and status refuse; inspect is a distinct action at "
                "odin/workerhost/cli_darwin.odin:425–439 #3ca70bfc86b1738b",
            ])
            self.assertEqual(worker["discovery"], [])
            self.assertEqual(worker["selector_candidates"], [])
            self.assertEqual(worker["positive"], [])
            self.assertEqual(worker["status"], "open")
        cursor = differences[audit.CURSOR]["current"]
        self.assertEqual(cursor["positive"], [
            "next page and empty oldest page at tests/definition_cli/check.py:184–185 #3da5673cd74a1707",
        ])
        self.assertEqual(cursor["refusal"], [
            "unknown and malformed cursors at tests/definition_cli/check.py:186–188 #d8ca21b388b918b2",
        ])
        self.assertEqual(cursor["handlers"][-2:], [
            "serve refuses the cursor option at odin/webcli/webcli_darwin.odin:173–187 #6bae7dff183bda88",
            "serve client and ordinary serve report cursor usage before execution at "
            "odin/webcli/webcli_darwin.odin:712–724 #b122d72e19332a9c",
        ])
        for key in ("cursor-serve", "cursor-entry"):
            witness = self.report["witnesses"][key]
            self.assertEqual((witness["task_candidates"], witness["result"]), ([], "open"))
        reverse = {row["command"]: row for row in self.report["reverse"]["commands"]}
        for command in ("noko service key list", *(f"noko serve client {verb}" for verb in
                         ("enroll", "save", "list", "show", "use", "remove", "status"))):
            identifier = command.replace(" ", ".")
            self.assertEqual(reverse[command], {
                "command": command, "registry": [identifier], "dispatch": [], "original": [], "status": "open",
            })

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

    def test_provider_help_requires_exact_add_update_row(self):
        spec = audit.WITNESSES["provider-help"]
        self.assertEqual((spec.path, spec.first, spec.last, spec.sha),
                         ("tests/help_guides/check.py", 74, 74, "11174efc7f099330"))
        citation = "guide check expects add and update spellings at tests/help_guides/check.py:74–74 #11174efc7f099330"
        self.assertEqual(audit.witness(self.sources, spec), citation)
        [provider] = [
            row for row in self.report["ledgers"]["cli-differences"]
            if row["key"] == ["uncatalogued_live_leaves", "noko provider save"]
        ]
        self.assertEqual(provider["current"]["alternative_evidence"][1], citation)

        with self.assertRaisesRegex(
            ValueError,
            r"^stale witness: tests/help_guides/check[.]py:70–70 \(guide check expects add and update spellings\)$",
        ):
            audit.witness(self.sources, replace(spec, first=70, last=70))
        row = '    "provider": "list show add update refresh remove serve",\n'
        changed = self.edit(spec.path, row, row.replace("update", "save"))
        with self.assertRaisesRegex(
            ValueError,
            r"^stale witness: tests/help_guides/check[.]py:74–74 \(guide check expects add and update spellings\)$",
        ):
            audit.witness(changed, spec)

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
