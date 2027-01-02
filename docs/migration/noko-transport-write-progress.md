# Noko Darwin TLS write progress and flush accounting

Design specification for the minimum production I/O compatibility fix in
`odin/providertransport/tls_darwin.odin` and its controlled-outcome offline
regression tests in `odin/providertransport/deadline_test.odin`.

## 1. Problem statement and source-verified root cause

After send-buffer pinning and terminal latching (`docs/migration/noko-loopback-backpressure-and-deadlines.md`),
46 of 48 real dual-mode loopback cells pass, while `blocked_upload` fails in
both `-o:none` and `-o:speed` with:

- `PRE.writes = 2`,
- peer received only the 129-byte HTTP request head (`peer.body_bytes_in == 0`),
- `PRE.fault = Timeout`, `PRE.stage = Terminal`,
- `R.phase = Head` instead of the expected `R.phase = Send`.

Root cause in the current source:

1. **`odin/providertransport/tls_darwin.odin:331-342` (`native_write`)**:
   ```odin
   rc := SSLWrite(t.ctx, raw_data(buf), uint(len(buf)), &processed)
   if processed > 0 { return int(processed), .Ok }
   if rc != ERR_WOULD_BLOCK { return 0, .Failed }
   ```
   - `native_write` hands the entire unbounded `uint(len(buf))` slice to
     `SSLWrite` in a single call.
   - Whenever `processed > 0`, `native_write` returns `(int(processed), .Ok)`
     immediately, ignoring `rc == ERR_WOULD_BLOCK` (`-9803`) and any fatal
     `rc != 0`.
2. **Caller contract (`vendor/odin-http-client/odin/http/exchange.odin:67-83,206-209,233,243`)**:
   - `write_all` loops over `rest := buf`, calling `wait_budget(c, deadline)`
     and `c.write(c.user, rest)`, advancing `rest = rest[n:]` on `.Ok` when
     `0 < n <= len(rest)`.
   - For `[]u8` request bodies (`exchange.odin:208-209`), `exchange` passes the
     full body slice (4,000,000 bytes in `blocked_upload`, or up to
     `DEFAULT_MEMORY_CAP = 16 MiB` in `types.odin:16`) to `write_all`.
   - As soon as `write_all` completes, `exchange` advances to `phase := Phase.Head`
     (`exchange.odin:233`) and enters `conn.read` (`exchange.odin:243`).
3. **Darwin Secure Transport behavior (`SecureTransport.h:1658-1674`)**:
   - `SecureTransport.h` declares:
     `OSStatus SSLWrite(SSLContextRef context, const void * __nullable data, size_t dataLength, size_t *processed)`
     and documents that `errSSLWouldBlock` and a partially completed transfer
     (or zero bytes transferred) are not mutually exclusive.
   - Under TCP backpressure (`SO_SNDBUF = 16 KiB`, peer `LISTEN_RCVBUF = 8 KiB`),
     `SSLWrite(t.ctx, raw_data(buf), 4_000_000, &processed)` encrypts and queues
     all 4,000,000 bytes into `SSLContext`'s internal write buffer, sets
     `processed = 4_000_000`, and returns `ERR_WOULD_BLOCK` when `tls_io_write`
     hits `EAGAIN`.
   - Because `native_write` returned `(4_000_000, .Ok)` on `processed > 0`,
     `write_all` exited after `PRE.writes = 2` (129-byte head + 4,000,000-byte
     body), `exchange` moved to `Phase.Head`, and `conn.read` timed out waiting
     for a response while the encrypted body remained unflushed in `SSLContext`.

## 2. Scope and preserved invariants

Exact allowed files for this task:

- `docs/migration/noko-transport-write-progress.md`
- `odin/providertransport/tls_darwin.odin`
- `odin/providertransport/deadline_test.odin`

Untouched files and preserved contracts:

- `odin/providertransport/dialer.odin`, `session.odin`, `fd_darwin.odin`,
  `trace_adapter.odin`, `vendor/odin-http-client/**`,
  `tests/provider_transport/loopback_tls/cases.json`, `check.py`, `fixture.py`,
  `selfcheck.py`, `adapter-manifest.json`, and all Lean/Quint models and replay
  mutants remain untouched.
- All previously approved fixes (`noko-loopback-backpressure-and-deadlines.md`,
  including `conn_now`/`conn_fired` latching, post-`SSLRead` stop check,
  session-origin deadline clamping, and replay fixes) remain intact.
- No public API changes, no new fields in `State`, `Native`, or `Tls`, no
  test hooks in production structs, no synthetic status overrides, and no
  case-specific or service-specific tuning.

## 3. Production design (`odin/providertransport/tls_darwin.odin`)

### 3.1 Bounded write chunking justified by the TLS record contract

Define a package-private constant in `odin/providertransport/tls_darwin.odin`:

```odin
@(private)
TLS_WRITE_CHUNK :: 16 * 1024
```

Justification from the transport/API contract:

- RFC 5246 §6.2.1 (TLS 1.2) and RFC 8446 §5.1 (TLS 1.3) specify the maximum TLS
  plaintext fragment length as `2^14 = 16,384` bytes (`16 * 1024`), matching
  Secure Transport's single-record plaintext ceiling.
- Bounding each `native_write` call to `want := uint(min(len(buf), TLS_WRITE_CHUNK))`
  ensures that at most one TLS application-data record is encrypted and queued
  inside `SSLContext` per call, eliminating unbounded multi-megabyte userspace
  ciphertext buffering.
- `exchange.odin:67-83` (`write_all`) already consumes partial progress
  (`rest = rest[n:]`) and enforces `wait_budget(c, deadline)` before every
  subsequent `conn.write`, so bounded partial progress integrates directly with
  the pinned HTTP client without altering `exchange.odin`.

### 3.2 `SSLWrite` flush contract and `tls_write_loop`

Important contract note: `SecureTransport.h`'s `__nullable` annotation on `data`
permits passing `nil` when `dataLength == 0`, but nullability alone does **not**
prove flush semantics. The flush behavior comes from Apple's Secure Transport
`SSLWrite` state machine: every `SSLWrite` call first drains any pending
ciphertext in `SSLContext`'s internal write queue through `tls_io_write`; when
`dataLength == 0`, `SSLWrite(t.ctx, nil, 0, &processed)` performs no new
plaintext encryption, returns `ERR_WOULD_BLOCK` (`-9803`) with `processed == 0`
while ciphertext remains queued, and returns `0` (`errSecSuccess`) with
`processed == 0` once the queued ciphertext has been handed to `tls_io_write`.
Because this runtime contract is not spelled out in the `SecureTransport.h`
docblock, the design both fails closed on any API deviation (unexpected non-zero
`rc` or non-zero `processed` during flush) and requires live Darwin
`Security.framework` validation of both normal writes and stalled delivery in
the follow-on 48-cell acceptance workflow (Section 5).

Factor the write loop into a package-private helper called by `native_write`
with `SSLWrite`:

```odin
@(private)
Tls_Write_Fn :: #type proc "c" (ctx: rawptr, data: rawptr, len: uint, processed: ^uint) -> i32

@(private)
tls_write_loop :: proc(st: ^State, buf: []u8, write_fn: Tls_Write_Fn) -> (n: int, op: Op) {
	if len(buf) == 0 || write_fn == nil { return 0, .Failed }
	t := &st.native.tls
	want := uint(min(len(buf), TLS_WRITE_CHUNK))
	accepted: uint = 0
	for {
		if op = check(st); op != .Ok { return 0, op }
		if op = write_guard(st); op != .Ok { return 0, op }
		processed: uint
		t.want_out = true
		rc: i32
		if accepted == 0 {
			rc = write_fn(t.ctx, raw_data(buf), want, &processed)
			if processed > want { return 0, .Failed }
			if processed > 0 { accepted = processed }
		} else {
			rc = write_fn(t.ctx, nil, 0, &processed)
			if processed != 0 { return 0, .Failed }
		}
		if rc == 0 {
			if accepted == 0 { return 0, .Failed }
			return int(accepted), .Ok
		}
		if rc != ERR_WOULD_BLOCK {
			if op = check(st); op != .Ok { return 0, op }
			return 0, .Failed
		}
		if op = tls_wait(st); op != .Ok { return 0, op }
	}
}

// Sends application bytes. Every attempt, including a retry after a wait,
// passes the session write guard first.
@(private)
native_write :: proc(st: ^State, buf: []u8) -> (n: int, op: Op) {
	return tls_write_loop(st, buf, SSLWrite)
}
```

### 3.3 Invariants satisfied by `tls_write_loop`

1. **No duplicated plaintext**:
   - Once `accepted > 0` (whether `accepted == want` or `0 < accepted < want`),
     subsequent iterations never pass `raw_data(buf)` or a non-zero length to
     `SSLWrite`. Only `write_fn(t.ctx, nil, 0, &processed)` is called to flush
     already-encrypted ciphertext.
   - When `accepted == 0` and `rc == ERR_WOULD_BLOCK`, no plaintext was accepted
     into `SSLContext`, so retrying `(raw_data(buf), want)` after `tls_wait(st)`
     cannot duplicate bytes.
2. **Preserved partial application progress**:
   - If `SSLWrite` accepts `0 < accepted < want` bytes and flushes to `rc == 0`,
     `tls_write_loop` returns `(int(accepted), .Ok)` without dropping or
     suppressing already-sent bytes. `write_all` advances `rest = rest[accepted:]`
     and immediately runs `wait_budget(c, deadline)` before the next write or
     before entering `Phase.Head`.
3. **Clock, cancellation, revocation, and ownership checks in every iteration**:
   - Every iteration — initial attempt, zero-progress retry, and every flush
     retry — executes `check(st)` and `write_guard(st)` before invoking
     `write_fn`.
   - `t.want_out = true` is set before `write_fn` so `tls_wait(st)` defaults to
     `POLLOUT` while still honoring `t.want_out = false` if `tls_io_read` blocks
     during a read callback.
   - `tls_wait(st)` (`fd_wait`) polls in `<= 20 ms` slices (`slice_ms(st)`) and
     re-runs `check(st)` before and after every `c_poll`.
4. **Fail-closed error and terminal-state handling**:
   - `len(buf) == 0`, `write_fn == nil`, `processed > want` (initial call),
     `processed != 0` (flush call), and `rc == 0 && accepted == 0` all fail
     closed as `(0, .Failed)`.
   - On any fatal `rc` (`rc != 0 && rc != ERR_WOULD_BLOCK`), `check(st)` runs
     first so an active stop/expiry wins over a concurrent I/O error; otherwise
     `(0, .Failed)` is returned and `conn_write` (`dialer.odin:496-499`) latches
     `.Policy` with `facts.io_failed = true`.
   - If a stop, timeout, or `.Failed` terminates `tls_write_loop` mid-flush
     (`accepted > 0`), `st.sess` is latched `.Terminal` with `fault != .None`,
     `writes >= 1`, and `possible_write == true`. `conn_enter`
     (`dialer.odin:470`) permanently rejects all further `conn_read`/`conn_write`
     calls, and `perform_with` defers `conn_close` -> `tls_teardown` (one
     nonblocking `SSLClose` attempt, `disarmed = true`, `CFRelease`, `c_close`),
     so a half-flushed `SSLContext` can never be reused.
5. **Compatibility with normal writes and stalled delivery**:
   - Small requests (`<= TLS_WRITE_CHUNK`, e.g. 129-byte head + 22-byte body):
     each call completes in one `SSLWrite` (`rc == 0`, `PRE.writes = 2`).
   - Stalled delivery (`blocked_upload`): once the kernel send buffer fills,
     `tls_write_loop` blocks inside `tls_wait` + `(nil, 0)` flush retries until
     `req_deadline` expires, returning `(0, .Timeout)` to `write_all` while
     still in `Phase.Send` (`R.err = Timeout`, `R.phase = Send`,
     `R.committed = 0`, `PRE.stage = Terminal`, `PRE.fault = Timeout`,
     `PRE.io_failed = false`, `PRE.writes > 0`, `PRE.possible_write = true`,
     `peer.body_bytes_in < len(body)`).

## 4. Controlled-outcome offline regression tests (`odin/providertransport/deadline_test.odin`)

Preserve all existing `@(test)` procedures unchanged and add deterministic
offline `@(test)` coverage of `tls_write_loop` using a local nonblocking
`posix.pipe` (no network, no certificates, no external binaries; `fds[1]` placed
in `st.native.fd` and closed by `release(&h)`, `fds[0]` closed by `defer`) and
a `proc "c"` test `Tls_Write_Fn` receiving a local script pointer via
`st.native.tls.ctx`:

1. **Bounded chunk size and normal write**:
   - Call `tls_write_loop` with `len(buf) > TLS_WRITE_CHUNK` (e.g.,
     `TLS_WRITE_CHUNK + 512`).
   - Assert `write_fn` receives `len == TLS_WRITE_CHUNK` and `data == raw_data(buf)`,
     returns `(TLS_WRITE_CHUNK, .Ok)`, `st.sess.writes == 1`,
     `st.sess.possible_write == true`, and session remains `.Secure`/`.None`.
2. **Accepted write + `ERR_WOULD_BLOCK` flush via `(nil, 0)` without plaintext duplication**:
   - Cover both full-chunk acceptance (`processed == want`) and partial-chunk
     acceptance (`0 < processed < want`):
     - Step 1: `rc = ERR_WOULD_BLOCK`, `processed = accepted`.
     - Step 2: `rc = ERR_WOULD_BLOCK`, `processed = 0`.
     - Step 3: `rc = 0`, `processed = 0`.
   - Assert steps 2 and 3 receive `data == nil` and `len == 0`, the plaintext
     pointer is supplied only on step 1, `tls_write_loop` returns exact
     `(int(accepted), .Ok)`, `st.sess.writes == 3`, and `Probes.cancelled` /
     `Probes.revoked` are exercised on every iteration (including `fd_wait`).
3. **Zero-progress `ERR_WOULD_BLOCK` retry**:
   - Step 1: `rc = ERR_WOULD_BLOCK`, `processed = 0`.
   - Step 2: `rc = 0`, `processed = want`.
   - Assert step 2 retries the exact same `(raw_data(buf), want)` and returns
     `(int(want), .Ok)` with `st.sess.writes == 2`.
4. **Stop and deadline expiry during flush (and blocked `tls_wait`)**:
   - Exercise cancellation, revocation, and deadline expiry (`phase_end` /
     `op_end` / `turn_end`) after `accepted > 0` with `ERR_WOULD_BLOCK`:
     - Both when the stop fires on the flush iteration's `check(st)` /
       `write_guard(st)` and when `fd_wait` is genuinely blocked on a filled
       nonblocking pipe (`POLLOUT` not ready until expiry).
   - Assert return is `(0, op)` with exact latched terminal fault (`.Cancelled`,
     `.Revoked`, `.Timeout`), exact `st.facts.fired`, `st.facts.io_failed == false`,
     `st.sess.writes >= 1`, `st.sess.possible_write == true`, and subsequent
     `conn_write` / `conn_read` rejected by `conn_enter`.
5. **Fail-closed API contract violations**:
   - Fatal `rc` (`ERR_CLOSED_ABORT`) without a stop returns `(0, .Failed)`;
     with an active stop returns the exact stop `Op` (not `.Failed`).
   - `rc == 0 && accepted == 0`, `processed > want` on initial call,
     `processed != 0` on flush call, `len(buf) == 0`, and `write_fn == nil` all
     return `(0, .Failed)`.

## 5. Verification and manifest governance

- Verification owned by this workflow:
  - exact scope and provenance validation,
  - pinned `tests/provider_transport/loopback_tls/adapter-manifest.json`
    receipt equality (never edited or regenerated here),
  - `mise run --jobs 1 noko:raven`,
  - `odin test odin/providertransport` in both `-o:none` and `-o:speed` with
    `-vet` and `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`,
  - `tests/provider_transport/loopback_tls/selfcheck.py` (original 23-case
    fixture including cancellation order).
- Separate follow-on workflows own reviewed source sign-off, manifest update,
  and the real 48-cell dual-mode `check.py` run validating live Darwin
  `Security.framework` normal writes and `blocked_upload` stalled delivery.
