# Gate A Darwin trust launch

Design revision, awaiting independent approval before implementation. This extends the approved
[transport](noko-provider-transport.md) and [trust](noko-transport-trust.md)
contracts. Gate A stays open. Keep `ADAPTER_READY` and
`PUBLIC_TRANSPORT_READY` false and ordinary unreserved production dials
closed. After approval edit only this document,
`odin/providertransport/launch_darwin.odin`,
`odin/providertransport/launch_darwin_test.odin`,
`odin/providertransport/slot_replay_darwin_test.odin` (if needed),
`tests/provider_transport/SlotOwnership.lean`, and
`tests/provider_transport/SlotOwnership.qnt`. Keep `trace_adapter.odin`,
manifest, fixtures, independent gates, vendor and host unchanged. No new
dependencies.

## Reservation and time

One global slot owns at most one launch, one child and one exchange.
Only a matching live reservation may advance. A stopped generation can
only drain. No stale completion can give authority to a later session.

1. Keep open free of spawn. A trusted host calls a bounded reserve operation
   on the opaque handle before handing out its dialer. Supply the intended
   effective HTTP limits, validated by the existing rules. Capture monotonic
   start before the first clock callback and charge all elapsed time.
   Reserve against the earliest of turn, start plus min(connect, request)
   and any tighter end. Check arithmetic and clock progress. Never restart
   the head, idle or turn clocks. Require matching limits at dial and
   honor any shortening immediately. Unsupported platforms refuse before effects.
2. Guard the handle before callbacks. Reject recursive reserve, dial and
   release. Serialize handle use and use atomic admission across handles.
   Take the existing slot without waiting before allocating launch resources.
   Assign a checked nonrepeating generation bound to this handle, destination
   and single auth attempt. Exhaustion permanently refuses. Publish Prepared
   only after verified startup and a fresh stop check. Expire unused children
   actively at the earlier of the reservation end and five seconds from
   preparation, even without another dial. Require release on abandonment.
3. Keep dial spending, target and limits checks before callbacks or effects.
   Replace the launch in `native_prepare` with exclusive transfer of a live
   reservation before DNS. Missing, expired, foreign or reused claims fail
   closed. Distinguish dial claim from consuming the one trust exchange.
   Retain the existing freshness check at exchange. Drain on every rejection,
   unused release, partial initialization, close and terminal path.
4. The owner alone samples borrowed controls throughout reserve and dial.
   Monitor launch independently of blocking native calls using a supervised
   worker and slot-owned storage. Pass copied scalars and owned resources
   only. Never retain session, allocator context, callbacks or caller buffers
   after release. No lock across probes, spawn, identity lookup or sleeps.
   Poll at most 20 ms clipped down to remaining time. Recheck around effects,
   waits, interruptions and publication. Equality expires. Cancellation,
   turn expiry, revocation then phase timeout win ties. Preserve first fault,
   allocation and stop facts. Launch failure denies delivery in Dial.

## Packaged entry and image

The later CLI and native fixture must link the same Darwin entry and call
it before normal parsing, configuration, credentials, logging or threads.
Audit runtime and package initializers too. Expose only this dispatch and
reservation as needed. Keep launch machinery private. Recognize a reserved
versioned mode with exact fixed argv and descriptor 3. Any malformed private
invocation exits unsuccessfully without ordinary host dispatch. No public
helper selector, executable parameter, environment switch or verdict hook.

* Use installed SDK signatures and availability in `mach-o/dyld.h`,
  `spawn.h`, `sys/spawn.h`, `libproc.h` and Security's `SecCode.h`.
  Resolve the running image internally. Reject ambiguous, truncated,
  relative, replaced or unverified paths. Pin the executable file while
  checking file identity and package integrity. Enforce at runtime only the
  checks a `.raven`-built native fixture satisfies without a fixture branch:
  internal resolution, regular-file `fstat` and path dev+ino match on the
  pinned `O_RDONLY` fd, an empty envp that strips `DYLD_*`, and live dynamic
  `SecCode` validity with a matching active code identity (such as CDHash)
  for self and child. The shipping-packaging invariants (root-owned
  non-writable installation tree, Hardened Runtime and library validation,
  shipping signing identity) are not runtime checks in this stage. They stay
  open for shipping package review, and ADAPTER_READY and
  PUBLIC_TRANSPORT_READY remain false until it closes. Residual assumption:
  this launcher does not detect a writable installation location.
  Use absolute `posix_spawn` with `POSIX_SPAWN_START_SUSPENDED`. Never
  use argv[0] for discovery, a shell, PATH, fork fallback or sidecar.
* Before SIGCONT or sending data, bind the returned direct child to the
  held generation and verify its actual executing image against live self.
  Require parentage, process instance, matching executable device/inode
  and validated matching active code identity. Assess dynamic
  `SecCodeCopySelf` and `SecCodeCopyGuestWithAttributes` with validity
  and unique signing identifier checks only if demonstrably local and
  bound to the running images. Reject static path-only evidence, matching
  signer alone, self-reported PID or socketpair peer PID as proof of exec.
  Require reciprocal parent verification in the entry and a fresh bounded
  startup challenge and exact acknowledgement on this pair before Prepared.
  Reject direct invocation with a fabricated channel. No auth data before
  verification. A challenge alone proves only channel possession.
* Use a fresh private Unix stream pair. Keep both parent copies close-on-exec,
  including during concurrent launches. Require host exclusion of competing
  fork/inheritance during non-atomic setup. Use `POSIX_SPAWN_CLOEXEC_DEFAULT`
  and one checked dup action from a distinct source above 3. Handle low
  descriptor collisions. Close both originals in the child and the child
  copy promptly in the parent. Inherit no stdio, other descriptors, session
  credentials or ambient environment. Pass explicit empty `envp` (`[1]cstring{nil}`),
  safe working directory and defined signal mask/defaults. Reject privilege
  transitions. Check every acquisition, action and disposal. Verify descriptor
  inventory, connected socket type and startup state before serving. Suppress
  SIGPIPE.
* **Darwin CoreFoundation initializer environment contract:** `spawn_helper`
  always passes a truly empty `envp := [1]cstring{nil}` to `posix_spawn`,
  stripping `DYLD_*` and every ambient variable. On Darwin, binaries that link
  `CoreFoundation.framework` (required by dynamic `SecCode` / `CFNumber` /
  `CFDictionary` image checks) execute `__CFInitialize` before `main()`; when
  started with an empty `envp`, `__CFInitialize` injects a single runtime entry
  `__CF_USER_TEXT_ENCODING=0x<hex>:0x<hex>:0x<hex>` into `environ` while
  descriptors `4..255` remain `EBADF`. Accordingly, `helper_inventory()` accepts
  `environ` if and only if it is either completely empty (`env == nil || env^ ==
  nil || env^[0] == nil`) or contains at most one entry (`env^[1] == nil`) whose
  exact bytes match `__CF_USER_TEXT_ENCODING=0x<hex>:0x<hex>:0x<hex>` (exact key
  prefix, three colon-separated fields each consisting of literal `0x` followed
  by 1 to 16 ASCII hexadecimal digits `[0-9a-fA-F]`, exact end-of-string, no
  whitespace or trailing bytes). Reject any second entry, any `DYLD_*` variable,
  any other variable name, or any malformed value with exit code 3. No
  general-purpose allowlist, no hardcoded user or machine IDs, and no semantic
  reading, forwarding, trusted use, or logging of `__CF_USER_TEXT_ENCODING` or
  any host environment value. All descriptor (`0..2` `/dev/null`, `3`
  `SOCK_STREAM`, `4..255` `EBADF`), privilege, reciprocal image/CDHash, and
  startup challenge/ack checks remain unchanged.
* After startup use the existing bounded frame and `trust_child_serve`
  once. Only immutable DER and approved identity cross for evaluation.
  Keep strict native hostname, chain, date, no-fetch and TLS checks.
  No external trust service, exception, global change or raw TLS. Require
  matching single reply, EOF, clean exit, successful drain and fresh checks
  before resuming. Preserve refusal and protocol distinctions. Wipe and
  release owned buffers and handles on all paths.

## Ownership and drain

Require default SIGCHLD with no automatic reap, no competing waiter,
signal handler, debugger, external resume or other process manager acting
on the child for its lifetime. Establish these host invariants before
launch or refuse. A mutex alone cannot prevent an outside reap and PID reuse.

* Transfer every successful spawn result immediately into the occupied slot,
  including late results and failures after spawn. Never trust a PID output
  on spawn error. Serialize all exact positive PID waits and signals under
  the same owner, including normal exchange exit and retained cleanup.
  Before each signal require the current generation and exact
  `waitpid(pid, WNOHANG)` reporting still live under exclusive ownership.
  An unreaped direct child pins its PID under these assumptions. Only that
  owner can resume or kill it. Never signal a group, guessed PID or reaped PID.
* Exact terminal status consumes ownership immediately. Only normal zero
  can support success. Retry EINTR within budget. ECHILD or ambiguous
  ownership permanently disarms signaling and poisons admission. Never
  count it as proved reap. Kill errors including ESRCH require reconciliation
  by exact wait. Never infer exit from EOF, timeout or signal success.
* On stop or failure atomically revoke publication and exchange, invalidate
  the channel, close owned ends once, SIGKILL any proven live child and
  poll exact exit. Use one monotonic 100 ms budget from first detection through
  worker completion, cleanup and reap. No reset at PID arrival, blocking
  join, detach or unowned work. On miss return failure, latch the violation
  and retain all outstanding ownership in the supervisor. A late spawn
  goes straight to drain. Require continued bounded supervision through
  confirmed disposal before reuse or host shutdown. Never claim a missed
  bound as success after eventual cleanup.

### First-writer-wins drain detection, invalidation and atomic expiry

Both the owner (`launch_drain_abort`) and the worker (`launch_worker` startup
failure/timeout and `launch_guard` unused-reservation expiry/abort) can
independently detect a stop or failure and initiate drain. To preserve exact
monotonic clock observations and a single shared 100 ms cleanup budget across
both controllers without clamping, artificial delay or weakening the oracle:

* **First-writer-wins detection latch (`drain_detect`):** Add a pure decision
  `detect_decide(current: i64) -> Detect_Step` (`.Latch` when `current == 0`,
  `.Keep` otherwise) applied under `s.mu` in
  `drain_detect(s: ^Trust_Slot, j: ^Launch_Job) -> i64`. Under `s.mu` (no
  nested locks, no syscalls, no busy loop), load `d := sync.atomic_load(&j.detect_ns)`.
  When `detect_decide(d) == .Latch`, capture `d = tick_ns()` once and store it
  into both `j.detect_ns` (atomic store) and `s.timing.detect_ns`. Return `d`.
  Remove the unlatched local fallback in `drain_end`; no drain path may
  synthesize an unpublished detection timestamp or overwrite an already-latched
  `detect_ns`.
* **First-writer-wins invalidation latch (`invalidate_mark`):** Call
  `invalidate(j)` (`c_shutdown(fd, SHUT_RDWR)` when `fd >= 0`) outside `s.mu`,
  then acquire `s.mu` and set `s.timing.invalidate_ns = tick_ns()` only if it
  is still zero. `c_shutdown` is idempotent on the live descriptor (which is
  only closed by `job_dispose` after `j.done == 1`), and an already-latched
  `invalidate_ns` is never overwritten.
* **Unified ordering at all three drain entry points:** Every drain entry
  point — `launch_drain_abort` (owner timeout, cancel, `j.done != 0` or
  unreserve/release), `launch_worker`'s startup-failure branch, and
  `launch_guard`'s expiry/abort branch (after winning the `JOB_READY ->
  JOB_ENDED` CAS) — must execute in order:
  1. `detect := drain_detect(s, j)`
  2. In `launch_drain_abort`, `sync.atomic_store(&j.abort, 1)` immediately
     after `drain_detect`
  3. `invalidate_mark(s, j)`
  4. `slot_drain_live(s, detect + TRUST_CLEANUP_NS)`
  Because `drain_detect` runs before `invalidate_mark` and `slot_drain_live` in
  every controller, and `slot_reap_pid` / `slot_drain_live` already latch
  `kill_ns` and `reap_ns` first-writer-wins under `s.mu`, every drain path
  preserves exact monotonic ordering (`detect_ns > 0`,
  `invalidate_ns >= detect_ns`, `kill_ns >= detect_ns` when signaled,
  `reap_ns >= kill_ns` when signaled and `reap_ns >= detect_ns`,
  `worker_done_ns >= detect_ns` on worker-drained paths, and
  `return_ns >= detect_ns`) and enforces one shared `detect + TRUST_CLEANUP_NS`
  budget. When `launch_guard` has already drained and set `j.done = 1` before a
  later `native_unreserve(st)`, `slot_drain_live` observes `s.live == 0`
  (`.Idle`) and `job_release` observes `j.done != 0` immediately without
  waiting on the already-elapsed budget, freeing the slot cleanly while
  preserving the worker's original `detect_ns`. Claimed reservations exit
  `launch_guard` on `JOB_CLAIMED` without draining, leaving `trust_teardown` as
  the sole timing writer for claimed exchanges.
* **Expiry at the transfer:** `launch_claim` compares the shorter atomic expiry
  after it wins `JOB_READY -> JOB_CLAIMED`, and equality has expired. A guard
  that has not run yet, or a pause across the claim, therefore cannot hand out
  an expired child. The refused child stays in the slot, the reservation stays
  untransferred, and `reservation_drop` is its one teardown. Nothing is resolved.
* **Atomic `Launch_Job.expire_ns`:** Treat `Launch_Job.expire_ns` as atomic to
  eliminate the test-triggered data race between worker reads and test expiry
  updates. Use `sync.atomic_store(&j.expire_ns, 0)` in `job_reset_locked`,
  `sync.atomic_store(&j.expire_ns, min(j.startup_end, j.prepared_ns +
  TRUST_PREPARED_TTL_NS))` in `launch_start`, `sync.atomic_load(&j.expire_ns)`
  in `launch_guard`, and `sync.atomic_store(&slot.job.expire_ns, ...)` in
  package tests (`an_unused_reservation_expires_by_itself`,
  `release_racing_the_guard_drains_exactly_once`, and the new worker-first
  expiry regression).
* **Lean and Quint proof and replay coherence:** Extend
  `tests/provider_transport/SlotOwnership.lean` and
  `tests/provider_transport/SlotOwnership.qnt` minimally to model the
  first-writer-wins detection latch (`detected`, `detectWrites`) and require
  `detected = true` before any `drainLive` step. Prove in Lean (clean axiom
  audit, no `sorry`) that detection latches at most once per reservation
  (`detectWrites <= 1`) and no live drain (reap or retain) occurs before
  detection, while preserving every existing ownership theorem. In
  `SlotOwnership.qnt`, preserve both negative controls (`UNLOCKED_PID_COPY` and
  `RELEASE_ON_ABORT`), keep the production mutant anchor
  (`if require_retained && !retained { return .Refuse }`) intact in
  `launch_darwin.odin`, exercise both `Latch` and `Keep` in `dual_drain_run`,
  and replay `detect` observations through production `detect_decide` in
  `slot_witnesses_replay_through_production`
  (`odin/providertransport/launch_darwin_test.odin`).
* **Deterministic worker-first and owner-first regression tests:** Add
  deterministic tests in `odin/providertransport/launch_darwin_test.odin`
  (passing in both `-o:none` and `-o:speed` with `-vet` and
  `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`) covering:
  1. Worker-first `launch_guard` expiry with a live child (`seam`), followed by
     `native_unreserve(st)`: snapshot `worker_detect := slot.timing.detect_ns`
     under `slot.mu` once `j.done != 0`, then call `native_unreserve(st)` and
     assert `detect_ns == worker_detect`, `detect_ns > 0`,
     `invalidate_ns >= detect_ns`, `kill_ns >= detect_ns`,
     `reap_ns >= kill_ns`, `reap_ns - detect_ns <= TRUST_CLEANUP_NS`,
     `worker_done_ns >= detect_ns`, `return_ns >= detect_ns`, and a clean slot.
  2. Worker-first startup failure/timeout in `launch_start` with a live child
     that closes its socket end and stays alive (`seam` with
     `seam_exchange = true`), followed by owner `launch_drain_abort` (both via
     `reserve_guarded` observing `j.done != 0` and confirming `detect_ns` and
     `invalidate_ns` latched by the worker are not overwritten by the owner):
     assert the same monotonic order, `return_ns >= worker_done_ns`, shared
     cleanup bound, and a clean slot.
  3. Owner-first drain (`native_unreserve` / cancel before worker expiry or
     abort): assert the owner latches `detect_ns` and `invalidate_ns`, the
     worker does not overwrite them, and the monotonic order and cleanup bound
     hold.

The SDK declarations establish neither atomic execution of a pinned file
by pathname nor a finite spawn, identity lookup, scheduling or kill-to-reap
bound. A blocked spawn can leave no PID to signal. A worker bounds caller
waiting alone. Require evidence for suspended image inspection, local-only
identity checks, descriptor isolation, parent lifetime and orphan prevention
including abrupt host loss. Where unavailable, document the specific gap,
refuse production activation and exercise every independently verifiable
part. Keep DER extraction bounds, shipping package review, independent TLS
fixtures and CLI integration open separately.

## Offline acceptance after approval

Add no-argument `tests/provider_transport/launch/check.py`. Locate sources
relative to the driver from checkout or Raven build cwd. Use pinned tools,
isolated temporary directories per AGENTS and fresh private `.raven` paths
for all generated fixtures, binaries and logs. Build and run a real native
host containing the production entry and launcher in both checked and speed
modes. Only launch owned short synthetic fixtures there. Bound the driver
and account for every descendant. No live credentials, user config, DNS,
external network, provider, real trust evaluation or system changes.

* Demonstrate real suspended launch, identity, ready, claim and one exchange
  with synthetic invalid DER and safe refusal. Check inherited descriptor
  inventory with open sentinel files and sockets, low fd collisions and
  synthetic environment markers (`NOKO_SECRET_MARKER`, `DYLD_INSERT_LIBRARIES`,
  confirming none reach the helper while allowing only empty `environ` or the
  single CoreFoundation-synthesized `__CF_USER_TEXT_ENCODING` entry). Reject
  wrong mode, extra args, missing, substituted or replayed channel, injected
  environment variables on direct invocation (valid socketpair on fd 3 with
  `env={'NOKO_SECRET_MARKER': '1'}` expecting exit code 3 and empty reply),
  wrong parent, changed image, bad identity, early exit, malformed startup,
  stale frame, extra reply and abnormal exit. In `direct()`, wrap socket send
  and half-close (`sendall`/`shutdown`) in `try/except OSError` so an early
  child exit never aborts cleanup or skips `wait()` and exit-code/empty-reply
  assertions. No release fixture branch. Separate injected failures from native
  evidence.
* The startup stall case needs a measured sample: a `Timeout` with a stall that
  took hold while `reserve` had not returned, the ordered timings, the bounds
  and a reaped child. Only an `Ok` status is a scheduling miss and is retried, a
  fixed number of times. No sample, or any other status, fails.
* Exercise each allocation and native failure, blocked launch before and
  after PID acquisition, late completion, unused expiry, simultaneous
  reservations, reentry, double claim/release, generation exhaustion,
  cancellation and deadline ties at each transition. Preserve invalid
  dial zero-probe coverage and prove zero spawn inside dial, zero unauthorized
  resolution, TLS and writes. Test EINTR, ECHILD, failed kill, delayed reap,
  retained saturation and safe reuse. Keep an unrelated owned sentinel
  child alive and independently reap it. Simulate unsafe PID races only.
* Repeat real stalled startup, request, reply and exit cases. Measure
  monotonic admission, stop request, detection, invalidation, spawn return,
  kill, exact reap, worker drain and caller return per case. Assert original
  end, polling and 100 ms cleanup limits on every sample including worst
  case. Check zero leaked descriptors, allocations, workers and zombies.
  Distinguish a controlled barrier from a blocked kernel call. Missing
  evidence, skipped modes or an unexplained overrun leave acceptance open.
* Only the verification node runs the supplied diff check, vetted package
  check, serial memory-tracked package tests in both modes and dedicated
  driver. Record final exit status and complete log path for each. Require
  independent review before acceptance. No verification claimed here.
