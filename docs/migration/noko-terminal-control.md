# Local terminal cancellation and reconnect

Design for Noko `8560d038`, approved by the independent design review. The
checks under Acceptance evidence are requirements. `verify:terminal-control`
exercises them; this document records no run result.

## Limitations

* A run held by a live writer cannot be cancelled. The guarded owner path
  answers busy and leaves no durable intent, unlike Rust.
* Cancellation targets one local run. There is no UUID routing, remote
  transport or proof that a live provider worker stopped.
* While the run is held, only its committed receipt is shown, without receipt
  rows.
* A healthy poll takes the store owner lock briefly, as plain refresh does.
* An unknown outcome stays latched for that revision until the session ends.
* Termination by signal does not restore the terminal.
* Allocation failure is exercised for the controller buffers only.

## Reference and scope

At Rust `a5e62e1aa6e2420f1a24de437dcba95ebf516340`, app-core
`tui_bridge.rs` distinguishes `CancelDrone { drone_id }` from revisioned
task cancellation and manual drain. The TUI `busy_turn_control.rs` test
types a UUID and observes delivery to the host while the delegator remains
busy. The command's `tui/busy_turn_test.rs` goes further. Before releasing
the blocked model it checks both stored Cancelling and the matching inbox
intent. Neither observation establishes worker termination.

`src/commands/tui.rs` forwards `tui.cancel_drone`, reports the control
result separately and refreshes the combined snapshot on request or a
two-second tick. A failed refresh publishes Disconnected and polling
continues. The remote adapter also sends the drone ID. These sources do
not establish exactly-once delivery across transport failure.

The Odin target is one explicitly selected local workflow run. A receipt
row, task, worker PID or most recent run never selects it. Support confirmed
nonterminal singleton runs accepted by the guarded owner, including parked
runs. Show the actual state. A parked run alone cannot demonstrate live
worker cancellation. No UUID routing, remote transport, provider launch or
Rust inbox equivalence is claimed.

## Command and input

Keep `noko tui --store ROOT --run-id ID`, `--help`, plain output and
the existing `runhost.status_snapshot` path unchanged. No control worker
or write capability there. Add exactly this interactive form through the
existing TUI dispatch on Darwin.

    noko tui --control --profile-dir DIR --profile NAME --run-id ID

Reject mixed, repeated, malformed or extra operands before I/O (usage 2).
Require a real input and output TTY for control (otherwise refuse with 1).
Use canonical run IDs and the same public localconfig resolution, admission
and effective Run_Store as `local_main.odin`'s `do_session`. Never fall back
to HOME, a default profile, raw store override or endpoint.

* Only decoded, unframed browse `c` on a fresh eligible snapshot arms.
  Paint profile, run ID, revision and `y confirm / n back`. Require the
  complete prompt to be visible and a separate typed `y` after successful
  draw. Discard queued confirmation in the arming batch. No repeat sends.
  Disarm on other input, paste start, lost visibility, refresh, changed
  target, disconnect or exit. Keep normal quit keys effective. Quit never
  requests cancellation or rolls back an already admitted request.
* Extend terminalinput at decoded browse dispatch only, preserving its
  default API and imports. Never scan raw reads for shortcuts. Keep split
  markers, rejected or timed-out frames fail-closed. Framed paste cannot
  arm, confirm or quit. Unframed bytes have no reliable paste provenance.
  Preserve find, grapheme editing, navigation, resize and refresh ordering.
  Repaint connection state without erasing the draft or changing focus.

## Local owner and fences

`odin/tuicontrol` owns the pure transition, target comparisons, effects and
retry budget. Use value inputs and bounded storage. Keep helpers private.
`odin/tui` owns terminal lifetime, rendering and the adapter to an owned
local service worker. Compose process entry in `odin/cmd/noko`. Use private
inherited pipes, one outstanding request, bounded length-checked frames,
fresh generation and increasing request ID. No public write shortcut,
listener or detached child. Worker restart must reopen real owner state.

1. Read `runhost.session_read` for the committed receipt. Pin profile
   locator and settings revision, effective store directory identity,
   run ID and full binding. Fence each proposal additionally by receipt
   revision and chain and worker generation. Match any detailed status
   view to that same head before displaying it. Reject rollback, equal
   revision with changed chain, changed pins and unsupported bindings.
   Never silently rebind. A new worker may recover the same run at a
   newer revision but inherits no authorization.
2. Consume confirmation before issuing one request. Worker revalidates
   the selected profile and receipt. Use `runhost.control_request` for
   Cancel with no launch grant and `control_execute` with native control
   platform and a one-use `Control_Guard` at the displayed revision.
   Under exclusive ownership runhost checks nonterminal head, exact
   receipt and revision. In the synchronous admit callback recheck the
   pinned profile, directory, binding and exact receipt via read-only
   public APIs plus live request and deadline before allowing effects.
   Refuse if any fence cannot be established. Never write store files,
   signal a run, invoke unguarded cancel or retry a mutation.
3. Map Refused to stale/denied, Unavailable to busy/unavailable. Neither
   queues work. The guarded path bypasses the unfenced busy marker.
   A live exclusive writer therefore cannot receive Rust-style durable
   intent through this API. Keep input responsive and require a fresh
   read and new confirmation after refusal. Record this compatibility
   gap even if cancellation succeeds after the lock clears.
4. Show pending until reconciliation. Confirmed requires a matching
   durable reread at the returned revision before reporting the actual
   cause. Failed, timeout, malformed reply or lost worker after dispatch
   means outcome unknown. Latch that proposal against resubmission,
   reconcile by reads only and never attribute a racing completion to
   this request. Ignore late or mismatched replies.

## Recovery bound and ownership

Poll healthy status every two seconds and on `r`. Coalesce refreshes.
On failure mark the last view stale immediately and show reconnect
progress. Allow three automatic read attempts per outage, each with
100, 200, 400 ms delay respectively and 1000 ms request budget including
worker startup. Use absolute monotonic deadlines, checked arithmetic and
nonblocking partial I/O. No extension on partial frames or repeated keys.
After exhaustion show offline and allow explicit `r` for a fresh bounded
cycle. Reset automatically only on a validated snapshot. Paint recovered
identity, revision, state and receipts, including terminal changes.

Keep input and resize live during waits. Bound control requests separately
to 3000 ms. Retire expired workers before replacement, close unused pipe
ends, handle EOF and EPIPE, terminate and reap only owned children. Give
cleanup a separate bounded grace then force termination and reap. Restore
termios, paste mode, cursor and screen on every handled exit including
errors. Finish cleanup before returning to `os.exit`. Copy retained data,
borrow callback context only for the call, free with the owning allocator,
check integer conversions and refuse counter wrap.

## Acceptance evidence

* In `odin/tuicontrol/proofs/Bound.lean` prove by induction that every
  prefix of one recovery cycle consumes at most three attempts and
  scheduled waits plus request budgets at most 3700 ms. Prove the
  subtraction guard equivalent to fitting the remaining budget without
  overflow for the native width. Check constants and boundaries against
  production. This excludes OS scheduling and teardown. Require clean
  pinned Lean with no holes, added axioms or warnings and rejection of
  a false smaller bound for the intended reason.
* In `odin/tuicontrol/model.qnt` model two targets, revisions and worker
  generations, finite input, link, confirmation, request and budget
  states. Record op and inputs from init onward. Check no unfenced or
  duplicate send, stale reply acceptance, paste/quit effect, retry after
  exhaustion or false recovery. Avoid reserved `next` and `item`. Run
  typecheck, invariant simulation, seeded traces and directed witnesses
  for success, refusal, race, loss before/after commit, replacement,
  exhaustion and recovery. Require each witness reached. Replay ITF
  deterministically from `tests/terminal_control` through the public Odin
  transition using inputs alone. Compare every observable and emitted
  target at init and each step. Require targeted changed effect, fence
  and budget expectations to fail at the changed step. Retain seed and
  shrink genuine divergences for regression.
* Run dependency checks and external compile/use probes for public and
  private symbols. Require command → tui → tuicontrol and terminalinput,
  retain runhost and Neko in tui, exclude I/O, vendor, host and tests
  from the reducer. Exercise debug and speed builds, allocation failure,
  leaks, bad frees, short reads/writes and closed pipes.
* Drive the real command on private PTYs with two profiles sharing a
  numeric ID, custom store leaf and decoy run. Create real local fixtures
  through public owners. Compare independent session status, revisions,
  journal effects and untouched decoys before and after. Require one
  durable Cancelled transition on eligible work. Race confirmation with
  completion, another cancel, profile/store replacement and a held owner.
  Verify refusal without marker or later automatic write. Exercise a
  blocked offline worker separately. Crash the service worker, replace
  it, lose a reply after commit, inject late replies and interrupt reads.
  Assert bounded attempts, visible stale/offline and correct recovered
  screen against independent state, with no duplicate dispatch.
* Check default and redirected bytes, help, quit while armed and waiting,
  split and oversized paste containing commands, Unicode search, resize
  through a hidden prompt, refresh, broken output, restoration and child
  cleanup. Use only owned fixtures and descriptors. No caller terminal,
  user data, credentials, providers, network or existing processes.

Add only `verify:terminal-control` once to `test` in mise.toml. Preserve
all old gates, paths, pins and proofs. Resolve the quoted build root via
`python3 -B scripts/odin_paths.py` before changing HOME. Use a private
`mktemp -d "$root/run.XXXXXXXX"` for isolated HOME and temp variables,
Raven-owned scratch under `.raven` for binaries and traces. Clean only
owned scratch. Fail clearly on missing prerequisites. Riela owns the
baseline, diff, vet and combined terminal gates. Record complete log
paths and final exits separately from proof scope and PTY observations.
Independent Neon review checks integration, correctness, hardcoded
decisions and readability. Missing evidence leaves the operation open.
