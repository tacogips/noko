# Rejoin durable launch values

Design only for HEAD `f8ed8bba3e96034086c9a870e95d0f830e59787d` (H) and reviewed `2515b5c14645c443bff3a74e7f618f7dcebec7fd` (L), common base `8a053a7ef93752748f28b6c9a82fff1f8cf99969`. Keep [the reviewed design](noko-launch-values.md) from L with all its acceptance obligations. Its baseline logs describe the earlier checkout. No local review reports or early design were present. No pin change.

## Reproduction

The failure is integration of two independently extended interfaces. The following is the complete foreground probe log, stored inline in `docs/migration/rejoin-noko-launch-values.md` under Reproduction. T below denotes the resulting conflict tree. All line numbers refer to T unless marked H or L. No build, runtime failure or gate result is inferred from this probe.

```text
$ git merge-tree --write-tree --name-only HEAD 2515b5c14645c443bff3a74e7f618f7dcebec7fd
0796e6de1a9a42c9fac4b59894d508205fa6ba57
odin/flowplan/inspect.odin
odin/flowplan/prepare.odin
odin/flowplan/tests/boundaries.py
odin/flowplan/tests/replay_controls.py
odin/flowrun/pool_test.odin
odin/planhost/check.py
odin/runhost/execute.odin
tests/direct_run/acceptance.py
tests/single_node_execution/mutants.py
tests/workflow_description/check.py

Auto-merging odin/flowplan/graph.odin
Auto-merging odin/flowplan/inspect.odin
CONFLICT (content): Merge conflict in odin/flowplan/inspect.odin
Auto-merging odin/flowplan/local/view.odin
Auto-merging odin/flowplan/plan.odin
Auto-merging odin/flowplan/prepare.odin
CONFLICT (content): Merge conflict in odin/flowplan/prepare.odin
Auto-merging odin/flowplan/schema.odin
Auto-merging odin/flowplan/tests/boundaries.py
CONFLICT (content): Merge conflict in odin/flowplan/tests/boundaries.py
Auto-merging odin/flowplan/tests/replay_controls.py
CONFLICT (content): Merge conflict in odin/flowplan/tests/replay_controls.py
Auto-merging odin/flowrun/host_darwin.odin
Auto-merging odin/flowrun/pool_darwin.odin
Auto-merging odin/flowrun/pool_test.odin
CONFLICT (content): Merge conflict in odin/flowrun/pool_test.odin
Auto-merging odin/flowrun/run.odin
Auto-merging odin/planhost/check.py
CONFLICT (content): Merge conflict in odin/planhost/check.py
Auto-merging odin/runhost/coordinator.odin
Auto-merging odin/runhost/execute.odin
CONFLICT (content): Merge conflict in odin/runhost/execute.odin
Auto-merging tests/direct_run/acceptance.py
CONFLICT (content): Merge conflict in tests/direct_run/acceptance.py
Auto-merging tests/single_node_execution/mutants.py
CONFLICT (content): Merge conflict in tests/single_node_execution/mutants.py
Auto-merging tests/workflow_description/check.py
CONFLICT (content): Merge conflict in tests/workflow_description/check.py
exit 1
$ git grep -n stdoutprojection 0796e6de -- odin/flowplan/command.odin odin/flowplan/schema.odin
0796e6de:odin/flowplan/command.odin:3:import sp "../stdoutprojection"
0796e6de:odin/flowplan/schema.odin:4:import sp "../stdoutprojection"
exit 0
$ git grep -n stdoutprojection 0796e6de -- tests/nodecatalog/mutants.py tests/workflow_convert/check.py
exit 1
```

The last probe checks for a required import in two cleanly merged staging lists. Exit 1 means neither names it. The following before/after cases are acceptance criteria. Before resolution the ten marked files cannot be consumed. The one-sided regressions below explain why merely removing the markers is insufficient.

## Contract and merge procedure

Use the [flowplan acceptance invariant](../../odin/flowplan/design.md) and [runstate invariants 1–5](../../odin/runstate/design.md). Validate all authored effects before selecting an entry. A run ID commits to one source, effective instance and policy. Every start must have the current committed ticket, sufficient remaining budget and independent live authority. Invalid assertions cannot cause creation, publication or dispatch. Reopening either reconstructs the same plan or refuses before recovery writes. Catalog inputs, native authority and effective file inputs remain distinct.

Only during implementation, check ancestry and MERGE_HEAD. If L is already an ancestor, inspect the integrated state. If L is the pending merge, continue it. Otherwise with no pending merge run exactly

```sh
git merge --no-ff --no-commit 2515b5c14645c443bff3a74e7f618f7dcebec7fd
```

Stop for a different pending merge. Preserve the merge parents and all independent edits. Leave staging and commit to automated verification. The file manifest is the 50 paths from `git diff --name-only f8ed8bba 0796e6de` plus this document, exactly the slice scope. Carry clean contributions unchanged except the two staging omissions below. No edits to central ledgers, task lists, dependencies or other checkouts.

## Product resolutions

1. **Plan dimensions.** In `odin/flowplan/inspect.odin:8–14` H adds native counts and L adds an independent width. Declare the full H count row ending in `plugins, natives: u32` and `max_issues, max_width: u32`. Keep lines 95–105 and the checked step timeout accessor. Dropping either field breaks its consumer at H `odin/runhost/admit.odin:167` or T `odin/flowplan/local/view.odin:63`. Keep zero width as the ordinary fallback and all three minima at 158, 189 and 193. In test:flowplan require both `native_compiler_closed_and_opt_in` (one native, zero plugins) and `effective_compilation_retains_canonical_values_and_refuses_partial_owners` (entry 1, width 1, limit 256, distinct presence pins and no leaks). The static and dynamic width mutants must still change actual reservations and starts.
2. **Literal regions.** In `odin/flowplan/prepare.odin:4–8,119–127` retain both aliases sp and lv. Keep projection scratch owned by Preparation and assigned before schema_check (16,170), effective options, typed default spans and separate binding resolution (78–102,162–180). Advance to `s.tape[i+1].next` and continue for bases, config, stdoutSchema or `(effective != nil && key == "parameters")`. Visit each inherited layer once. Only operand objects can reference parameters. L alone misreads a schema property called param. H alone misreads JSON defaults. Preserve H `command_projection_test.odin:18–50` including missing argv offset and bound argv. Add a separate effective case in `odin/flowplan/effective_test.odin` using the existing two-step shape with a JSON default containing `{"param":"undeclared"}`. Expect that exact literal through the real v operand, then require Missing_Parameter for an undeclared operand. Keep existing canonicalization, allocation and legacy refusal cases. Retain strict requiredEnvironment, command and native validation alongside effective-only JSON and agent timeout validation in schema, graph and plan. Never enable an effect by selecting another entry.
3. **Admission on both paths.** In `odin/runhost/execute.odin:583–594,1467–1477` L predates H's native-aware catalog wrapper. Keep H's two admit_catalog_source calls verbatim. Creation uses selected source, resupplied input view, supplied and `req.native != {}`. Reopen uses frozen source_buf[:sn], input view, true and s.is_native. H `admit.odin:118–120` already delegates ordinary catalogs to admit_source_inputs. Calling that directly loses native capabilities. Immediately after each catalog arm retain L's else-if admit_effective with s.source and supplied when s.effective_values is non-nil, or source_buf[:sn] and true when bound_values. Keep allocator s.a and the existing child binding and ordinary question fallbacks. H alone would compile bare source, losing required JSON and the effective pin. Keep validation at 322–325, native count/grant agreement at 610–654 and 1506, and the separate native resume verdict at 1688–1693. Exercise ordinary and native catalog creation/reopen, absent or mismatched grant denial, and direct_cases, recover_cases and stale_fences for the file route. Expect equal pins and no duplicate invocation after a cut, and unchanged store on stale or altered material. Use test:runhost, verify:catalog-admission, verify:catalog-durable, verify:direct-run and verify:graphql-operations, plus verify:native-journeys at integration.

### Clean product hunks to retain

Keep L's directrun parser and cmd/noko direct and serve adapters, bounded launchvalues codec, shared tape aliases and effective compiler. Preserve explicit grants and guarded public transport. GraphQL compares both probes against locally frozen controls, with invalid, missing and different assertions yielding VALIDATION, UNSUPPORTED and RESOLVER respectively. Keep unrelated denials, one owner call and confirmed receipt. Preserve typedrun's import-free decisions, replay, Quint safe invariant, five effective witnesses and Lean `effective_accept_requires_comparisons`, `effective_issue_limit_bounded` and `explicit_step_limit_takes_precedence`. They cover decisions and arithmetic. Native evidence comes from the consumers.

Keep runhost launch, effective, admit_pin, driver and coordinator changes. Check source, executable and grant before acquiring a creating owner and again under lock (execute:930–961). Publish immutable material before the journal, check record and pin on confirmation and before reuse (1049–1104,1440–1516). Preserve the independent catalog and HTTP checks. Compare the actual chosen agent grant at dispatch. Borrow frozen storage through drain and physical join, release reopened storage once, and return empty owners on allocation failure. Keep flowrun's atomic publication, command stop callbacks and pool owner/token validation. Reset the step cap per reused job, prefer an explicit timeout over the default and intersect with remaining root and turn time without changing stream policy. Keep expiry before start, ordered joins, independent clocks, crash cuts and all pin, deadline and capacity mutations.

## Check resolutions

* **Exact dependency closure.** H added stdoutprojection and L moved the scanner to launchvalues. Both are production imports (flowplan/command.odin:3, schema.odin:4, tape.odin:4, plan.odin:5). In `odin/flowplan/tests/boundaries.py:62–70` add VALUES to H's compiler set, retain stdoutprojection's standalone singleton, replay equal to compiler union REPLAY and RAVEN, forbidden imports and linkage checks. Either old set rejects a correct compiler. In `odin/flowplan/tests/replay_controls.py:68–80` stage both packages and retain L's precedence mutation and original bytes at ../launchvalues/tape.odin (scanner anchor line 187). Require original, exact syntax/badTail mismatch and restored replay. In `odin/planhost/check.py:312–318`, `tests/single_node_execution/mutants.py:40–44` and both `tests/workflow_description/check.py:50–55,371–376` append both package names once to the existing lists, respecting each relative root. Missing either dependency fails compilation before the witnesses. Require test:flowplan and test:planhost, plus verify:single-node-execution and verify:workflow-description at integration, including layout, exact counts and all mutations.
* **Two silent staging omissions.** In `tests/nodecatalog/mutants.py:52–54` and `tests/workflow_convert/check.py:130–131` add odin/stdoutprojection alongside odin/launchvalues. Both private copies otherwise lack the imported directory even after conflicts are fixed. For verify:node-catalog require clean replay and each intended divergent mutant. For verify:workflow-convert the intact copy must have no unresolved imports and deleting datastep must report exactly the original five paths (check.py:357–380). Do not add stdoutprojection to expected failures. Both gates remain in integration.
* **Worker publication.** In `odin/flowrun/pool_test.odin:192–245` the scripts changed independently to prevent exit before the request is written. Keep the failure drain through EOF before writing launched and exiting 7. On success validate the exact newline-terminated request as H does and consume through EOF before output. Preserve L's whole-request check by collecting the remaining input and rejecting extra nonempty content before emitting either event. Use H's fmt.tprintf with grant.model in init and modelUsage. No provider model literal. Preserve join before observation, nil handle, exactly one Failed callback with zero bytes and launch marker, reset publication, exactly one Ok with callback bytes and empty allocation and bad-free maps. Early exit can cause a pipe failure instead of the intended callback. Require `worker_thread_publishes_failure_after_dispatch` in test:flowrun at integration.
* **Direct acceptance.** Both sides inserted independent functions at `tests/direct_run/acceptance.py:794–813` and calls at 831–835. Keep both definitions and call package_grant_refusal(binary, job / "package-grant") and launch_values_acceptance(binary, scratch) once per label after the existing fixture block. Dropping one hides either unauthorized package creation or broken binding. Require denial with unchanged state and no runs directory, then direct, width, timeout and independent clock cases under verify:direct-run. Keep GraphQL parity, unchanged-tree refusals, malformed inputs, prefix controls and all launch mutations. A compile failure cannot kill a mutant.
* Retain L's `tests/owned.py` and `tests/verdicts_test.py` early refusal handling. Only refusable empty EOF permits inspection after broken stdin. A partial line or URL without secret delivery must fail and reap. Preserve `tests/durable_window/fault_check.py` and the driver-only bounded publication wait. H `tests/durable_window/fake_worker.py:162` creates the marker after writing the start event, so require that event at the cut and keep orphan cleanup. Retain the exact source call inventory in `tests/run_identity/check.py` and descriptor identity checks. Keep all existing check-mode conversions, routine checks and release gates.

## Evidence after implementation

Before handoff inspect both parent diffs, check `git diff --check` and search the scoped working files for remaining conflict markers. No manual commit. The sealed verify node runs the following batch once. Keep ODIN_CHECK_RELEASE unset and use scripts/check_modes.py. Keep inherited internal roots and slots, resolve the build root before private HOME, isolate TMPDIR/TMP/TEMP per run and keep traces and binaries under .raven. Only offline fixtures, no visible UI, real accounts or live providers.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:safety verify:packages verify:check-modes verify:discovery verify:help-guides verify:cli-matrix verify:migration-ledger verify:graphql-operations verify:graphql-launch verify:graphql-rerun verify:direct-run verify:run-defaults verify:catalog-admission verify:catalog-durable verify:durable-plan verify:durable-routes verify:run-identity verify:run-family verify:dynamic-fanout verify:durable-window verify:fanout-window verify:step-combinations verify:full-access test:flowplan test:planhost test:runhost test:runstate test:runstore verify:session-directory verify:default-root
```

Record the sealed SHA, each final exit and complete runner log path. Missing or truncated evidence stays open. For verify:migration-ledger retain both audit steps (mise.toml:339–346). If stale, report the exact ledger, row/key, expected and reconstructed values, contributing source paths and revisions, command, exit and full log for independent reconciliation. No mismatch is assumed here. The coordinator alone runs `mise exec -- python -B scripts/migration/run_checks.py --all` at integration, including the additional consumers named above. No duplicate exploratory batch or release build.
