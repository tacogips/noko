# Odin port review loop

Run from the repository root with the reference tree and pinned toolchain prepared.

```sh
sh .riela/workflows/noko-flowapi/prepare.sh
python3 -B scripts/migration/run_workflow.py noko-flowapi
python3 -B .riela/workflows/noko-flowapi/routes.py
```

The last command checks the happy path, rejection at each review, failed
verification, both proof failures and exhaustion without acceptance.
Run one writer at a time. The coordinator waits for the terminal result and
starts a fresh session at `design-revision` after a proof handoff. The new
session must pass independent design review and record a new snapshot before
implementation. To restart manually with the failed gate log, run:

```sh
python3 -B scripts/migration/run_workflow.py noko-flowapi --entry-step design-revision --previous-log .raven/PROOF-LOG
```

A direct Riela invocation stops at the terminal handoff and reports the gate
log and revision entry; use the coordinator to continue. Existing snapshots
are immutable. The routes command remains available for offline checks.

gpt-6.3-astra drafts the initial design and the initial Lean proof. gemini-4-neon independently reviews the design and proof (P0/P1 only); a separate gemini-4-neon design-revision step authors any necessary fixes before a fresh review. The
record and recheck commands in `scripts/verify-design.sh` bind approval to
the reviewed files for this session. Inspect the record and recheck logs in
`.raven` on failure. Run `sh scripts/watch-proof.sh flowapi` in a separate
terminal when the revision author needs compiler diagnostics.
gemini-4-neon design-revision revises rejected designs for a separate fresh review. claude-sonnet-5-6 then implements,
tests, and handles failed checks or review findings. The command node saves
the latest result in `.raven/noko-flowapi-check.log`. gemini-4-neon inspects the evidence
and the source. Only explicit approval reaches the terminal step. Require
both a completed run and `rootOutput.accepted == true`. The default execution
budget is 22 steps including retries with an eight-hour wall clock limit. On exhaustion, inspect the last log and
review before resuming. Infrastructure failures require separate diagnosis.

The workflow does not publish changes or launch the GUI.
