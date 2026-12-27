# Conversion staging after dependency waves

## Failure and verdict

At 4e3b8d36b071fe3f65bdefcfe582ba480433c2ba the defect is in
`tests/workflow_convert/check.py:360–361`. The deletion control still expects
only data, git and plugin. Merge cbe14e32 introduced a fourth production
import in `odin/flowplan/dynamic.odin:8`. The scanner found it correctly.
The message “a copy without datastep was accepted” describes the wrong
failure. The copy was detected as broken, with an unexpected inventory.

I reproduced this on the slice base with a focused offline Python probe
through `mise exec -- python -B`. With a private HOME and temporary directory
and RAVEN_RUN_DIR under .raven, load the gate with runpy.run_path, call
stage on a fresh directory, inspect missing_imports and the staged import
lines, then invoke check_controls without running main. Clean returned
`[]`. The earlier simulated call timeout and mutant failure were consumed
by check_calls. The uncaught SystemExit came from line 360 after deleting
only the staged datastep directory. Exit 1, complete probe log at
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r1-repair-convert-inventory-88a59eebdaad742b/completion/design-inventory.log`.
This reproduces the terminal failure in the separate integration run at
9890a960 (verify:workflow-convert exit 1, task log
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r1-final-verdict-shell-67982b21e7db73fa/checks.so_vlr4w/verify-workflow-convert.log`).
Neither result establishes a pass for subsequent controls.

## Why the product is correct

`docs/migration/retained-dependency-waves.md:53–54` requires preservation
of positional batch receipts. A partial report can lose positions and
cannot supply the full gather input. Plan validation calls check_dynamic
at `odin/flowplan/plan.odin:142`. At `dynamic.odin:135–138` the combination
of Collect_Partial, a Data join and `u32(ds.Op.Gather)` returns Invalid_Policy
in the graph phase. The import identifies the operation using its owning
package's enum. The existing discriminator in
`odin/flowplan/dynamic_test.odin:204–210` expects the same positional plan
to compile under collect-all and fail under collect-partial. Keep that
rule and test intact. Flowplan already depends on datastep. No package,
ownership, runtime, proof or vendor change is needed.

## Exact inventory

The invariant is equality of the entire ordered list of unresolved
source/import pairs, including multiplicity. At check.py:130–159 stage
copies workflowconvert including tests and omits proofs and test files
from dependencies. The scanner starts at workflowconvert, visits each
reachable package directory once and scans its immediate Odin files in
sorted order. Both emit.odin:10 and convert_test.odin:12 reach flowplan.

An independent read of the import declarations in these immediate files
gives the following relative edges, counting each source occurrence.

| Package | Targets and counts before deletion |
| --- | --- |
| workflowconvert | workflowcli 6, flowplan 2 |
| flowplan | agentaccess 3, datastep 4, statestep 2 |
| statestep | cachepolicy 3 |
| workflowcli, agentaccess, datastep, cachepolicy | none |

All targets except datastep still have sources after deletion. The four
affected files under `odin/flowplan/` each declare `import ds "../datastep"`
once, in this order.

| Source | Use |
| --- | --- |
| data.odin:6 | ds.Op at line 9 |
| dynamic.odin:8 | ds.Op.Gather at line 136 |
| git.odin:7 | ds.Input_As at line 14 |
| plugin.odin:7 | ds.Input_As at line 17 |

The other flowplan occurrence in plugin_test.odin:6 is excluded by stage.
Nested directories are never globbed recursively. A read-only comparison
against the pending r1-retained-change-evidence tree found only core:mem
and core:strings added in flowplan/change_tracking.odin among these files.
Neither is relative. Include no pending input in the expectation. Recheck
the declarations if upstream changes these inputs before sealing.

## Bounded repair and regression

This document is the only design edit. The implementation changes only
`tests/workflow_convert/check.py` around lines 352–361.

* Keep the real stage and deletion. Factor the assertion into a small
  local function taking the observed list. Build the fixed expected list
  with the existing format `odin/flowplan/{name}.odin: ../datastep` and
  literal tuple `("data", "dynamic", "git", "plugin")`. Use require with
  direct list equality and a distinct inventory mismatch message showing
  expected and actual. Read missing_imports(broken) once and pass it to
  this function outside any exception handler. This is the red-to-green
  case. Never derive expected entries from the scanner or source at runtime.
* Exercise the same assertion with copies of that validated result.
  Omit index 1 to reproduce the old three entries. Separately replace
  index 1 with `odin/flowplan/dynamic.odin: ../statestep` while preserving
  length and file order. Also append a duplicate of the dynamic row.
  For each, catch SystemExit only around that assertion, require the
  inventory mismatch prefix, and fail in the else branch if accepted.
  These witnesses catch accepting the old subset, counting files without
  checking targets and ignoring surplus occurrences. Exact equality also
  rejects reordered rows, unrelated sources and any other missing edge.
* Leave stage, IMPORT, missing_imports, clean and mutant closure checks
  (lines 172 and 242), recorder cases, all five mutations, dependency
  checks, proof and runtime gates unchanged.

## Verification

During implementation the focused check_controls probe above should
return normally with all three mismatches rejected. No Odin compilation
is needed for this probe. Keep ODIN_CHECK_RELEASE unset and preserve
the existing check_modes selection and private run directories.
On the sealed implementation commit run the slice once in the foreground.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:workflow-convert verify:check-modes
```

Require runner exit 0 and both finished task records with exit 0 and
complete log paths in `.raven/completion/checks-run.json`. Record the
checked commit and logs. Keep any later failure open. No duplicate full
precommit run. The coordinator owns the complete integration suite.
