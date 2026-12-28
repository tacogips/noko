# Explicit Raven replay of Noko receipts

## Evidence and decision

Noko base `fe4e418cf8e47c1ed20891db08c3be36bdbdc1b0` pins
`vendor/raven` at `2b50b167e45c360f27a203ec8fd33de72ce8ee74`.
Move the gitlink to `2d5278b971d9545c1e4438f0f0d148f55b69f032`.
The local remote-tracking ref `origin/feature/noko-explicit-replays` resolves
to that commit and its ancestry includes `ff5530a7fd868751232e5f431c874d7caa3e8465`.
Use the immutable commit. No edits inside the dependency.

I ran a disposable comparison with the copied runner and an observation task
(`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report report.json verify:probe`).
The first scratch launch lacked the Python tool declaration and exited 1 before
the runner started. Copying the checkout's tools into the scratch manifest fixed
that. The completed runner and observer both exited 0. The complete retained log
is `.raven/design.xq4mnhj2/verify-probe.log` with adjacent `report.json` in this
checkout. The report identifies the disposable repository and its original
temporary log location. The observer printed each CLI status independently.

| Selected operation | Base bin/raven | Published CLI built from local git archive with check_modes.tool() |
| --- | --- | --- |
| Explicit trace and directory, list | 2, rejects both mappings | 0, four parts |
| Same selection, jobs 1 | 2, rejects both mappings | 0, four passed, zero failed, blocked, unresolved or skipped |
| Remove replays only, list | 2, rejects trace target | 2, same refusal |
| Select copied graphql_events.qnt without config, list | 1, missing safe | 1, missing safe with setting and candidate |

This establishes the behavior change in isolation. It does not certify the new
bootstrap, the full repository inventory or the sealed gates. The scratch CLI
digest is specific to that build. Never use it as the installed binary oracle.

## Causes and invariants

1. **Dependency limitation.** At the base, `vendor/raven/formal/replay.odin:106–138`
   filters candidates by `imports_quint` before registration and requires the
   import on a main source. Lines 138 and 159 consequently report
   `replays names no replay program` and `traces names no replay program`.
   `tests/web_editor/receipt_replay/main.odin:1–9,281–330` is a real main
   program that decodes JSON itself and replays recorded inputs against
   webeditor. Its lack of a runtime import is correct. The old bootstrap
   project test at `tests/native_raven/bootstrap.py:773–815` exercises Lean
   selection and cannot detect this gap. Add the positive regression below.
   At the new pin, `formal/replay.odin:115–165,27–39` permits a non-skipped,
   non-test main source in the exact configured directory when its nonempty
   models list names discovered machines. Trace routing alone never registers
   a program. Preserve the implicit import rule and the negative control.
2. **Stale check after upgrade.** Base `vendor/raven/formal/discover.odin:398`
   emits only the missing invariant. The new lines 396–407 and
   `formal/invariant_hint.odin:15–21` append guidance for an absent default.
   `odin/eventquery/graphql_events.qnt:140` declares `inv`. Raven must never
   silently substitute it for `safe`. The old exact line in
   `tests/native_raven/bootstrap.py:829–835` fails against the observed new
   diagnostic. In `test_noko_project_inventory_refuses_unresolved_sources`
   require this entire line, including its original prefix, with exit 1,
   the existing inventory counts condition and all other exact findings intact.

```text
unresolved   odin/eventquery/graphql_events.qnt: has init and step but no invariant safe. Set models.odin/eventquery/graphql_events.qnt.invariant in raven.json. Candidate to review: inv
```

## Pin and artifact contract

Update `scripts/raven-setup.py:21` and the independent PIN literals in
`tests/build_paths.py:14`, `tests/native_raven/bootstrap.py:18` and
`tests/native_raven/dependency.py:14` together with the gitlink. Stage the
gitlink before bootstrap because setup checks the index at lines 63–78 and
128–133. A partial update rightly fails exact index, HEAD or receipt checks.
Keep OLD, PREVIOUS_PIN and REFERENCE controls. No change to the submodule URL,
build recipe or task graph. The two Raven revisions have identical mise.toml
and Noko's ordered sources at `mise.toml:104–117` already prefix those patterns
with `vendor/raven/`, including formal/*.odin. Keep exact list equality.

Use the standard bootstrap. Its lines 156–187 and 327–351 compare tracked
input bytes, compiler path, digest and version, mode, recipe, checkout, pin
and executable digest, and recheck inputs before publication. Preserve strict
reuse refusal, source omission, stale pin and executable, alias, worker pair,
placement, upgrade, concurrent publication and override controls. Retain
`assert_pinned` and both build path tests. For the new regression require the
actual root receipt pin and checkout and both installed and active executable
SHA-256 values equal to the receipt. Use absolute paths and remove
`NOKO_RAVEN_DIR` from the child environment. Never select Raven from PATH.

## Regression in tests/native_raven/bootstrap.py

Add a NativeBootstrap test alongside test_project_verify. Use setUp's private
project, HOME, output root and command helper with logging. Initialize a local
Git project. Make real copies at the same relative paths of the entire
`odin/webeditor` and `tests/web_editor/receipt_replay` directories and the single
saved trace below. Preserve relative imports. Provide the runner's offline
Rust evaluator cache by copying rust-evaluator-v* from the check's isolated
HOME/.quint into the fixture HOME/.quint before execution
(`scripts/migration/run_checks.py:455–459`). Resolve the pinned Quint and Odin
from the mise environment. Missing tools must fail. Write only the private
project's raven.json.

```json
{
  "version": 1,
  "models": {"odin/webeditor/receipts.qnt": {"steps": 40}},
  "traces": {"tests/web_editor/receipt-crossed-project.itf.json": "tests/web_editor/receipt_replay"},
  "replays": {"tests/web_editor/receipt_replay": {"models": ["odin/webeditor/receipts.qnt"]}}
}
```

First omit only the replays key. Run the list command below and require exit 2
and the exact stderr line
`raven: raven.json: tests/web_editor/receipt-crossed-project.itf.json: traces names no replay program: tests/web_editor/receipt_replay`.
Restore the full object. Run from the fixture with the checkout's bin/raven
for inventory and .raven/raven for execution. Pass both selectors together.

```sh
"$installed" verify --list tests/web_editor/receipt-crossed-project.itf.json tests/web_editor/receipt_replay
"$active" verify --jobs 1 tests/web_editor/receipt-crossed-project.itf.json tests/web_editor/receipt_replay
```

Require exit 0 for each and the exact ordered inventory below. Listing must
leave .raven, _apalache-out and the private output root absent.

```text
build        tests/web_editor/receipt_replay
model        odin/webeditor/receipts.qnt (simulate 1000x40, 10 runs)
replay       tests/web_editor/receipt_replay (odin/webeditor/receipts.qnt)
replay       tests/web_editor/receipt_replay (1 checked-in trace)
raven verify: 4 parts, 0 skipped, 0 unresolved
```

For execution also require four distinct anchored ok rows for the build,
model, generated replay with that model path and saved replay with that trace
count. Allow variable timing. Require the exact final summary
`raven verify: 4 passed, 0 failed, 0 blocked, 0 unresolved, 0 skipped`.
The model step checks simulation and named run outputs before replay
(`vendor/raven/cli/verify_steps.odin:108–134`). The receipt invariant
at `odin/webeditor/receipts.qnt:145–164` includes immutable sealed slots,
ordered rows and evaluations bounded by issues. The crossed-project run
expects corrupt_storage. This is bounded simulation and replay, with Raven's
simulation-only notice. It proves neither exhaustive safety nor coverage of
other Noko replays. Leave all default verification, proofs, mutations and
unresolved sources in place. No root raven.json, exclusions or binding edits.

## Verification

The implementation can probe the changed bootstrap via the runner with
`--jobs 1 verify:native-raven-bootstrap` if needed. The sealed verify step
runs the following batch once with ODIN_CHECK_RELEASE unset.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/explicit-replays-checks.json verify:native-raven-bootstrap verify:native-raven-paths verify:native-raven-dependency verify:packages verify:check-modes verify:safety verify:migration-ledger
```

The dependency gate stages the exact local pin independently, runs native
helper checks, parity, mutants, build path and run edge tests, formal Odin
tests including invariant guidance, and the FIFO control. Preserve the
original failure even if a diagnostic retry passes. The Noko bootstrap gate
executes the new regression, inventory, build path and negative tests.
Record final runner and task exit codes, full log paths and checked commit.
Only finished evidence counts. The coordinator owns --all at integration.
