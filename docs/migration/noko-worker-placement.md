# R7 offline worker placement

First design for [R7](runtime.md#r7-distributed-and-isolated-execution).
Implementation waits for explicit approval by read-only design review.
All acceptance work below is pending.

## Public contract

One private Darwin root holds one immutable batch. Run two local children
to classify document headers with `odin/anydoc.detect`. Return each format
or detection failure in input order. Detection makes no parse guarantee.
Use the following commands.

```text
noko worker classify --root DIR --allow-native
noko worker resume --root DIR --allow-native
noko worker cancel --root DIR
noko worker inspect --root DIR
```

Classify reads one closed JSON array from stdin into a fresh empty root.
Accept 1 to 16 objects with exactly `name` and `head`. Use an ASCII leaf
of 1 to 64 letters, digits, dots, underscores or hyphens. Reject dot entries.
Decode canonical base64 headers up to 4096 bytes each. Cap stdin at 96 KiB.
Reject duplicate fields, trailing data and unknown options before mutation.
Names never become paths. Resume uses only committed inputs. Cancel records
batch intent without launching. Inspect returns a consistent snapshot.
Emit versioned JSON with batch ID, revision, ordered job states, attempts,
charges, pending deliveries, stop evidence and receipt summaries. Omit raw
inputs and private paths. Return zero for successful inspection, durable
cancel request or completed classification. Return nonzero with a stable
reason for rejection, blocked recovery, cancellation or failed execution.

Register only these four operations in discovery, help and operator tests.
Keep child entry private. Preserve all existing routes and defaults.
No runhost dependency, workflow syntax, durable session bridge, remote
transport, escalation, answers, plugins or containers enter this slice.

## Ownership

* `odin/placement` owns fixed value types and the deterministic public
  transition from state and typed event to decision, next state and effects.
  Take time and evidence as inputs. Import no host, database or classifier.
* `odin/placementstore` imports placement. Own the private Hako SQLite
  binding, schema, transactions and read-only projection. Follow catalog's
  pinned archive convention. Keep handles private. Never open a run journal
  or modify an existing catalog.
* `odin/workerhost` composes both with anydoc. Expose classify, resume,
  cancel and inspect to the CLI and independent consumers. Own process
  admission, clocks, pipes, staging and cleanup. Keep Darwin code local.
  The command root parses and renders. No new adapter hierarchy.

Borrow arguments through the call. Copy retained bytes into bounded owned
storage. Return snapshots in caller storage. Defer release of temporary
allocations, statements, descriptors and child handles on every exit.
Roll back failed writes. Resolve uncertain commits by rereading before
retry. Never infer success from an allocation or IO failure.

## Admission and lifetime

Trust the installed binary, local OS and private owner. This native mode
provides no hostile-code sandbox. Require explicit authorization on every
launching invocation. Preflight both slots before spawning. Refuse missing
controls, unsupported policy, changed binary or limits and any executable,
environment, command or network override. Never fall back to another mode.

Pin the running image by OS identity and SHA-256. Spawn only that image
directly with fixed private argv. Check identity again in the child before
work. Require dedicated inherited pipes, a matching parent identity and a
fresh single-use launch challenge bound to the slot and epoch. Reject bare
entry, replay and malformed frames. Use a close-by-default descriptor list,
private working directory per slot, null unused streams and an empty
environment. Pass no database handle. No descendants or external tools.

Allow two concurrent children, one assignment each, two attempts per item
and at most 32 launches per batch. Persist launch reservations first.
Use 8 KiB length-bounded frames, 5 seconds per attempt on a continuous
monotonic clock and 60 seconds per controller invocation. Set hard child
limits before readiness of 10 CPU seconds, 32 descriptors, 64 KiB per file
and zero core size. Bound job scratch to 1 MiB per child. Check all counters,
sizes and time arithmetic before use. Refuse overflow. On timeout or pipe
loss stop work. The parent closes dispatch, terminates and reaps children
with bounded escalation. Leave unresolved ownership blocked.

## Authority and replay

1. Hold a single controller lock. Serialize cancel and controller mutations
   with SQLite write transactions and expected revision checks. Use full
   synchronization and a rollback journal. Persist the batch, input hashes
   and policy before dispatch. Advance the controller epoch on takeover.
   Assign lowest queued index to lowest free slot in each scheduling round.
   Preserve join order regardless of reply order.
2. Persist a reservation before sending. Bind protocol version, batch ID,
   index, operation, name, input length and SHA-256, worker slot and fresh
   incarnation, controller epoch, attempt, generation, native policy, image,
   limits and absolute deadline in a canonical length-delimited dispatch.
   Increment attempt and generation on replacement. Compare the whole
   binding and originating channel on every live event.
3. The target validates and records acceptance before execution. It sends
   ready and waits for durable parent authorization. Commit one unit per
   accepted attempt before sending go. Charge at most 32 units. Never
   refund acknowledged work on death, expiry, cancellation or restart.
   Keep a bounded target ledger by dispatch and operation. Duplicate
   delivery returns the recorded phase or result without running twice.
   Reject changed payloads under the same key. Never resend go to a new
   incarnation for an old attempt.
4. Keep a durable worker result outbox in its private slot and a controller
   cancellation outbox in SQLite. Reserve one entry of each kind per
   attempt before admission, at most 32 each. Key by full dispatch and
   kind. Persist before send. Retry outstanding entries in key order up to
   three sends per invocation. Persist counts and expose exhaustion as
   pending. Resume drains pending evidence before new work. Reclaim only
   after durable matching disposition. Retain deduplication evidence.
   A full queue blocks dispatch and never drops cancellation.
5. Enforce one terminal row per batch and index. In one transaction check
   current binding, charge, cancellation, validated artifact and time,
   insert the receipt and select its artifact. Only then acknowledge.
   An exact committed replay returns the same receipt even after expiry.
   During recovery match archived evidence against the stored binding
   without admitting old traffic as new work. Reject competing bytes,
   stale generations and wrong senders. Record fenced delivery disposition
   separately so rejected outbox entries can drain without publication.
6. Process cancellation before results in the same turn. Recheck durable
   intent inside the publication transaction. Earlier commits stand.
   Cancel queued items immediately. Retain active bindings and send stop
   until verified stopped, even after expiry. Then finalize cancellation.
   Never retry a cancelled item. At or beyond deadline refuse new success.
   Lost work needs verified stop before retry or terminal exhaustion.

Use a stable private per-slot lifetime file. Make both files durable before
the first reservation can commit. Launch and recovery never create them, so
a controller killed before spawn can still recover. Acquire an exclusive open-file
lock before spawn and pass that locked description to the child. Drop the
parent copy after spawn without unlocking. Child retains it through exit.
Record the ready process identity before go. Live parents require wait
status. After a crash require reacquisition on the same pinned inode and
confirmation that the recorded process incarnation is gone. Before ready
the lock alone excludes an outstanding launch capable of work. Never
signal a recycled PID. Missing evidence, a busy slot or uncertain identity
blocks replacement. Expiry, EOF and a stop message alone prove nothing.
Fence uncommitted old results on takeover. Reconcile committed replies,
stop records and charges before scheduling replacements.

## Transfer and inspection

Require owner-only directories and regular single-link files with modes
0700 and 0600 respectively. Walk relative to pinned directories without
following links. Reject unsafe ownership, aliases and identity changes.
Use generated names only. Stage inputs and results in separate attempt
directories. Sync temporary bytes, rename exclusively and sync directories
before advertising a manifest. Bind direction, dispatch, length and SHA-256.
The receiver checks exact EOF and digest from the opened file. Cap results
at 1024 bytes. Validate the typed classification against the original input.
Copy validated bytes into parent-owned immutable storage before commit.
Recheck the fence and deadline after transfer. No staging file alone
publishes anything. Discard unselected partials only after verified stop.

Inspect opens existing state read-only. Never create, recover a hot journal,
repair, acknowledge, reap or launch. Report busy or recovery required when
a consistent read is unavailable. Fail closed on corrupt state, unsupported
versions, missing selected bytes or digest mismatch. Resume alone performs
controller recovery. Preserve evidence on ambiguous failure.

## Acceptance plan

Add `verify:worker-placement` to `mise.toml` and the existing test aggregate.
Require the pinned Hako build and link check. Fail on missing prerequisites,
missing witnesses, skipped cases or incomplete logs. Run the following
against real debug and `-o:speed` CLI builds.

* Observe two overlapping distinct child identities, separate directories,
  clean environment, descriptor allowlist and effective limits. Compare
  ordered outputs for PDF magic over a text suffix, mixed-case CSV, ZIP
  refusal and repeated equal inputs. Prove both children did work.
  Check bare child rejection and zero launches on denied admission.
* Drive real pipes and files at observable protocol boundaries from an
  external harness. Duplicate assignment and go. Drop result and cancel
  acknowledgements. Race cancel against staged success. Kill a charged
  worker and restart the controller before go, during transfer and after
  commit before ACK. Hold the old slot lock across takeover. Verify no
  premature retry, no duplicate execution per dispatch, retained charges,
  one receipt per item and bounded convergence after release and rejoin.
* Truncate, extend, swap and corrupt staged files. Deliver late, conflicting
  and old-epoch replies. Exercise exact expiry, queue saturation, retry
  exhaustion, writer contention and interrupted sync. Compare durable
  revisions and selected bytes. Check repeated inspect leaves contents and
  directory entries unchanged on valid, missing and damaged stores.
  Assert cleanup and no surviving children. Use no production fault flags.
* Exercise public imports from a separate consumer. Check compiler source
  lists with the package dependency helper and linked dependencies separately.
  Exclude host and SQLite from placement, host from storage and runhost,
  providers and UI from the reusable worker path. Track leaks and invalid
  frees. Inject allocation failures through every ownership transfer.

Prove receipt uniqueness in runnable Lean beside placement. For every
reachable event prefix and job key, once a receipt exists all extensions
retain that exact value and the count of fresh publications stays one.
Prove by induction over the guarded transition including cancel, retry,
restart and replay. Include a reachable successful commit. Check without
admits or new axioms. This theorem assumes serialized durable transitions.
Native process and filesystem behavior require separate evidence.

Model two slots, two jobs and two generations in Quint. Check uniqueness,
charge monotonicity, cancel priority, stop before reuse and outbox bounds.
Record init and each operation with all inputs. Require deterministic ITF
witnesses for each race above at the decision level. Replay from an external
Odin package through the public production transition using decoded inputs
only. Compare initial and every subsequent decision, effect, binding,
phase, charge, outbox, stop and receipt. Require first divergent steps for
mutants accepting stale generations, double charging, publishing after
cancel, treating timeout as stop and replacing a receipt. Preserve seeds
and minimize real failures under tests. Never seed actual state from expected
outputs.

Use only synthetic offline fixtures. Resolve the checkout build root with
`python3 -B scripts/odin_paths.py` before changing HOME. Create a private
`run.XXXXXXXX` beneath it for HOME, TMPDIR, TMP, TEMP and data. Clean only
that run. Separate binaries, proof output and traces under scoped `.raven`
paths. No shell workers, user data, services, sockets or live providers.

Verification owns `git diff --check HEAD` and
`mise run --jobs 1 verify:worker-placement ::: verify:discovery`.
Record final exit status and complete log path for each. The coordinator
runs `mise run test` after merging the additive CLI, registry and task edits.
Keep existing gates, proof contracts and dependency pins intact.

## Implementation handoff

Status. The code, tests, proofs and gates are written. The verify node owns run results. Independent review remains open.

Files.
- `odin/placement`: pure kernel, tests, `model.qnt`, `proofs/Placement.lean`, `replay`.
- `odin/placementstore`: Hako SQLite store.
- `odin/workerhost`: process host, children, protocol and the `noko worker` parser.
- `odin/cmd/noko/main.odin`: the `worker` route.
- `odin/operator`: four operations at ordinals 115 to 118 and the `Worker` group, see [the worker discovery design](noko-operator-119.md).
- `tests/worker_placement/check.py`: real debug and speed acceptance.
- `mise.toml`: `verify:worker-placement`, part of `test`.

Honest notes.
- The CLI parser lives in `workerhost`, not in `cmd/noko`.
- Outbox bounds of 32 Stop and 32 Ack rows are tested in the store only. Quint does not model them.
- Mutant field lines in `replay/check.py` were derived by hand. A mismatch there means the pinned line needs a look, not that the mutant survived.
- The recovery acceptance kills the whole process group. The case with a held slot lock is covered by a host unit test only. A second descriptor stands for the old worker.
- A host unit test covers a kill between a committed reservation and its spawn.
- Durable session, network and container bridges stay unclaimed.
