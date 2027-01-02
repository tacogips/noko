# Registered batch and transform in local task runs

Design for independent review on fe4e418cf8e47c1ed20891db08c3be36bdbdc1b0.
No earlier design, parallel handoff or review report was present in this slice.
Only local registered execution is in scope.

## Why both operations belong here

At Rust a5e62e1aa6e2420f1a24de437dcba95ebf516340,
`src/commands/work/task/run.rs:80–104,190–198` resolves the scoped registration,
builds local execution for work, prepares callees before claiming and runs the
claimed executor. `src/composition/execution/build.rs:124–138,562–578,868`
uses the common local catalog with handover added. The list starts with
LOCAL_DATA_BUILTINS from
`crates/services/noko-server/src/builtin_execution/local_host/defaults.rs:84–90`,
including both exact IDs. `crates/services/noko-adapter/src/workflow_plugin/data.rs:76–144`
dispatches both as built-ins, checks cancellation and rejects a supplied
version other than "1", renders authored config and returns the operation output.

Under docs/migration, capabilities.tsv:181,433,441,488 marks task run,
transform, batch receipts and task dispatch ported. Those separate rows do
not demonstrate composition. parity-cli.md:128 flags T1. The narrow lane
in noko-task-command-parity.md:374–381 was extended by retained-task-data.md
for selector. noko-data-steps.md:251–312 defines config, canonical JSON,
results and bounds. tests/task_command/GAPS.md:8–17 still documents the
restriction. The Rust consumer and these decisions justify exactly the two
requested pure operations using the existing **required** task version and
inline or registered config. They grant no provider fallback, routing, join,
fanout, executable, installed plugin or new continuation authority.

## Reproduction and verdict

Foreground external Odin consumer against unchanged package copies in private
scratch, using check_modes.tool(), fatal bad memory and private HOME.
Complete source, command, base, output and final exit are in
`.raven/completion/task-ops-baseline.log` (exit 1). Two discarded harness
attempts also exited 1, recorded in `.raven/completion/task-ops-syntax.log`
(loop syntax) and `.raven/completion/task-ops-format.log` (formatting JSON
broke the positive control). The corrected probe concatenates literal bytes.
This is parser and evaluator evidence only.

With input `{"rows":[1,2,3]}`, each ds.check_config and ds.evaluate returned
.None. Each registration uses one plugin p, step s and empty payloads.
All version "2" controls were refused.

| Plugin and config | Canonical ordinary output | workflow_parse version "1" |
| --- | --- | --- |
| noko/array-select `{"items":"{{rows}}"}` | `{"inputCount":3,"items":[1,2,3],"matchedCount":3}` | true |
| noko/array-batch `{"items":"{{rows}}","size":2}` | `{"batchCount":2,"itemCount":3,"items":[[1,2],[3]]}` | false, require true |
| noko/json-transform `{"input":"{{rows}}","steps":[{"take":2}]}` | `{"value":[1,2]}` | false, require true |

Both are **product omissions**. In odin/taskcommand, run_data.odin:9–10,31–53
matches and validates only Select. run_workflow.odin:125–168 defaults both
IDs to refusal. This becomes "task is not runnable" at
odin/cmd/noko/task_run_service_darwin.odin:118–122 before claim.
Fixing recognition alone would send both through .Select at service:335–343.
run_data.odin:138–164 hardcodes ds.Select and requires selector counts.
Batch needs batchCount and itemCount instead, possibly four members.
Transform has only value. Staging and publication at run_data.odin:166–201
also assume three fields. No existing expectation is wrong.
tests/task_command/data_process.py:148–156 passes whereAll, sortBy and limit
to batch, correctly invalid under odin/datastep/evaluate.odin:6–20.
Keep that exact refusal and add separate positive and unknown-plugin controls.

## Production delta and review invariants

1. **Closed admission.** Change odin/taskcommand/run_workflow.odin and
   run_data.odin. Retain the existing .Select execution class and has_select
   flag as the compatibility boundary for bounded local data. Document their
   wider meaning. Add a distinct operation tag to Node with zero Invalid,
   Select, Batch and Transform. Map exact ds.op_id spellings to those tags
   and only those tags to evaluator operations. Refuse invalid tags at
   evaluation. No general op_of acceptance. This keeps the exhaustive
   recovery refusal in odin/runhost/session_recovery_darwin.odin:367–369,418–419,
   continuation.odin:337–354 and custody's explicit in-process class check
   in odin/taskreconcile/local/task_run_custody_darwin.odin:413–432 intact.
   The effect boundary for both additions is synchronous bytes in and out
   through the existing pure datastep import, with the same host stop poll.
   No new execution class or out-of-scope consumer edit.

2. Require the same strict plugin envelope, exact string "1", matching
   body id, safe same-row nodeFile or inline body, duplicate rejection and
   object source span of at most 262144 bytes before compaction. Freeze
   compact bytes preserving escapes and numbers. Keep the literal Select
   guard targeted by tests/task_command/check.py:60–62,353–372 exactly once.
   Branch by tag to ds.check_config(.Batch, ...) or (.Transform, ...) on
   those same pinned bytes. Use evaluate.odin:27–49,171–266 for required
   keys, literal constraints, schema and template syntax. Defer variable
   resolution until execution. Mark every such node including unused ones
   at run_workflow.odin:280–305. A bad sibling or callee forbids claim.
   Preserve service:108–147 graph depth, cache, cycle, scope and local
   placement checks and task_run_host_darwin.odin:165–178,323–328 pin handoff.
   Custody:115–153 rechecks the full active pins under the admission guard,
   including definition and payloads. Execute only the prepared node.
   Changing version, config, source or callee before claim must invalidate
   the pin. Never look up fresh config to execute a claimed step.

3. **Equivalent output.** In run_data.odin factor the checked input encoder,
   evaluator and canonical result ownership into one bounded data path.
   Keep select_array as a selector-only entry for replay and existing tests.
   In odin/cmd/noko/task_run_data_darwin.odin call the shared operation from
   the synchronous adapter. Use current variables including accepted writes,
   taskId and instruction, .Json, no join, the frozen tag and config, existing
   non-nil stop and default budgets (datastep/types.odin:14–23). Render once
   via ds.evaluate. Require .None, positive in-range length and a complete
   strict object parsed from an arena-owned copy of the exact returned bytes.
   Preserve the selector checks. Transform requires exactly value of any JSON
   type including null. Batch requires items as ordered nonempty arrays
   (outer array may be empty), batchCount equal to outer length, itemCount
   equal to the checked sum of inner lengths, both within MAX_ROWS. Permit
   only one optional extra, context or receipt, preserving its complete value
   as emitted by batch.odin:147–174. Trust the evaluator for sealing and
   schema checks. Never flatten, recompute digests of batches, or re-render
   result values. Pass canonical bytes unchanged to service:226–254 for
   acceptedOutput and SHA-256 outputDigest.

4. **Publication.** Carry the tag with the validated result. Generalize
   stage_selection to reserve count plus actual validated member count
   after overflow and paired-length checks. Replace only returned keys in
   independent parallel arrays, preserve unrelated bindings. Replace the
   publication minimum of three with a check appropriate to that validated
   shape, retaining all denial guards and rejecting empty or incomplete
   staging. Prefer passing the validated result to a shared checked helper
   and retaining selector-specific wrappers for current replay callers.
   In odin/cmd/noko/task_run_service_darwin.odin:308–410 use that helper for
   the .Select class. Evaluate convergence on staged variables, publish only
   after guarded record acceptance with no observed stop. Preserve visit
   limits, loop failure, renewal, busy retry polling, stop before child,
   child snapshot and merge only on completion. Keep the single pending
   terminal root and atomic settlement. No publication on evaluation failure,
   refused record, interruption or lost ownership. Follow existing Broken,
   cancellation, loss and rollback paths. No new durable state or authority.

   Scratch buffers and evaluator workspace die on return. Retain config,
   canonical bytes, parsed leaves and staged arrays in the job arena through
   retries. Check every allocation, append, copy and bound before use.
   Release scratch once at full capacity, return empty on failure and move
   staged ownership once. No new worker or callback lifetime.

The review basis is odin/taskcommand/proofs/TaskRun.lean:213–280
(bad_registration_prevents_start, accepted_iff, denied_preserves_bindings,
publication_preserves_counters and publication_allows_at_most_one_settlement).
These are generic over registration facts and staged values. They do not
prove the parser, operator mapping or SQLite behavior. Preserve the existing
TaskRun Quint replay, all mutants and datastep/proofs/Batch.lean greedy split
proof. No transition, algorithm, dependency or proof change is needed.

## Discriminating tests and files

* First add the table above to odin/taskcommand/run_data_test.odin and list
  new tests in tests/task_command/check.py with exact counts. Compare tag,
  frozen bytes, canonical output, staged values and committed view against
  direct ds.evaluate. Require both positive rows to fail on the parent at
  parsing and pass after repair. Include unknown/zero tag, mutated source
  after parse, escaped strings, empty batch, context, bound receipt with
  independently computed ordered digests, transform scalar/null, one-pass
  literal braces, source cap and cap+1, failing allocators through every
  acquisition, early and mid-work stop, denied publication and no aliasing.
* Extend tests/task_command/data_process.py in its existing per-binary
  private stores. Use tests/data_steps/check.py:549–575 node run as the
  independent CLI control with identical config and current variables.
  Add the two table vectors to NODE_CASES there, retaining existing cases.
  In the task harness invoke the same binary's node run separately in a
  private home with --config, --variables and --output json. Check both
  against explicit expected objects. Run compose overwriting stale rows,
  operator, then compose consuming every output key. Repeat through a
  registered nodeFile child with resumed caller, and chain batch into
  transform. Include a data step that calls a child. Use conflicting seed
  keys and check unrelated values survive. Exercise convergence and exhaustion.
* For each valid task compare dry-run against the exact typed task projection
  and unchanged files and rows. task_commands_darwin.odin:161–178 returns
  before execution. It cannot preview operator output. Check the real receipt
  and reopened SQLite executions against the ordinary result, canonical
  digest, local backend, execution order, root/child links, workflow witness,
  one reconciled attempt and outcome, version/fence and released ownership.
  Restart via fresh CLI invocations, repeat and reconcile, require unchanged
  evidence and no second execution. Exercise a terminal data step too.
* Refuse missing/numeric/wrong version, bad keys, size zero, invalid steps,
  bad schema, mixed references, inactive or foreign source, invalid unused
  node or nested callee, nonlocal placement, unknown, effectful, gather,
  command and agent nodes before writes. Keep existing selector and handover
  refusals. Test pin drift between prepare and admit using existing guarded
  test facilities where available and verify no claim. Confirm data in a
  handover suffix never becomes a supported compose continuation.
* Distinguish runtime errors from admission failures. Use a syntactically
  valid missing variable, rendered scalar for array operations and an output
  over 8,000,000 bytes with legal small config and in-bound input. For example
  repeat a whole-variable 41 kB string 196 times in batch items or transform
  input with empty steps. Check direct evaluator Limit and a smaller success
  control. Require only the preceding committed prefix, abandoned attempt,
  needsDecision and no child or subsequent bindings. Reuse data_process.py:
  204–250 SQLite triggers for cancellation before record, fence loss before
  and after, record rejection and terminal rollback. Assert cancellation
  settles once, stale owners cannot close and rollback preserves checkpoints.
  No timing races. Update only the plugin list and template qualification
  in tests/task_command/GAPS.md after evidence. No other files planned.

## Verification

Use inherited internal roots, unset ODIN_CHECK_RELEASE and take modes from
scripts/check_modes.py. Resolve the scratch root with
`mise exec -- python -B scripts/odin_paths.py` before changing HOME.
Use private run directories for HOME and TMPDIR/TMP/TEMP, synthetic inputs,
no UI, credentials, network or providers. Keep logs, binaries and generated
traces under .raven. Use odin check alone for vetting. For a focused red
then green probe run the new consumer with the baseline command recorded
above against fresh copies, or use the affected harness through the runner.
Retain fatal memory checks and safety-guide sanitizer probes for new manual
allocation. Batch compatible checks once. The sealed verify step owns this
full slice command, with no duplicate full precommit run.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/task-data-operators-sealed.json verify:safety verify:packages verify:check-modes verify:task-command-parity verify:task-reconcile verify:task-attempts verify:task-handover-packets verify:data-steps verify:step-combinations verify:cli-matrix verify:discovery
```

Record exact commit, complete log paths and terminal exits for runner,
builds, checks, probes and controls. Incomplete logs remain open. Integration
owns --all. Candidate verification and independent reviews remain pending.
