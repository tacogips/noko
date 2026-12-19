# Riela migration queue

Run the recovery kernel, durable journal and CLI integration in order.
Start with a fresh checkout, pinned submodules and full history.
Set RIELA_SOURCE to a local clone of Riela if it is outside ../riela.
Run from the repository root.

```sh
sh scripts/migration/start.sh
```

All Codex steps use medium reasoning effort. Astra 6.3 drafts the initial design, Sol 6.2 reviews the design and the final changes, and Terra 6.1 implements and tests.

The queue holds a checkout lock and records one JSONL log per session
under .raven/durable. Existing designs and rejected drafts go to Sol 6.2
at `design-revision` before a fresh review. A session retry cannot
return to Astra.
Terra 6.1 revises failed implementations. Sol 6.2 reviews the resulting code.
Only a completed session with a positive acceptance result advances.
The queue gives each session its own scratch directory under the
checkout-hashed run directory. Keep probes in TMPDIR and persistent evidence
in Raven. The queue owns scratch cleanup. A failed Codex session whose final
events identify a refused temporary-run cleanup trap gets one fresh attempt
per package per queue invocation. The replacement session never executes the
refused command. Sol revisits the design and each approval and verification
gate runs again. A second refusal stops the queue for inspection. Other
adapter failures and unrelated paths do not qualify for that shortcut.

An explicitly failed run_result is retried after a minute. On a missing
result or truncated final record, the queue checks the local Riela session
and its execution lock. It waits while the lock is held, a status query
fails or input is suspended. After a crash it confirms an unowned running
session twice before restarting. A new attempt starts at design revision
or design review, with increasing delays from 15 seconds to five minutes.
Cancellation stops the queue. A missing session ID is recoverable only
after the queue has reaped its own child. An identity mismatch requires
inspection. A completed status alone never counts as acceptance.
Check the log and live process before any restart. There is no automatic
commit, merge or deployment. The coordinator verifies each candidate
against the current migration branch and integrates it separately.

## Independent lanes

Use separate checkouts so each proof gate, log, generated plan and command
has a single writer. The default is `durable`. Launch the other two with
`NOKO_LANE=authoring sh scripts/migration/start.sh` and
`NOKO_LANE=providers sh scripts/migration/start.sh`. Each advances through
three reviewed packages. Merge the pure contracts first. When combining host
changes, rerun the complete CLI and loopback regression matrix on the merged
tree. A green branch does not cover a competing change to the same adapter.

## Reference coverage

Each invocation exports separate Noko and Riela trees below .raven/durable
after taking the lock. The log gives both commit IDs, document counts and
paths. The launch fails on any missing or changed document listed in
[references.tsv](../../docs/migration/references.tsv) or
[riela.tsv](../../docs/migration/riela.tsv). Run
`mise exec -- python -B scripts/migration/test_evidence.py` to exercise
corruption, missing files and restoration on disposable exports.

For each package use [the plan](../../docs/migration/README.md) to select
operator journeys. Link the historical requirement, proposed replacement,
actual caller, fixture and result. Preserve the user outcome when replacing
old wire formats, commands or storage layouts. Keep unsupported journeys
open across lane approvals. The four queues cover recovery, authoring and
agent routing and subscription windows. Connectors, remote workers and operator surfaces have separate
acceptance criteria.

Use `NOKO_LANE=quota sh scripts/migration/start.sh` in a fourth checkout
for agentquota. Its public fixture consumer can run independently of the
per-turn ledger. Keep this checkout off the CLI and service files until
the [consumer checks](../../docs/migration/implementation-order.md#agentquota)
can run on the combined branch.

When a finished step is followed by an explicit session wall-clock failure,
the next Riela session resumes design if necessary. For all later steps it
repeats design review and the proof gate to bind the current sources to
the new session before implementation or verification. An interrupted coordinator can
recover the same four terminal records from the newest package log after
taking the checkout lock. A timeout while reading a live process does not
qualify. Test with `python3 -B scripts/migration/test_expiration.py`.

## Verification inputs

Each command in the verification step must finish with the same package
files, modes and SHA-256 digests as at entry. This includes untracked tests
and fixtures. The first line of the check log identifies the input manifest.
Keep generated reports under `.raven`. A mutation control must restore its
inputs within its command. Changes made and reverted inside one command
are invisible to this check. Compare the manifest again before integrating
a reviewed result if the checkout has since changed.
Run `python3 -B scripts/migration/test_verify.py` for the offline controls.
