# Observing HTTP turns and blocked launch cleanup under load

Design for `http-supervision-observers` at `d28a3cdc4eff5e130108bfcef6a420755fa62f31`. Both reproduced failures are fixture errors. The reported historic assertions alone cannot identify which schedule occurred on that machine. Keep production authority, timeouts, transport behavior, pinned dependencies, proofs and gate logic unchanged. The test hook changes a reviewed source digest in the loopback adapter manifest.

## Focused baseline

The following complete foreground logs are relative to this checkout. Each ends with its exit status. These are offline probes with an isolated home and temp directory, not acceptance results.

| Log | Exit | Observation |
| --- | --- | --- |
| `.raven/completion/tls.log` | 0 | Prepared the pinned HTTP client's TLS dependency |
| `.raven/completion/delayed-worker.log` | 1 | One selected Darwin test, 29,747,125 ns from detection to return, violation and busy both zero, cleanup failure absent |
| `.raven/completion/consumer-build.log` | 0 | Real checked consumer built for loopback execution |
| `.raven/completion/delayed-listener.log` | 1 | systemone success allocation 5 printed 5 / 1 / 1 for allocations / sends / dials. Connection delta was zero. By close there were three connections and two POSTs including the two successful baseline calls |

To reproduce the worker schedule, copy `odin/providertransport` into a private run tree with the same relative vendor link. Insert only a 70 ms `c_poll(nil, 0, 70)` at worker entry before reading the job and print the measured span in the test. Run the selected test below against that copy. The extra print shifts the assertion one line. To reproduce the HTTP schedule, use the unmodified consumer binary and run the consumer checker in memory restricted to systemone success. After measure-success, wrap the handler's setup to delay 100 ms before calling the original, print the delta before the original assertion and totals after close. The failure is the original line 103 comparison. Neither delay belongs in the repair.

## Establish the blocked worker before cancellation

In `odin/providertransport/launch_darwin_test.odin:67–88,117–126,985–1004`, the 30 ms cancel clock starts at bind. The 400 ms simulated block starts independently when the worker reaches the barrier. In `odin/providertransport/launch_darwin.odin:435,444–449,640–652` the owner can cancel before worker entry. The worker then correctly returns at the first abort check without ever blocking. It can finish within the budget. Conversely a delayed owner can miss the finite block. Merely setting a hold also leaves the first race in the delayed fixture at test lines 714–732.

The reviewed rule in `docs/migration/noko-transport-launch.md:152–160` requires a single real 100 ms budget from first detection. See `launch_darwin.odin:308–318,529–540,564–591` and `trust_super_darwin.odin:32`. A worker still blocked at expiry must remain owned with a latched miss. After release it must see abort before entering the spawn seam. A genuinely late kernel spawn remains subject to the existing exact-PID drain. This test models the pre-call block only.

* In `odin/providertransport/launch_darwin.odin:68–78` use the existing atomic held word for an opt-in package-test handshake. Give the pre-spawn test two distinct named nonzero values, armed and entered (e.g. 2 and 3). Under `when ODIN_TEST` at Before_Spawn immediately before the hold loop, compare-exchange armed to entered. Never overwrite a concurrent release to zero. Leave ordinary hold 1, timed barriers, acceptance hooks and the abort checks unchanged. No extra thread or job reset. The hold survives job initialization at lines 256–270.
* In `odin/providertransport/launch_darwin_test.odin` add an optional slot to Ctl. For this option require both the original elapsed threshold and an atomic observation of entered in c_cancelled. Record that observation in the owner context. Return false without waiting when unacknowledged. Leave cancel_spawned and other callers unchanged. Use this option and arm before reserve in both pre-spawn cases above. Replace the 400 ms delay with the explicit hold. Reset the word before reuse. Missing arrival must fail through the existing finite startup limit and status assertion.
* Require Cancelled, observed entry, no PID or spawn return, abort set and done still zero. Read timing under the existing lock. Keep the worker held through the **unchanged** `span >= TRUST_CLEANUP_NS && span < TRUST_CLEANUP_NS + 100 * MS_TO_NS`, violation, cleanup_failed, busy and failed immediate reap assertions. Keep the other case's 50 ms probe timeout and non-idle assertion. Atomically release before each existing 2000 ms disposal probe. Keep zero launches after disposal, sticky violation in the miss test and idle, empty handle and free slot checks. Retain deferred session release and mandatory disposal on every exit (test lines 346–369,387–399). Keep slot and seam context alive through join. Never wait for the worker under the slot mutex.
* Add a focused control with the elapsed threshold already met and the hold armed. Cancellation must remain false until entered. Exercise the real worker in the existing tests and repeat the delayed-entry probe on the changed copy. The old callback cancels early. The repaired test must time out against a held worker even on that schedule. An early return, actual upper-bound overrun, lost retention or spawn after release still fails. Scheduling the owner out during the measured drain can still violate the upper bound and must be reported. Never restart the clock or discard a sample.

## Finish the listener's work at every child boundary

`tests/http_turns/consumer/check.py:52–60,82–111` reads shared counters after subprocess return and reuses the same listener across allocation cuts. In `tests/http_turns/check.py:85–115` a daemon handler increments connections in setup, after accept, and appends the request only after reading its body. Child exit synchronizes neither operation. Shutdown alone can leave queued accepts or running handlers. A delayed increment can disappear from one delta and inflate the next.

`odin/httpturns/transport.odin:391–414` counts one admitted dial attempt before `decision_dial` (`odin/httpturns/decision_socket_darwin.odin:12–57`). The checked fixture actually connected as the late third observation shows. A send receipt need not produce a complete POST. Keep the independent wire oracle alongside `tests/http_turns/Decision.qnt:56–60` and `consumer/decision.odin:138–164`. The model bounds logical sends. It does not prove kernel accepts. A real failed connect or extra dial in this controlled fixture must still fail.

* In `tests/http_turns/check.py` extract the existing handler factory for reuse, preserving the original threaded CLI server including its stall cases. For the consumer only, implement a serial HTTPServer listener in `tests/http_turns/consumer/check.py` with the same ephemeral loopback binding and response logic. Count each successful accept once in get_request, disabling the setup increment for this variant. Process handlers inline including body capture and socket close. Preserve existing broken-pipe/reset handling on response and surface unexpected server errors to the checker.
* Keep one listening socket per route/mode. Wrap **every** run_consumer invocation including baseline and measurement in a serving interval. Start one owned non-daemon thread with a fresh stop event before the child. Use a nonblocking listening socket, bounded select for stop responsiveness and a finite timeout on accepted sockets. After child exit or exception signal stop in finally. Have the same thread finish any active handler and drain queued accepts synchronously until a fresh nonblocking accept **after stop** returns BlockingIOError. Handle interrupted calls, fail other errors. Join before reading either counter, validating wire data or starting another child. Bound completion, propagate timeouts and errors, close resources on failure and never continue with a live observer. Close the listener in the outer finally. No shutdown of an unstarted serve_forever loop.
* This works because each local child is the sole producer, has exited and cannot issue another connect, and a completed connection is already queued or owned. A single server thread orders all observation and join publishes it. End the interval independently of expected counts, including zero. Never poll until counts agree. Preserve lines 87, 97, 103–104 exactly, every allocation cut, all denial, stdout, receipt and final path/header/body checks. No synthetic connection on the measured port for synchronization.
* Add deterministic loopback controls in the consumer checker. Gate serving until a connect-and-close client has exited, then finish the interval and require one accept and zero POSTs. Follow with an empty interval requiring both deltas zero. Gate a complete POST before recording until its sender has closed, then require the request and exact bytes in that interval. Release gates in finally with bounded waits. Include two queued connections to prove draining counts both and the at-most-one predicate rejects that observation. Keep controls separate from product counts. Reapply the delayed-handler schedule to the real allocation sweep. The observed cut must now have delta one even if setup finishes after child exit. Do not hardcode an allocation index as a substitute for the sweep.

## Design review P1 — preserve loopback adapter source verification

The change set includes this design, the four source files above and `tests/provider_transport/loopback_tls/adapter-manifest.json`. Its line 8 pins the current SHA-256 of `odin/providertransport/launch_darwin.odin` to `7fd76348290ed2e365face48c16d0909ecdc544c725c15161687eb89e3c07b6a`. The handshake is test-only but its containing file is a non-test input. The exact-byte invariant in `tests/provider_transport/loopback_tls/check.py:186–206` correctly rejects the edited file with the old pin. The omission was in the design.

After reviewing the launch diff for test-only scope, run the existing generator once from the checkout root in the private environment below. Inspect the entire manifest diff. Commit only the changed digest for that launch file alongside the source. Confirm it equals the new file hash. Investigate any unrelated drift independently. Keep the verifier, generator, other pins, templates, frozen cases and mutation controls intact.

```sh
mise exec -- python -B tests/provider_transport/loopback_tls/make_manifest.py
git diff -- tests/provider_transport/loopback_tls/adapter-manifest.json
shasum -a 256 odin/providertransport/launch_darwin.odin
mise exec -- python -B -c 'import json, runpy; m = runpy.run_path("tests/provider_transport/loopback_tls/check.py"); m["verify_sources"](json.loads((m["HERE"] / "adapter-manifest.json").read_text()))'
```

The final command is a focused probe of the real adapter verifier. With edited source and stale manifest it must report digest drift. With the refreshed pin it must exit zero. Record its full log path and exit status. Require the full `loopback/adapter-check` in `tests/provider_transport/gate/run.py:274–286` to pass under `verify:provider-transport` in the coordinator's integration `--all` run. Keep the sealed slice batch unchanged.

## Evidence and handoff

Use the inherited internal roots, resolve the build root with `mise exec -- python -B scripts/odin_paths.py` before setting private HOME and TMPDIR/TMP/TEMP, and clean only the private run. Leave ODIN_CHECK_RELEASE unset. For focused development inside that environment with prepared TLS, use a private output directory under .raven and the following commands (use the copied package path for the scheduling probe).

```sh
mode=$(mise exec -- python -B -c 'from scripts.check_modes import tool; print(tool())')
mise exec -- odin test odin/providertransport "$mode" -vet-nil-deref -vet-uninitialized -vet-atomic-access -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=providertransport.stop_before_the_pid_exists_misses_the_bound_and_stays_supervised,providertransport.a_delayed_worker_keeps_its_fixture_until_disposal -out:"$out/worker"
mise exec -- odin build tests/http_turns/consumer -vet -vet-packages:main "$mode" -out:"$out/consumer"
mise exec -- python -B tests/http_turns/consumer/check.py "$out/consumer"
```

Reuse an unchanged consumer binary. The sealed verify node alone runs the slice batch after implementation and independent review, recording complete logs and final statuses on the checked commit.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:http-turns verify:http-models verify:check-modes verify:safety
```

Retain all native, CLI, proof, replay, mutation and negative controls. The coordinator runs `--all` at integration. Neither acceptance nor post-repair results are claimed here.
