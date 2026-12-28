package httpturns

import "core:c"
import "core:net"
import "core:sys/posix"
import "core:time"
import http "../../vendor/odin-http-client/odin/http"

// Typed responses require observable close success and no bytes after the
// framed response. The pinned default Conn.close drops the close result.
@(private)
decision_dial :: proc(x: ^Decision_Exchange, target: ^http.Target, limits: http.Limits) -> (http.Conn, http.Error, http.Phase) {
 if target.kind != .Ip4 || target.ip4 != ([4]u8{127, 0, 0, 1}) || target.port == 0 {
  return {}, .Policy_Denied, .Dial
 }
 start := time.tick_now()
 socket := posix.socket(.INET, .STREAM, posix.Protocol(0))
 if socket < 0 { return {}, .Connect, .Dial }
 x.fd = i32(socket)
 connected := false
 defer if !connected { decision_socket_close(x) }
 if net.set_blocking(net.TCP_Socket(socket), false) != nil { return {}, .Connect, .Dial }
 addr := posix.sockaddr_in{
  sin_len = size_of(posix.sockaddr_in), sin_family = .INET,
  sin_port = u16be(target.port), sin_addr = transmute(posix.in_addr)target.ip4,
 }
 if posix.connect(socket, (^posix.sockaddr)(&addr), size_of(addr)) != .OK {
  err := posix.errno()
  if err != .EINPROGRESS && err != .EINTR { return {}, .Connect, .Dial }
  for {
   if stop_check(x.ex) { return {}, .Cancelled, .Dial }
   left := limits.connect - time.tick_diff(start, time.tick_now())
   if left <= 0 { return {}, .Timeout, .Dial }
   pfd := posix.pollfd{fd = socket, events = {.OUT}}
   ready := posix.poll(&pfd, 1, c.int((min(left, SLICE) + time.Millisecond - 1) / time.Millisecond))
   if ready < 0 && posix.errno() == .EINTR { continue }
   if ready < 0 { return {}, .Connect, .Dial }
   if ready > 0 { break }
  }
  soerr: c.int
  size := posix.socklen_t(size_of(soerr))
  if posix.getsockopt(socket, posix.SOL_SOCKET, .ERROR, &soerr, &size) != .OK || soerr != 0 {
   return {}, .Connect, .Dial
  }
 }
 peer, err := net.peer_endpoint(net.TCP_Socket(socket))
 ip, is_v4 := peer.address.(net.IP4_Address)
 if err != nil || !is_v4 || ip != net.IP4_Address(target.ip4) || peer.port != int(target.port) {
  return {}, .Policy_Denied, .Dial
 }
 if stop_check(x.ex) { return {}, .Cancelled, .Dial }
 connected = true
 return {
  user = x, read = decision_socket_read, write = decision_socket_write,
  set_timeout = decision_socket_timeout, close = decision_socket_close,
  start = start._nsec,
 }, .None, .Dial
}

@(private)
decision_socket_timeout :: proc(user: rawptr, budget: time.Duration) -> bool {
 x := (^Decision_Exchange)(user)
 x.socket_budget = budget
 return true
}

@(private)
decision_socket_wait :: proc(x: ^Decision_Exchange, writing: bool) -> http.Io_Status {
 start := time.tick_now()
 for {
  left := x.socket_budget - time.tick_diff(start, time.tick_now())
  if left <= 0 { return .Timeout }
  events := posix.Poll_Event{.OUT} if writing else posix.Poll_Event{.IN}
  pfd := posix.pollfd{fd = posix.FD(x.fd), events = events}
  ready := posix.poll(&pfd, 1, c.int((min(left, SLICE) + time.Millisecond - 1) / time.Millisecond))
  if ready < 0 && posix.errno() == .EINTR { continue }
  if ready < 0 { return .Error }
  if ready == 0 { return .Timeout }
  return .Ok
 }
}

@(private)
decision_socket_read :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
 x := (^Decision_Exchange)(user)
 if status := decision_socket_wait(x, false); status != .Ok { return 0, status }
 if stop_check(x.ex) { return 0, .Error }
 n := posix.recv(posix.FD(x.fd), raw_data(buf), uint(len(buf)), {})
 if n > 0 { return int(n), .Ok }
 if n == 0 { return 0, .Eof }
 if err := posix.errno(); err == .EAGAIN || err == .EINTR { return 0, .Timeout }
 return 0, .Error
}

@(private)
decision_socket_write :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
 x := (^Decision_Exchange)(user)
 if status := decision_socket_wait(x, true); status != .Ok { return 0, status }
 if stop_check(x.ex) { return 0, .Error }
 n := posix.send(posix.FD(x.fd), raw_data(buf), uint(len(buf)), {.NOSIGNAL})
 if n > 0 { return int(n), .Ok }
 if err := posix.errno(); n < 0 && (err == .EAGAIN || err == .EINTR) { return 0, .Timeout }
 return 0, .Error
}

@(private)
decision_socket_close :: proc(user: rawptr) {
 x := (^Decision_Exchange)(user)
 if x.fd < 0 { return }
 if x.ex.status == 200 && x.framed && x.ex.latch == .None {
  // The request advertises Connection: close. Require EOF to rule out
  // trailing data received after the read containing the frame terminator.
  deadline := time.tick_now()
  x.socket_budget = SLICE
  extra: [1]u8
  for !stop_check(x.ex) && time.tick_diff(deadline, time.tick_now()) < ms(HEAD_MS) {
   _, status := decision_socket_read(user, extra[:])
   if status == .Timeout { continue }
   x.peer_eof = status == .Eof
   break
  }
  extra[0] = 0
  if !x.peer_eof { set_latch(x.ex, .Other) }
 }
 close_decision_fd(x, decision_fd_close)
}

@(private)
close_decision_fd :: proc(x: ^Decision_Exchange, close: proc(posix.FD) -> bool) {
 if x.fd < 0 { return }
 fd := x.fd
 x.fd = -1
 x.closed = close(posix.FD(fd))
 x.close_failed = !x.closed
 if x.close_failed { set_latch(x.ex, .Other) }
}

@(private)
decision_fd_close :: proc(fd: posix.FD) -> bool {
 return posix.close(fd) == .OK
}
