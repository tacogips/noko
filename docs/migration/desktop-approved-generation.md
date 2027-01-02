# Approved generation for private desktop launches

**Invariant.** A managed app may enter election, select a sibling, admit a
request or issue new child authority only while the foreground owner holds
the same private run and the committed current installation agrees with
the owner's independently approved state. The executable launched by the
owner, the running app's original file and the selected CLI must belong to
that exact tree. Freeze their identities once. A change to either name,
object or content, a different receipt even for the same bytes, or loss of
custody fences new work until a fresh authorized launch. A refusal never
supplies an alternate image. Existing work retains its stop and recovery
paths.

This addresses only P1 `desktop-approved-generation` in the integrated
browser/native gap assessment and [desktop delivery](desktopdelivery.md)
items 5 and acceptance 2. At `a5e62e1aa6e2420f1a24de437dcba95ebf516340`,
`bins/noko-app/src/main.rs` delegated to the design-only window in
`crates/desktop/noko-desktop/src/lib.rs`. The standalone cask declaration
did not implement this check. This is an explicit native commitment.
Distribution, signing, Finder enrollment, live update and historical
launch options are outside this change.

## What the shipped sources establish

**There is no production handoff today.** In `odin/cmd/noko-desktop-delivery`,
`offline_launcher.py::OfflineRun` owns the run flock and pinned directories.
Its control accepts input files and delivery requests. Its spawn target is
the delivery command. The command's status operation ends with a report and
closes the session. Neither launches the elected app with an approval.
`tests/desktop_delivery/command/check.py` exercises help, invalid arguments,
CLI, storage and a separate sibling consumer. A successful probe cannot
establish what the real no-argument app admits.

In `odin/cmd/noko-app/main_darwin.odin`, argument handling precedes HOME,
`desktop_owner_open`, attachment or election, then service setup and
`desktop_jobs_start`. In `odin/desktopjobs/{owner,jobs}_darwin.odin`,
`open_elected` obtains owner resources and `open` calls
`workerhost.desktop_sibling` before validating the run directory and
`app.lock`. Jobs.app_pin identifies the profile App directory. It says
nothing about the app binary. The service binds before the hub starts.
The shell can run with launches unavailable.

`workerhost/process_darwin.odin` resolves the executable name and pins
adjacent noko by file identity, hash and protocol seal. `desktop_spawn`
rechecks that CLI. `desktopjobs/child_darwin.odin` checks self against the
parent's record. Neither knows which build was approved. Reopening the
current pathname via `pin_image` cannot identify a previously mapped
executable after a swap. The CLI seal is no requirement on noko-app.

### Evidence and authority

* The reviewed build pin binds build inputs and role outputs. The bundle
  pin is generation plus digest of the canonical bundle record. That record
  binds the build, metadata, ordered members and tree digest. Version, build
  number, tree digest alone, adjacent files and protocol do not confer
  approval. Keep all five leaves and directory, image, size and mode rules.
* The private installer owns `.delivery-control/state`, its journal,
  transaction and review, current and previous trees, member identities,
  removal progress and metadata evidence. Preserve v3 control and self
  identity, creation observations and legacy v1/v2 absence semantics per
  [metadata custody](desktopdelivery-metadata.md). Preserve stage metadata
  under the separately pinned run owner. Never synthesize absent evidence.
* Follow `dispatch(.Status) → local.apply(..., nil) → install_run →
  install_locked → observe_install`. The independent root lock, record and
  inventory checks, occupied-slot inspections, final snapshot, release and
  close results matter. Status returns directly before adapter.decide.
  Adding a check solely in `install_decide` would miss it. Empty status can
  succeed. Require a committed, nonempty current, clean result and exact
  state and receipt transaction. Reject pending, journal, incomplete,
  foreign, missing, busy, recovery and cleanup uncertainty.
* Command `inspect_installed` uses `staged_manifest` from
  `workspace/stage-<generation hex>/bundle.record` and `local.inspect_at`
  on the actual slot. Retain sidecars for both pins. Standalone
  `local.inspect` expects a root `bundle-<generation>` leaf. The command
  does not publish that layout. Do not create it, parse private state in
  the app, or substitute inspection of the staged app for installed status.
* The delivery ticket, consumed write nonce, compatibility attestation,
  preview digest, public state token and dry plan carry no job permission.
  Deskproof generation, build, invocation, replay and comparison receipts
  attest their own exact inputs and outcomes only. Neither those receipts
  nor slot records, run journals or terminal workflow receipts approve
  software. Keep their formats, inventories, checks and owners separate.

## Proposed private path

1. Add one foreground control to the existing trusted OfflineRun, for
   example `{"launch":{"expect":"STATE","transaction":"TX","current":"PIN"}}`.
   Require the operator's independent selection of the reviewed committed
   result in this run. Bind it to the owner's retained successful apply
   result and reviewed target, or an explicitly reconciled recovery result
   and its surviving committed receipt. For recovery compare the restored
   or committed mapping against the original reviewed transition. Obtain
   the surviving receipt transaction from fresh status, which can differ
   from the recovery request ID. Never adopt the first observed status,
   accept a superseded selection or infer approval from the app. Fail
   closed on lost history. No new persistent approval database.
2. Serialize the entire operation against invocation and input writes.
   Before executing product code invoke the existing native status under
   the same lease, wait for exit zero and validate its bounded single
   response, clean committed result, exact canonical state, sequence,
   current, previous and transaction. Reject duplicate or inconsistent
   fields. Bind to the actual run, workspace, install and private home
   identities. Under continuous exclusive custody open and retain the
   named Current tree, Contents, MacOS, app and CLI with descriptor-relative
   no-follow checks. Capture their IDs and stable role lengths and SHA-256
   before exec. Cross-check against the validated tree by bracketing this
   observation with matching clean status and rechecking named versus
   open objects. Spawn only that absolute Current/Contents/MacOS/noko-app
   (Current is Noko.app), no arguments, private environment and empty PATH.
   No arbitrary path, command, shell, new installer verb or write grant.
3. Pass pinned workspace, install and run descriptors and a fresh private
   socketpair at 3, 4, 6 and 5 respectively. Use a distinct versioned,
   bounded, exact launch frame, separate from NOKODLV1. Include caller,
   run, root IDs, profile home ID, full expected state using
   `desktopdelivery.decode_state`, transaction, original tree and role
   observations, fresh nonce, parent and spawned PID/birth and bounded
   startup deadline. Bind a single challenge/reply to this child and nonce.
   Check peer PID against the actual parent, euid, own PID/birth, exact
   lengths, no trailing data, raw monotonic time without regression, lease
   contention on an independent description and named roots as in
   `launcher_darwin.odin`. Use bounded poll, short IO and EINTR handling,
   no SIGPIPE. Mark inherited descriptors CLOEXEC immediately and exclude
   them from every child. Keep the channel live for loss detection. Reject
   EOF, replay, timeout, wrong peer, malformed or missing parts. Startup
   freshness does not extend a delivery grant or replace job deadlines.
4. The trusted foreground parent and exclusion of other writers from
   inspection through exec and physical shutdown are explicit assumptions
   of [the private run](desktopdelivery-command.md). A same-user socket or
   arbitrary caller-supplied descriptors cannot establish that trust.
   Retain the pre-exec app descriptor in the parent through launch and
   validate the exact child before acknowledging. The app must match its
   resolved executable to the named descriptor walk and the **pre-exec**
   file and digest, then hold its own open original through join. This
   continuity under custody binds the running image. A fresh hash of
   whatever now occupies the name cannot replace the pre-exec observation.
   If continuity cannot be established, refuse. No claim of atomic
   path-based exec against an uncontrolled concurrent writer.
5. Parent waits and reaps, refuses delivery operations throughout and
   requires explicit clean drain/join acknowledgement plus confirmed exit
   before releasing product custody. Attachment never releases another
   owner's custody. On channel loss, abnormal exit, unjoined descendants
   or ambiguous shutdown fence the run for owner reconciliation. Never
   clear that fence merely by resetting `_in_flight` in a finally block.
   No automatic restart, installer repair, lock breaking or unrelated kill.

### Startup and admission

Preserve sole `--help`, usage errors and output failures before all launch
IO. For no args classify **before** HOME effects or election. Resolve the
actual executable independently of argv. A bundle layout (including
Contents/MacOS under stage, previous or renamed slots), a managed launch
channel or an ambiguous managed location requires managed validation.
Check original and canonical paths, reject aliases, partial layouts,
unresolvable paths and substitutions. Treat a bundle shape only as a
requirement to check. Missing receipt, missing parent or broken validation
cannot fall through to loose mode. Reserve the launch channel explicitly
for the owner protocol, never use an environment opt-out. Only a positively
identified ordinary loose, non-bundle launch outside the delivery layout
with no handoff keeps existing unmanaged election, attachment, sibling
checks and unavailable-jobs behavior. A copied loose development pair
has no managed status. Preserve direct unmanaged offscreen consumers.
Unprovisioned private installations may run managed jobs with this owner
and ordinary consent. Passkeys remain unavailable and no signing, TCC,
helper or provider privilege follows.

Use a Darwin app-side read-only adapter over the public delivery APIs.
Open run and workspace with independent IDs, bind stage metadata, open
root and bind an Install_Adapter restricted to status. Acquire/release
check the live parent, lease and named roots. Cancellation detects loss.
Deny every mutation callback including source and consume. For inspection
use the same bounded 0600 stable sidecar read and `inspect_at` as the
command for each occupied slot. Copy Current's role evidence and returned
tree ID inside the callback. Publish only after `apply(.Status, nil)`
and all checks and cleanup succeed. Compare the full state, transaction,
tree, ordered exact members and both role observations to the launch
frame. No second command during product custody. No installer change
is required.

* Before `desktop_owner_open` validate managed startup. On failure exit 1
  with a bounded diagnostic before profile creation, activation, logs,
  Desk, services or launches. Preserve Refused, Attached and Elected
  semantics. Only Elected can own jobs. Pass the frozen approval explicitly
  into a managed elected constructor. Revalidate **before** calling
  `desktop_sibling`, compare its returned path, device, inode and SHA to
  the approved CLI and recheck both named images before publishing Jobs.
  Preserve the 1024-byte path, executable safety, seal and hash checks.
  Never invoke the unguarded constructor as recovery. Fail closed before
  service binding on mismatch, unwind already acquired owners.
* Bind a generation guard to the same runtime and jobs table through join.
  Check confirmed Catalog in `catalog_run_action` before selection and
  again in `catalog_launch_borrowed` before `runhome.reserve`. Check
  Instance Run, Concurrent and Reload in `desktop_authorize` before
  selection. Settings takes the same Source review. In `jobs.launch`
  require the live matching guard before ticket advancement or pending
  publication. Selection can already hold the owner mutex. Keep blocking
  inspection outside selection and jobs locks, use a synchronized
  same-session veto inside, never re-enter owner observation there.
  Keep one-use review invalidation on refusal. No reusable consent.
* Repeat full installed status and original app/CLI comparisons on the
  service thread before taking a slot and immediately before spawn.
  Recheck stamp, stopping and time after expensive IO. Serialize status
  access without holding jobs or owner locks. Preserve `verify_elected`,
  profile, target, grants, incarnation, lifetime locks and CLI
  `desktop_image_current`. Check continued custody and unchanged pinned
  names and stable metadata against the full observation at Intent,
  Prepared_Ack and Start_Ack queue and each pending flush. Fail closed
  on any drift, including same-byte inode replacement, original app
  replacement with unchanged CLI, whole-tree exchange or A→B→A. Never
  refresh the pin in place. Keep the original descriptors and compare
  open and named identities, size, mode, timestamps and generation.
  Full checks include storage, resources, receipt and retained backup.
  Fast vetoes between full checks rely on the exclusive owner assumption.
* Preserve child self-hash, nonce, PID/birth, exact argument and binding
  checks, durable Intent and reservation barriers. A preexisting mismatch
  causes zero new reservations, slot writes, spawns, dispatches or profile
  mutations. A later failure cannot undo an already reserved number,
  transmitted frame or committed row. Stop further authority, request
  stop, reap and retain existing indeterminate/recovery semantics. Never
  delete history or claim a definite refusal after possible delivery.
  Continue cancellation, drain and observation. No new starts after loss.
* Store immutable fixed-size pins by value. One stable owner holds
  descriptors, synchronization and callback storage. Borrow it through
  physical supervisor join, including startup failure and NOT_STOPPED.
  Close root then workspace then run, check every close, release once.
  No retained arena views. Preserve shutdown ordering and the 3000 ms
  supervisor grace. Check cancellation between inspections and measure
  worst-case latency against existing deadlines. Never extend a deadline
  or skip verification to obtain a successful launch.

## Proof boundary and file order

Keep `tests/deskproof/{approval,install,custody,owner,handoff,overlap}.qnt`
and all existing gates unchanged. Their safe obligations cover grant
scope and clocks, receipt and recovery order, physical metadata custody,
profile election and publication, durable handoff and settlement, and
locked competing instance admission respectively. Preserve additional
invariants including handoff settlementSafe, all witnesses, private
seams, transport receipts, bounds, regressions, mutations and current
consumer replays. None relates a pre-exec app to first sibling selection.
No new exact algorithm or Lean binding is needed.

The one new state machine is the private launch session. Before dependent
code specify `tests/desktop_delivery/managed/generation.qnt` separately.
Use two distinct same-protocol generations, two file identities per role
including equal bytes, two owners, absent/current/previous, changed
sequence with equal pin, clean/interrupted and live/lost custody.
Model approved observation, exec, challenge, election/attach, first
selection, admission, queued request, spawn, authority send, loss, drain,
join and fresh restart. Permit substitution and loss between every cut.
Record init and every operation, inputs, frozen and observed identities,
decision and effect counters. Express `safe` as the opening invariant at
each authorizing event using the independent pre-event observations,
plus immutable pins, no effect increment on denial, no recovery from
fenced without fresh launch, and no switch while unjoined. Distinguish
already issued effects from later observations.

Require reachable counterexamples to `noApprovedStart`,
`noMixedFirstRefusal`, `noAppOnlyReplacementRefusal`,
`noQueuedCliReplacementRefusal`, `noStaleRollbackRefusal`,
`noLostOwnerFence` and `noFreshRestart`. Independently remove each
comparison in controls and require detection. Simulate then verify and
refute before production changes. Replay from a separate consumer against
real guard transitions using only decoded inputs, comparing every output
after init and each action. Keep OS identity, actual exec and IO as native
obligations. No proof verdict is asserted here.

Small independent changes after review, in order:

1. New model, replay consumer and external fixture under
   `tests/desktop_delivery/managed/`. No edits to counted harnesses.
2. `odin/cmd/noko-desktop-delivery/offline_launcher.py` for owner control
   and supervision. New `odin/cmd/noko-app/generation_darwin.odin` for
   frame and lifecycle, `installed_darwin.odin` for the status adapter.
   Keep delivery imports at the app composition boundary. No builder,
   installer, command ABI, manifest, worker wire or packaging edits.
3. `odin/cmd/noko-app/{main,jobs}_darwin.odin` for startup and lifetime.
   `odin/desktopjobs/generation_darwin.odin` for the replayable guard,
   `{owner,jobs,slot}_darwin.odin` for explicit binding and enforcement.
   Keep unmanaged API compatibility and reject zero managed bindings.
4. `odin/appmodel/desktop.odin` for the borrowed preflight callback and
   `odin/appscreens/flows/{desktop_source,desktop_launch}_darwin.odin`
   plus `odin/appscreens/instances/desktop_reader_darwin.odin` for the early
   guards. No delivery imports in screens, workerhost or the ordinary CLI.

## Independent offline acceptance

Use a private foreground run, isolated HOME/XDG/scratch, paths with spaces,
empty PATH, reviewed fixture icon and two real builds with different
role bytes and the same protocol. Record independent hashes, IDs, state,
transaction, profile snapshots and counters at each cut. Exercise the
actual launch control and shipped app for early exits and pre-election
denials. For success use a coordinator-built test composition of the same
app entry with an offscreen Desk and deterministic Source actions, built
from a separately reviewed fixture export through the normal build/stage/
install chain. Substitute only the Desk and event source in that export,
never patch an installed image or expose a production bypass. Compare
with the unchanged production export and report this distinction.
Use event barriers, real election, local no-provider workflow, real sibling
and storage, count exec, Intent, reservation, start and durable completion
independently. A driver alone or app help is insufficient.

* Install A, require exactly one reviewed start and terminal receipt.
  Exercise duplicate consent, attach, missing unmanaged sibling and
  loose compatible pair. Check help and invalid argv without HOME.
* Before exec and independently before first pin mix A/B, replace just
  the app, CLI, storage, icon or plist, exchange directories, remove
  sidecars, change metadata, submit stale or wrong-root state, replay
  a channel or lose the parent. Require zero unauthorized starts.
  After pin repeat app-only and CLI-only replacements including identical
  copies, before confirmation and between enqueue and spawn. Test loss
  during partial send, drain and unconfirmed join separately.
* With all products joined, exercise compatible reads, reviewed upgrade
  to B, interruption on both sides of receipt publication, fenced reopen,
  authorized recovery twice, rollback to A with advanced sequence and
  uninstall. Reject old approvals even after rollback. Compare the same
  isolated profile and unrelated sentinels across delivery operations,
  accounting separately for explicitly authorized workflow records.
  Include allocator failure, lock contention, short IO, close failure
  and deadline exhaustion. No external effects, credentials or visible UI.

Coordinator retains formal execution, scoped native checks, importer and
package checks, safety, check modes, applicable sanitizers, independent
review and final integration. Keep exact inputs, final exits and complete
log paths. This document records source inspection only. Implementation,
verification and evidence remain open.
