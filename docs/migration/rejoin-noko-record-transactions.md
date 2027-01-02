# Rejoin scoped records transactions

Design for HEAD `771dab176d7b599e099922d73a8ef29181a63d4c` (H) and reviewed
`b8cb1df972bc68fa0aa52544a9ff6b1a9f3cb9a0` (T). Their merge base is
`cf847754f3110cf85b8a46cd2db41c02bc112acb`. Retain T's
`docs/migration/noko-record-transactions.md` as the domain contract, including
its limits, recovery cases and proof obligations. The rejoin adds the routine
gate. No local early design, review reports or open findings were present.
No dependency revision or central ledger change is needed.

## Reproduction

The complete foreground probe logs are inline at
`docs/migration/rejoin-noko-record-transactions.md#reproduction`. All three
ran on H. These are integration and source diagnostics only. No suite ran.

1. `git merge-tree --write-tree --name-only HEAD b8cb1df972bc68fa0aa52544a9ff6b1a9f3cb9a0`
exited **1**. Complete output follows.

```text
59c3ae7c97f45ce97780b6abc00bdfd4fd9ee2fc
tests/state_steps/check.py

Auto-merging mise.toml
Auto-merging tests/state_steps/check.py
CONFLICT (content): Merge conflict in tests/state_steps/check.py
Auto-merging tests/state_steps/mutations.py
```

2. Isolate the first import in the combination fixture layout by giving H's
source a synthetic staged path without a routine directory. This reproduces
the missing dependency without compiling, staging or executing a case. The
probe exited **1**. It tests only the first exception.

```sh
mise exec -- python -B -I - <<'PY'
from pathlib import Path
p = Path("tests/state_steps/check.py")
exec(compile(p.read_text(),str(p),"exec"),dict(__name__="state_checks",__file__=str(Path(".raven/completion/stage")/p)))
PY
```

```text
Traceback (most recent call last):
  File "<stdin>", line 3, in <module>
  File "tests/state_steps/check.py", line 36, in <module>
    from bound import approve as approve_routine  # noqa: E402
    ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
ModuleNotFoundError: No module named 'bound'
```

3. The admission table probe exited **1**. Complete command and output follow.

```sh
mise exec -- python -B -I - <<'PY'
from pathlib import Path
import re
s=Path("odin/statestep/types.odin").read_text().split("op_id ::")[1].split("op_of ::")[0]
ids=re.findall(r'return "noko/([^"]+)"',s)
missing=[x for x in "durable-queue snapshot-store snapshot-scan snapshot-rotate write-intent-store".split() if x not in ids]
print(len(ids),missing)
raise SystemExit(bool(missing))
PY
```

```text
25 ['durable-queue', 'snapshot-store', 'snapshot-scan', 'snapshot-rotate', 'write-intent-store']
```

## Resolution and regression criteria

**One textual conflict in the check harness.** In `tests/state_steps/check.py`
both branches insert imports immediately after ROOT at base line 34.
H:35–36 provides the independent approval issuer used at H:572.
T:35–38 puts HERE first so a caller loading by path can resolve the two
sibling modules. T:477–483 and 609–619 require both modules, including the
observer-only case. The generated tree above has markers at lines 35–43.
Neither feature supersedes the other. Resolve just that block with T's HERE
insertion, comment and both imports. Move H's issuer dependency into
`case_routine` as described below. Keep the merged body including process,
one_case, noko_cases and all previous branches. Check the resolved working
file for markers and import it by path. After sealing, T must be an ancestor
and the same merge-tree command against T must exit zero without conflicts.
The original pair of immutable commits will always conflict.

**A check dependency error even with both import blocks concatenated.**
H `tests/step_combinations/check.py:39–43,51,107` executes the state module
by path to use only private_base. Its mutation stage at
`tests/step_combinations/mutations.py:23–34` plus
`tests/command_steps/mutations.py:76–86` copies state_steps and its shared
dependencies but no routine issuer. An unconditional bound import breaks
the unedited control before its assertion. In `case_routine`, before making
any changes, use the existing importlib.util pattern from check.py to load
`ROOT / "tests" / "routine" / "bound.py"` by exact path under a distinct
module name and assign its approve to local approve_routine. Do not add a
global routine search path, catch import failure or skip any case. The
issuer must be available whenever that case runs. This also avoids choosing
a different installed bound module. Keep T's transaction_recovery import
of transactions and its deferred workflow_owner load (T:13,23–24).

For the regression use a **real** combination stage with its copied siblings,
not the synthetic missing tree in probe 2. In a fresh isolated interpreter
load the staged combination check by path without the source tree on
PYTHONPATH. Require statec.private_base callable and the two transaction
modules from that stage. No call to process is needed from this importer
(the path loader does not register state_checks in sys.modules). The old
eager import fails before these assertions. Require the unmodified combination
controls to run and every mutant to fail for its named reason. Independently
run the real state harness through its existing noko mode. Preserve
H:560–585 including refusal of opt-in from either source, unmet condition,
unapproved completion, visible opt-in and unchanged record and approval
inode. H `odin/statestep/host/routine_darwin.odin:150–151,345–350` exposes
the stored flag and checks both inputs. No state grant authorizes catalog
deactivation. Keep the killed receipt replay too.

**Missing product operations on H.** H `odin/statestep/types.odin:11–18,33–68`
has 25 IDs. H `odin/flowplan/records.odin:28` rejects all five missing IDs
before lowering. Restore T's entire production and test delta. T's exact
appended rows at `types.odin:61–65,87–89,101–103` justify 30 entries without
changing any existing ordinal. Repeat probe 3 for `30 []` and exit zero,
then require operation_ids_round_trip, effect_table_is_fixed, schema and
grant negatives and the six transactions.CASES through driver and CLI.
A valid queue, snapshot or intent journey cannot pass H's admission.
Keep the following properties of T.

* Flowplan calls check_transaction after check_config (records.odin:48–52).
  Pure statestep validates literal coordinates and closed action shapes.
  The host rechecks rendered data and exact queue, snapshot or intent
  allowances before storage. Only scan and literal loads are new reads.
  Keep grant sealing, rejected substitutions, no owner on denial, and
  guarded HTTP and non-durable refusals. Preserve H's unrelated publication,
  input EOF handling on success and failure, and configured grant.model.
* Keep memory decisions pure. A claimed FIFO front excludes a second claim,
  stale snapshot heads cannot replace current values, scan and rotation
  respect pins, and staging protects the selected live intent. Preserve
  owner and reference checks, exact bytes and corruption refusals.
* T `odin/statestep/host/records_darwin.odin:92–210` retains private directory
  checks, noncreating lookup, no shared KV for transactions, bounded lock
  retries and cancellation. Keep the late lock test. In the same directory
  `transactions_darwin.odin:449–465,478–540,557–583` holds one owner through
  replay and publication. Validate before staging, archive the previous
  receipt, write unreachable spare data, then conditionally publish manifest
  and receipt together at the observed revision. Preserve Lost on ambiguous
  publication, copy outputs before arena teardown, and close and reap on
  every acquired path. No new allocator, callback or thread boundary.
* Keep all six Transactions.lean theorems covering stale and existing
  deliveries, archival lookup, publication with receipt, prior receipts
  and reachable slots. Keep transactions.qnt safe (reachableUnchanged,
  receiptsSurvive, onePublication), both directed runs and seeded exploration.
  These abstract properties require separate native evidence for cuts,
  dropped replies, interposed deliveries, replay, locks and child cleanup.
  Retain transaction_recovery.run and the existing state_step production replay.

## Files and merge procedure

Only the implementer starts `git merge --no-ff --no-commit b8cb1df972bc68fa0aa52544a9ff6b1a9f3cb9a0`
if T is neither an ancestor nor already MERGE_HEAD. Inspect any existing
merge first. Continue the same merge on retry. Leave staging and commit to
automated verification. Do not replace either tree wholesale.

The preview differs from T on only three of T's 27 changed paths.
The only hand edit is `tests/state_steps/check.py` above. Verify the other
two automatic unions against H and T.

* `tests/state_steps/mutations.py:19–29` in the preview stages data_steps,
  state_steps, workflow_owner, routine/bound.py and check_modes.py.
  Keep observer_only, M1–M12 and M13–M16 for FIFO exclusion, stale head,
  copied owner and split receipt. Require clean baselines and specific
  assertion failures, never import or build errors as mutation evidence.
* `mise.toml` must differ from H by T's four proof/model commands only
  (preview lines 7227–7230). Preserve all dependencies, package checks,
  filtered counts, both process invocations, routine checks, mutation logs,
  verify:apple-effects, and H's odin check conversions.

The remaining paths should match T byte for byte. Brace lists denote files.

* `docs/migration/noko-record-transactions.md`
* `odin/flowplan/{records,records_test}.odin`
* `odin/memory/{intent,queue,queue_test,snapshot_values}.odin`
* `odin/runhost/records_grant_test.odin`
* `odin/statestep/{config,config_test,transactions,types,types_test}.odin`
* `odin/statestep/host/{host_darwin,host_darwin_test,intent_darwin,queue_darwin,records_darwin,snapshot_darwin,transactions_darwin}.odin`
* `tests/state_steps/{Transactions.lean,transaction_recovery.py,transactions.py,transactions.qnt}`

## Verification ownership

Before handoff inspect `git diff HEAD --stat`, `git diff HEAD --check` and
`git diff HEAD -- mise.toml tests/state_steps/mutations.py`. Inspect the
working copy even if the index is still unmerged. Require no conflict markers.
For focused import feedback use the following from the checkout with
ODIN_CHECK_RELEASE unset. Use only the inherited internal roots and offline
tools. The temporary stage is private and removed on exit.

```sh
mise exec -- python -B -I - <<'PY'
import importlib.util as util
import os, pathlib, subprocess, sys, tempfile
def load(name, path):
    spec = util.spec_from_file_location(name, path)
    module = util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module
root = subprocess.check_output([sys.executable, "-B", "scripts/odin_paths.py"], text=True).strip()
with tempfile.TemporaryDirectory(prefix="run.", dir=root) as d:
    os.environ.update(HOME=d, TMPDIR=d, TMP=d, TEMP=d)
    stage = load("controls", "tests/step_combinations/mutations.py").stage(pathlib.Path(d), "clean")
    probe = """
import runpy, pathlib
s = runpy.run_path("tests/step_combinations/check.py")["statec"]
assert callable(s.private_base)
for m in (s.transactions, s.transaction_recovery):
    assert pathlib.Path(m.__file__).resolve().parent == pathlib.Path("tests/state_steps").resolve()
"""
    subprocess.run([sys.executable, "-B", "-I", "-c", probe], cwd=stage, check=True)
PY
```

No exploratory batch. Use scripts/check_modes.py and odin check alone for
any necessary type or vet probe. Every program gets a private HOME. Keep
verification artifacts under .raven. The sealed verify node runs once with

```sh
mise exec -- python -B scripts/migration/run_checks.py test:flowplan test:runhost verify:step-combinations verify:workflow-http verify:safety verify:check-modes verify:state-steps verify:memory-snapshots verify:memory-records verify:memory-history verify:memory-retention verify:service-records verify:routines
```

Record sealed SHA, command, terminal status and complete log paths. Preserve
all release gates. Only the integration coordinator runs the runner with
`--all`. If a ledger input is stale, report the exact ledger row, expected
and observed inputs, affected commit and full failure log for independent
reconciliation. Leave the ledger unchanged.

Design inventory check on H, `mise exec -- python -B -I -`, exit **0**.
Compared the incoming Git paths and expanded file list with slice.json,
matched the ordered task list and compiled the embedded Python snippets
for syntax only. Complete stdout below, empty stderr.

```text
27 incoming paths and 13 checks match. Python probe syntax OK.
```
