# Local task claim and settlement

The design below was approved by independent read-only design review. It keeps
the packet and attempt lifecycle designs and proofs. It resolves their overlap
on Darwin and replaces their conflicting selection and retry rules. The
implementation status section at the end lists what is still open.

## One owner

For each enrolled directory and database identity, canonical topic and exact
`t-[a-z0-9]{1,32}` task, at most one successor can spend the current seal.
Only its live lease can renew or settle. Only an exact authenticated retry
can read its disposition again. Refusal changes no durable state.

Keep packet construction and selection in `odin/taskhandover`. Keep pure
claim, lease, evidence and receipt comparisons in `odin/taskattempt`.
Use bounded text identities throughout the packet path. Never truncate the
224 digit Park key, strip a prefix, hash an ID into a number or infer a
board row. Compose both packages in `odin/runhost`. It owns journal replay,
owner checks and private Hako SQLite handles. No workboard, GraphQL or CLI
import there. No transport, SQL, provider or test dependency in decisions.

Extend the enrolled `task.db` schema under a new checked version. Only bind
creates it. Reject unsupported versions and missing or replaced enrolled
files. Never initialize over old data. Keep a separate durable head per
task with a foreign key to its latest source generation. Validate both
directions, consecutive history across source and successor rows, counts,
unique run, request and seal IDs,
and all successor and receipt links on reopen. A missing last row must
remain detectable even when no generations survive. Keep run facts in
the journal. Never import a packet through FD 3 or copy it to a board.

Acquire the existing run owner before `BEGIN IMMEDIATE`. Reload under both.
Check directory, marker, schema, lock inode and live owner through commit.
Reprove the pinned workflow, instance, committed seed, exact Park ticket,
attempt, question, revision, binding and confirmed receipt chain. Require
the same pending head, valid boot and budget and no stop or terminal for
new transfers. Reject drift on live writes. Keep workflow continue and
cancel independent. Claim grants no answer, launch or resume right.
Task completion never marks the workflow complete.

## Checked transitions

* Bind, deferred request and seal retain generation checks and source
  revisions 1, 2 and 3. Persist a monotone task fence and task write
  version in the head. Start both at one. Advance the version once per
  changed image. Advance the fence on replacement, claim and settlement.
  Keep Park revision separate. On rebind reset only the source phase
  revision. Freeze workflow revision, actual resume
  step, prior execution identities and required outputs from verified
  source evidence. Refuse unsupported or incomplete contracts.
* Claim compares the frozen grant with the head version and revision.
  Require the latest sealed unspent generation and matching handover,
  source attempt and session, fence and rebuilt canonical packet digest.
  An omitted handover selects only that winner. Require trusted placement
  covering all presence traits. Refuse unresolved input, active claims,
  live predecessor leases and conflicting history. Atomically consume the
  seal, fence the predecessor and insert one prepared authorized successor
  at maximum generation plus one with fresh attempt, session and decision
  IDs. Keep the source generation immutable. Record both generations and
  the incremented fence and revision. Reserve successor capacity before
  writing. Block rebind while outstanding. A later bind must follow the
  highest allocated generation and the existing terminal closure rule.
  Keep exact packet reads. Remove spent seals from awaiting without
  falling back to older matches.
* Bind the lease to that full key, principal and host. Generate 32 fresh
  random bytes. Return unpadded base64url only after commit when selected.
  Store only the SHA-256 verifier of the encoded credential. Compare all
  bytes. Use host UTC milliseconds, TTL 300000 and heartbeat interval 15000.
  Require current running task, authorized phase, exact live binding,
  credential and strict `now < expiry` for heartbeat and fresh report.
  Renewal takes `max(expiry, now + TTL)`. Preserve revision, generation,
  token and fence. Never revive, reclaim or simulate node start.
* Fresh settlement requires independent operator attestation for this
  exact successor. Recompute the snapshot digest and ordered inline
  deliverable IDs, lengths and digests. Check completed root session,
  workflow, time order, prior executions, required steps and outputs.
  Reject partial, foreign, duplicate or unresolved evidence. Commit
  succeeded, accept, done, terminal reconciliation, one decision and one
  receipt together. Advance revision and fence once. Release the lease
  and clear its live verifier. No other terminal outcome is supported.
* After authentication check for a receipt **before** fresh write version,
  live lease or evidence callbacks. Accept the original settle grant again
  or a matching receipt grant. Bind the former to the recorded precommit
  revision and the latter to the committed revision. Verify current task
  lineage, old and successor fences, actor, host, session, attempt, source,
  generations, original verifier and strict final expiry. Match the
  fingerprint of recursively key-sorted snapshot and ordered deliverables
  and cross-check the stored decision and disposition. Return the original
  result even after unrelated topic edits. No write, new evidence check or
  special client retry mode. Never treat damaged terminal state as fresh.
  A receipt-only grant cannot settle. Retain fresh write version checks.

Check every increment, time sum and conversion before publication. Use
int length arithmetic before size_t conversion. Keep full sync, rollback
journal, foreign keys, bounded statements and exact affected counts.
Roll back definite failures. Resolve uncertain commits by reopening the
unique durable key. Never resend a claim or regenerate a lost token.
Report uncertain delivery when resolution fails. Reads use existing-only
snapshots and recheck heads. No repair or partial list on corruption.
Borrow inputs for one call. Copy retained values. Defer allocator release,
statement finalization, rollback, close, wipe and unlock on every path.

## Host and compatibility

Keep every prior main line in order. Insert one exact `task` hook to
`task_main`. Select takeover and `serve --attempts` before packet scope
parsing. Rename the attempt parser and its caller together. Preserve both
help forms, bind, handover, seal, handovers with `--handover-id`, awaiting,
all three packet serve profiles and the full attempt grant and client
syntax. Reject mixed, reordered or extra flags with exit 2 before IO.
Keep real setup, separate app roots and existing 0, 1 and 124 exits.

For packet attempts use the exact text ID in argv, grant, client and
GraphQL. Bind `--revision` to task revision and `--expected` to task write
version. Expose these and the current generation and fence in committed
local seal and takeover JSON so operators can form grants. For later
shots read current counters from the same private head under operator
authority. Never refresh a supplied write expectation during dispatch.
FD 3 confirms the stored key and
trusted placement. It cannot supply replacement history. Retain numeric
unmanaged board operations as a disjoint legacy input to the same host
and decisions. Never fall back between namespaces. Preserve the board
image checks for those clients. Merge the attempt collection in
`workboard/types.odin`, directory checks in `store/store_darwin.odin` and
the bounded NKWB0003 codec with existing plain and managed validation in
`store/codec.odin`. Preserve both workhandover mutant builders including
all existing substitutions and copy their taskattempt dependency.

Reuse Oneshot, runtimesession, exact Host, single-use stdin bearer and
pinned GraphQL validation before effects. One authorized root per shot.
Keep 401 for failed transport identity. Return `unauthorized` for principal
or placement mismatch, `invalid_input` for unsupported values, `conflict`
for stale or changed work, `not_found` for missing visible targets and
`internal` for integrity or IO failures. No success data on denial.

Use Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340` remote.rs and
handover_disk documents verbatim as client fixtures. Port the takeover
options cases at the provider boundary.
Keep String IDs, variables, nullable selections and selected fields only.
Exercise `taskHandover` and `tasksAwaitingHandover` against the same
verified packet. Emit `packet.reason.presence.traits` and derive summary
`requiredTraits` from it. Check canonical bytes, redaction and digest
independently. Gate `requestTaskHandover` to required manual reason,
absent or false immediate, absent target and empty or store-only sinks.
Optional nulls use defaults. Test each rejected value before mutation.

Default omitted host and traits from trusted placement. Test explicit
mismatches separately. Allow zero or one selected `heartbeatToken` on
`takeoverTask`. Omission still spends the seal and gives no recovery.
Reject duplicate projections including fragments. The CLI requests it
once and releases it only to the private output pipe. Exercise the actual
`heartbeatAttempt` and `reportAttempt` documents with object snapshots
and ordered object lists including empty lists where permitted. Keep
local-terminal-1 as a separate local format. Check the historical
completed SessionSnapshot shape against its real fixture. Refuse any
shape lacking durable evidence. Leave full remote execution, arbitrary
workflows, forced orphaning, snapshotless release, cancellation delivery,
external sinks and unsupported snapshot variants explicitly open.

## Acceptance gates

1. In both debug and `-o:speed` run the pinned real CLI with a synthetic
   serial screen Park. Bind, request, seal and query via JSON and fresh
   authenticated loopback shots. Reverse CLI and HTTP producers and reads.
   Claim that actual seal with the CLI and repeat independently with a
   GraphQL client on a fresh root. Beat, settle, lose the reply, reopen,
   retry and deny stale beat and changed report. Inspect SQLite independently
   for one successor, decision per transition and receipt. Compare output,
   rows and journal before and after. Race two claims and two identical
   settles. Require one claim winner and identical report results. Repeat
   after unrelated edits including numeric board tests. Replace obsolete
   denial expectations with positive assertions and adjacent negative
   controls. Vary all IDs, roots, times and payloads. Test omitted token,
   wrong actor, host, topic, revision, generation, fence, credential,
   expiry equality, corrupt receipts and restored success.
2. In `tests/task_handover_packets/check.py` retire each REMAINING entry
   only with executed evidence. Require every injection to fire in both
   modes. Keep the unfinished gate failing.
   * Cut before and after each task commit and before each reply. Reopen
     and count zero or one effects including retries.
   * Fail allocation, sync and SQL separately. Check rollback or resolved
     commit, allocation balance, handle release and successful reacquire.
   * Replace the lock and separately change the owner between acquire and
     commit. Require refusal without publication.
   * Append a valid uncommitted answer tail. Require unchanged needsAnswer
     until confirmed. Retain both Boolean and foreign occurrence controls.
   * Delete the newest and separately the sole generation. Require failed
     reads and writes without fallback or rebind. Restore each fixture
     and prove the same operation works.
3. Compile executable Lean 4.36.0 with warnings fatal. Prove successful
   claim implies every key comparison and excludes a second claim. Prove
   strict live renewal, one settlement and exact receipt replay preserving
   state across unrelated version advances. Run positive and boundary
   examples. Removing a fence comparison must break the proof. This covers
   decisions only. Keep prior proofs and negative controls intact.
4. Model heads, ownership, Park confirmation, seal, lease, clock, receipt,
   reopen, contention and refusals in Quint. Record init and every input.
   Use seeded Rust runs and deterministic ITF witnesses. Replay inputs only
   through public production decisions in an independent consumer. Compare
   all state, errors, projections and effect counts at every step. Reject
   mutants dropping scope, owner, generation, fence or expiry checks,
   accepting changed evidence, double spending or gating replay on topic
   version. Restore and rerun. Retain minimized failing regressions.
5. Require checked memory tests, public and private import probes with
   positive companions, direct imports, deps.py closure and linked host
   checks. Keep both lane tasks unchanged. Add only `verify:task-transfer`
   once to the test aggregate. Preserve registry lines, old tasks, flags,
   Sonnet 5.6 and all pins. No Turso or dependency changes.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for runner scratch. Isolate test HOME,
XDG, TMPDIR, TMP, TEMP and databases in a private checkout Raven run with
separate build, trace, fixture and log paths. Use synthetic data, scripted
offline workers and ephemeral IPv4 loopback only. Reap owned children and
clean only owned scratch. No live providers, external services, user data,
real credentials or UI.

Verification owns the diff, pinned vet and joint input checks and the serial
transfer, packet, attempt, work-handover and GraphQL work-detail gates.
The coordinator owns integrated `mise run test`. Require final exit status
and complete log path per foreground command. Missing prerequisites,
skipped cases and incomplete logs leave acceptance open.

## Implementation status and integration notes

Nothing here has been compiled or run yet. The verify step owns every result.

Integration notes

* `noko task head S TASK` prints revision, version, generation and fence. Seal
  JSON prints the same counters. Takeover client output is unchanged. Read
  the head after a claim or heartbeat.
* The `task.db` schema is version 2. Version 1 stores are refused.
* Board attempt images used `NKWB0004` in the unpublished draft. `NKWB0003`
  already names delegated managed images, so the design wording about
  NKWB0003 cannot apply. The final format is `NKWB0006`, as set in
  [the board image mapping](noko-board-state-integration.md).
* Packet takeover grants hold `source` with `handoverId`, `sourceAttemptId`,
  `sourceSessionId`, `generation`, `fence` and `digest`, plus `placement` with
  `traits`. Lease and report grants keep the board shape.
* Packet settlement uses `local-terminal-1` with the packet workflow revision,
  the source run as the only prior execution, the resume step and no
  deliverables.

Known differences from the design

* A journal tail past the confirmed receipt fails reads with `internal`. It
  never ends needsAnswer, but the flags are not served unchanged.
* The fixture driver fails allocations and statements by ordinal. It models a
  sync failure before and after the commit. It does not fail a real fsync.

Still open

* The transfer Quint model covers decisions and version advances. It does not
  model heads, ownership, Park confirmation or reopen.
* The transfer mutants cover generation and binding comparisons. No mutant
  covers the host scope or owner checks. The owner check has a process test.
  No mutant gates replay on the write version inside the host.
* Historical completed SessionSnapshot input is not accepted or compared with
  its fixture. The takeover options cases are not ported one by one.
* Identical settles run from two waiting hosts one after the other, not at the
  same instant. Expiry is tested past the deadline. Exact equality is tested
  only on the pure decisions.
