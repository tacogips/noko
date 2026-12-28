# Use Odin's checker for external visibility and vetting

Base `83eb982c794c1fcac1875e7452a157b1017d1d15`. The implementation changes only the 29 lines of `mise.toml` below. This design is the only other file in scope.

## Failure and invariant

Each listed command requests an executable for a question answered by the compiler front end. This is a defect in how the check runs. The product API and the expected diagnostics are correct. The public fixtures exercise imports and type checking from another package. No task consumes their outputs, including the fixtures with calls or assertions inside main. The private fixtures must fail before linking. The cursor case separately vets a replay that the same gate also builds and runs. None of these sites checks native symbols, inspects generated code or exports dependencies.

Preserve the following predicate for each row. The same sources, build tags and vet options must pass for every positive case. Each negative case must fail, and its own combined log must satisfy **every** existing diagnostic match, including package qualifiers where specified. A missing import, unknown compiler option or one inaccessible symbol cannot substitute for the other required diagnostics. Every independent artifact, link check, execution, proof and mutant must still run with its original inputs.

## Changes and observations

The audit parsed 322 tasks and examined the shell commands, including argument forwarding and outputs consumed by convention. The base has 347 literal `odin build` sites, 198 `odin test` sites and three `odin check` sites. For each row replace only `odin build` with `odin check` and remove that invocation's `-out:"..."` and either `-o:none` or `$check_plain`. The latter supplies the build optimization flag in ordinary checks. Neither output nor optimization flags belong on check. Keep mode setup, quoting, redirections, failure branches, loops, greps and all remaining arguments verbatim.

Paths below are relative to `tests/`. A pair means `probe_ok` then `probe_private`. A lone negative uses `probe_private` unless the suffix is shown. Line numbers are in the base task file. Results are direct checks of the proposed commands on the pinned compiler. Numbers in parentheses count required diagnostic matches, including repeated names under different imports.

| Lines | verify task | Fixture directory | Observed exit and diagnostic owner |
|---|---|---|---|
| 958–959 | root-result | root_result pair | 0, 1 runhost (10) |
| 1216 | local-cursor | local_cursor/replay | 0 |
| 1502–1503 | graphql-models | graphql_models pair | 0, 1 runhost (10) |
| 1782–1783 | graphql-session-views | graphql_session_views pair | 0, 1 runhost (10) |
| 1916 | graphql-rerun | graphql_rerun/private | 1 runhost (7) |
| 2155 | node-catalog | nodecatalog | 1 nodecatalog (2), nodecataloglocal (3) |
| 3315 | single-node-execution | single_node_execution | 1 noderun (4), host (2), runhost (2) |
| 3577 | routines | routine/private_probe | 1 routinestore (1) |
| 3995–3996 | run-identity | run_identity pair via `$suite` | 0, 1 runhost (4), runstore (3) |
| 4271 | configuration-profiles | configuration_profiles | 1 localconfig (2) |
| 4325 | configuration-owner | graphql_configuration_owner | 1 localconfig (3) |
| 4367–4368 | providers | providers pair | 0, 1 pv and ps (6) |
| 4417–4418 | model-list | model_list pair | 0, 1 mc (4) |
| 4460–4461 | graphql-session-snapshot | graphql_session_snapshot pair | 0, 1 runhost (3) |
| 4528–4529 | session-directory | session_directory pair | 0, 1 runhost (5), sessiondirectory (2) |
| 4580–4581 | session-activity | session_activity pair | 0, 1 runhost (4) |
| 4773 | session-reports | session_reports | 1 runhost (14) |
| 4870–4871 | task-handover-packets | task_handover_packets pair | 0, 1 runhost (6) |
| 5122 | service-records | service_records/private_probe via `$tests` | 1 owner (2) |

All pairs retain `-vet` and their negatives retain `-max-error-count:20`. The same two flags apply to 1916, 2155, 3315 and 4773. Keep 3577, 4271 and 4325 without either flag. Keep just `-vet` at 5122, both symbol greps and the no-file assertion at 5129. Keep providers and model-list matching the quoted name followed by `is not exported` without adding an alias requirement. Use exactly `odin check tests/local_cursor/replay -vet -vet-packages:main` at 1216.

## Builds and controls retained

* Only the unused `replay-check` output goes away. Lines 1217–1218 still invoke Raven and the separate replay harness. `tests/local_cursor/replay.py:131–149,164–193` builds local-cursor-replay, executes pristine and regression inputs, tampers with traces and rechecks restored inputs. The CLI, child and consumer at 1210–1212 remain executable.
* Keep GraphQL consumers, including rerun at 1914–1915. The producer's sibling `reader_probe` at 3144 is located by `tests/graphql_loop_views/check.py:587`. Keep the operation row probe at 6825–6827, durability binaries at 4955, 4990 and 5043, fault drivers and interruption cuts. Keep the routine consumer and link checks at 3568–3575, configuration consumers at 4269 and 4323, model-list consumers at 4437–4441 and records consumer at 5118–5120. Keep all other process fixtures, signers, readers, vectors, native consumers and drivers, including those passed by directory or selected by mode.
* Keep replay and mutant builds through variable paths such as `$pkg`, `$suite` and the `mismatch` function at 6130–6142. Keep the reusable test executable at 6400, all test commands, sanitizer runs, app link builds (including 6966), CLI, storage, release artifacts and builds forwarded through `scripts/noko_artifact.py`. The generic Odin wrapper provides artifacts or runs tests. Dependency helpers need compiler dependency export. Leave delegated scripts, scanner rules, mode selection and task dependencies alone.
* Existing checks at 969, 3253 and 5906 stay intact, including the separate undeclared-name assertion at 972. No changes to package visibility, fixtures, dependencies or submodule pins.

## Evidence and verification

Complete local logs relative to this checkout, with terminal status:

* `.raven/completion/mise-before.log` exited 1. The structural check found all 29 listed lines still requested builds. This is the failing regression condition. No existing suite failure is inferred.
* `.raven/completion/mise-design.log` exited 1. Direct probes before prerequisite preparation encountered the missing generated TLS import at `vendor/odin-http-client/odin/http/tls_gate.odin:5`. That failure cannot establish privacy. The checkout pins `vendor/odin-http-client` at `490724217f80ece1ee532bb63eabbcbe9991f970`. The existing preparation dependency at `mise.toml:279–280,1381` supplies it. No dependency repair is needed.
* `.raven/completion/mise-design-ready.log` exited 0. Offline preparation exited 0, then 11 positives exited 0 and 18 negatives exited 1. All 109 required matches were present. The log includes commands, full compiler output, required strings and missing lists. These are focused observations on base sources, not sealed acceptance.

For implementation, compare `git diff 83eb982c794c1fcac1875e7452a157b1017d1d15 -- mise.toml` against the table. Parse with `mise exec -- python -B -c 'import tomllib; tomllib.load(open("mise.toml","rb"))'`. Require each listed line to contain `odin check ` and none of `-out:`, `-o:` or `$check_plain`. Require zero violations, 318 builds, 32 checks and no other diff in the task file. Counts alone cannot establish coverage.

For focused reproduction use the inherited internal roots, unset ODIN_CHECK_RELEASE, resolve `root=$(mise exec -- python -B scripts/odin_paths.py)` before setting a private HOME and all three temp variables to a fresh `mktemp -d "$root/run.XXXXXXXX"` directory inside the probe environment. Clean up only that directory on exit. If needed prepare with `mise exec -- python -B vendor/odin-http-client/scripts/prepare_tls.py`. Run the edited table fragments under mise with fresh private d/work directories, suite and tests as above, including each original conditional and all following diagnostic assertions. For example the root commands are `odin check tests/root_result/probe_ok -vet` and `odin check tests/root_result/probe_private -vet -max-error-count:20` with the latter's output captured for lines 962–964. Record complete logs and exit statuses. Reuse unchanged evidence and recheck changed inputs.

The automatic sealed verification node runs this batch once:

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:root-result verify:providers verify:graphql-models verify:check-modes verify:safety verify:packages
```

Keep the complete logs and terminal statuses. The coordinator runs `mise exec -- python -B scripts/migration/run_checks.py --all` at integration, including the other affected tasks. Neither batch was run during design.
