# One remote header under worker custody

## Reproduction and verdict

Subject 13aa839b9a406b308f782f8afa7c5d92c0a32a41, vendor/raven
15dfed5a8bc4a1f932357a1de2b3c5ca445a7133. No earlier design, early
review or open review file was present here. The saved-service-selection
design at lines 72–83 excludes worker authority. Recheck the merged
dependency before implementation and verification. Never import its saved
selection, user session or service key as a worker grant.

With ODIN_CHECK_RELEASE unset,
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/build-probe.json build:noko-check`
exited 0. Complete build log
`.raven/checks.m321tyjz/builds.log`. This prepared the executable only.
The foreground `mise exec -- python -B -` fixture driver exited 0 confirming
the refusals, complete log `.raven/completion/lease-probe.log` including
executable hash, argv, outputs and individual exits. Use .raven/check/noko
under a private run directory from scripts/odin_paths.py, empty 0700
control, a, b and home directories, only system PATH, private HOME and
private TMPDIR/TMP/TEMP. Invoke each form below with the indicated absolute
root. Feed classify `[{"name":"a-pdf","head":"JVBERi0xLjcK"}]` and EOF.
The other calls get EOF. All five new forms exited 2 with v1 rejected
`usage`, empty stderr and no files. No peer could even register. This
demonstrates missing routing before credential handling. It provides no
positive lease evidence. The two old controls exited 2 with exact reasons
`missing` for plain inspect and `missing-native-authorization` for plain
classify. Retain both.

* AUTH-02 is a product gap. odin/cmd/noko/main.odin:450–453 already
  forwards the tail. odin/workerhost/cli_darwin.odin:208–231,281–319,
  336–361,425–438 accepts only a root and optional local native consent.
  controller_darwin.odin:189–235 acquires a local slot and spawns here.
  placement/placement.odin:36–45,168–224 has no peer identity or policy.
  eventstore/policy/claim.odin:155–165 correctly refuses Remote_Only on
  the local path. Keep that refusal. Add the separate selected route
  below. The built lease_loss_no_fallback test must reach a real peer,
  survive expiry and takeover and publish only the fresh result.
* AUTH-03 is a product gap. cli_darwin.odin:389–423 reads state.db and
  renders jobs. webhost/workers_darwin.odin:94 and
  webworkers/transition.odin:117,167 describe the local self-check pool.
  Neither observes the owner of an external lease. Add the scoped
  controller read below. worker_lease_view must see A change independently
  of B without changing any durable byte.
* tests/worker_placement/check.py:146–186,339–440,448–460 tests real
  local children and process-group recovery. These expectations are
  correct. Extend coverage with independently surviving peers. The exact
  local help at odin/operator/tests/check.py:1927–1943 describes today's
  product accurately. Expand discovery only after the built journeys
  demonstrate the additional forms. No existing failing check or pinned
  dependency defect is inferred from these probes.

## Interface and trust boundary

Implement R7 (runtime.md:134–140, replacements.md:52, assignments.md:38,
parity-authority.md:102–109) for one Darwin header, two independently
started foreground processes and one controller on the same host and boot.
Use the existing four worker operations. After `noko worker` the new forms
in the probe are

    resume --root CONTROL --controller
    resume --root A --peer a --allow-native
    resume --root B --peer b --allow-native
    classify --root CONTROL --remote-only a --isolation native --allow-native
    inspect --root CONTROL --peer a

Also support `resume --root CONTROL --remote-only b --isolation native --allow-native`
for explicit retry of the stored job, `cancel --root CONTROL --remote-only a`
for the selected job and `cancel --root CONTROL --stop-peer a` for orderly
peer shutdown. IDs in these examples are variables. Accept one lowercase
ASCII letter followed by up to 31 lowercase letters, digits or hyphens.
Select the extended parser only by an exact new option in option position.
Reject duplicates, missing values, mixed forms, extra tokens and malformed
IDs before IO. Keep the local parser, four original forms, help lines,
private child and all existing rejection precedence. No new top-level
command, status alias, legacy RPC, web pool or event dispatch change.

Use a trusted offline launcher. Supply one closed versioned bootstrap
record by inherited pipe fd 3, length-prefixed, at most 4096 bytes, exact
EOF, bounded read. Document the field order and widths beside the codec
and independently encode it in the fixture. No secrets in argv, environment,
database, outputs or children. Controller gets a fresh 128-bit realm ID,
two distinct enrolled IDs with separate random 256-bit symmetric keys,
policy generation, per-peer native permission, pinned image digest,
capacity one, realm-wide attempt and charge caps (1 or 2), and separate SHA-256
verifiers for random read and operate capabilities scoped to the realm
and allowed peer IDs. Persist the canonical configuration fingerprint on
first private initialization and require it on recovery. Reject zero,
duplicate or aliased credentials, invalid limits and configuration drift.
Only the owner can provision or reopen that private controller root.
Peer bootstrap contains only its realm, ID, key, pinned policy and image,
and controller IPv4 loopback port. Bind the peer root to that enrollment
and an independently generated durable instance ID on first use. Pin that
instance at registration, refuse replacement roots for outstanding work.
Client gets realm and its own capability. Compare domain-separated
verifiers in constant time before lookup. Read cannot submit, retry, stop
or cancel. Require a separate operate grant for those. Neither human
nor service credentials, local native consent alone, nor a peer key
authorizes a client. Same-UID malicious filesystem access and a dishonest
enrolled executor are outside this private fixture trust model.

Controller inherits an already bound listening TCP socket on fd 4,
verify 127.0.0.1 and nonzero port, never bind wildcard. Keep the launcher
copy for restart. Only peers use this stream. Clients submit to the
controller's private SQLite inbox under a revision check and read its
snapshot. No network client API. Use standard library HMAC-SHA256 with
distinct direction and message domains, mutual fresh random challenges
and a session transcript covering realm, both nonces, peer, instance,
epoch, policy, image and advertised capacity. Authenticate every
length-delimited frame including kind, sequence, session and complete
payload. Reject gaps, old sessions, wrong direction, bad tags and trailing
bytes before effects. Retransmit logical messages under fresh framing.
Bound frames to 16 KiB, two active peers, bounded handshake slots, one
pending transfer per peer and finite poll/read/write deadlines. Never
send an input before mutual authentication. Bind one active session per
ID. Reconnect retransmits the durable tuple in the new session without
changing its original epoch. After takeover allow only reconciliation,
fenced dispositions and verified stop for old work. Synthetic data only, no
claim of transport confidentiality, Internet operation or general compute.

Authorize before reporting unknown peer or unsupported isolation. Use
stable v1 exit 2 reasons usage, denied, unknown-peer, unsupported-isolation,
missing-native-authorization, unavailable, capacity, budget, conflict,
busy-or-recovery-required, corrupt and unsupported-version as appropriate.
A valid unsupported selector such as container fails even with native
consent. Missing authority never creates a store. Classify accepts exactly
one existing parse_items item. Wait boundedly for its receipt, cancellation
or blocked outcome. Return v1 JSON, 0 for receipt, successful inspection,
accepted control or orderly shutdown, 1 for failed or unsettled work.
A client timeout cannot revoke custody. Repeat identical submission reads
the same job, changed input or selection conflicts. Retry requires the
explicit resume form. One job per controller root for its entire life.

## Transitions and durable evidence

Keep odin/placement/placement.odin import-free and unchanged. Add
odin/placement/lease.odin and lease_test.odin with fixed-size value
state, typed evidence, pure step and projection. Wrap one placement.State
(n=1). The kernel slot is logical. Record its selected peer separately
and never infer identity from slot index. Map only the transitions below
to existing step. Consume its Launch as a remote offer exclusively.
No call to local launch, local retry, anydoc.detect or controller's local
result recomputation at controller_darwin.odin:381 on this path.

1. A single controller lock serializes startup. Open at nonzero epoch or
   atomically Takeover with a strictly higher epoch before accepting any
   traffic. Mark all connections down, invalidate old offers and grants,
   retain charges, receipts, old owner and stop obligations. Never wrap
   counters. Reject backwards clock, boot mismatch or unsafe arithmetic.
   Use the shared Darwin monotonic clock (sys_darwin.odin:140), persisted
   boot identity and checked additions including child grace. Heartbeats
   every 250 ms, disconnected on EOF or 1000 ms silence. Disconnect
   inhibits new work and publication until fresh authenticated rejoin.
   It never extends the fixed deadline. A fresh connection alone cannot
   resurrect lost work.
2. Validate operator scope, explicit route, enrolled connected idle peer,
   current session, matching executable and policy, bilateral native
   authorization, supported fixed limits (proto.odin:12–23), capacity,
   remaining attempts and charges and valid clock in the write transaction.
   Schedule once. Persist reservation and Assign outbox together. Bind
   realm, random job ID, selected ID and instance, policy generation and
   digest, image, Remote_Only, native limits, budget, exact name and head
   lengths and SHA-256 of their length-prefixed bytes, head SHA-256,
   and the entire placement.Binding including epoch, attempt, generation
   and exclusive now+5000 ms deadline. Compare the full canonical tuple
   on every operation, including stop. Never choose the other idle peer.
3. Peer independently checks all fields against enrollment, capacity,
   local consent, current epoch and remaining time. Stage the one complete
   head privately by digest, read back and verify exact lengths and hashes
   before Ready. No executable launch on partial, corrupt or conflicting
   transfer. Same assignment replays the recorded phase. Reject lower
   generations, changed bytes at the same key and stale grants. Keep a
   durable high-water mark and terminal tombstones across restart.
4. Controller applies Ready then Authorize only while still current,
   connected, uncancelled, within budget and strictly before deadline.
   Commit the single charge and Go outbox atomically before send. Charge
   means durable authorization as in placement.odin, even if Go is lost.
   Peer rechecks all guards and staged bytes on Go, holds an exclusive
   stable lifetime lock and commits a consumed marker before spawn. Only
   that transition can spawn the pinned constrained child in the peer
   root. Reuse sys_darwin.odin:395 and child_darwin.odin:59–197 with
   HELLO, facts, empty environment, descriptor allowlist, D1 and READY.
   Recheck time immediately before spawn and child GO. Add an exclusive
   deadline guard immediately before first classification in the child
   (lines 154–170), retaining duplicate result replay. Grace permits
   cleanup only. Never respawn a consumed attempt after an uncertain crash.
5. Peer validates child output and commits exact bounded bytes, code,
   digest and binding to its result outbox before reporting. Controller
   checks authenticated origin, canonical legal format/failure encoding,
   length, digest, input binding and current authority. Serialize pending
   cancellation first, then expiry, then fresh result using transaction
   time. Only Charged in the current epoch with now < deadline can
   publish. Atomically insert the unique local receipt, mark Done and
   queue ACK. Exact committed repeats get the same ACK even after takeover
   without a fresh publication. Conflicts never replace it. Retain result
   until ACK or durable fenced disposition. Reconnect drains result before
   ordinary completion stop so an undelivered result cannot trigger retry.
6. Expiry, takeover, failure or cancellation fences new publication.
   Persist Lost for active work and Stop outbox, keep its slot. Cancel
   sets the kernel cancel flag, including on queued work. Receipt first
   remains final. Stop-peer withdraws capacity, fences any live assignment,
   drains and exits after acknowledged stop. On loss of controller link
   enforce the deadline independently. Close child input, bounded TERM
   then KILL if needed and reap owned children. Persist stop tombstone
   only after exclusion of future Go and exclusive reacquisition of the
   original child-held lifetime lock under the peer root lock. Record
   and check device/inode before any launch. Hold the peer root lock for
   the entire peer lifetime. After peer death require same-root recovery
   and that lock, never a PID guess or recreated file.
   For an unseen offer persist a no-start tombstone before attesting.
   Missing or ambiguous evidence stays blocked.
7. Accept stop only over the authenticated enrolled session for that
   instance, bound to a fresh controller challenge, current controller
   epoch and exact outstanding old tuple. Reissue challenge after restart.
   EOF, timeout, BYE, stop request, wrong proof and older proof never free
   custody. Apply Stopped once. Done keeps its receipt, cancelled stays
   cancelled, budget exhaustion blocks further grants, otherwise a queued
   retry waits for explicit selection. Retry uses a new generation and
   attempt. Rejoining peers replay unacknowledged records in bounded order,
   including stop and cancellation dispositions. A delayed old result
   can neither free nor publish against a successor.

## Storage, observation and implementation files

* Add odin/placementstore/lease_darwin.odin, peer_darwin.odin and
  lease_darwin_test.odin. Reuse the pinned SQLite primitives and private
  path checks. Separate control.db and peer.db in mutually disjoint roots.
  Local state.db schema, version and outbox stay untouched. Follow
  store_darwin.odin:8–44,332–385 for FULL sync, DELETE journal,
  BEGIN IMMEDIATE, expected revision, checked rollback and commit. Use
  distinct versioned constrained rows for enrollment, connection and
  heartbeat, job and immutable input, request, attempt history with
  unique charge per tuple, singleton receipt, peer consumption and
  outboxes keyed by binding and kind. Store bytes in bounded blobs with
  recomputed hashes, never raw native structs. Check ranges, row counts,
  ownership, digest, history and kernel invariant on reopen. Corruption
  cannot initialize a fresh authority. Refuse symlinks, hardlinked files,
  substituted roots and unsafe permissions. Store imports only placement
  among repository packages.
* The client write checks authority and current selection inside the
  transaction. Keep one pending submission or retry, and separate
  idempotent cancellation and shutdown flags. Bind requests to observed
  controller epoch and expected job generation. Cancel sets the durable
  veto in that same transaction. Recheck it on every grant, send and
  result decision. A replacement controller invalidates pending starts
  with a visible fenced outcome and preserves vetoes. Uncertain commits
  require reopen and exact reconciliation before effects. Keep one
  pending record per kind per attempt until its durable answer or explicit
  supersession. Transmit at most one frame per peer per poll turn, retry
  with bounded backoff, coalesce heartbeats, never replay unbounded
  history. An in-flight Go may have reached the old peer. Hold custody
  until verified exclusion even if no send was recorded.
* Add odin/workerhost/lease_cli_darwin.odin, lease_controller_darwin.odin,
  lease_peer_darwin.odin, lease_wire.odin, lease_io_darwin.odin and
  corresponding tests. Wire routing and USAGE in cli_darwin.odin. Share
  constrained spawn and child checks within workerhost, extracting
  helpers from controller_darwin.odin and sys_darwin.odin only as needed.
  Preserve existing lock inheritance and descriptor closure. Make the
  child deadline change in child_darwin.odin. Use single-owner bounded
  poll loops, no detached work. Shutdown refuses admission, drains or
  durably fences outstanding work and closes transports. A stop of an
  idle peer requires authenticated drained confirmation too. Persist
  stopped before confirming exit and require explicit peer restart with
  fresh session. Own all buffers through IO completion, clear secrets,
  check allocations, arithmetic, partial IO, EINTR, sync, close and
  wait status. No borrowed frame or trace storage survives buffer reuse.
* Inspect opens only control.db read-only in a consistent read transaction.
  Compare the read verifier before peer lookup. Return a closed projection
  with realm-safe ID, capabilities and policy generation, capacity and
  occupied count, controller epoch, last contact, liveness and optional
  lease (job ID, owner, epoch, generation, attempt, deadline, phase,
  charges, publication count and stop pending). Keep connection state
  separate from lease validity. Derive disconnected from stale peer or
  controller heartbeat, expired at equality even during outage, and
  stopped only from durable confirmation. Preserve last attempt summary
  after release. Never refresh, create, recover, send, schedule or expose
  keys, paths, raw names, headers or session nonces. Report missing store,
  busy recovery, unsupported version and damage distinctly.
* After process evidence, update odin/operator/operator.odin:346,1141–1168,
  operator_test.odin:290–315, tests/operator_consumer/main.odin:209–212,
  491–494 and odin/operator/tests/check.py:772–801,1927–1987. Preserve
  IDs 115–118, order, effects, grants, local syntax, examples, exact
  original help prefix, private entry exclusion and every refusal.
  Describe the additional forms, inherited grants, loopback scope and
  limits in worker help and operator details. Independently assert full
  new bytes, group title and scoped read semantics. No new catalog
  identity. No worker entries were found in odin/catalog/clispec or
  check_cli.py requiring edits. Keep CLI matrix counts and independent
  catalog checks intact.

## Proof and falsification plan

The invariant is one outstanding owner at most, including lost work.
Every consumed Go has a distinct charged reservation. For each prefix,
accepted receipts ≤ 1, charges = number of distinct committed Authorize
transitions ≤ reservations ≤ 2, also within the enrolled caps. A receipt
exists iff Done and is immutable. Only the selected authenticated peer
can cause a fresh publication under the exact current live charged tuple.
No successor reservation without matching verified stop. Read, refusal,
stale traffic and exact replay cannot increase counters. The controller
has no local execution effect.

Preserve Placement.lean:185–243 (one_publication, terminal_row_is_final,
receipt_unique, commit_reachable), existing model, replay, source checks,
13 witnesses, random coverage and six mutants. Add
odin/placement/proofs/Lease.lean. Prove by induction on serialized steps
that projecting accepted lease events gives existing placement steps or
stutter, that only fresh authorization adds one charge, publication
requires the complete guard, custody survives loss until matching stop
and a successful retry is reachable. Include a concrete expiry, takeover,
stop and retry witness. Audit both files with Raven. State the assumptions
of authentic evidence, serialized durable writes, clock and lock fidelity.
Lean cannot establish those native facts.

Add odin/placement/lease.qnt and lease_replay/main.odin. Extend
odin/placement/replay/check.py via an additive lease stage (lease.py)
with its own source protection, dependency and public API checks. Model
two peers, one job, two attempts, independent durable sends and delivery,
clock steps, stale identities, cancellation, stop proof and recovery.
Record init then every operation and all inputs in the post-state.
Require Quint checking, seeded runs and directed ITF for each case below.
Replay through public production decisions from the separate consumer,
comparing initial and every subsequent decision, effect, owner, tuple,
capacity, phase, liveness, veto, pending sends, charges and receipt.
Never derive actual values from expected output. Fail malformed traces
and altered observables. Retain seed and failing path, shrink deterministic
divergences and keep confirmed minimal regressions under tests/worker_placement.
Require isolated compiling one-edit mutants to fail at the designated
witness step and field for wrong peer, ignored digest or policy, deadline
equality, stale epoch, duplicate grant, lost veto, early ACK, release on
disconnect, foreign stop and local fallback. Require native negative
controls for skipped authentication, consumed marker and lock check.
A build error or missing mutation site never counts as a kill.

Extend tests/worker_placement/check.py:448–460 to invoke lease.py for
every executable selected by check_modes. Use private distinct HOME,
cwd, roots, keys and process groups, actual built CLI, foreground owned
launcher and bounded loopback relay. Synchronize on frames, committed
rows and process events. Always reap all descendants. Independently
inspect parentage, peer staging, actual constrained child facts, canonical
PDF result and SQLite rows. Observe all launches with Darwin EVFILT_PROC
NOTE_FORK on the controller and clients before submission (gate clients on bootstrap),
and on both peers before dispatch. Calibrate with a known fork and
fail on registration errors. Count attempts independently from durable
consumption records since kernel events can coalesce. Require
zero controller children and no B launch until selected. Exercise

* worker_lease_view across registration, idle, active, disconnect before
  expiry, expiry, takeover, stopped and rejoined. Compare A and B.
  Freeze unrelated writers at barriers for whole-tree before/after hashes
  including journals. Cover malformed, absent, denied, swapped and
  service credentials, bad enrollment, busy, damaged and future schema.
* lease_loss_no_fallback holds A's actual charged result, partitions A,
  expires the lease, kills and reopens only the controller, delivers old
  traffic, tries B before proof and then after valid proof. Require one
  retained charge before retry, two after, one B receipt, no stale ACK
  as success and identical totals after further reopen and delayed A.
  Exercise both old-session frames and authenticated replay of old data.
* Reject unsupported isolation, absent bilateral consent, full capacity,
  exhausted budget, wrong image, partial frame, corrupted staged bytes,
  changed name, length or digest before launch with zero charges for
  pre-Ready failures. Duplicate Assign and Go produce one execution and
  charge. Drop ACK after commit, restart each side and require identical
  receipt, one charge, drained outboxes and no re-execution. Exercise
  same-key conflicting results and forged stop challenges.
* Cancel before Ready, after charge concurrent with result, and after
  receipt. Expect respectively zero charges, one retained with no
  receipt, and one immutable publication. Kill peer before and after
  consumption, hold child lock across peer restart, prove no reissue
  while busy and convergence after release. Crash around each transaction
  and send boundary. Test stale revisions, allocation failures at every
  site, clock and counter overflow, sync failures and partial writes.
  Keep all local admission, link, inspect, recovery and cancellation
  checks running. No test-only bypass or supplied success verdict.

## Acceptance evidence

Use only inherited internal paths, private fixtures and unset
ODIN_CHECK_RELEASE. Use scripts/check_modes.py, unoptimized odin check
for type and vet probes, fatal bad memory for native tests and the safety
guide sanitizer coverage for new manual ownership. Keep generated
artifacts under .raven. During repair use focused --jobs 1 probes only.
After independent design review, implementation and sealing, verify once
on the exact revision and require independent implementation review.

    mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
      --report .raven/completion/worker-lease-verify.json \
      verify:safety verify:packages verify:check-modes verify:migration-ledger \
      verify:discovery verify:cli-matrix verify:worker-placement \
      verify:worker-settings verify:claim-transfer verify:sandbox-run \
      verify:service-keys verify:service-generation verify:operation-check \
      verify:help-guides

Require finished report, final runner and individual exits, full log
paths and no unrun checks. Integration owns --all. If ledger fails, keep
the exact error and independently compare approved and sealed trees per
reconcile-dispatch-inputs.md using audit_ledger.py:1631,1832–1855.
Validate both reconciliations, compare every baseline group and full raw
input map by path, record old and new hashes and prove the exact diff
reconstructs the observed digest. Check witnesses and dispatch separately.
Report any other discrepancy independently. Leave the central report,
ledger, proof gates and audit untouched. A stale digest remains a failed
gate pending independent reconciliation. No post-change result is claimed.

## Launcher record and implementation scope

The codec in `odin/workerhost/lease_wire.odin` specifies the closed fd 3
records and authenticated frame layout. The launcher supplies SHA-256 of the
capability identity domain, realm and random capability for each grant. This
lets the controller detect aliases during provisioning. A client presents
the original capability. Verification binds the digest to the requested role,
realm and enrolled-peer scope before looking up a peer or isolation selector.

A classify caller can stop waiting while the assignment remains under peer
custody. A successor requires the controller's matching stop challenge and
the original peer root's durable exclusion evidence. The supported workload
is one synthetic document header, with native limits on one Darwin host and
boot. The loopback protocol authenticates traffic and leaves payloads visible
to the fixture relay. Controller and peer roots have independent databases and
lifetime locks.
