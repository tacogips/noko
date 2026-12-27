# Finish adopting records channels before READY

Design for `d3d27e5a873506388fee37f45a2c9943a89260d1`. The reported failure is a product race. Keep the check and its exact expectations. No dependency or policy change.

## Evidence

The slice reports one failure in 2,066 assertions at `b9ae98de`. The relevant records sources and process check are unchanged between that commit and this base. The historical log does not establish the child's syscall result. The following focused probes reproduce the symptom and isolate the ordering on this base. Paths below are relative to this checkout.

* `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:noko-check --report .raven/records-design-build.json` exited 0. Complete build log `.raven/checks.p3p1_6rs/builds.log`. This built the executable only.
* Stock `.raven/check/noko`, exit 0 for the probe, complete log `.raven/records-stock.log`. Isolated `sc_first_frame` passed 171 assertions. Another 60 three-client sessions wrote the framed reordered body and closed stdin before reading READY. All passed. This harness did not record owner PIDs for these sessions. On a live Darwin Unix stream pair, setting nonblocking and SOL_SOCKET option 0x1022 to 1 succeeded and subsequent peer close read as EOF. Closing the peer first instead gave EINVAL (22) at setsockopt.
* Forced schedule, probe exit 1, complete log `.raven/records-forced.log`. In a temporary copy of `odin` with the checkout's vendor tree linked, insert only a bounded wait immediately after successful `ro_reply` at `odin/cmd/noko/records_owner_darwin.odin:809–815`. Wait while the atomic stop flag is zero and a 3000 ms deadline remains, yielding for 1 ms per iteration. Build that copy for execution with `check_modes.tool()` into `.raven/records-forced-noko`. Run the original `sc_first_frame` alone. All three valid forms returned exact ready then exit 1 with `noko: records: failed`, including `first:reordered`. The other 168 scenario assertions passed. This delays scheduling only. It injects no error, changes no frame and never forces a return code.

Both process probes used `mise exec -- python -B`, imported `tests/service_records/process_check.py`, selected scenarios in memory for `run_mode(label, absolute_exe, private_run_path, time.monotonic()+180)` (120 seconds for forced), and exited nonzero on any report failure. Resolve `scripts/odin_paths.py` first, create a private `run.*` there, set HOME and all three temp variables inside it, and remove only that run on exit. Keep binaries and complete logs under .raven. These probes are baseline evidence only.

## Causal chain and invariant

1. `tests/service_records/process_check.py:679–754,486–508,570–574` accepts register by decoded fields, checks the exact three-client reply and closes stdin immediately. `odin/cmd/noko/records_cli_darwin.odin:322–359,896–926,991–1017` validates registration, starts the owner, opens each parent client and sends public ready. Boundary EOF correctly returns 0 at 850–858. JSON ordering cannot affect the child.
2. `records_owner_darwin.odin:1019–1055,1072–1119,1159–1178` relocates child ends, maps control to 3, directory to 4 and data to 5+i, closes parent copies of child ends on return and transfers each parent client once. Child checks layout and socket type, pins the store, opens the owner, verifies identity and lock and starts the watcher (759–808). An fstat socket check does not configure the socket. Success READY at 809 precedes `service.serve` at 819.
3. After READY the parent may close every client before sending stop (`records_cli_darwin.odin:1030–1044`, `records_owner_darwin.odin:923–961`). The watcher can already have observed stop (694–709). Meanwhile `odin/records/client/service/service_darwin.odin:202–220` still has to adopt every endpoint before inspecting stop. `odin/records/client/link_darwin.odin:125–147` requires SO_NOSIGPIPE and closes on failure. A disconnected peer can therefore produce .Io, then .Failed, then child .Serve (69) at 821–824. The strict reap predicate correctly turns that into parent exit 1 and the diagnostic at CLI line 1133. There is no need to relax this predicate or extend a timeout.

The lifetime contract at owner lines 20–41 and service lines 11–14 requires that successful READY imply **all** bound data links are already usable. Until then the ordinary parent retains all peer ends. After publication the parent may immediately finish without a call. Closing peers must then be observed by the pump as normal drain or stop, with the owner alive until the pump returns and the watcher joined before its borrowed state expires. This is a transport ordering invariant outside the records data proofs.

## Exact edits

* `odin/records/client/service/service_darwin.odin` — add an optional synchronous ready procedure returning bool and a borrowed context pointer to Config. Nil preserves existing callers. Invoke once only after all link opens succeeded, before the first stop check or poll, on the serving thread. A false return takes the common .Failed cleanup at 242–245. No callback on partial setup. Keep adopting or closing every remaining fd, closing each successful link exactly once. Preserve every existing poll, channel error and busy result.
* `odin/cmd/noko/records_owner_darwin.odin` — move the sole successful READY send into that procedure. Pass a stack-local record with control fd, verified device/inode and two initially false flags for attempted and sent. Set attempted before the bounded original send, sent from its result. No pointer escapes the synchronous call. Leave the watcher running across setup, publication and pumping. Once serve takes the endpoints it alone closes them. End the watcher on every return from serve, then classify the result before deferred owner/config/control cleanup. If never attempted, send one failure READY (.Serve, .None, zero identity) and return .Serve with the fixed serve diagnostic. Do not call the old fail helper that closes raw data fds again. If attempted but unsent, return .Handshake with the ready diagnostic, without a second write. After successful publication retain .Failed → .Serve and only .Stopped/.Drained → .Ok. Preserve earlier failures, deadlines, identity checks, byte layout, parent stop order and waitpid checks. Update the handshake comment. No changes to client.link_open, CLI parsing, lock behavior or error mapping.
* `odin/cmd/noko/records_owner_darwin_test.odin` — extend the already selected `records_owner_process_serves_bound_clients_and_persists` with a separate fresh-root helper so the fixed command test list and count gate still agree. Use the existing forked ro_inline path. Add a test-only switch defined in the test file, set before fork and restored on exit. In the owner file under `when ODIN_TEST` at the successful READY publication point, when enabled, wait for the existing watcher to set stop using an atomic load and bounded deadline shorter than shutdown. Timeout must fail the child, never fall through as success. Keep the same barrier with the send when moving it. Parent starts, takes and opens every client, closes all immediately without a request, then stops. Require successful startup, reaped zero, no signal or kill, repeat stop unchanged and successful reopen after release. The barrier forces the baseline's 69 and the candidate's clean stop without scheduling guesses. No production delay, new thread, environment switch or extra wire byte.
* `odin/records/client/service/service_test.odin` — use synchronous real rigs with three pairs. Close all host peers inside the ready callback and return true, require exactly one notification and .Drained. Repeat requesting stop for .Stopped. Return false with live peers for .Failed. With the last peer disconnected before adoption require .Failed and zero callbacks even with stop set. Check all consumed descriptors closed, clear transferred slots and retain the existing invalid-descriptor and owner usability assertions. This guards against moving the notification early or masking setup failures.

## Verification

First run the forked regression with just the barrier and test on the original ordering, then on the repair. Use a private run as above and select the mode from scripts/check_modes.py. Run the focused execution probe with the selected mode:

```sh
mode=$(mise exec -- python -B -c 'import sys; sys.path.insert(0, "scripts"); import check_modes; print(check_modes.tool())')
mise exec -- odin test odin/cmd/noko "$mode" -vet -vet-packages:main \
  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 \
  -define:ODIN_TEST_NAMES=main.records_owner_process_serves_bound_clients_and_persists \
  -out:.raven/records-stop-test
```

Rebuild the candidate once with the build command above. Repeat the stock probe with the identical 60 rapid closes and isolated first-frame scenario. Include contention and immediate reopen, require exact replies, silence on clean exit, no trailing frames and no surviving observed child. Keep the original invalid, interleaved, competing owner, lost owner, broken pipe, stall, kill and reap coverage. Record complete logs and final statuses. A stress pass alone cannot replace the forced regression.

Run the mandatory batch once on the sealed commit:

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:service-records verify:safety verify:check-modes
```

Leave ODIN_CHECK_RELEASE unset. Preserve all package, integrity, count, mutation, Lean, Quint, replay and real process gates. Full integration belongs to the coordinator.
