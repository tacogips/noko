# HTTP launch and teardown under scheduling delay

Design against `5c48945afa203bcaceb8cfa3baa22247f81e1968`. Keep all four real success-path tests and their exact bounds. Repair wakeups, final accounting and fixture ordering. A thread prevented from running for 140 ms inside a 100 ms interval cannot return on time. Such a schedule must fail the positive oracle and pass a separate negative test only by reporting and supervising a real miss. No retry, sample exclusion, clock substitution or backdating.

## Foreground evidence

Complete log paths relative to the checkout, with exit status in each log. Private HOME and temporary tree under the resolved internal build root, pinned offline tools, one test thread, fatal bad memory and the default mode from scripts/check_modes.py. These are focused probes only.

| Log | Exit | Observation |
| --- | --- | --- |
| `.raven/completion/deadline-tls.log` | 0 | Prepared the local vendor TLS input |
| `.raven/completion/deadline-probe.log` | 1 | First scratch compile failed on unqualified diagnostic prints and existing plain accesses in test fixtures under atomic vet. No runtime result |
| `.raven/completion/deadline-runtime.log` | 1 | All four original tests failed under delay. Used fmt.eprintln and separate production vet |
| `.raven/completion/deadline-vet.log` | 1 | Incorrect check flags, including a build mode |
| `.raven/completion/deadline-native.log` | 0 | All four passed once unchanged |
| `.raven/completion/deadline-check.log` | 1 | Missing no-entry-point and unscoped diagnostics including vendor test code |
| `.raven/completion/deadline-timing.log` | 1 | Only timing prints added, guard race failed at 1437 |
| `.raven/completion/deadline-package.log` | 0 | Correct package-scoped check with all three vets |

To reproduce, copy odin/providertransport to the private run's odin/providertransport and link its sibling tree at run/vendor to this checkout's vendor. Use the four-test command below on the copy. For the delay run insert one `_ = c_poll(nil, 0, 140)` at each of the following sites in the copy only.

* After observing done at launch_darwin.odin:674 before abort. At 182,571,208 ns the internal release was still considered successful. Test line 1145 rejected the late return.
* Immediately after launch_guard returns at 545 before worker completion. Release broke at test line 1437 with 100,917,417 ns elapsed and done zero.
* After the After_Spawn barrier at 477 only for the 60 ms fixture. At 113,948,833 ns the worker was unfinished. Lines 1085–1086 correctly rejected violation and busy both one.
* Immediately before cleanup_ns at trust_super_darwin.odin:204. The 154,871,417 ns teardown failed primary, cleanup_ok and the duration check at trust_super_darwin_test.odin:345,365–366.

The diagnostic at launch line 596 before slot_try_free printed elapsed since detection, done and internal ok. A successful claim resets done. The timing-only run printed elapsed, worker_done minus detect, reap minus detect and ok at that point (the print label stayed unchanged). In the failing iteration elapsed was 169,315,791 ns, worker_done unset and reap at +169,315,666 ns. Another iteration had worker completion at +5.668 ms and observation at +50.166 ms. These samples demonstrate scheduling sensitivity. They cannot identify how much time the kernel, scheduler or each poll consumed. The prior 194.385 ms sample is supplied history.

## Contract and scope

Follow docs/migration/noko-transport-launch.md:152–160,193–210,240–261 and tests/provider_transport/SlotOwnership.qnt:195 onward. One detection, at most one consuming exact wait and one join, never signal a copied stale PID. One absolute deadline D = first detection + TRUST_CLEANUP_NS (100 ms), including invalidation, reap, worker and active owner cleanup. Completion at D is in bounds. No further wait at D. Preserve monotonic raw marks, the earlier detection on either writer, and the separate 20 ms stop polling bound. Quint covers ownership decisions. Wall time and wakeup latency need native tests.

Edit only the following files besides this design.

* odin/providertransport/launch_darwin.odin and trust_super_darwin.odin
* odin/providertransport/launch_darwin_test.odin and trust_super_darwin_test.odin
* tests/provider_transport/loopback_tls/adapter-manifest.json for reviewed changed source hashes

No submodule change. Keep existing decision procedures, replay and mutation anchors, public surface, grants and acceptance hooks. Keep ODIN_TEST references in production files confined to launch_darwin.odin per gate/evidence.py:250–254. Repair plain accesses to atomic slot and job words in the touched tests using sync.atomic_load/store, including multi-assignments split into individual stores (see deadline-probe.log). Preserve mutex protection for composite snapshots.

## Production changes

### Wake the peer on progress

The product uses uninterruptible timer polls for owner observation (launch_darwin.odin:662–679), guard checks (497–514), worker release (336–351,586–595) and both exact reap loops (138–164,234–261). The intended 1, 5 and 20 ms waits can resume much later. A kill, abort, claim or completed worker does not wake a sleeping peer. The startup failure at 547–553 already starts the clock correctly. The owner unnecessarily sleeps through its drain. A release at 581–584 may also spend the budget waiting for a sleeping guard. The checks are right.

1. Add a stable slot-local sync.Futex progress word, initially zero. Use atomic increment and futex_broadcast after publishing a transition. Snapshot the word **before** checking predicates, compare-and-wait on that snapshot only if still pending, then recheck on every wake, mismatch, interruption or timeout. Never wait under s.mu. Keep the word across job resets. Only signal finite transitions, never every poll. Use a strictly positive time.Duration capped by the remaining absolute interval and the old slice. Zero on Darwin means an unbounded wait. Do not spin on a stale snapshot.
2. Notify after live PID publication, READY, first detection, abort, winning CLAIMED (even when expiry then refuses transfer), terminal PID change and worker completion. Publish done and notify while holding s.mu so the claim cannot reset storage between them. Keep worker_done_ns immediately before done. No worker access to the session. Keep the full check before and after readiness, including callbacks and ties. While starting, wait at most the existing slice and startup remainder. Once detection is visible, also cap by D and enter the shared failed-launch drain if D is reached before done. Never return ready on a failed/ended launch. The guard waits at most 5 ms or the remaining expiry and wakes immediately on claim or abort. Keep its CAS and independent expiry. Preserve shutdown to interrupt socket I/O.
3. Replace the two 1 ms PID retry sleeps with the same bounded wait, at most 1 ms even without a peer. Re-read live under lock on every launch retry. A kernel exit alone does not change the word, so keep WNOHANG retries. Retain immediate first exact wait, EINTR handling, SIGKILL only on proved live ownership, late-spawn drain and permanent loss poisoning. Use bounded progress waits also while waiting for done, rechecking for a late PID in the abort loop. Keep join and destruction outside the lock after exclusive claim. No new worker, detached work, blocking waitpid or new descriptor.

### Decide the result before publishing reusable storage

The product currently checks time only while waiting. A late successful wait wins over expiry at launch lines 143–145 and 199–206. Done wins over the deadline at 339 and 589. Lines 596–602 free before recording return and never reject elapsed success. trust_super_darwin.odin:181–208 frees before sampling and can fail cleanup_ok without latching violation. A new admission can reset timing before the old write. The stalled reply check at trust_super_darwin_test.odin:405–411 is right, as are stalled send, exit and stop checks. Fix both paths.

* Leave exact disposal authoritative. A late consumed PID stays consumed. Never retain or signal it again. A still-live PID at expiry moves to retained, an ambiguous wait poisons. On a missed worker keep its job, thread, channel and busy until supervision. Check the deadline before waiting again and after actual disposal, including join. Do not let observing done after a timeout convert an unfinished-at-expiry worker to on-time success. Record actual late worker and reap marks even when the other controller already consumed the PID. Keep the first violation sticky across supervision. Judge the current operation from its own marks and outcome, never from an old sticky bit alone.
* Factor a common owner finish under s.mu after disposal. Use free_decide directly under that lock, without recursive slot_try_free. Sample tick_ns there, write the actual return mark, compute the outcome, latch violation on any miss and mark any outstanding job retained before exposing a free slot. If no ownership remains and free_decide permits, release busy last even on an elapsed-only failure. Never invent work to retain. No old-generation slot writes after free. Keep the supervisor's independent claim/free path and refuse admission during an active owner disposal. In particular prevent a concurrent supervisor taking the last retained PID and freeing an idle job before owner finalization (use a mutex-protected owner-finishing flag set before drain, cleared in finalization, checked by supervisor free and admission). Do not hold s.mu across shutdown, waits or join.
* Distinguish a later drop of an already autonomously expired **successful reservation** per the reviewed design at lines 205–210. At owner entry snapshot under the lock whether this is an active untransferred ready reservation already ended by the guard, done with no live/retained/lost child and all worker drain marks within D. Only this already-complete guard case allows later bookkeeping without waiting for more drain work. Preserve original detection, report actual later return, require successful exclusive disposal and free. Never extend D for a racing release, startup failure (no active reservation), late guard, claim refusal or claimed exchange. Do not infer this exception merely from done becoming true during the loop.
* launch_drain_abort returns false on failure and sets facts.cleanup_failed, preserving the original Cancelled, Timeout, Revoked or Launch_Failed result. native_unreserve must return false on a missed race. Keep reservation consumption idempotent. For trust_teardown use began through the common final sample for cleanup_ns and return_ns, persist cleanup_ok and Done once. Keep the actual exchange stop and single close. Preserve tls_darwin.odin:229–232 and fd_darwin.odin:233–234. At launch_darwin.odin:800–802 deny a nominally successful acceptance exchange on failed cleanup as TLS already does, retaining any earlier non-Ok stop. No deferred modification of copied return values.

## Scheduling and regression tests

Use per-slot bounded acknowledgements and atomic release, with mandatory release of holds and disposal on every exit. Missing milestones are failures. Keep static slot, seam and callback data alive through join. Use the existing test seams and disposal helpers. No sleep establishes readiness. Real delays below are workload or explicit deadline violations.

* **Prompt startup cancellation.** Test lines 1077–1086 currently start 30 ms at bind (136) independently of a 60 ms block after spawn. Cancellation can precede worker entry or miss startup entirely. Extend the existing armed/entered handshake at launch lines 75–91 to acknowledge After_Spawn **before** the timed barrier. Require both elapsed threshold and acknowledged live child in c_cancelled, capture its PID, and keep the worker there through owner abort and exact reap. Release the special hold on owner drain completion before waiting for done, including failure unwind. Keep the full 60 ms real barrier running concurrently from entry, ignoring abort, and the 30 ms threshold. Use remaining-time bounded waits for the timed portion. Leave ordinary holds and acceptance barriers unchanged. Apply the same ordering to owner-first at 1150–1166 and contender at 1575–1596, preserving cancel_spawned semantics and contender join. Test armed alone cannot cancel, early worker entry delay cannot cancel before spawn, cancellation during startup remains Cancelled, real ordered kill/reap, PID gone, return span within existing bounds, zero violation/busy and no cleanup failure. Retain the separate pre-spawn and post-spawn long holds and miss assertions.
* **Startup failure.** Keep the real closed-channel live-child seam and all assertions at 1126–1146. Gate the worker just before exchange failure until the owner has taken its progress snapshot. Exercise notification both before wait and with a waiting owner. Require original worker detect/invalidate, one launch, ordered disposal and actual return within 100 ms. Add a distinct delayed-observation case holding the owner after done until past D using the real monotonic clock. Require Launch_Failed, late return, cleanup_failed and violation one despite completed disposal. This last pair fails on the old code.
* **Guard release.** Keep all 48 races, expiry offsets, real jitter and eight failed launches at 1423–1453. Establish guard entry by acknowledgement before perturbing expiry, notify on test expiry writes, and keep the jitter solely as perturbation. Add forced owner-first, guard-first and concurrent cases using a bounded rendezvous at the guard wait and release. Require exact PID gone, one consuming reap and one job claim (test-only counters at the locked transitions), false second release, clean slot and unchanged success. Include a completed on-time autonomous expiry followed by a deliberately late drop. Separately hold the guard after drain before done through D. Require false release, violation, cleanup_failed, busy, retained job, refused premature supervision and admission. Unblock and prove exactly one join and disposal, persistent violation and no second signal. Also hold within budget then release by event to test prompt wake. Never require an over-budget unfinished guard to succeed.
* **Claimed and standalone cleanup.** Keep real stalled reply, large send, stalled exit, stop, denial and success tests with all duration, primary, exact ECHILD and verdict checks. Add a test-only helper in the launcher invoked immediately before common finalization to delay a selected slot past D after exact disposal. Repeat stalled reply and a nominally successful exchange. Require actual elapsed overrun, cleanup_ok false, violation one, unchanged Timeout for the stall, denied outward success, no double close or second wait and no leaked ownership. The old elapsed-only path misses the violation. Repeat with outstanding PID/job and require supervised retention. Test final decision at D−1, D and D+1 independently of real samples. Race a new admission against finalization and verify no stale timing writes.
* Reapply the scratch delays as negative controls. The original positive assertions must still reject real overruns. The new miss tests must pass on the same schedules. For timer-specific controls gate progress between snapshot and wait and require immediate predicate recognition even if notification already occurred. Preserve real scheduler-load tests. Report any spontaneous positive failure, including an actual OS delay beyond D.

## Proof commands and handoff

Resolve root with `mise exec -- python -B scripts/odin_paths.py` before changing HOME. Use `mktemp -d "$root/run.XXXXXXXX"` for private HOME, TMPDIR, TMP and TEMP, clean only that run on exit. Use inherited roots, unset ODIN_CHECK_RELEASE and a private out directory below .raven. With prepared TLS, run focused development checks in the foreground. Select added cases in the same test binary. Record complete log paths and final exits.

```sh
mode=$(mise exec -- python -B -c 'from scripts.check_modes import tool; print(tool())')
mise exec -- odin check odin/providertransport -no-entry-point -vet-packages:providertransport -vet-nil-deref -vet-uninitialized -vet-atomic-access
names=providertransport.a_prompt_stop_during_startup_drains_cleanly,providertransport.a_startup_failure_keeps_the_worker_detection,providertransport.release_racing_the_guard_drains_exactly_once,providertransport.stalled_reply_times_out_and_the_child_is_reaped
mise exec -- odin test odin/providertransport "$mode" -vet-nil-deref -vet-uninitialized -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES="$names" -out:"$out/deadlines"
```

After fixture atomic repairs also run the focused test build with -vet-atomic-access and -vet-packages:providertransport. Review the production diff before regenerating the two exact adapter hashes. Confirm the existing verifier rejects stale hashes then passes with only those pins refreshed. Preserve templates, substitutions, frozen inputs and verifier.

```sh
mise exec -- python -B tests/provider_transport/loopback_tls/make_manifest.py
git diff -- tests/provider_transport/loopback_tls/adapter-manifest.json
shasum -a 256 odin/providertransport/launch_darwin.odin odin/providertransport/trust_super_darwin.odin
mise exec -- python -B -c 'import json, runpy; m = runpy.run_path("tests/provider_transport/loopback_tls/check.py"); m["verify_sources"](json.loads((m["HERE"] / "adapter-manifest.json").read_text()))'
```

The sealed verify node runs the following batch once on the reviewed commit. Keep all native tests, loopback consumers, proofs, witnesses, negative controls and mutations. Integration owns --all. No post-change or acceptance result is claimed here.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:http-models verify:provider-transport verify:check-modes verify:safety
```
