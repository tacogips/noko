# F2 · Late device approval across restart

## Parent and verdict

At `7fff30c695603d70633813d55ecbfeac1e9ba495` the defect is missing process evidence in
`tests/web_auth_device/check.py`. In `exchange`, the only helper calls are
`grant(first, "kim")` at 215 and `grant(third, "lee", "revoke")` at 253.
Lines 226–229 cancel `second` and immediately check poll and info. Lines 244–255
restart with `third` pending and check replay of `first`. No helper invocation
ever targets the cancelled ID, and no observation of that ID crosses restart.
The success-only wrapper at 165–168 discards both output streams.

Thus a helper that reported success only on late approval of a cancelled row
would pass every existing exchange assertion. So would a restart that reopened
only cancelled rows. This is a coverage failure independent of the gate result.
No product failure is established. The earlier allocation issue in the handover
does not explain this gap.

## Reproduced parent blocker

The foreground parent command below finished on clean HEAD as recorded in
`.raven/completion/restore-device-cancel-parent.json`. Runner exit 1,
shared builds and verify:packages exit 0, verify:web-auth-device exit 1.
Lean and the in-memory tests exited 0. The local suite ran 11 tests with
one failure. The gate stopped before Quint, mutants and loopback. The
missing A calls above are a source finding. No parent HTTP result or
executed mutation is claimed.

* Build log `/Volumes/NVME 4TB/builds/raven/r1-restore-device-cancel-a2d3b9ea55f9c1eb/checks.1e2s48al/builds.log`
* Task and stage index `/Volumes/NVME 4TB/builds/raven/r1-restore-device-cancel-a2d3b9ea55f9c1eb/checks.1e2s48al/verify-web-auth-device.log`
* Failed stage, exit 1, `/Volumes/NVME 4TB/builds/noko-slices/r1-restore-device-cancel/.raven/web-auth-device-logs._1fohane/11-test-odin-webdevice-local-debug.log`

The failing check is `a_second_preflight_keeps_the_writers_lock` in
`odin/webdevice/local/store_darwin_test.odin:188–207`. Its subprocess at
176–183 sends `BEGIN IMMEDIATE; ROLLBACK;` together. On this host
`/usr/bin/sqlite3` 3.54.0 reports only the secondary error
`cannot rollback - no transaction is active` three times, matching lines
197 and 203 twice. Both free probes succeeded. The failed BEGIN left no
transaction to roll back and the last diagnostic masks the reason for
refusal. This is a check defect. The observed nonzero exits alone cannot
establish that the lock was held.

Separate prerequisite for the store test owner, outside this slice's write
scope: send only `BEGIN IMMEDIATE;` at line 177. The one-shot child closes
its connection on exit, releasing any acquired transaction. Keep the process
error and locked diagnostic assertions and all five observations. The same
test must show free success, three locked failures including both preflight
modes, then free success. Any different BEGIN error remains a failure.
Do not accept rollback text, bypass the native suite or edit the gate.
After independent repair, rerun the same command with a fresh parent stage
on the repaired baseline before applying the exchange change, recording
the new revision and complete evidence. Until then process reproduction
and acceptance remain open.

## Invariant for independent review

For a live pending A, once a cancel with its own secret commits, approval of
that same ID by a valid user must return Expired. A stays cancelled, with no
user and no token returned, even across a clean reopen of the same origin and
store. A different live pending B stays pending through both attempts and can
then be approved and collected exactly once. The distinguishing event is the
committed cancellation. Neither elapsed time nor a wrong ID may explain refusal.

* `odin/webdevice/proofs/DeviceAuth.lean:88–101,129–142` gives
  `terminal_dominates` and `cancel_dominates`. These cover decisions on records.
  Persistence, helper arguments and HTTP responses need separate evidence.
* `odin/webdevice/webdevice.odin:137–166` restricts approval and info to live
  pending records and consumes a live authorization once. Keep the controlled
  cancellation and deadline-equality cases in `odin/webdevice/webdevice_test.odin:65–85`.
* `odin/webdevice/local/store_darwin.odin:454–471,499–535` loads by exact ID,
  writes approval only on success, generates a token only for an authorized poll
  and commits cancellation. Lines 33–37 and 287–316 allow the clock watermark
  to advance on refusals. Compare specific device rows, never whole file bytes.
* This fixture sets only the device root (check.py:42–63).
  `odin/webhost/device_darwin.odin:62–76` supplies no issuer without accounts.
  No session for A means no authorized or consumed A, no assigned user and no
  token in any A reply. There is no sessions table here to count. This proves
  neither account sign-in nor concurrent redemption.

## Implementation after design approval

Change only `tests/web_auth_device/check.py` in addition to this design.
Extend `exchange` in place. Keep every existing request, assertion and cleanup,
including wrong-secret cancellation, plaintext checks, origin pinning, first
replay and third's revoked 401 then 410. Leave product, helper, gate, admin,
passkey, UI and device_approve fixtures unchanged.

1. Factor the bounded subprocess call out of `grant`, preserving the private
   environment, store, working directory, stdin, timeout and optional revoke.
   Return the captured result. Keep success checks for existing calls.
   For late approval require exactly exit 1, stdout `b"Expired\n"`, empty
   stderr and the saved A ID at argv index 2. The helper at
   `tests/web_auth_device/approve/main.odin:13–24` exits 2 for usage, can exit
   1 silently on attach failure and prints the enum after close. A generic
   nonzero exit cannot witness expiry. Never print argv, tokens or response data.
2. Use `second` as A. Save its original ID and bound pair when started. Before
   the successful cancel at 227 verify a pending poll with this pair and info
   with A's own code and origin. Keep the exact 200 cancelled response using
   the bound pair without browser headers. Preserve the immediate 410 checks.
   Start a separate B after cancellation and before the restart, distinct in ID
   and secret from A. Keep `third` independent for revocation. Use B as the
   uncancelled control with the same valid synthetic user and helper arguments
   except ID. Check B's own info and exact 200 pending poll before attempting A.
3. Run the same late-attempt routine twice, just before stopping and after
   reopening. Reuse the original fixture, store and port and compare origins.
   Factor lines 171–174 to obtain fresh bootstrap CSRF headers on each listener.
   On reopen check A and B before any new approval to detect restoration errors.
   Each time invoke the real helper with saved A, assert the refusal above,
   then require both browser info by A ID and bound A poll to equal
   `(410, envelope("expired"))` via `Server.device` and `expect`. Verify B's
   info with its own code and origin and poll exactly
   `(200, b'{"status":"pending"}')`. Use fixed phase labels for diagnostics.
4. Confirm durable state immediately after cancellation, around the attempts
   and after collection. Use short, explicitly closed SQLite read-only
   connections to the fixture database with parameterized device IDs. Require
   one matching row each, A unchanged at (Cancelled, NULL, 0) and B initially
   (Pending, NULL, 0) for (status, user_name, revoked). Stored statuses are
   Pending 0, Authorized 1, Consumed 2, Cancelled 3
   (`odin/webdevice/webdevice.odin:37–43`). Require A's original expires_at_sec
   still ahead of device_meta.last_now_sec after the second refusal and polls,
   so normal timeout cannot satisfy this case. No clock edits, waiting or sleeps.
   Close reads before any subprocess, HTTP write or shutdown.
5. Approve B once without revoke, requiring the saved B ID, exit 0, stdout
   `b"None\n"` and empty stderr. Check B authorized for that user, then run
   the full authorized response checks from lines 217–222 for B, including
   exact members, user, token shape and distinction from both secrets and
   the first token. Require B consumed for that user and replay 410 expired.
   Repeat A's expired info and poll and check both final rows. Keep the
   existing stop and finally/kill ownership at 247–258. No additional listener.

## Failure controls and acceptance

Use the same predicates on real observations and negative controls inside
`exchange`. Require the real A refusals in both phases first. Then substitute
B's actual successful exit and output for A's result while retaining A's argv.
The refusal predicate must reject it. Separately substitute B's ID in the
captured arguments while retaining A's genuine refusal bytes and exit. This
must fail the identity check alone. Also require the pending predicate to
reject B's authorized reply. Change copies only. Never catch a broad exception
as proof of detection or send a second grant to B. Emit a fixed success marker
only after all observations and controls pass.

The parent lacks both A samples and cannot detect late success or mixed IDs. On the candidate require the same ordered exchange including
both samples and the control rejections in the loopback log. Missing samples,
a surviving control, generic helper failure, 403 from stale CSRF, missing A row,
expired deadline, cross-device change or extra token leaves F2 open. If real
behavior fails, retain the regression and report the phase and sanitized
evidence to the events owner. Do not change the expectation or product here.

Require independent review of the invariant and failure cases before editing
the test. Run the following foreground command with STAGE set to parent for
the baseline and a distinct sealed stage for the workflow verify step. Reuse
the recorded baseline. No duplicate full pre-commit run.

```sh
unset ODIN_CHECK_RELEASE
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report ".raven/completion/restore-device-cancel-${STAGE}.json" verify:web-auth-device
```

Resolve the scratch root with `python3 -B scripts/odin_paths.py` before HOME
changes. Use private run directories and TMPDIR, TMP and TEMP per AGENTS,
the runner's private HOME and offline loopback fixtures, and existing
`scripts/check_modes.py` selection. Preserve the entire gate including native
counts, Lean, Quint, replay and the accept_any_secret, reusable_poll and
inclusive_expiry mutants. Require finished reports with checked commit,
runner and task exits, complete build, task and stage logs including loopback,
and independent implementation review on that exact clean candidate.
Incomplete evidence remains open.
