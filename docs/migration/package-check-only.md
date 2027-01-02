# Package visibility checks

Base `83eb982c794c1fcac1875e7452a157b1017d1d15`. The defect is in the check drivers. Ten commands request executable output for external imports whose only observations are compiler status and diagnostics. The successful public probe discards its binary. The negative probes must fail during name resolution, before linking. No product failure, changed export, ownership change or dependency revision is implicated.

## Invariant and edits

For each unchanged external main package, the public references must type-check with the existing vet settings. A private reference must still yield the specified visibility diagnostic. A missing dependency, invalid option or link failure cannot demonstrate privacy. This equivalence applies only to these front-end observations. No claim about code generation follows from it.

Change only the following nine drivers. Each row gives the base location, operand after `odin check`, retained flags and observed result on the pinned compiler. Replace the command verb, remove its `-out:` argument and remove its mode argument. The three rows marked V drop the entire `*check_modes.plain()` expansion and retain `-vet -max-error-count:20`. The others drop literal `-o:none`. Do not add `-no-entry-point`. Each input has a main procedure. Keep the wrappers, working directories, environment, timeouts, log names, status handling and every assertion unchanged.

| Driver under odin/ | Package | Flags | Exit and observed names |
|---|---|---|---|
| configgraph/check.py:97–100 | tests/graphql_configuration/consumer/private_probe | none | 1, cg.live and lc.publish |
| diffgraph/check.py:161–163 | tests/diffgraph_consumer/private_probe | none | 1, dg.private_probe |
| doctorstorage/check.py:90–91 | tests/doctorstorage/private_probe | none | 1, dsl.observe_into |
| envlive/check.py:96–100 | tests/environment_live/probe_private | V | 1, live.Slot, live.State, live.find |
| localweb/check.py:432–434 | tests/local_web/probe_private via PRIVATE_PROBE parent | V | 1, webhost.read_port, publish, unpublish, mint_token, parse_head on lines 8–12 respectively |
| loopviews/check.py:159–161 | tests/loopviews_consumer/private_probe | none | 1, lv.node_equal |
| runhost/check.py:396–397 | generated ok_dir | collection and -vet | 0, process_main, consume_start, matches_reply |
| runhost/check.py:417–424 | generated str(leak_dir) | collection, -vet and dynamic error limit | 1, all 42 entries of leak_names exactly once |
| storagecompact/check.py:82–83 | tests/storage_compact/private_probe | none | 1, local.vacuum |
| workflowcopy/check.py:258–261 | tests/workflow_copy/probe_private | V | 1, publisher.walk, retire, restore, remove_empty, write_file, Job |

In runhost also correct the printed verb at 417. Keep the generated source at 389–415, `-collection:noko=<absolute checkout>/odin` and `-max-error-count:{len(leak_names) + 1}` (43 here). Keep `private_refusals` at 430–436 and the recorded subprocess result. Localweb must still use `private_refusal` at 180–186 with absolute source path, exact line/name mapping and no extra errors. Preserve envlive's existing alias alternatives and failure predicate. In the focused evidence compare actual error headers for every row, including diffgraph where the directory itself contains the expected word. No replacement of existing verdicts with a generic failure test.

## Scope audit and exclusions

Follow the output through wrappers, dictionaries, staged trees and child scripts. No other scoped build was identified as a visibility or type-only check.

* Existing check-only paths stay intact, including eventhistory, eventschedules, eventstore, eventvalidation, occurrence, flowapi, flowrun/window_replay and placement/replay external probes, runhost's separate release-field probes (456, 463) and scripts/check-noko.sh:18.
* Keep the positive consumer **builds** paired with these private probes. Configgraph 92–96, diffgraph 156–160, doctorstorage 87–89, envlive 119–121, localweb 454–456 and loopviews 154–158 execute the output. Workflowcopy 275–278 runs the visibility fence and 343–353 hands real consumer and CLI executables to process tests. Storagecompact 121 onward runs CLI variants. Runhost 367, 680, 782–807 and 910 retain allocation, repair, driver, CLI and replay binaries.
* Keep all other executing consumers and fixtures, including eventhistory's consumer map passed at 224, eventvalidation's two targets at 201–206, flowplan's target loop at 75–89, agentquota's admission/consumer/race helper, flowapi's consumer at 205–210, sessiondiff 144–146 and the catalog durability and fault variants. Preserve scripts/check-noko.sh replay, fixture and CLI branches. A child process using the path counts as execution.
* Keep the scoped replay, vector, proof comparison, pristine, mutated and restored binaries, including dynamic builders in runstate, runstore, runhost, planhost, flowrun, placement and managerpolicy's expanded command list. Preserve test-mode builds and test selection in scripts/mutation_unit.py:86, runstore/tests/mutations.py:125–127, gcsweep/remove/check.py:638 and pdfwrite/tests/mutants.py, including synthetic build controls. A compile error cannot replace a predicted runtime divergence.
* Keep planhost/check.py:427–433 for otool and nm, planhost/tests/check.py:235 and its build gate for the actual CLI, all SQLite link checks and the dependency helper's object and JSON export (.agents/skills/odin-package-design/scripts/deps.py:165–166). The pinned check command cannot emit that dependency report. Keep scripts/raven-setup.py:342,432 for tool artifacts and scripts/noko_artifact.py for executable delivery and fallback. Leave scripts/verify_check_modes.py including scanner fixtures, mode selection, tags, test defines, proofs, mutations and task dependencies untouched.

## Reproduction and verification

The regression is the command shape. The visibility assertions themselves should pass on either side. A read-only Python AST audit of the scoped Python files found eleven matching argv lists including the already correct runhost fields-public-probe. Ten violated the command rule. The first audit expected ten total and also selected that existing control (exit 1, `.raven/completion/package-design-argv.log`). The corrected audit below reproduced ten violations, exit 1, complete log `.raven/completion/package-design-argv-11.log`. Require eleven matches and zero violations after implementation. Run from the checkout root and capture the new output separately.

```sh
mise exec -- python -B - <<'PY'
import ast, json, pathlib
seen = bad = 0
for path in json.load(open(".raven/completion/slice.json"))["scope"]:
    if not path.endswith(".py"):
        continue
    for node in ast.walk(ast.parse(pathlib.Path(path).read_text())):
        if not isinstance(node, ast.List) or len(node.elts) < 3:
            continue
        args = list(map(ast.unparse, node.elts))
        target = args[2]
        if args[0] != "'odin'" or not (
            target in ("ok_dir", "str(leak_dir)", "str(Path(PRIVATE_PROBE).parent)")
            or "/private_probe" in target or "/probe_private" in target
        ):
            continue
        seen += 1
        ok = args[1] == "'check'" and not any(
            k in str(args) for k in ("-out:", "-o:", "check_modes."))
        bad += not ok
        print(path, node.lineno, ok, args)
print(seen, bad)
raise SystemExit(int(seen != 11 or bad != 0))
PY
```

Focused compiler evidence on the base, with private HOME and temporary directory and ODIN_CHECK_RELEASE unset, used the table commands directly. The initial harness exited 1, complete log `.raven/completion/package-design.log`. Seven static probes matched. Localweb and both runhost inputs stopped at vendor/odin-http-client/odin/http/tls_gate.odin:5 because the generated ../../.raven/tls import was absent. This was an unprepared checkout. The existing build:http-tls recipe (mise.toml:1378–1381, `mise exec -- python -B vendor/odin-http-client/scripts/prepare_tls.py`) prepared the pinned source offline, exit 0. Retrying only those three inputs passed both exact judges and the public check, harness exit 0, complete log `.raven/completion/package-design-prepared.log`. No submodule fix is needed.

For implementation evidence, resolve the root with `mise exec -- python -B scripts/odin_paths.py` before setting a private HOME, TMPDIR, TMP and TEMP in a fresh run directory there. Use the prepared dependencies. Exercise the edited argv for each table row in isolation through the pinned toolchain, e.g. `mise exec -- odin check tests/workflow_copy/probe_private -vet -max-error-count:20`. For runhost isolate stage_external_visibility with its existing generator and judge. Compare exits and every quoted name in the export errors against the table and the original leak_names list. Record complete logs and statuses, then clean only that scratch directory. These probes do not establish a passing package suite.

The automatic sealed node runs the full slice once on the reviewed commit.

```sh
mise exec -- python -B scripts/migration/run_checks.py test:runhost verify:workflow-copy verify:check-modes verify:safety verify:packages
```

Keep the final runner status and complete task logs. Integration alone runs `mise exec -- python -B scripts/migration/run_checks.py --all`, including the other affected packages. Neither gate has been run for this design.
