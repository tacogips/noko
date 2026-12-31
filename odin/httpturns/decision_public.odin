package httpturns

import "core:mem"
import "core:sync"
import "core:time"
import policy "../agentpolicy"
import httpturn "../../vendor/miko/httpturn"
import http "../../vendor/odin-http-client/odin/http"

// The wrapper borrows its context through the synchronous exchange. A
// successful dial transfers its connection to the wrapper, which closes it.
Decision_Connection_Wrapper :: struct {
 ctx: rawptr,
 wrap: proc(ctx: rawptr, conn: http.Conn) -> http.Conn,
}

Public_Decision_Perform :: #type proc(destination: policy.Decision_Destination, ctl: Public_Control,
 req: http.Request, connection: Decision_Connection_Wrapper, a: mem.Allocator) -> (http.Response, http.Failure, Public_End)

@(private)
g_public_decision: struct {
 state: u32, // atomic: unset, installing, ready
 perform: Public_Decision_Perform,
}

install_public_decision :: proc "contextless" (perform: Public_Decision_Perform) -> bool {
 if perform == nil { return false }
 if _, won := sync.atomic_compare_exchange_strong(&g_public_decision.state, 0, 1); !won { return false }
 g_public_decision.perform = perform
 sync.atomic_store(&g_public_decision.state, 2)
 return true
}

public_decision_installed :: proc "contextless" () -> bool {
 return sync.atomic_load(&g_public_decision.state) == 2
}

Decision_Credential_Status :: enum u8 { Invalid, Ok, Denied, Io, Cleanup }

// ctx is the reader identity sealed by the issuer. read is called at most
// once, with a cap-plus-one buffer. Ok attests EOF and a successful close.
// On early exchange failure the caller still owns any unopened descriptors.
Decision_Credential_Reader :: struct {
 ctx: rawptr,
 read: proc(ctx: rawptr, buffer: []u8, ctl: Public_Control) -> (int, Decision_Credential_Status),
}

@(private)
decision_public_control :: proc(ex: ^Exchange) -> Public_Control {
 return {
  ctx = ex, cancelled = public_cancelled, revoked = public_revoked,
  now_ms = decision_public_now, deadline_ms = ex.control.deadline_ms,
 }
}

@(private)
decision_public_now :: proc(ctx: rawptr) -> u64 {
 ex := (^Exchange)(ctx)
 now := now_ms(ex)
 if latch_transport_stop(ex, decision_transport_stop(ex.typed, now)) && ex.stop == .Expired {
  return ex.control.deadline_ms
 }
 return now
}

@(private)
read_public_decision_credential :: proc(x: ^Decision_Exchange) -> bool {
 ex := x.ex
 reader := x.reader
 x.reader = {} // no second call, including reentry while reading
 if !public_decision_installed() || reader.read == nil || reader.ctx == nil { return false }
 n, status := reader.read(reader.ctx, x.credential[:], decision_public_control(ex))
 if stop_check(ex) { return false }
 switch status {
 case .Ok:
 case .Denied: x.credential_error = .Denied; return false
 case .Cleanup: x.credential_error = .Cleanup; return false
 case .Io, .Invalid: x.credential_error = .Protocol; return false
 }
 if n <= 0 || n > MAX_CREDENTIAL_BYTES || !credential_valid(x.credential[:n]) {
  x.credential_error = .Protocol
  return false
 }
 x.credential_len = n
 ex.credential = string(x.credential[:n])
 return true
}

@(private)
send_public_decision :: proc(ex: ^Exchange, req: http.Request) -> httpturn.Send_Result {
 x := ex.typed
 if stop_check(ex) || !policy.decision_send(x.run, x.grant, x.route, now_ms(ex), decision_external_stop(x.controls)) {
  return stop_result(ex)
 }
 ex.counts.sends += 1
 resp, fail, end := g_public_decision.perform(x.route.request.binding.destination,
  decision_public_control(ex), req, {ctx = x, wrap = monitor_public_decision}, ex.alloc)
 http.response_destroy(&resp)
 ex.counts.dials += end.dials
 ex.counts.writes += end.writes
 ex.possible_write = ex.possible_write || end.possible_write || end.writes > 0
 if stop_check(ex) { return stop_result(ex) }
 // The client can complete its parse while the adapter cannot prove cleanup.
 x.close_failed = fail.err == .None && !end.clean
 if fail.err == .None &&
    (!end.clean || end.dials != 1 || end.writes <= 0 || !x.public_wrapped ||
     ex.counts.heads != 1 || !x.framed || !x.closed || !x.peer_eof || ex.latch != .None) {
  fail = {err = .Socket_Io, phase = .Done}
 }
 return finish(ex, fail)
}

// Borrow the inner session's clock and deadlines. Its waits already poll
// in short slices, and an operation timeout permanently faults the session.
@(private)
monitor_public_decision :: proc(ctx: rawptr, conn: http.Conn) -> http.Conn {
 x := (^Decision_Exchange)(ctx)
 ex := x.ex
 if x.public_wrapped || conn.read == nil || conn.write == nil || conn.close == nil ||
    conn.set_timeout == nil || stop_check(ex) || !decision_live(x) {
  if conn.close != nil { conn.close(conn.user) }
  set_latch(ex, .Other)
  return {}
 }
 x.public_wrapped = true
 ex.wrap = {ex = ex, inner = conn}
 return {
  user = &ex.wrap, read = public_decision_read, write = public_decision_write,
  set_timeout = public_decision_timeout, set_deadline = wrap_set_deadline,
  fired = wrap_fired, now = wrap_now, start = conn.start, close = public_decision_close,
 }
}

@(private)
public_decision_timeout :: proc(user: rawptr, budget: time.Duration) -> bool {
 w := (^Wrapped)(user)
 return !stop_check(w.ex) && w.inner.set_timeout(w.inner.user, budget)
}

@(private)
public_decision_read :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
 w := (^Wrapped)(user)
 if stop_check(w.ex) { return 0, .Error }
 n, status := w.inner.read(w.inner.user, buf)
 if stop_check(w.ex) { return 0, .Error }
 if status == .Ok && (n <= 0 || n > len(buf) || !decision_framing(w.ex.typed, buf[:n])) {
  set_latch(w.ex, .Other)
  return 0, .Error
 }
 return n, status
}

@(private)
public_decision_write :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
 w := (^Wrapped)(user)
 if stop_check(w.ex) { return 0, .Error }
 w.ex.possible_write = true
 n, status := w.inner.write(w.inner.user, buf)
 if stop_check(w.ex) { return 0, .Error }
 return n, status
}

@(private)
public_decision_close :: proc(user: rawptr) {
 w := (^Wrapped)(user)
 ex := w.ex
 x := ex.typed
 if w.inner.close == nil { return }
 if ex.status == 200 && x.framed && ex.latch == .None && !stop_check(ex) {
  // http.exchange returns at the terminator. Keep the current idle deadline
  // during one final bounded read; the session intersects it with expiry.
  now := now_ms(ex)
  if !latch_transport_stop(ex, decision_transport_stop(x, now)) && now < ex.control.deadline_ms {
   budget := ms(min(IDLE_CAP_MS, ex.control.deadline_ms - now))
   extra: [1]u8
   if w.inner.set_timeout(w.inner.user, budget) && !stop_check(ex) {
    n, status := w.inner.read(w.inner.user, extra[:])
    x.peer_eof = !stop_check(ex) && n == 0 && status == .Eof
   }
   _ = mem.zero_explicit(raw_data(extra[:]), len(extra))
  }
  if !x.peer_eof { set_latch(ex, .Other) }
 }
 wrap_close(w)
 x.closed = true // physical cleanup is independently checked by the adapter
 _ = stop_check(ex)
}
