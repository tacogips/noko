# Foreground approval admission and first durable effect

## Invariants and decision

One reviewed private history has one foreground parent, one authenticated
companion and one pinned run directory. The launch root, projection pin,
companion cwd, fd 6, ticket run identity, lease, metadata owner and base of
every companion environment path must denote that same directory. A valid
Status ticket admits a session without acquiring an installer lease or
spending authority. Admission alone earns zero compared rows.

For mutation, count each attempted nonce once even across loss. A first
effect requires independent evidence of the authorized change under
custody. Preserve distinct observations of attempted work, durable intent,
object identities, receipt publication, cleanup and release. Never use a
later result to satisfy an earlier cut.

This proposes **one private approval layout exception** to the
[launch ABI](deskproof-launch-abi.md#layout-observations-and-completion)
after evidence and independent review. Retain the [base](deskproof.md),
[repair](deskproof-repair.md), [private seams](deskproof-private-seams.md#approval),
[clock](deskproof-approval-clock.md) and [transport](deskproof-transport.md)
contracts otherwise. No production, algorithm, model, proof, schema, entry
or wire change. Source baseline 466e42676817416afbf788b54ef26cbd26f6f00a.
The incoming serving report at 4b729b40 and scoped review at 10d14094
describe prior work. Neither establishes a current private run. Both
reported differences are predictions pending independent evidence.

## First required observation on the unchanged layout

Before any implementation, the coordinator must preserve an **authenticated
failed attempt** on the integrated baseline. Start with existing complete
logs and receipts. Use the original approved private approval history
from the independent generation inventory, preferably
`physical_competing_lease_run` (physicalInit, 15 rows including init)
if so routed. Bind its exact identity before execution. Do not invent a
one-row trace, change a route, derive approval from the files being tested
or use the control inventory. Missing authority blocks this step.

1. Independently match generation receipt, approved canonical inventory
   digest and membership, History digest, model revision, source and
   imports, generator options, schema 3, start and operands, name or
   seed/index, purpose, fixture, route, rows, trace length and SHA-256.
   Reject aliases, duplicates and extra or missing entries. Keep a fresh
   attempt nonce separate from any command nonce. Verify exact inputs and
   receipts against trusted pins before and after use. A self-consistent
   launch pair or a locally computed manifest alone cannot authorize it.
2. Use the actual integrated replay main with DESKPROOF_BOUND=true and
   the real stage.BuildPlan, build_lane and run_history. Require the
   deliverylocal predecessor receipt, reviewed production copy, links,
   plist, helper pins, compiler, mode, collections and complete source/load
   dependency sets. Only private/launcher/approval_steps_darwin.odin and
   transport/approval/entry_darwin_test.odin enter the staged command
   package. Pin runner and test image separately with build receipts.
   Select only `-tests:deskproof_session`, one test thread, fatal bad
   memory, STATE_LOG and exact `main.deskproof_session` accounting.
   Stage the two local clock predicate tests separately. No scratch
   entry, control peer, custody overlay or source rewriting.
3. Keep the original `run.XXXXXXXX/case`. Independently decode retained
   NDPL and NDPP against the approved inputs and actual pins, full modes,
   hashes, exact lengths, EOF, launch SHA, timing and root. Require the
   private trace copy byte-for-byte, checkout argv runner/approval/trace,
   positional 9 and 12, selection equal to bind over the same fully
   validated owned bytes, exact init, launch_info and sealed_plan.
   Preserve running-image checks on both sides, projection-only peer 9,
   request/reply 10/11, NDPF identity, index and request hash. No worker,
   wait allowance, inherited launch, trace, expected output or next input
   at the peer. Record failures of any precondition at their own cut.
4. Retain separate exclusive output, process.json, launch.bin,
   projection.bin, exact ITF, companion.json, companion.log,
   companion.stderr.log, stdout.log and stderr.log with pins, lengths,
   hashes and complete log paths. Check report launchSha, firstError,
   row/field/occurrence/remote error, actual pid, raw wait, decoded exit
   or signal, drain/EOF, Closed, group finality, reaping, forced and
   uncertain flags, log completeness, native test states, all cleanup
   errors, checkout exit and stage failure. Keep both original streams
   even when native_tests.exact rejects the combined transcript. Do not
   infer a wait, clean termination or comparison from a printed line.
   Missing, truncated, unauthenticated or uncertain evidence cannot
   establish the predicted diagnostic. Preserve it as a separate blocker.

### What should distinguish the failure

In tests/deskproof/transport/stage.py, history_workspace creates the outer
private run and environment uses it for checkout scratch. run_history
creates a different root named `case` and six children. launch_bytes seals
its path and pin in NDPL and projects the pin and launch digest in NDPP.
In replay/approval/replay_darwin.odin, bound_history routes private to
run_bound_admission. fixture_darwin.odin open_approval_parent flocks this
inner root exclusively, creates workspace and install there and owns the
socketpair. link/session_darwin.odin checks approval_layout against the
sealed root, maps workspace/install/socket/root to 3/4/5/6, changes cwd
by descriptor and builds the environment from the same root. 7/8 are
absent for Status. The checkout keeps the lease and services the other
endpoint in link's bounded poll loop.

The parent sends a 474-byte NOKODLV1 Status ticket with actual run,
workspace and install device/inode pairs, nonzero synthetic caller/run,
zero nonce and transaction, raw now plus 30 seconds, SHA-256 of
`status\0` and absent optional inputs. The singleton accepts the link,
reads request zero, exercises predicates, parses real Status and calls
open_session once. In odin/cmd/noko-desktop-delivery/launcher_darwin.odin
descriptor protection, nonblocking channel, peer PID equal to parent,
effective uid, SO_NOSIGPIPE, full transfer, magic, fields, flags, argv
and live ticket precede launcher_environment. The latter uses Darwin
F_GETPATH on **6** and requires a leaf starting with `run.` with a
nonempty suffix. An ancestor named run.* cannot satisfy it. Refusal
precedes opening local owners, session_current, metadata and installer bind.

Require row 0 occurrence 1, authenticated 50-byte failure reply, code 4,
`launch.openSession.environment`, remote Authority, complete transfer,
positive bracket before ≤ ticket ≤ after, live deadline, environment false,
runLeaf=case, acquired=false, consumed=false and zero command cleanup
errors. Check the actual parent partial-transfer and cleanup diagnostics.
The environment probe is a second read. Corroborate with stable physical
names, pins and child paths throughout. No raw authority in logs.
An earlier predicate, parse, peer, transport or filesystem failure, a
different leaf, unexpected success or later divergence stands as observed.
Stop attribution and investigate before changing layout. Preserve the
full history, first prefix and last good preimage, including absence of
a compared init. Never convert the failure into a positive history.

## A. Shared stage owner only

After that baseline and approval, change only
`tests/deskproof/transport/stage.py` and
`tests/deskproof/transport/test_stage.py`. In run_history's existing
bound layout branch select the direct child `run.case` for
`history.lane == "approval" and history.route == "private"`, otherwise
keep `case`. The parent is already unique per attempt. Create exclusively
under that fresh private parent before sealing anything. No hardcoded
absolute base, second root, symlink, rename after bind, fd substitution,
environment override or compatibility retry. Preserve runner HOME and
scratch, output cwd and evidence isolation. Do not precreate workspace
or install over the checkout's exclusive mkdirat.

Use the one resulting case_root everywhere, including process evidence,
six pinned direct 0700 children home, scratch, config, data, state, cache,
NDPL path and full pin, NDPP projection and all rechecks. Keep canonical
physical descriptor walks, no-follow named/open equality, owner and mode,
2..1023 encoded path bytes including all derived paths (also workspace
and install), 8192 record cap, private parents and exact file limits.
Fail on overflow even if the former shorter name fit. Keep budget,
collision-safe closed-default mapping, umask 077, isolated offline
environment, diagnostic custody and cleanup rules. Preserve 9 through
sealed_plan and single close of 12 according to projection_consumed.
The earlier pre-bind ownership issue in [owner retirement](deskproof-owner-retirement.md#separate-coordinator-work-on-launch-custody)
remains separate. No probing reused slots or implicit clearance of that gate.

### Paired controls

* Repeat the approved entry with fresh seals and the same stimuli and
  pinned binaries where inputs permit. Require environment true, successful
  open_session, same-device named private workspace/install under the
  ticket root, contention from a fresh description, metadata owner bound
  before installer, no acquire or spend, balanced closes. With today's
  unchanged diagnostic, the strongest positive signal is **code 5 with
  primary None**, row 0 `launch.initialObservation`, zero cleanup.
  Codes 1–3 and code 5 with another primary fail their own cuts. Code 5
  alone proves nothing about dispatch. deskproof_admission_reply always
  sends failure and returns false, exchange_admission returns Remote and
  the caller aborts and fails. Expect a red process, no checkpoint and
  no Closed success. Keep the same exact test and wait requirements.
* Preserve the old real invocation as the negative twin. Separately
  exercise `case`, bare `run.`, wrong environment base or child,
  missing/insecure/replaced child, alias, wrong root pin or fd, wrong
  workspace/install name, lost lease and substituted peer or ticket.
  Mutate one boundary at a time only in isolated controls. Seal valid
  old-name inputs before launch to reach the launcher. A corrupt seal
  must fail earlier. Distinguish spawn refusal, ticket failure, environment
  refusal and later custody refusal. Never add a selectable bypass to
  stage or product. Require zero unauthorized effects and no next request.
* Extend the real foreground test_stage matrix to assert actual recorded
  root, projection, cwd, children, stream identities and events. Its
  approval control uses home/config and a service byte. Its clean finish
  tests transport only. Keep all old literal goldens, invalid selectors,
  substitutions, budgets, log, timeout, cleanup and singleton negatives.
  Bound public approval retains case and 9 alone. Owner, custody and
  handoff retain case, their exact routes and no approval resources.
  Preserve handoff sibling, ledger, starts and frozen public negatives.
  Install and overlap remain unbound with neither descriptor. Compare
  unchanged lanes against their own baseline including existing reds,
  historical witnesses and minimized pairs. No new acceptance entries.

## B. Independent installer observation owner

This investigation is independent of A. Before changing any observation
or expectation, obtain baseline evidence from the unchanged approval
tests, particularly `approval_live_first_effect_precedes_publication_and_complete`,
and original consumer on independently pinned inputs. Target
`expiry_minus_one_run` (fresh upgrade effect row 5),
`approved_recovery_run` and the physical competing-lease word separately.
Keep historical and current schemas and routes distinct. The public path
can stop at wire validation and the private path currently stops at init.
Do not claim either reached effect. A separate ordinary fixture can
witness an operation, never fill that gap. Retain earlier differences
including argv_binding_run step 2 Unauthorized versus Allow.

In tests/deskproof/approval.qnt consume increments attempts and spends,
response records the reply, and successful effect sets effects, journal
and inodeChanges to one with Recovery_Required. publishReceipt separately
sets receipt, clears logical journal and reports Committed. The model
does **not** increment inodeChanges on attempt. It does couple successful
effect to a binary inode observation without naming the object.
In local/install_darwin.odin successful consume sets run.attempted before
the final veto. That flag preserves uncertainty even without mutation.
Fresh Write_Intent calls save_next in install_records_darwin.odin, which
creates .pending, takes its self identity, writes and checks it, renames
over the pinned state, syncs and rechecks. A successful save can replace
the **state inode** while every app slot and member stays fixed.

The reviewed apply_attempt compares only `a.first.slots != a.image.slots`.
This misses the record and compares entire Node_Image values, so metadata
alone can also look like an inode change. The existing test's unequal
Raw_Record includes bytes. Its created count alone cannot prove the
rename. receipt_from_image checks a prefix and digest, not every self
field. A slot-only first comparison is therefore insufficient to decide
a model error. Keep `effect.first.inodeChanges` and the subsequent
`effect.first.projection` failure visible. Do not use the historical
terminal increment, an attempted write, any byte difference or a later
candidate move to turn either green.

After baseline, allow additive evidence only in
`tests/deskproof/replay/approval/{fixture_darwin.odin,records_darwin.odin,approval_darwin_test.odin}`.
Keep the existing comparisons. Capture in one local.apply under both
independently probed locks and the adapter lease, with stable borrowed
callback data and checked, owned copies before return.

1. Pin root, control, old state, absence of pending, all slot and member
   names, metadata, bytes, receipt and journal before consume and again
   at final veto. At created record actual kind, occurrence, borrowed fd
   stat and independent no-follow named pending identity while old state
   remains. Do not close the borrowed fd. Keep old and new identities
   distinct even if a later name disappears or an inode is recycled.
2. At the first subsequent loop cancellation observation before reloading,
   require exact pending-to-state device/inode continuity, old state
   replaced, pending absent, complete authenticated v3 bytes, self and
   control pins, expected intent transaction and unchanged receipt,
   sequence, slots and members. Check actual successful operation and
   errors separately. A creation alone or unobserved sync cannot certify
   successful durability. Keep independent failure and uncertainty counts.
3. Capture each subsequent change, first slot transition, receipt with
   journal still present, cleanup, release and reopened outcome separately.
   Preserve historical source/destination pins and per-object counts.
   Do not equate the model journal bit at publication with physical
   disappearance. For Recover derive the actual first inverse move, swap,
   cleanup or clear from the pinned interrupted schedule. Require exact
   before/after placement and original receipt where undo leaves it
   unchanged. No universal Write_Intent or assumed Committed on Recover.
4. Pair with veto after successful consume, negative/lost reply, no-op
   Complete, unchanged preview, interrupted save, same bytes/new inode,
   metadata-only change, substituted pending or state and wrong occurrence.
   Require the intended first mismatch, no extra spend and unchanged
   inventory where required. Preserve inaccessible cuts as open.

Only after independent adjudication may a later proposal map the binary
counter to a proven first object identity transition with separate exact
slot checks. If the contract requires a slot move at intent, or any legal
schedule lacks the required effect, preserve the counterexample and
request a separately versioned refinement with invariant first, old
identities and verdicts intact. No widening to arbitrary changes, dropping
counters, edits to approval.qnt or replay comparator here. Require a Lean
theorem before any new exact algorithm and coordinator verification of
any new model before dependent code.

## Independent command and later history obligations

Keep odin/cmd/noko-desktop-delivery/offline_launcher.py unchanged.
OfflineRun creates its own random run.* below the resolved private base,
locks that directory and creates all eight direct children. Its fd 6
already satisfies the leaf rule. The ordinary replay fixture under
desk-approval.* uses local APIs directly. Neither exercises the staged
cwd and projection chain. The witnessed command has a real serialized
parent, fresh ids, digest over each argument followed by NUL, independent
deadline, exact challenge and issued/consumed serial checks. The current
Status service only writes a ticket. It cannot witness a nonce exchange.

Coordinator retains unchanged replay/approval/command_witness.py with
--command, --cut-helper, --source, --toolchain, --source-digest,
--toolchain-digest and --revision independently pinned, offline fixture
icon and actual staged versions. Preserve transport/cut/main_darwin.odin
and command_cut_darwin.odin. The 60 s helper borrows RUN_FD and B,A,C
pins (32 hex, colon, 64 hex), cwd run/scratch and outer resolved TMPDIR
for the descendant check. Keep path, lease and private directory checks.
Retain real argv and over-window refusals, zero spend, post-swap Status
Recovery_Required with receipt A/B sequence 2, unchanged preview record
and review, separate empty desired rejection, exact Recover desired A,
one spend, original A/B inodes restored, scratch slots absent, receipt
unchanged, Unchanged and repeat Complete with identical settled record
and no new spend. Preserve refusal diagnostics and failing exit.

A and B can proceed in parallel after their evidence prerequisites.
Freeze A against the original consumer before integrating B. Serialize
deliverylocal integration with custody. No shared link, replay main,
private harness, entry, recipe, witness, tooling beyond A, or other lane
edits. Reserve the following work for **separate review after refreeze**.

* The launcher owner alone has tests/deskproof/private/launcher/approval_steps_darwin.odin.
  The checkout owner has tests/deskproof/replay/approval/wire_darwin.odin
  and replay_darwin.odin, taking the three B files only after handoff.
  Freeze the typed input and observation table together. Keep Status
  diagnostic separate. Never open Status then transplant a mutating
  request or pre-authorize a future row. If authority for a valid command
  cannot be obtained from permitted inputs at the required cut, stop there.
* Require one stable Session, exact peer and ticket, independently checked
  ordered up/A/B predicate vectors, swapped arguments, digest-only change,
  embedded NUL and distinct job digest. Preserve caller/run, nonce,
  verified, root, verb, sequence, source, desired, transaction, review
  and deadline checks at their actual boundaries. Keep outer flock,
  installer flock, adapter acquire/release and competing Busy probes
  distinct. Retain all six bracketed raw ns samples in order from ticket,
  snapshot, grant, send, positive reply to first enactment. Preserve
  positive nondecreasing time, strict expiry, inclusive 600000000000 ns
  window, five-second transfers and all clock vectors separately. Never
  inject raw vectors into live samples. Keep spent-before-transfer,
  negative, lost, malformed and delayed replies, spent repetition,
  post-consume veto uncertainty, continuation without reconsume,
  Build/Stage spend and Inspect/Package no-spend. Keep real alias coverage
  open where only a symlink refusal exists.
* Compare actual init and every indexed action including repeated dispatch
  and stutter, all fields and ordered cuts before checkpoint and next
  request. Preserve structural preflight, paired semantic mutations and
  first-error abort. Only complete Close, request EOF, cleanup,
  Closed(N,0,0), reply EOF, exact zero waits, group finality, clean logs
  and exact singleton completion can earn replay credit.

## Coordinator gates still open

Apply [all private gates](deskproof-private-seams.md#cleanup-and-coordinator-gates)
and [transport accounting](deskproof-transport.md#inventory-and-dependency-order)
including later lane additions and historical failures separately.
Preserve all 39 approval names and 204 rows, both starts, definedness,
ready Veil and exhaustive safe, Rust 1000 × 60 seed 12345 per start,
directed seed 12345, Rust-first noSpentLoss and noApprovedRecovery
refutations 20000 × 60 seed 42 with intended edges. Preserve every
other bound, theorem, marker, mutant, negative and regression. Use
formal.py evidence keyed by source, transitive imports, options, tools
and Raven pin with intact logs. Two heavy slots globally, 180 s per
search, timeout or missing engine leaves no verdict, no identical timeout
retry, one isolated kill retry, documented single-model Java fallback
only after native no verdict with immediate teardown.

Resolve the checkout build root before HOME isolation. Keep generated
artifacts and evidence under coordinator-owned .raven, retain unresolved
scratch, reap before cleanup and remove only owned runs. Keep scoped vet,
all existing and five added approval tests, standalone staged predicates,
command and installer importers, fatal bad memory, allocation controls,
applicable sanitizers, safety, packages and check modes. Preserve ordinary
-o:none and release-only speed. Rebind changed builds and replay the
current integrated consumer independently of formal results. Record
terminal status and complete log path for each command. Defer remaining
discovery, proofs, models, mutations, acceptance and one full mise run test
to final integration. No execution or verification verdict in this design.
