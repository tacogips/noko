# Noko loopback cancellation mark and byte-accounting order

Design specification for the loopback TLS test fixture synchronization and
exact post-mark byte-accounting fix.

## Problem statement

During loopback TLS fixture self-checks (`22` cases), `case_cancellation`
intermittently failed at `tests/provider_transport/loopback_tls/selfcheck.py:428`
(`fixture sent nothing after the mark`), reporting pre-mark chunk-0 bytes as
post-mark `bytes_out_after("cancel")`.

Independent inspection identified three concrete defects:

1. **P1 (`concurrency/send-mark-race`) — `tests/provider_transport/loopback_tls/fixture.py:915`**
   In `Fixture._send` (`fixture.py:904-924`), `count = tls.send(view[sent:])`
   pushes chunk bytes into the loopback socket (releasing the GIL) before
   `rec.add_out(count)` runs at line 923 and timestamps the write via
   `time.monotonic_ns()`. In `selfcheck.py:hold_case` (`selfcheck.py:412-414`,
   used by `case_cancellation`, `case_cancellation_detector`, and
   `case_revocation`), the client thread can receive chunk 0 from
   `read_chunked(..., stop_after=1)` and call `fx.mark(label)`
   (`fixture.py:461-468`) before the fixture worker executes
   `rec.add_out(count)`. Because `mark()` does not synchronize with `_send()`,
   the pre-mark write is recorded after `self._marks[label]`, so
   `fx.bytes_out_after(label)` returns `len(encode_chunk(chunks[0]))` instead
   of `0`.

2. **P1 (`observation/exact-byte-ordering`) — `tests/provider_transport/loopback_tls/fixture.py:256`**
   `_Rec.after` (`fixture.py:256-265`) classifies pre-mark vs post-mark bytes
   solely by comparing `time.monotonic_ns()` timestamps captured outside
   `rec.lock` (`add_in` at line 221, `add_out` at line 235) against
   `self._marks[label]` (`fixture.py:468`), and truncates the event log at
   `EVENT_CAP` (`fixture.py:241-247`). Even after serializing `_send` and
   `mark()`, two serialized events on macOS (e.g. ~41.67 ns monotonic clock
   granularity) can share the same `time.monotonic_ns()` value:
   - `stamp <= when_ns` misclassifies a same-tick post-mark read or write as
     pre-mark (failing open).
   - `stamp < when_ns` misclassifies a same-tick pre-mark write as post-mark
     (false failure).
   `EVENT_CAP` replacement also distorts post-mark accounting on long streams.

3. **P2 (`tests/deterministic-regression`) — `tests/provider_transport/loopback_tls/selfcheck.py:406`**
   `hold_case` (`selfcheck.py:406-432`) only exposes the `_send`/`mark` race
   under incidental thread scheduling and lacks a positive witness verifying
   that `fx.bytes_out_after(label)` reports exact post-mark bytes when the
   fixture writes after `mark()`.

## Scope and invariants

Allowed files (exact set):

- `docs/migration/noko-loopback-cancellation-order.md` (this design)
- `tests/provider_transport/loopback_tls/fixture.py`
- `tests/provider_transport/loopback_tls/selfcheck.py`

Immutable contracts (out of scope for edits):

- `tests/provider_transport/loopback_tls/adapter-manifest.json`,
  `tests/provider_transport/loopback_tls/cases.json`, and all golden/reviewed
  inputs remain byte-for-byte untouched.
- All `22` existing cases in `selfcheck.py` remain intact with their exact
  names, byte checks, timing checks, closure checks, detector controls, and
  fail-closed checks.
- Observation JSON schema (`obs["marks"]` mapping `label -> int` nanoseconds,
  connection record fields in `rec.d`, error reporting) remains unchanged.
- Per-peer connection isolation, `MARK_LABEL` validation, duplicate-mark
  rejection (`FixtureError("duplicate_mark")`), unknown-mark/connection
  fail-closed errors (`ObservationError("unknown_mark_or_connection")`), and
  synthetic local loopback (`127.0.0.1`) confinement remain unchanged.
- No retries, no `time.sleep` ordering assumptions, no assertion weakening or
  masking, no external services, no hardcoded local paths, and no Git writes.

## 1. Per-connection send/mark synchronization (`fixture.py`)

### `_Rec` lock addition

Add a per-connection send serialization lock in `_Rec.__init__`
(`fixture.py:163`):

```python
self.send_lock = threading.Lock()
```

### `Fixture._send` and `_record_out`

Add a thin 1-line helper on `Fixture` so deterministic regression tests can
hook the exact point between `tls.send` returning and `rec.add_out(count)`
completing without duplicating `_send`:

```python
def _record_out(self, rec, count):
    rec.add_out(count)
```

In `Fixture._send(self, tls, rec, data)` (`fixture.py:904-924`), hold
`rec.send_lock` around each `tls.send(view[sent:])` and `self._record_out(rec, count)`
pair:

```python
def _send(self, tls, rec, data):
    view = memoryview(data)
    sent = 0
    deadline = self._until(SEND_LIMIT_S)
    while sent < len(view):
        if self._halted():
            raise _Halt()
        if time.monotonic() >= deadline:
            rec.set(write_error="Timeout")
            return False
        with rec.send_lock:
            try:
                count = tls.send(view[sent:])
            except (ssl.SSLWantReadError, ssl.SSLWantWriteError, socket.timeout, TimeoutError):
                continue
            except (ssl.SSLError, OSError) as exc:
                rec.set(write_error=type(exc).__name__)
                self._note_peer(rec, "reset")
                return False
            sent += count
            self._record_out(rec, count)
    return True
```

Why this is bounded and safe:

- `_handshake` (`fixture.py:699`) sets `tls.settimeout(POLL_S)` (`0.02s`), so
  `tls.send(view[sent:])` cannot block indefinitely while holding
  `rec.send_lock`.
- On any exception (including `SSLWantReadError`, `SSLWantWriteError`,
  `TimeoutError`, `OSError`, or an injected fault in `case_internal_fault`),
  the `with rec.send_lock:` block exits cleanly and releases `rec.send_lock`.
- `self._halted()` and `deadline` checks stay outside `rec.send_lock` so
  teardown and timeout detection never contend on the send lock.

## 2. Exact byte-counter mark baselines (`fixture.py`)

### State in `Fixture.__init__`

Initialize `self._mark_baselines = {}` alongside `self._marks = {}`
(`fixture.py:381`).

### Per-connection snapshot helper and `Fixture.mark`

Add a small helper on `Fixture` to snapshot one connection's exact counters
under the required lock order:

```python
def _snapshot_rec(self, rec):
    with rec.send_lock:
        with rec.lock:
            return (rec.d["app_bytes_in"], rec.d["bytes_out"])
```

Update `Fixture.mark(self, label)` (`fixture.py:461-468`):

```python
def mark(self, label):
    """Timestamp an external event (cancel, revoke) for after-mark queries."""
    if not isinstance(label, str) or not MARK_LABEL.match(label):
        raise FixtureError("bad_mark_label")
    with self._lock:
        if label in self._marks:
            raise FixtureError("duplicate_mark")
        recs = list(self._recs)
    baselines = {rec.d["index"]: self._snapshot_rec(rec) for rec in recs}
    when_ns = time.monotonic_ns()
    with self._lock:
        if label in self._marks:
            raise FixtureError("duplicate_mark")
        self._marks[label] = when_ns
        self._mark_baselines[label] = baselines
```

Properties:

- Any `tls.send` whose bytes already reached the client was executing inside
  `with rec.send_lock:` on that connection, so `_snapshot_rec(rec)` cannot
  read `rec.d["bytes_out"]` until that `tls.send` + `rec.add_out(count)` pair
  has completed and released `rec.send_lock`.
- Reading `(rec.d["app_bytes_in"], rec.d["bytes_out"])` while holding
  `rec.send_lock` and `rec.lock` produces an exact byte-counter baseline
  independent of monotonic clock tick granularity.
- `self._marks[label] = when_ns` is preserved in `obs["marks"]` for full
  observation JSON compatibility.
- Re-checking `label in self._marks` under `self._lock` prevents a race
  between two concurrent calls to `mark()` with the same label.
- Any connection accepted after `recs = list(self._recs)` is absent from
  `baselines`, so its baseline defaults to `(0, 0)` (all its bytes count as
  post-mark, preserving fail-closed accounting).
- Each connection is snapshotted independently by `rec.d["index"]`, preserving
  per-peer isolation.

### Exact post-mark queries (`Fixture._after`)

Update `app_bytes_in_after`, `bytes_out_after`, and `_after`
(`fixture.py:564-580`):

```python
def app_bytes_in_after(self, label, index=1):
    """Application bytes the peer received after `mark(label)` on a connection."""
    return self._after(label, index, 0, "app_bytes_in")

def bytes_out_after(self, label, index=1):
    """Application bytes this fixture sent after `mark(label)` on a connection."""
    return self._after(label, index, 1, "bytes_out")

def _after(self, label, index, pos, total_key):
    with self._lock:
        baselines = self._mark_baselines.get(label)
    rec = self._rec(index)
    if baselines is None or rec is None:
        raise ObservationError("unknown_mark_or_connection")
    baseline = baselines.get(index, (0, 0))[pos]
    with rec.lock:
        return rec.d[total_key] - baseline
```

### Dead-code cleanup in `_Rec`

Remove the unused timestamp-comparison event log (`read_events`,
`write_events`, `_event`, and `_Rec.after`) and the unused `EVENT_CAP`
constant from `fixture.py` (verified no other file in `tests/provider_transport/`
references them). Keep `first_app_ns` in `_Rec.add_in` and `bytes_out` in
`_Rec.add_out` unchanged.

## 3. Lock ordering and deadlock-freedom analysis

All locks in `fixture.py` and their strict acquisition discipline:

| Lock | Scope | Locks that may be acquired while holding it |
| --- | --- | --- |
| `Fixture._lock` | Fixture metadata (`_recs`, `_conns`, `_threads`, `_marks`, `_mark_baselines`, `_errors`, `_accepted`) | **None** (never held across I/O, callbacks, or any other lock) |
| `_Rec.send_lock` | One connection's `tls.send` + `add_out` accounting pair | `_Rec.lock` of the **same** `_Rec` only |
| `_Rec.lock` | One connection's `rec.d` dictionary | **None** (leaf lock) |
| `_Conn.lock` | One connection's socket handle / close state | **None** (leaf lock; released before `sock.close()` / `sock.shutdown()`) |

Deadlock-freedom proof:

1. `Fixture._lock` and `_Conn.lock` are never nested with any other lock.
2. The only nested lock acquisition in the module is
   `rec.send_lock -> rec.lock` on a single `_Rec` instance (in `Fixture._send`
   and `Fixture._snapshot_rec`).
3. Neither `Fixture._send` nor `Fixture._snapshot_rec` ever holds two
   different `_Rec` locks simultaneously or acquires `Fixture._lock` while
   holding `rec.send_lock` or `rec.lock`.
4. The lock acquisition graph is a strict DAG of depth 2 (`rec.send_lock ->
   rec.lock`), so circular wait is impossible.
5. Every blocking call inside `rec.send_lock` (`tls.send`) is bounded by
   `POLL_S = 0.02s`, so `mark()` and `stop()` always make forward progress.

## 4. Deterministic regression control (`selfcheck.py`)

Keep all `22` existing cases in `CASES` (`selfcheck.py:613-636`) unchanged and
append one named regression case, `case_cancellation_mark_order` (total `23`
cases), using `Fixture` subclasses (matching the pattern of
`case_internal_fault`) with **no sleeps and no retries**:

### Sub-check 1: Pre-mark send completion ordering (deterministic race gate)

Subclass `GatedSendFixture(Fixture)` for scenario `"cancellation"` (`_b_hold`):

- Override `_record_out(self, rec, count)`:
  When recording the final byte of chunk 0 (`not self._gated` and
  `rec.copy()["bytes_out"] + count == len(OK_HEAD) + len(encode_chunk(self.chunks[0]))`),
  set `self._gated = True`, signal `self.at_gate.set()`, and wait on
  `self.release_gate.wait(WAIT_S)` before calling `super()._record_out(rec, count)`.
  Because `_record_out` runs inside `with rec.send_lock:`, the worker holds
  `rec.send_lock` across the gate after `tls.send` has already delivered chunk 0
  to the client.
- Override `_snapshot_rec(self, rec)`:
  Signal `self.mark_syncing.set()` before calling `super()._snapshot_rec(rec)`.

Client/test sequence (wrapped in `try ... finally: fx.release_gate.set()` so
failure can never leave the worker blocked):

1. Connect, `send_request(tls, fx)`, `head, rest = read_head(tls)`,
   `first = read_chunked(tls, rest, stop_after=1)`, verify `len(first) == 1`.
2. Wait `check(fx.at_gate.wait(WAIT_S), ...)`.
3. Start a helper thread that calls `fx.mark("cancel")` and records any
   exception plus sets `mark_done`.
4. Wait `check(fx.mark_syncing.wait(WAIT_S), ...)` so the helper thread is
   deterministically inside `mark("cancel")` attempting to acquire
   `rec.send_lock`.
5. Assert `check(not mark_done.is_set(), "mark waits for in-flight send accounting")`.
   This holds deterministically because `rec.send_lock` cannot be released
   until `fx.release_gate.set()` runs.
6. Call `fx.release_gate.set()`, join the helper thread with timeout `WAIT_S`,
   and verify `not marker.is_alive()`, `mark_done.is_set()`, and no exception.
7. Close `tls`, wait `fx.wait_connection(1, WAIT_S)`, call `fx.finish()`, and
   assert:
   - `fx.app_bytes_in_after("cancel") == 0`
   - `fx.bytes_out_after("cancel") == 0`
   - `conn["chunks_sent"] == 1 and not conn["terminal_sent"]`
   - `fx.evaluate() == []`

On the unfixed code (without `rec.send_lock`), `mark("cancel")` completes
before `rec.add_out(count)` and `fx.bytes_out_after("cancel")` deterministically
fails with `len(encode_chunk(chunks[0]))`. On the fixed code, it passes
deterministically on every run.

### Sub-check 2: Post-mark send positive witness

Subclass `PostMarkSendFixture(Fixture)` for scenario `"cancellation"`
(`_b_hold`):

- Define `extra = encode_chunk(b"post-mark-witness\n")`.
- Override `_b_hold(self, conn, tls, rec)`:
  1. Send `OK_HEAD` and `encode_chunk(self.chunks[0])`, bump `chunks_sent`.
  2. Wait on `self.after_mark.wait(WAIT_S)` (exiting early if `self._halted()`).
  3. Send `self.extra` via `self._send(tls, rec, self.extra)` and signal
     `self.extra_sent.set()`.
  4. Drain `self._drain(tls, rec, self.timing.hold_s)` and finish truncated on
     expiry, matching base `_b_hold`.

Client/test sequence (wrapped in `try ... finally: fx.after_mark.set()`):

1. Connect, `send_request(tls, fx)`, `head, rest = read_head(tls)`,
   `first = read_chunked(tls, rest, stop_after=1)`, verify `len(first) == 1`.
2. Call `fx.mark("cancel")` (completes synchronously).
3. Signal `fx.after_mark.set()`.
4. Read the post-mark chunk via `more = read_chunked(tls, b"", stop_after=1)`,
   verify `len(more) == 1 and more[0][1] == b"post-mark-witness\n"`, and wait
   `check(fx.extra_sent.wait(WAIT_S), ...)`.
5. Close `tls`, wait `fx.wait_connection(1, WAIT_S)`, call `fx.finish()`, and
   assert:
   - `fx.app_bytes_in_after("cancel") == 0`
   - `fx.bytes_out_after("cancel") == len(fx.extra)`
   - `fx.evaluate() == []`

This proves `bytes_out_after("cancel")` is not weakened and reports exact
post-mark byte counts even when the post-mark write occurs on the same
monotonic clock tick as `mark("cancel")`.

## 5. Verification plan

After independent design approval and implementation:

1. Verify scoped diff integrity (only the 3 allowed files modified, no merge
   markers, valid Python syntax, immutable `adapter-manifest.json` matching the
   signed-off receipt).
2. Run the full loopback fixture selfcheck twice consecutively in isolated
   `.raven/loopback-fixture.XXXXXXXX` temporary directories via the pinned
   `mise` toolchain:
   `mise exec -- python -B tests/provider_transport/loopback_tls/selfcheck.py`
   and confirm `all 23 cases passed` with exit status `0` on both runs.
3. Reviewed-input regeneration and the full dual-mode adapter matrix remain in
   a separate workflow.
