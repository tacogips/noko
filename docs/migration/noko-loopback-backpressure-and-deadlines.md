# Noko loopback backpressure and production deadline accounting

Design revision for:

- **Previously approved and implemented findings** from the 48-cell Darwin
  loopback adapter matrix (`45/48` passed, `selfcheck.py` `22/22` passed;
  preserved and verified here):
  1. **Blocked upload crossed from `Send` to `Head`** in both `-o:none` and
     `-o:speed` (`blocked_upload`: `PRE.writes=2`, `R.phase=Head`, expected `Send`).
  2. **Optimized `metadata_trickle` timed out leaving `PRE.stage=Secure` and
     `PRE.fault=None`** (expected `Terminal` / `Timeout`) when `exchange.odin`
     detected expiry via `conn_now` / `conn_fired` without invoking `conn.read` or
     `conn.write` again.
  3. **Post-`SSLRead` stop boundary gap** in `odin/providertransport/tls_darwin.odin`
     `native_read`, which returned `(int(processed), .Ok)` without rechecking
     `check(st)` after `SSLRead`.
- **Additional release blockers** observed on full production and Quint seeded
  replay runs (16 prior trace samples from the original default run; two
  identical `set_deadline` mismatches in `seed12345-33` and `seed12345-5`,
  followed by an unhandled `KeyError` in the gate negative-control runner):
  4. **Session-origin deadline clamping bug** in `odin/providertransport/dialer.odin`
     `conn_set_deadline`, which clamped against literal monotonic epoch `0`
     instead of the session origin `st.start_ns`.
  5. **Fail-open / crashing report negative controls** in
     `tests/provider_transport/gate/run.py` and
     `tests/provider_transport/gate/evidence.py`, which indexed missing
     `mutants` / mode keys on a failing baseline `report.json` and raised
     `KeyError`, aborting the gate before subsequent checks and `g.finish()`.
- **Newly isolated replay mutation blockers** observed after the full default
  baseline replay passed cleanly (`284` traces, `10,167/10,167` matching steps
  and `0` unexplained in both `-o:none` and `-o:speed`, Lean, Quint, false
  controls, and both restored baselines passing; 8 of 10 mutants detected):
  6. **Surviving `expiry-after-equality` mutant** in both `-o:none` and
     `-o:speed` (`OK incomplete_then_stallTest`, `OK op_timeout_equalityTest`),
     because `trace_begin` anchors virtual time on the live monotonic clock
     and nanoseconds always elapse before `check(st)` / `write_guard(st)` read
     `tick_ns()`, turning virtual equality (`now == end`) into strict
     inequality (`now > end`).
  7. **Surviving `write-guard-skips-fault` mutant** in both `-o:none` and
     `-o:speed` (`OK partial_then_revokeTest`), masked by two redundant
     defenses: `Session.lean`'s `FaultFinal` / `Core` invariant (`stage ==
     .Secure -> fault == .None` on all reachable states) makes dropping only
     `s.fault == .None` from `write_allowed` semantically equivalent over all
     reachable traces, and `trace_write` (`check(st)` before `write_guard(st)`)
     short-circuits on `signalRevoke` before `write_guard(st)` is invoked.

This document specifies the minimal, source-verified design for the production
callback path (`odin/providertransport`), the trace adapter and replay
verification suite (`odin/providertransport/trace_adapter.odin`,
`tests/provider_transport`), the test-only loopback adapter
(`tests/provider_transport/loopback_tls`), and the provider transport gate
diagnostics (`tests/provider_transport/gate`).

## Scope and invariants

Allowed implementation files (exact set):

- `docs/migration/noko-loopback-backpressure-and-deadlines.md`
- `odin/providertransport/dialer.odin`
- `odin/providertransport/tls_darwin.odin`
- `odin/providertransport/trace_adapter.odin`
- `odin/providertransport/deadline_test.odin`
- `odin/providertransport/session_test.odin`
- `tests/provider_transport/Session.lean`
- `tests/provider_transport/replay.py`
- `tests/provider_transport/replay.md`
- `tests/provider_transport/loopback_tls/adapter-design.md`
- `tests/provider_transport/loopback_tls/check.py`
- `tests/provider_transport/loopback_tls/templates/harness_net.odin`
- `tests/provider_transport/loopback_tls/templates/host_main.odin`
- `tests/provider_transport/gate/run.py`
- `tests/provider_transport/gate/evidence.py`
- `tests/provider_transport/gate/evidence_test.py`

Unchanged contracts (out of scope for edits in this checkout):

- All 24 cases in `tests/provider_transport/loopback_tls/cases.json` remain
  byte-for-byte immutable (exact bytes, budgets, assertions and expected phases).
- `odin/providertransport/fd_darwin.odin`, `odin/providertransport/policy.odin`,
  and `odin/providertransport/session.odin` are unchanged; ordinary production
  socket configuration, pure policy checks, and pure session state transitions
  are never altered.
- `tests/provider_transport/loopback_tls/fixture.py`, `selfcheck.py`,
  `tests/provider_transport/consumer/main.odin`, `tests/cases/**`, trust launch,
  and `vendor/odin-http-client/**` are unchanged.
- No substitution beyond `S0`–`S6` is added to the loopback stage.
- `tests/provider_transport/loopback_tls/adapter-manifest.json` is never edited
  or regenerated during implementation, testing, verification or review; the
  initial approved receipt remains intact for separate comparison.
- Existing Quint models (`Session.qnt`, `SlotOwnership.qnt`), `SlotOwnership.lean`,
  and all default replay parameters (`44` witnesses, seeds `12345` and `5162887`,
  `120` traces per seed, `40` steps, `284` total traces, `both` modes, all `10`
  mutant names, tamper control, and restored baseline checks) remain intact; no
  prior test, assertion, or model invariant is weakened, deleted, or excluded.
- Deferred out-of-scope doc/model cleanups (do **not** edit in this checkout):
  removing the stale mismatch note in
  `tests/provider_transport/consumer/README.md:298-300` and optionally
  clarifying `tests/provider_transport/Session.qnt:317` from `maxI(e, 0)` to
  `maxI(e, s.start)` (semantically identical since `s.start == 0`).

## 1. Local test-only client send buffer (`blocked_upload`)

### Root cause in real source

- `cases.json:52-54` configures a `4,000,000`-byte upload (`16 * 250000`, within
  `fixture.BODY_LIMIT = 4 * 1024 * 1024` and `host_main.MAX_BODY_BYTES = 4 * 1024 * 1024`).
- `fixture.py:44,434-435` shrinks only the server listener's `SO_RCVBUF` to
  `LISTEN_RCVBUF = 8 * 1024`.
- Production `odin/providertransport/fd_darwin.odin:173-185` leaves the client
  socket at Darwin's default loopback `SO_SNDBUF` with TCP send auto-tuning
  (`SB_AUTOSIZE`) enabled.
- Consequently `exchange.odin:206` writes the 129-byte head (`PRE.writes=1`) and
  `exchange.odin:209` -> `tls_darwin.odin:335` (`SSLWrite`) -> `c_send` buffers
  the entire 4,000,000-byte body into kernel memory in one call (`PRE.writes=2`)
  without hitting `EAGAIN`/`ERR_WOULD_BLOCK`; `write_all` completes and
  `exchange.odin:221-243` advances to `Phase.Head`.
- By contrast, `selfcheck.py:40,275-276` sets `SO_SNDBUF = BLOCKED_SNDBUF_BYTES`
  (`16 * 1024`) on the client socket so backpressure is deterministic.

### Design

Keep `cases.json` and production `fd_darwin.odin` unchanged, add no case-name
matching, and reuse existing fixture/selfcheck definitions and existing seam `S3`:

1. **`tests/provider_transport/loopback_tls/check.py`**:
   - Import the existing selfcheck constant directly:
     `from selfcheck import BLOCKED_SNDBUF_BYTES` (`selfcheck.py` has no import
     side effects; `main()` is guarded by `if __name__ == "__main__":`).
   - Derive the per-case client send buffer capacity from the fixture's own
     blocked-transfer declaration (`fixture.HEAD_ONLY_SCENARIOS`, `fixture.py:105`):
     ```python
     sndbuf_bytes = BLOCKED_SNDBUF_BYTES if case["scenario"] in fixture.HEAD_ONLY_SCENARIOS else 0
     ```
     No case-name magic is used.
   - Pass `f"sndbuf_bytes={sndbuf_bytes}"` explicitly to the host on every case.
   - In `judge_case`, assert `T.sndbuf_bytes` equals `str(BLOCKED_SNDBUF_BYTES)`
     when `case["scenario"] in fixture.HEAD_ONLY_SCENARIOS` and `kind != "no_connection"`,
     and `"0"` otherwise.
2. **`tests/provider_transport/loopback_tls/templates/host_main.odin`**:
   - Define a named bound `MAX_SNDBUF_BYTES :: MAX_BODY_BYTES`.
   - Parse `sndbuf_bytes := need_int("sndbuf_bytes", 0, MAX_SNDBUF_BYTES)` and
     set `cfg.sndbuf_bytes = c.int(sndbuf_bytes)` in `Harness_Cfg`.
   - Emit `say("T.sndbuf_bytes", t.sndbuf_bytes)` in `print_telemetry`.
3. **`tests/provider_transport/loopback_tls/templates/harness_net.odin`**:
   - Define `@(private) HARNESS_SO_SNDBUF :: 0x1001` (Darwin `<sys/socket.h>`
     `SO_SNDBUF`), reusing package-private `SOL_SOCKET` (`0xffff`) and
     `c_setsockopt` already declared in `fd_darwin.odin`.
   - Add `sndbuf_bytes: c.int` to `Harness_Cfg` and `sndbuf_bytes: c.int` to
     `Harness_Tel`.
   - In `harness_configure`, fail closed if `cfg.sndbuf_bytes < 0`.
   - Inside `harness_map_connect` (`S3`, invoked at `fd_darwin.odin:183` where
     `st.native.fd` already exists with `FD_CLOEXEC`/`SO_NOSIGPIPE`/`O_NONBLOCK`
     and `c_connect` has not yet been called), after validating configuration,
     single call, pin equality, and target port: when `harness_cfg.sndbuf_bytes > 0`,
     require `st != nil && st.native.fd >= 0`, call
     `c_setsockopt(st.native.fd, SOL_SOCKET, HARNESS_SO_SNDBUF, &sz, size_of(sz))`,
     fail closed (`t.map_refused = true; return {}, 0, .Failed`) on any error,
     and record `t.sndbuf_bytes = sz`.

Setting `SO_SNDBUF` before `c_connect` disables Darwin `SB_AUTOSIZE` and pins
the client send buffer deterministically only for blocked-transfer scenarios in
the test-only stage.

## 2. Production `conn_now` and `conn_fired` deadline latching (`dialer.odin`)

### Root cause in real source

- `vendor/odin-http-client/odin/http/exchange.odin` checks expiry directly via
  `expired(conn, deadline)` and `rem := deadline - conn_now(conn)` in
  `wait_budget` (`37, 39, 40-41, 44, 48`), `Head_Ready` (`270-271, 279, 302, 318`),
  `stream_deliver` (`168, 178`), `Data` (`324, 341, 352-353, 357`), and
  `Complete` (`362`).
- In `odin/providertransport/dialer.odin:515-524`, `conn_fired` only reads
  `st.facts.fired` and `conn_now` only returns `tick_ns()` without running
  `check(st)`.
- When `exchange.odin` observes `now >= deadline` before the next `conn.read` or
  `conn.write` (e.g., `metadata_trickle` in `-o:speed`), it returns `.Timeout`,
  `perform.odin:63` calls `conn_close` (which disarms I/O and closes native
  handles without modifying `st.sess`), and `pt.inspect` observes
  `stage == .Secure`, `fault == .None`, `facts.fired == false`.

### Contract verification and design

In `odin/providertransport/dialer.odin`, update `conn_fired` and `conn_now` to
synchronize through `check(st)` under the existing ownership and re-entry rules:

1. **Null / invalid handle**: `st := state_of(user)`. If `st == nil`,
   `conn_fired` returns `false` and `conn_now` returns `tick_ns()`.
2. **Re-entry guard**: if `st.busy`, record `st.facts.reentry = true` and return
   immediately without re-entering `check(st)` or clearing `st.busy`
   (`conn_fired` returns `st.facts.fired`; `conn_now` returns `tick_ns()`). This
   matches `release` (`160-163`), `dial_proc` (`332-335`) and `conn_close`
   (`532-535`).
3. **Inactive / closed / terminal guard**: if
   `st.closed || st.sess.stage != .Secure || st.sess.fault != .None`, do not
   call `check(st)` and do not set `reentry`; `conn_fired` returns
   `st.facts.fired` and `conn_now` returns `tick_ns()`. This preserves:
   - non-`.Secure` unit test calls (e.g. `.Bound` in `deadline_test.odin:267`),
   - post-close inspection, and
   - post-fault `expired()` checks in `exchange.odin:247,251` (e.g.
     `truncated_tls`, `cancel_control`, `revocation`).
4. **Active `.Secure` session (`!st.busy && !st.closed && st.sess.stage == .Secure && st.sess.fault == .None`)**:
   - Set `st.busy = true` with `defer st.busy = false`.
   - Call `op := check(st)`.
   - `conn_fired` returns `st.facts.fired`.
   - `conn_now` returns:
     - `st.prev_ns` when `op == .Ok`,
     - `tick_ns()` when `op != .Ok`.

### Why `conn_now` returns `st.prev_ns` only when `op == .Ok`

- When `op == .Ok`, `clock_step(st)` succeeded (`st.facts.clock == .None`) and
  updated `st.prev_ns` to the exact monotonic timestamp that `check(st)` proved
  is strictly less than `st.phase_end`, `st.turn_end`, and (when active)
  `st.op_end`. Returning `st.prev_ns` avoids a second `tick_ns()` read that
  could cross `deadline` in `exchange.odin:40-41` (`rem := deadline - conn_now(c)`)
  without `check(st)` having latched `.Timeout`. Because every `exchange.odin`
  deadline check satisfies `st.phase_end <= deadline` (set by `dial_locked:400`
  and `conn_set_deadline:511`), `op == .Ok` guarantees `st.prev_ns < deadline`.
- When `op != .Ok`, `st.sess` is already latched `.Terminal` with the winning
  fault in the documented tie-break order (`cancelled` > `turn_end` > `revoked`
  > `phase_end` / `op_end`). In particular, on `turn_end` expiry
  (`clock_step` `.Exhausted`, `dialer.odin:219-222`), `st.prev_ns` is **not**
  updated and remains `< st.turn_end`; likewise on `.Cancelled`, `.Revoked`, or
  `.Clock`, `st.prev_ns` may predate the callback or clock fault. Returning
  `tick_ns()` when `op != .Ok` ensures `conn_now` never returns a stale pre-expiry
  timestamp on `turn_end` or stop, while `st.sess` and `st.facts.fired` already
  hold the latched terminal state.
- Clean success (`valid_*`, `redirect`) and stream callback `.Stop`
  (`cancel_stream`) remain `.Secure` / `.None` because `conn_close` never
  latches expiry and `.Stop` returns `.Cancelled` from `stream_deliver:173`
  without tripping a transport fault.
- `cancel_control` and `revocation` set the atomic trigger inside `stream_cb`;
  the post-callback `expired()` check at `exchange.odin:178` enters `conn_now`,
  runs `check(st)`, latches `.Terminal` / `.Cancelled` (or `.Revoked`) with
  `fired == false`, and the subsequent `conn.read` fails in `conn_enter`,
  yielding `Socket_Io` with the exact `PRE.fault` and `first_chunk` committed.

## 3. Post-call stop check in `native_read` (`tls_darwin.odin`)

### Root cause in real source

`docs/migration/noko-provider-transport.md:120-122` requires rechecking stop and
deadline conditions before effects, after waits, interruption and native calls,
and before delivery and return. `native_tls` (`tls_darwin.odin:281-283`)
rechecks `check(st)` immediately after `SSLHandshake`, whereas `native_read`
(`tls_darwin.odin:311-314`) only checked before `SSLRead` and returned
`(int(processed), .Ok)` immediately when `processed > 0`.

### Design

In `odin/providertransport/tls_darwin.odin:313-314`, immediately after `SSLRead`
and before `if processed > 0`:

```odin
rc := SSLRead(t.ctx, raw_data(buf), uint(len(buf)), &processed)
if op = check(st); op != .Ok { return 0, op }
if processed > 0 { return int(processed), .Ok }
```

- Any `SSLRead` that straddles `cancelled`, `turn_end`, `revoked`, `phase_end`,
  `op_end`, or a clock fault latches the terminal fault and delivers **zero
  bytes** to `exchange.odin`.
- On abrupt TLS truncation without a stop (`truncated_tls`), `check(st)` returns
  `.Ok`, `processed == 0`, `native_read` returns `(0, .Failed)`, and `conn_read`
  latches `.Policy` with `facts.io_failed = true`, preserving `Socket_Io` and
  exact first-chunk committed bytes.
- `native_write` (`tls_darwin.odin:329-340`) is intentionally left unchanged:
  bytes already accepted by `SSLWrite` (`processed > 0`) must be accounted as
  partial progress by `write_all`, and the next `wait_budget` / `native_write`
  step enforces `check(st)` before any further send.

## 4. Direct regression tests (`odin/providertransport/deadline_test.odin`)

Preserve all existing `@(test)` procedures unchanged and add direct unit tests
covering:

1. `conn_now` and `conn_fired` latching `.Terminal` / `.Timeout` / `fired=true`
   on a `.Secure` session at both `phase_end` and `turn_end` (verifying
   `conn_now` returns `st.prev_ns` when `.Ok` and `>= turn_end` on `turn_end`
   expiry).
2. Tie-break precedence through `conn_now` and `conn_fired` on a fresh `.Secure`
   session: `cancelled > turn_end > revoked > phase_end`.
3. Re-entry guard on `conn_now` and `conn_fired` when `st.busy == true`
   (records `st.facts.reentry = true`, does not re-enter `Control` callbacks,
   leaves `st.busy == true`).
4. Non-expired `conn_close` leaving a `.Secure` session at `.Secure` / `.None`
   with `fired == false`, and post-close `conn_now` / `conn_fired` not invoking
   `Control` callbacks or mutating `st.sess`.
5. Post-`SSLRead` stop boundary in `native_read` / `conn_read`: using a real
   Secure Transport context (`SSLCreateContext` with `tls_io_read`/`tls_io_write`
   and `tls_teardown` cleanup, no network) where the first `check(st)` before
   `SSLRead` returns `.Ok` and a stop condition (`cancelled`, `revoked`, or
   expired `phase_end`) becomes active before the post-`SSLRead` `check(st)`,
   asserting zero bytes delivered, exact terminal fault (not `.Policy` /
   `io_failed`), and clean teardown.

## 5. Session-origin clamping in `conn_set_deadline` (`dialer.odin`)

### Root cause in real source

- `odin/providertransport/dialer.odin:511` currently clamps:
  ```odin
  st.phase_end = max(min(deadline, st.turn_end), 0)
  ```
  against literal monotonic epoch `0` instead of the session origin `st.start_ns`.
- In `tests/provider_transport/Session.qnt:317` (`doDeadline`), `s.start` is `0`,
  so `maxI(e, 0)` clamps to session start.
- In `odin/providertransport/trace_adapter.odin:225-235,663-668`, `trace_begin`
  shifts all session clocks by `t.delta = t.anchor - now_ticks * TRACE_TICK_NS`
  (so `st.start_ns = t.v_start + t.delta = t.delta` since `t.v_start == 0`), and
  `trace_set_deadline` translates `end_ticks * TRACE_TICK_NS + t.delta` before
  calling `conn_set_deadline`.
- Two Quint seeded traces hit identical mismatches at `set_deadline`:
  - `seed12345-33` row 1 (`deadline = -1`, `now = 0`):
    `real_deadline = anchor - 1e9 > 0`.
  - `seed12345-5` row 1 (`deadline = -2`, `now = -1`):
    `t.delta = st.start_ns = anchor + 1e9` and `real_deadline = anchor - 1e9 > 0`.
- Because `real_deadline > 0`, `max(..., 0)` did not clamp, and `trace_finish`
  mapped `st.phase_end` back to `-1` and `-2` ticks instead of `0` relative to
  the session origin.

### Governing invariants and compatibility

Per `docs/migration/noko-provider-transport.md:104-118`,
`tests/provider_transport/Session.qnt:122-128,513`, and
`tests/provider_transport/Session.lean:119-128,994-1053`:

1. All session clocks share the `st.start_ns`-anchored monotonic domain
   (`0 <= st.start_ns < st.turn_end` established in `open`, `dialer.odin:108-126`).
2. `st.phase_end` satisfies `st.start_ns <= st.phase_end <= st.turn_end`
   (clamped defensively to `st.turn_end` as the outer bound).
3. `now < st.start_ns` is a clock regression (`Time_Fault.Regression`) checked
   in `clock_step` before phase expiry; equality expires (`now >= st.phase_end`).
4. Virtual translation in `trace_adapter.odin` **must** precede validation so
   `trace_adapter.odin` remains a pure coordinate shift with no decision logic
   and preserves the true monotonic clock.
5. Clamping in production to `st.start_ns` is translation-invariant and never
   extends time because every non-regressed clock reading satisfies
   `now >= st.start_ns`.
6. **Compatibility with `conn_now` / `conn_fired` latching (Section 2)**:
   at any non-regressed `now >= st.start_ns`, `now >= st.phase_end` still holds
   (equality expires) and latches `.Terminal` / `.Timeout` / `fired = true`,
   while any regressed `now < st.start_ns` still triggers `Time_Fault.Regression`
   (`.Policy`, `fired = false`) first. `conn_set_deadline` itself does not call
   `conn_now`, `conn_fired`, or `check`, and no mutant anchor in
   `tests/provider_transport/replay.py:602-636` touches line 511.

### Design

In `odin/providertransport/dialer.odin:511` (`conn_set_deadline`):

```odin
st.phase_end = min(max(deadline, st.start_ns), st.turn_end)
```

- Keeps `st.start_ns <= st.phase_end <= st.turn_end` for every normal session
  (`st.start_ns <= st.turn_end`) and preserves the upper `st.turn_end` bound
  defensively.
- Update the comment above `conn_set_deadline` (`dialer.odin:502-506`) to note
  that ends before session start clamp to `st.start_ns` (already expired at any
  non-regressed reading).
- Keep `trace_adapter.odin`, `Session.qnt`, `Session.lean`, and `replay.py`
  unchanged.

### Direct regression tests (`odin/providertransport/deadline_test.odin`)

Preserve all existing `@(test)` procedure names unchanged:

1. Update `set_deadline_uses_the_supplied_end_clipped_to_the_turn`
   (`deadline_test.odin:263`) so `conn_set_deadline(st, -5)` asserts
   `testing.expect_value(t, st.phase_end, s)` (`st.start_ns`, replacing the
   stale `i64(0)` expectation) and retains
   `testing.expect_value(t, check(st), Op.Timeout)`.
2. Add a named deterministic regression test (e.g.
   `set_deadline_clamps_to_session_origin_and_turn_end`) covering all four input
   regions:
   - `deadline < 0` (e.g. `-5` and `min(i64)`),
   - `0 <= deadline < st.start_ns` (e.g. `0` and `st.start_ns - 1`, verifying
     `st.start_ns > 0`),
   - `st.start_ns <= deadline <= st.turn_end` (`st.start_ns`, an interior value,
     and `st.turn_end`),
   - `deadline > st.turn_end` (`st.turn_end + 1` and `max(i64)`),
   asserting:
   - `st.phase_end == st.start_ns` for pre-start and negative inputs,
   - immediate expiry at `now >= st.start_ns` through `check(st)`, `conn_now`,
     and `conn_fired` on a `.Secure` session (latching `.Terminal` / `.Timeout`
     / `fired == true`),
   - a regressed clock (`now < st.start_ns`, e.g. `st.start_ns = tick_ns() + 30 * SN`,
     `st.prev_ns = st.start_ns`, `conn_set_deadline(st, -5)`) still latches
     `.Policy` / `Time_Fault.Regression` with `fired == false` ahead of phase
     expiry.

## 6. Fail-closed gate report negative controls (`gate/run.py`, `gate/evidence.py`, `gate/evidence_test.py`)

### Root cause in real source

- When `replay/full` fails on baseline, `tests/provider_transport/replay.py:815`
  skips `run_mutants` and writes `report.json` with `report["modes"][mode]`
  containing only `"baseline"` (no `"mutants"` or `"restored"` keys, and missing
  a mode entirely if a baseline build fails).
- `tests/provider_transport/gate/run.py:175` unconditionally calls
  `evidence.damaged_reports(report)`, which at
  `tests/provider_transport/gate/evidence.py:86,89,92` indexes
  `survived["modes"]["none"]["mutants"][MUTANTS[0]]["status"]`,
  `del short["modes"]["speed"]`, and
  `cut["modes"]["speed"]["baseline"]["traces"]`.
- On an incomplete or failing report, this raises an unhandled
  `KeyError: 'mutants'` (or `KeyError` on a missing mode/`baseline`), aborting
  the gate before `loopback`, `launch`, `consumer_steps`, `noko_steps`, and
  `g.finish()`.
- Silently synthesizing missing mutant or mode entries inside `damaged_reports`
  would be unsafe because `replay_report(report)` already emits
  `"none mutant mixed-set-accepted is None"`, which would make
  `control/replay-report-mutant-mixed-set-accepted` pass vacuously on a failing
  report.

### Design

1. **`tests/provider_transport/gate/run.py` (`replay`, lines 173-181)**:
   - Compute `problems = evidence.replay_report(report)`.
   - When `problems` is non-empty:
     - Record `g.fail("replay/report", "; ".join(problems))` (preserving exact
       verdicts).
     - Record `g.fail("control/replay-report", "cannot run report negative controls on an incomplete or failing replay report")`
       and `return` from `replay()`.
     - Never invoke `evidence.damaged_reports(report)` on a failing or
       incomplete report; subsequent gate steps and `g.finish()` still run and
       fail closed.
   - When `problems` is empty:
     - Record `g.ok("replay/report", f"modes {sorted(report['modes'])}")`.
     - Run the unchanged `evidence.damaged_reports(report)` loop, retaining all
       three negative controls (`control/replay-report-mutant-mixed-set-accepted`,
       `control/replay-report-modes`, `control/replay-report-baseline-traces`)
       for actual successful runs.
2. **`tests/provider_transport/gate/evidence.py` (`damaged_reports`, lines 82-94)**:
   - Reject invalid or incomplete reports up front before indexing nested keys:
     - Verify `isinstance(report, dict)` and run `problems = replay_report(report)`.
     - If `problems` is non-empty, raise `ValueError` naming the problems
       (never an opaque `KeyError`, and never silently populating missing keys).
     - Defensively verify the nested mapping/key paths (`modes`, `none`,
       `mutants`, `MUTANTS[0]`, `speed`, `baseline`, `traces`) before mutating,
       raising `ValueError` naming the missing key if any are absent.
3. **Deterministic regression tests (`tests/provider_transport/gate/evidence_test.py`)**:
   - Executable directly via `python -B tests/provider_transport/gate/evidence_test.py`
     (stdlib only, exiting 0 on pass and non-zero on failure).
   - Cover:
     1. A complete passing `report`: `evidence.replay_report(report) == []`,
        `evidence.damaged_reports(report)` returns all 3 damaged copies, and
        each damaged copy is rejected by `evidence.replay_report` with its
        required diagnostic text (`mutant mixed-set-accepted`, `modes`,
        `baseline traces`).
     2. A failed baseline `report` lacking `"mutants"` and `"restored"`:
        `evidence.replay_report` reports the missing restored/mutant entries,
        and `evidence.damaged_reports` raises `ValueError` (not `KeyError`)
        naming the problems.
     3. A failed build `report` missing a mode (e.g. `"speed"`) or `"baseline"`:
        `evidence.replay_report` reports the failure, and
        `evidence.damaged_reports` raises `ValueError` (not `KeyError`).
     4. `gate/run.py` `replay()` on a failed baseline `report.json` lacking
        `"mutants"` (using an isolated temp dir and stubbed `Gate`):
        returns cleanly without raising `KeyError`, records `replay/report` as
        failed with the exact problems, records `control/replay-report` as
        failed, and records no vacuous `control/replay-report-*` passes.
     5. `gate/run.py` `replay()` on a complete passing `report.json`:
        records `replay/report` as passed and all three
        `control/replay-report-*` negative controls as passed.

## 7. Eliminating surviving replay mutants (`expiry-after-equality` and `write-guard-skips-fault`)

After Sections 1–6 brought the full default dual-mode replay baseline to
`284/284` traces and `10,167/10,167` matching steps (`0` unexplained) in both
`-o:none` and `-o:speed` with Lean, Quint, false controls, and both restored
baselines passing, 8 of 10 mutants were detected and exactly two survived in
both modes:

- `expiry-after-equality`: `NOT DETECTED`, `OK incomplete_then_stallTest`,
  `OK op_timeout_equalityTest`.
- `write-guard-skips-fault`: `NOT DETECTED`, `OK partial_then_revokeTest`.

Both are pre-existing monitor/design gaps documented in
`tests/provider_transport/replay.md:174-184` (R4 and R5). The design below
resolves both with zero model relaxation, zero changes to production behavior
when `PROVIDER_TRANSPORT_TRACE` is `false`, and genuine semantic mismatch
detection in both `-o:none` and `-o:speed`.

### 7.1 `expiry-after-equality`: exact virtual clock at the equality boundary

#### Root cause in real source

- `tests/provider_transport/replay.py:612-617` mutates all four equality
  comparisons (`>=` -> `>`, `<` -> `<=`) in `dialer.odin:248`, `policy.odin:233`,
  and `session.odin:123,129`, and checks `incomplete_then_stallTest` (`tick(10)`
  with `phaseEnd == 10`) and `op_timeout_equalityTest` (`send(1, 1, 16)` with
  `opEnd == 16`).
- `odin/providertransport/trace_adapter.odin:225-235` (`trace_begin`) reads
  `t.anchor = tick_ns()` and sets every deadline to `v_end + t.delta`, so an
  end equal to `now_ticks` equals `t.anchor`.
- However, `clock_step` (`dialer.odin:213`), `write_guard` (`dialer.odin:259`),
  and `conn_set_timeout` (`dialer.odin:496`) call `tick_ns()` directly, which
  reads the live Darwin nanosecond monotonic clock (`time.tick_now()._nsec`).
- Because real nanoseconds always elapse between `trace_begin` and `check(st)`
  / `write_guard(st)`, the observed `now` is always strictly greater than
  `t.anchor` (`now > st.phase_end` and `now > st.op_end`). Consequently both
  original (`>=`) and mutated (`>`) code evaluate to `true` in both `-o:none`
  and `-o:speed`.

#### Design

1. **`odin/providertransport/dialer.odin` (`real_tick_ns` and `tick_ns`)**:
   - Split the raw monotonic read into a package-private helper `real_tick_ns`:
     ```odin
     @(private)
     real_tick_ns :: proc() -> i64 {
         return time.tick_now()._nsec
     }

     @(private)
     tick_ns :: proc() -> i64 {
         when NATIVE_SUPPORTED {
             when TRACE_ENABLED {
                 if trace_clock_active { return trace_clock_ns }
             }
         }
         return real_tick_ns()
     }
     ```
   - **Cross-platform and normal / production builds (`!darwin` or `PROVIDER_TRANSPORT_TRACE` defaults to `false`)**:
     The outer `when NATIVE_SUPPORTED` guard (matching `dialer.odin:100`) skips
     typechecking `TRACE_ENABLED` on `!darwin` targets where `native_other.odin`
     is compiled instead of `trace_adapter.odin`. On Darwin default builds
     (`PROVIDER_TRANSPORT_TRACE == false`), Odin's compile-time
     `when TRACE_ENABLED` eliminates the trace branch entirely. Normal builds
     contain zero trace symbols, zero branches, zero `TRACE_MARKERS`
     (`evidence.has_trace` stays clean), no `State` struct changes, and
     identical behavior. Every existing mutant anchor in `dialer.odin` remains
     byte-for-byte intact.
   - **Trace builds (`-define:PROVIDER_TRANSPORT_TRACE=true`)**:
     `check`, `clock_step`, `write_guard`, `conn_set_timeout`, and `conn_now`
     observe the exact pinned step timestamp `trace_clock_ns` with zero
     sub-microsecond drift, without altering any production decision logic or
     introducing any mutant-specific branch.

2. **`odin/providertransport/trace_adapter.odin` (inside `when TRACE_ENABLED`)**:
   - Declare package-private `@(private) trace_clock_active: bool` and
     `@(private) trace_clock_ns: i64`.
   - In `trace_open` (`.None` branch, line 194), call `real_tick_ns()`.
   - In `trace_begin(t, now_ticks)`:
     - Read `t.anchor = real_tick_ns()`, compute `t.delta` and translate all
       session time fields as before.
     - Pin `trace_clock_ns = t.anchor` and `trace_clock_active = true`.
   - In `trace_finish(t)`:
     - Set `trace_clock_active = false` unconditionally at entry (so even early
       returns when `t.released || t.st == nil` can never leave the trace clock
       pinned).
     - Measure wall-clock skew against the real clock:
       `if real_tick_ns() - t.anchor >= TRACE_SKEW_NS && t.anchor != 0 { t.skew = true }`.

3. **Behavior verification across baseline and mutants**:
   - **All 284 baseline traces**:
     - Every virtual timestamp `now_ticks * TRACE_TICK_NS + t.delta` equals
       `t.anchor` exactly, so `floor_tick(st.* - t.delta)` recovers exact tick
       values for `start`, `prev`, `turn_end`, `phase_end`, and `op_end`.
     - `check(st)` calls `clock_step(st)` twice (`dialer.odin:240,246`); the
       second read sees `now == st.prev_ns`, which is not a regression
       (`now < previous` is `false`).
     - Regressed clocks (e.g. `clock_regressionTest`, `seed12345-5`) still have
       `t.anchor < st.start_ns` or `t.anchor < st.prev_ns` and still latch
       `Time_Fault.Regression`.
     - `metadata-refreshes-deadline` (`trace_read` runs while
       `trace_clock_active == true`) still detects via `head_timeout_and_trickleTest`.
   - **`expiry-after-equality` (unchanged anchors in `replay.py:612-617`)**:
     - `incomplete_then_stallTest` at `tick(10)`: `now == st.phase_end == t.anchor`.
       Original latches `.Timeout` (`fired = true`); mutant evaluates
       `now > st.phase_end` as `false` and returns `Ok` in stage `Dialing`.
     - `op_timeout_equalityTest` at `send(1, 1, 16)`: `now == st.op_end == t.anchor`.
       Original latches `.Timeout` (`writes = 1`); mutant passes both `check(st)`
       (`now > st.op_end` is `false`) and `write_guard(st)` (`now <= end` is
       `true`), returning `Ok` with `writes = 2`.
     - Both witnesses diverge semantically in both `-o:none` and `-o:speed`.

4. **Direct unit test (`odin/providertransport/deadline_test.odin`)**:
   - Preserve all existing `@(test)` names unchanged and add
     `clock_check_equality_expires_at_exact_nanosecond` verifying
     `clock_check(start, prev, end - 1, end) == .None`,
     `clock_check(start, prev, end, end) == .Exhausted`, and
     `wait_slice(end, end) == 0` / `wait_slice(end - 1, end) == 1`.

### 7.2 `write-guard-skips-fault`: redundant defenses, proof justification, predicate-boundary test, and non-collateral replay mutant

#### Root cause in real source and pinned model

`tests/provider_transport/replay.py:623-625` currently defines:

```python
"write-guard-skips-fault": (["partial_then_revokeTest"], [
    (SESSION, "return s.stage == .Secure && s.fault == .None && s.pin_set",
     "return s.stage == .Secure && s.pin_set")]),
```

This single-site mutation is masked by **two independent redundant defenses**:

1. **Reachable-state equivalence in `Session` (`Session.lean:212-213,244-246`,
   `Session.qnt:492-494`)**:
   - Every transition in `odin/providertransport/session.odin` that sets
     `s.fault != .None` (`fail` at lines 51–57, `session_new(.None)` at line 46)
     simultaneously places `s.stage` in `.Terminal` (or keeps `.Released`).
   - By `Session.lean`'s `session_safety` (`FaultFinal` and `Core` clause 12),
     for every reachable state `w` (`Reach pub w`), `w.s.stage = Stage.secure`
     implies `w.s.fault = Fault.nothing`.
   - Therefore, dropping only `s.fault == .None` from `write_allowed`
     (`session.odin:123`) while retaining `s.stage == .Secure` is a
     **semantically equivalent mutant** over the entire reachable state space of
     `Session`: no reachable trace in `Session.qnt` can ever distinguish them.
2. **Pre-guard short-circuit on the write path (`dialer.odin:458`,
   `tls_darwin.odin:334-335`, `trace_adapter.odin:616-621`)**:
   - For a write after a previously latched fault, `conn_enter`
     (`dialer.odin:458`) rejects `st.sess.stage != .Secure || st.sess.fault != .None`
     before `write_guard` is reached.
   - For a write where a fresh stop is pending (as in `partial_then_revokeTest`,
     where `signalRevoke` precedes `send(7, 7, 7)`), `check(st)` runs before
     `write_guard(st)` in both `native_write` (`tls_darwin.odin:334-335`) and
     its replay stand-in `trace_write` (`trace_adapter.odin:616-621`), latching
     `stage = .Terminal, fault = .Revoked` and returning `.Revoked` without ever
     calling `write_guard(st)`.

#### Design

Keep `odin/providertransport/session.odin`, `odin/providertransport/tls_darwin.odin`,
and `tests/provider_transport/Session.qnt` unchanged (preserving all defense-in-depth
layers and all model invariants), and close the gap at all three levels:

1. **Machine-checked proof justification (`tests/provider_transport/Session.lean`)**:
   - Prove directly from `session_safety` (zero new axioms, no `sorry`/`admit`):
     - `secure_implies_no_fault`: `Reach pub w → w.s.stage = Stage.secure → w.s.fault = Fault.nothing`.
     - `write_fault_clause_redundant_on_reachable`:
       `Reach pub w → (writeAllowed w.s now deadline ↔ w.s.stage = Stage.secure ∧ w.s.pinSet = true ∧ w.s.dials = 1 ∧ w.s.connects = 1 ∧ now < deadline)`.
   - Add `#print axioms write_fault_clause_redundant_on_reachable` at the end of
     `Session.lean` so `evidence.lean_problems` audits it alongside the existing
     8 theorems (`reports >= 8`, standard axioms only).

2. **Direct predicate-boundary unit test (`odin/providertransport/session_test.odin`)**:
   - Preserve all 13 existing `@(test)` procedures unchanged and add
     `write_allowed_denies_faulted_secure_session`:
     - For each stop/fault cause `f` in `{.Revoked, .Cancelled, .Timeout, .Policy}`,
       construct the exact white-box predicate-boundary state `s := secure(); s.fault = f`
       (so `s.stage == .Secure`, `s.pin_set == true`, `s.dials == 1`,
       `s.connects == 1`, `now < end`, and only `s.fault == .None` fails).
     - Assert `!write_allowed(s, 5, 10)`.
     - Call `s2, ok := session_write(s, 5, 10)` and assert `!ok`,
       `s2.stage == .Terminal`, `s2.fault == f` (first fault preserved),
       `s2.writes == 0`, and `!s2.possible_write`.
   - This directly tests the defense-in-depth `s.fault == .None` conjunct in
     `session.odin:123` and fails immediately under the original 1-line mutant
     in both `-o:none` and `-o:speed`.

3. **Smallest representative non-collateral replay mutant (`tests/provider_transport/replay.py` and `tests/provider_transport/replay.md`)**:
   - Retain the mutant name `"write-guard-skips-fault"` and its witness
     `["partial_then_revokeTest"]`.
   - **Edit 1 (`SESSION`, `odin/providertransport/session.odin:123`)**: retain the
     original removal of `s.fault == .None` together with its `FaultFinal`-equivalent
     partner `s.stage == .Secure`, leaving `s.pin_set && s.dials == 1 && s.connects == 1 && now < end`
     intact:
     - Old: `"return s.stage == .Secure && s.fault == .None && s.pin_set"`
     - New: `"return s.pin_set"`
   - **Edit 2 (`ADAPTER`, `odin/providertransport/trace_adapter.odin:616-621`,
     unique anchor in `trace_write`)**: after `check(st)` latches a fault on a
     write, query `write_guard(st)` and only proceed if `write_guard(st)` itself
     wrongly returns `.Ok`:
     - Old:
       ```odin
           op := check(st)
           if op == .Ok {
               out.end = effective_end(st) - t.delta
               out.guarded = true
               op = write_guard(st)
           }
       ```
     - New:
       ```odin
           op := check(st)
           if op == .Ok {
               out.end = effective_end(st) - t.delta
               out.guarded = true
               op = write_guard(st)
           } else if st.sess.fault != .None && write_guard(st) == .Ok {
               out.end = effective_end(st) - t.delta
               out.guarded = true
               op = .Ok
           }
       ```
   - **Proof of non-collateral detection**:
     - *Control (Edit 2 alone, unmutated `session.odin`)*: at `send(7, 7, 7)` in
       `partial_then_revokeTest`, `check(st)` latches `.Terminal` / `.Revoked`
       and returns `op = .Revoked`. `write_guard(st)` calls `session_write`,
       which denies and preserves the first fault `.Revoked`, returning
       `.Failed != .Ok`. The `else if` body is not entered, `op` remains
       `.Revoked`, `writes` remains `1`, `bytes` remains `3`, and
       `partial_then_revokeTest` passes with zero divergence.
     - *Full mutant (Edit 1 + Edit 2)*: `write_guard(st)` calls mutated
       `write_allowed`, which returns `true`; `session_write` increments
       `writes` to `2` and returns `ok = true`; `trace_write` delivers `7` bytes
       with `res = "Ok"`, `writes = 2`, `bytes = 10`, triggering both a genuine
       semantic step mismatch (`res`, `writes`, `bytes`) and the
       model-independent invariant breach `"write counted after the first fault"`
       in both `-o:none` and `-o:speed`.
   - Update `tests/provider_transport/replay.md` (`Mutants` table and `Repair tasks`
     R4 and R5) to document the trace clock seam and the proof/test-backed
     redundant-defense resolution for `write-guard-skips-fault`.

## 8. Verification and manifest governance

- During this workflow's verification step:
  - exact scope and non-regression checks,
  - pinned `adapter-manifest.json` receipt equality against the initial
    reviewed receipt (never regenerated here),
  - `mise run --jobs 1 noko:raven`,
  - `python -B tests/provider_transport/gate/evidence_test.py`,
  - Lean proofs (`Session.lean`, including `write_fault_clause_redundant_on_reachable`
    with standard axioms only), Quint model (`Session.qnt` unchanged), and full
    default native replay via `tests/provider_transport/gate/run.py` (`proofs`
    and `replay`: 44 witnesses, seeds `12345` and `5162887`, 120 traces, 40
    steps, `284` total traces, `none` and `speed` modes, `0` unexplained in both
    baseline and restored baselines, and **all 10/10 mutants detected** in both
    modes including `expiry-after-equality` and `write-guard-skips-fault`),
  - `odin test odin/providertransport` in both `-o:none` and `-o:speed` with
    `-vet` and bad-memory detection (covering `clock_check_equality_expires_at_exact_nanosecond`
    and `write_allowed_denies_faulted_secure_session` alongside all existing tests),
  - `tests/provider_transport/loopback_tls/selfcheck.py` (22/22).
- This workflow does **not** edit `adapter-manifest.json` and does **not** claim
  the 48-cell real loopback `check.py` matrix has passed.
- After independent Neon approval, a separate coordinator workflow explicitly
  reviews all changed inputs, refreshes only those fingerprints in
  `adapter-manifest.json`, and runs the full 48-cell `-o:none` and `-o:speed`
  `check.py` matrix plus all regressions.
