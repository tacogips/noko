# Conversion staging after mixed Gather

Base `3feec66f450654dcdbea23de17c3f126799581ca`. The defect is in
`tests/workflow_convert/check.py:360`. Its four-file expectation predates
the mixed plan validator. Keep the product and the import walker unchanged.

## Why the fifth import is required

[Mixed Gather dispatch, section 1](mixed-gather-dispatch.md) requires a
JSON Batch source and terminal Gather around the two distinct worker roles.
`odin/flowplan/plan.odin:142` calls `check_mixed`. In
`odin/flowplan/mixed.odin:115–141` it rejects a wrong topology or operation
with `.Invalid_Policy`. Lines 126–128 specifically compare against
`ds.Op.Batch`, `ds.Input_As.Json` and `ds.Op.Gather`. Line 3 supplies the
file-local alias. Removing it would break compilation even with all four
other imports present.

The staging invariant is one diagnostic per unresolved relative import
occurrence in each reachable source, in walker order. An intact copy has
none. `tests/workflow_convert/check.py:129–159` copies the converter and
its dependencies, excluding dependency tests and proofs. The converter
directly reaches flowplan through `odin/workflowconvert/emit.odin:10`.
The walker visits each folder once and scans sorted immediate Odin files.
Deleting only the staged datastep directory at lines 357–359 leaves these
five imports, each spelled `import ds "../datastep"`, in this order.

| Source under odin/flowplan | Import line | Example use |
|---|---:|---|
| data.odin | 6 | 46, check_config |
| dynamic.odin | 8 | 149, Op.Gather |
| git.odin | 7 | 97, check_config |
| mixed.odin | 3 | 126–128, Batch, Json and Gather |
| plugin.odin | 7 | 17, Input_As |

The staged source scan found no other references to that relative path.
`plugin_test.odin:6` is excluded by staging. With no other package removed,
each row contributes exactly `odin/flowplan/<name>.odin: ../datastep`.

## Baseline evidence

Focused offline probes used private scratch and HOME, with release mode unset.
Complete logs relative to this checkout are under `.raven/completion/`.

* `convert-inventory.log` exited 1. Loading the unchanged gate with
  `runpy.run_path` and calling `check_controls()` reached line 367 and
  failed with the four expected rows versus the five above. The clean scan
  returned an empty list. The earlier timeouts are scripted children in
  `tests/workflow_fixture.py:53–96`. Both initial type checks exited 1
  because this compiler rejects the build flag `-o:none` on `check`.
* `convert-typecheck.log` exited 0. On a fresh `stage(tree)`,
  `odin check "$tree/odin/flowplan" -no-entry-point` exited 0. Repeating
  after blanking just line 3 of the scratch mixed.odin exited 1 with
  undeclared `ds` at exactly lines 126, 127 and 128.

## Implementation and regression

Change only `tests/workflow_convert/check.py` besides this design.

1. At line 360 keep the literal independent expectation and insert
   `"mixed"` between `"git"` and `"plugin"`. Keep exact ordered list
   equality at line 364, including multiplicity, file and target. Never
   derive the expectation from the scan.
2. In the existing witness loop at lines 368–377 add
   `("omitted mixed import", observed[:3] + observed[4:])`. This recreates
   exactly the old four rows. Also substitute an unrelated source at the
   same position with `observed[:3] + ["odin/flowplan/other.odin: ../datastep"] + observed[4:]`
   to catch a count-only or target-only comparison. Both must raise
   `SystemExit` with the existing `FAIL missing import inventory mismatch:`
   prefix. Keep the omitted, redirected and duplicate dynamic witnesses,
   the clean-copy assertion, all five mutants and every other control.

Before repair the real deletion fails and the old four rows satisfy the
stale predicate. After repair only the precise five rows pass and both new
witnesses fail for the named reason. The gate must continue through units,
mutants and process cases.

## Acceptance

Run once on the sealed implementation commit with `ODIN_CHECK_RELEASE`
unset and inherited recovery paths. Keep the runner's final status and
complete per-task logs.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:workflow-convert verify:check-modes
```

Both tasks must exit zero. These gates remain pending. The coordinator owns
the full integration run.
