# Rejoin durable media and speech

Design only. H is d4a85f76126154dc27e1a5ea8d02971cab0b22e0, M is the reviewed e3054b25b3a600071e76f72012afa7ce96d88a04, and their merge base is f8ed8bba3e96034086c9a870e95d0f830e59787d. Retain M's docs/migration/{noko-media-speech,media-apple-local,media-apple-runner}.md with the integration decisions below. No local previous design, review findings or parallel evidence were present.

## Baseline

Complete foreground log at docs/migration/rejoin-noko-media-speech.md#baseline. T denotes the diagnostic tree printed below. This failure occurs before a build. All behavioral consequences below are source predictions, with no suite result claimed.

```text
$ git merge-tree --write-tree --name-only HEAD e3054b25b3a600071e76f72012afa7ce96d88a04
abb47339f2d503ffd7d6c2c5a0cd7eb2387a6935
mise.toml
odin/runhost/execute.odin
tests/nodecatalog/mutants.py
tests/step_combinations/check.py

Auto-merging mise.toml
CONFLICT (content): Merge conflict in mise.toml
Auto-merging odin/flowplan/graph.odin
Auto-merging odin/flowplan/local/view.odin
Auto-merging odin/flowplan/plan.odin
Auto-merging odin/runhost/driver_darwin.odin
Auto-merging odin/runhost/execute.odin
CONFLICT (content): Merge conflict in odin/runhost/execute.odin
Auto-merging tests/nodecatalog/mutants.py
CONFLICT (content): Merge conflict in tests/nodecatalog/mutants.py
Auto-merging tests/step_combinations/check.py
CONFLICT (content): Merge conflict in tests/step_combinations/check.py
exit 1
```

## Integration procedure and file set

Only the implementer runs the following, from this checkout. Check ancestry and MERGE_HEAD first. If M is already an ancestor inspect the integrated result. If MERGE_HEAD is M continue that merge. Stop on a different merge head. Otherwise run

```sh
git merge --no-ff --no-commit e3054b25b3a600071e76f72012afa7ce96d88a04
```

Keep the design. Resolve in the worktree, including clean merges. Leave staging and the merge commit to automated verification. The exact incoming file list is reproducible with
`git diff --name-only f8ed8bba3e96034086c9a870e95d0f830e59787d e3054b25b3a600071e76f72012afa7ce96d88a04`.
Carry all of it including the three designs, Odin packages, CLI and web labels, platform/media-apple helper, guest, lockfile and tests, synthetic fixture and tests/media_speech. The four manual paths are below. Keep new denial cases with the existing Odin fixtures in odin/cmd/noko/media_darwin_test.odin or odin/runhost if private entry access is required. No dependency pin, ledger, workflow or verdict edit.

## Product integration

### Creation order, including the clean merge

H odin/runhost/execute.odin:788,922–968 now builds the binding and checks effective launch authority before taking ownership. M:810–851 stages after host creation and before policy hashing. T:345,815–820,936–982 silently puts media_stage before acquire_owner and before assigning s.host_fd. M odin/runhost/media_binding_darwin.odin:168–180 passes that descriptor to odin/mediacustody/staged_darwin.odin:14–26. The private directory check must reject -1. Even a zero-input synthesis needs a manifest. This is a product ordering defect. Skipping the descriptor check or staging after hashing would violate custody.

Extract H:922–967 into one private boolean create-reservation helper in execute.odin using s, out, now and s.req. Keep the same errors and return false on each early failure. Preserve pool allocation, effective prelock, acquisition, both observations, owner token revalidation, reservation predicate, before_create, mkdir, session descriptor assignment, after_create and synced_host in that order. Keep names and temporary strings local to the helper. Call it exactly once per successful create.

* For selected media call immediately before media_stage at T:817. Keep the earlier run_id initialization (H:788, make_pool uses it at H:522), signals and preflight. Require a plain FILE media request with no effective launch. Use the staged, reopened and checked manifest seal as fp before policy_digest, plan pin, header and binding construction. No later alternative fingerprint branch may apply.
* For every other request call at H's existing point after s.binding_bytes. In particular effective_prelock must still fail before owner creation. After both paths converge borrow host_fd from s.host_fd and set result_ctx with the final identity. Preserve immutable writes, binding before journal, owner lifetime and cleanup. Failed staging must leave no runnable journal or external call. Never remove a possibly published directory or transfer a borrowed descriptor twice.

The invariant is exclusive reservation before staging, verified staging before binding, and committed success before any downstream product use. Keep exact EOF, stable identity, digest and close handling on success and failure (M odin/mediacustody/files_darwin.odin:152–158, staged_darwin.odin:34–50,152–154), including uncertain publication and guest cleanup. Preserve the M product writer and Apple process input shutdown and drain paths. Authority.lean's staged_or_uncertain_product_cannot_authorize and recorded_dispatch_cannot_repeat justify the disposition rules. They do not prove OS ordering.

Regression against a marker-only resolution of T with the original call position intact should fail media_cli_speech_restart_fixture (M odin/cmd/noko/media_darwin_test.odin:54–113) at creation. Require three calls, both distinct audio sources, terminal resume and offline status with no additional call. Preserve cut exit 47 then two calls, lost exit 48 then Ambiguous and zero calls. Keep tool positive and denied observations. Also assert a rejected before_create leaves no host and a changed input between preflight and staging yields no binding, journal or processing. Retain tests/launch_values/cases.py:405 prelock versus observed checks and verify:run-identity reservation controls.

### Reopen and explicit authority

T odin/runhost/execute.odin:1530–1543 splices two independent guards into one closing brace. H:1504 checks the stored effective grant seal and exact supplied grant. M:1489 checks the media binding. Each parent is correct for its domain. Dropping either creates a product validation gap.

After s.plan assignment run media_binding_ok(s, fp) unconditionally with structural corrupt_validate on failure, then the complete H bound_values && req.has_grant block with request_given, session_seal, effective_grant_matches and denied on mismatch. Close each block independently before header checks. The media helper returns true for ordinary sessions (M media_binding_darwin.odin:206–217). Keep effective_open, identity and deadline checks, frozen-source recompilation, media_load_manifest, media_reopen_grant and both resume gates. Reject req.media_grant != "" with effective != nil at execute_with_host (T:322–325). Reject simultaneous bound_values and s.media.selected in the existing manifest failure branch before choosing admission (T:1476), preserving wipe and release. Manifest presence alone conveys no permission.

Require exact operation mask, source, scope, rows, staged bytes, fingerprint and fresh live configuration before dispatch even if legacy needs are empty. Keep safety-only settlement without launch. Preserve separate Native public transport guards, ordinary grants, old seals and default denials. M odin/cmd/noko/speech_darwin.odin:20 takes the configured row model and odin/speechstep/transport.odin:82,86 passes p.model to both builders. Preserve grant.model wherever the caller has a grant. Keep fixture values configuration-derived.

Test both parents' omissions independently. A changed effective grant must be denied without a write. Substitute a validly encoded but differently scoped media manifest, change staged bytes, or present both records and require structural refusal with zero calls. Missing or wrong explicit selector must never start work. Include a direct mixed effective/media admission denial before mutation. Keep positive ordinary, effective and media reopen, legacy grants, status, guarded public calls and the existing CLI refusals. Each missing guard must be detectable independently of syntax checks.

## Check integration

1. **Aggregate.** Both mise.toml:54 lines edit a single dependency array. H alone loses verify:media-speech and M alone loses verify:home-assistant. Take H's ordered array and insert verify:media-speech once in M's position. Preserve M:6673 onward's complete task, dependencies, CLI and process fixtures, Lean, both Quint suites and helper checks. Preserve every H task, including routine, operation, ledger and release paths, and existing odin check conversions. T cannot parse. After resolution parse all three TOML files with tomllib, assert the exact union of tasks.test.depends without duplicates and that both task definitions survive unchanged. Discovery must see both.
2. **Mutant source closure.** tests/nodecatalog/mutants.py:52–54 on M adds stdoutprojection. H already includes that and launchvalues. H odin/flowplan/prepare.odin:4–5 imports both. Use the union once each, retaining all other directories and actual mutations. A missing package makes the clean replay fail before exercising any mutant. Require clean compilation then every existing mutant killed for its intended assertion under verify:node-catalog. Keep M tests/nodecatalog/check.py:368–384's exact compiler/catalog equality and flowcore coverage with only the two checked Plugin mappings and standalone exclusions. Media and Native are typed adapters, so adding flowcore tags to satisfy a spelling comparison would change the execution contract.
3. **Deep interruption.** H tests/step_combinations/check.py:361–405,647–694 requires three live bindings and the exact dispatch-7 sleep frame, checks them again, withholds reply through kill and verifies SIGKILL. M:600–620 independently requires SIGSTOP at after_create:3. These are different moments. Combining both waits on one stopped child deadlocks. Preserve H's kill_at_deep_cut and pure negative frame controls. Factor M's occurrence-based pause into a separate helper, with its own fresh environment and store for each of deep and changed. Run both variants through the existing case bodies at H:702–732 with unique scratch names. Preserve the original case selectors. Use RH_CALL_BARRIER=1 and RH_PAUSE_POINT=after_create:3 only for the creation variant. Require the three bindings and bounded WUNTRACED SIGSTOP observation, kill and reap in finally, propagate early exit, timeout and cleanup failures. Keep a single signal import. Retain both occurrence counting and H's RH_CRASH_WAIT_FILE in odin/runhost/driver_darwin.odin. Require the same seal, zero-effect, changed endpoint/plugin refusal, unchanged snapshot, restored resume and exactly-once assertions for both. T fails Python parsing. Selecting only one side misses a cut. verify:step-combinations must detect a wrong occurrence or malformed frame.

Inspect the clean merges too. Preserve Media = 13 and typed graph validation alongside agent-only timeout checks, effective lowering, options and all width clamps in odin/flowplan/{graph,plan,local/view}.odin. Preserve nonrepeatable Plugin lowering without standalone or plugin authority. Keep M tests/catalog_admission/counted.sh's private process fixtures and tests/node_policy/check.py's held live child, timeout, PID, receipt, reaping and no-late-write assertions. Keep all other fixture mutations and strict validation.

## Evidence and acceptance

Check the four worktree files for conflict markers and parse both Python sources with ast.parse without generating caches. Run `git diff --check HEAD` and inspect the combined changes against each parent. After automated staging require no unmerged index entries, and on the sealed merge verify both parent ancestries. A fresh merge-tree of the original parents will still conflict.

Use inherited internal roots, private scratch and HOME for every invocation of the program, offline fakes only, no UI, devices, live services or credentials. Leave ODIN_CHECK_RELEASE unset and use scripts/check_modes.py. Use odin check for type-only probes. Keep fatal bad-memory, safety, proof and mutation coverage. The specifically affected media execution gate is absent from this slice's 26 checks. For focused diagnosis of the staging failure if a single fixture cannot isolate it, use
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:media-speech`.
Require its full results at integration even if probed earlier. Do not edit slice.json or count catalog-admission as proof of the crash, Lean, Quint or Apple checks.

The automated sealed node alone runs this batch on the checked merge.

```sh
mise exec -- python -B scripts/migration/run_checks.py \
  test:flowplan test:runhost verify:step-combinations verify:workflow-http \
  verify:safety verify:check-modes verify:plugin-steps verify:node-catalog \
  verify:discovery verify:catalog-admission verify:service-manifest \
  verify:graphql-runtime-catalog test:flowrun test:planhost verify:run-identity \
  verify:container-registry verify:container-ops verify:container-steps \
  verify:sandbox-run verify:voice-input-lifecycle verify:run-reconcile \
  verify:single-node-execution verify:durable-plan verify:durable-routes \
  test:runstate test:runstore
```

Only the coordinator runs `mise exec -- python -B scripts/migration/run_checks.py --all` at integration. Confirm coverage of verify:media-speech, verify:direct-run (effective launch cases), public-workflow and all independent release prerequisites. Record commit, exact command, complete log path and final exit for each task. A timeout, incomplete log or missing task remains open. Report any stale ledger input with path, row, expected and observed values, source revision and supporting task log for independent reconciliation. Require independent design and implementation review.
