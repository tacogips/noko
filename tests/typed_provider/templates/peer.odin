#+build darwin
package publicturns

// Compiled beside a private copy of publicturns. Only its Ops initializer is
// replaced. The public installer, gate, request, dial wrapper and HTTP parsing
// remain production code. This peer cannot use sockets or spawn any helper.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import pt "../providertransport"
import http "../../vendor/odin-http-client/odin/http"

@(private = "file")
Peer :: struct {
 action: string,
 reply, expected_head, expected_body: []u8,
 dest: pt.Destination,
 opens, reserves, dials, timeouts, reads, closes, releases, drops, supervises: int,
 writes: u32,
 used, cursor: int,
 target_ok, wire_ok, possible_write: bool,
 sent: [80 * 1024]u8,
}

@(private = "file")
peer: Peer

typed_fixture_prepare :: proc(action: string) -> bool {
 peer.action = action
 files := [3]string{"reply", "request-head", "request-body"}
 contents := [3]^[]u8{&peer.reply, &peer.expected_head, &peer.expected_body}
 for name, i in files {
  bytes, err := os.read_entire_file_from_path(name, context.allocator)
  if err != nil { return false }
  contents[i]^ = bytes
 }
 return true
}

typed_fixture_finish :: proc() -> bool {
 defer {
  _ = mem.zero_explicit(raw_data(peer.sent[:]), len(peer.sent))
  delete(peer.reply)
  delete(peer.expected_head)
  delete(peer.expected_body)
  peer = {}
 }
 record := fmt.tprintf(
  "{{\"destination\":\"%v\",\"opens\":%d,\"reserves\":%d,\"dials\":%d,\"timeouts\":%d,\"writes\":%d,\"reads\":%d,\"closes\":%d,\"releases\":%d,\"drops\":%d,\"supervises\":%d,\"target_ok\":%t,\"wire_ok\":%t,\"possible_write\":%t}}\n",
  peer.dest, peer.opens, peer.reserves, peer.dials, peer.timeouts, peer.writes, peer.reads, peer.closes, peer.releases,
  peer.drops, peer.supervises, peer.target_ok, peer.wire_ok, peer.possible_write,
 )
 return os.write_entire_file("observation.json", transmute([]u8)record) == nil
}

@(private = "file")
peer_open :: proc(dest: pt.Destination, _: string, ctl: pt.Control, _: mem.Allocator) -> (pt.Handle, pt.Open_Status) {
 peer.opens += 1
 peer.dest = dest
 if peer.action == "before-dial" { return nil, .Unsupported }
 if peer.action == "cancel-open" { _ = posix.kill(posix.getpid(), .SIGINT) }
 if ctl.revoked(ctl.ctx) || ctl.cancelled(ctl.ctx) || ctl.now_ms(ctl.ctx) >= ctl.end_ms { return nil, .Time }
 return pt.Handle(rawptr(&peer)), .Ok
}

@(private = "file")
peer_reserve :: proc(_: pt.Handle, _: http.Limits) -> pt.Reserve_Status {
 peer.reserves += 1
 return .Ok
}

@(private = "file")
peer_dial :: proc(user: rawptr, target: ^http.Target, _: http.Limits) -> (http.Conn, http.Error, http.Phase) {
 peer.dials += 1
 host, origin: string
 #partial switch peer.dest {
 case .OpenRouter_Decisions: host, origin = "openrouter.ai", "/api/alpha/decisions"
 case .OpenRouter_Extractions: host, origin = "openrouter.ai", "/api/alpha/extractions"
 case .TypeSafe_SystemOne: host, origin = "api.typesafe.ai", "/v1/systemone"
 }
 peer.target_ok = host != "" && target.kind == .Dns && target.tls && target.port == 443 &&
                  target.host == host && target.authority == host && target.origin == origin
 if !peer.target_ok { return {}, .Policy_Denied, .Dial }
 // The typed wrapper requires a bounded stream. This peer's callbacks
 // complete synchronously from memory, so they only need a positive budget.
 conn := http.Conn{user = user, write = peer_write, read = peer_read, close = peer_close,
                   set_timeout = peer_set_timeout}
 if peer.action == "missing-timeout" { conn.set_timeout = nil }
 return conn, .None, .Handshake
}

@(private = "file")
peer_dialer :: proc(h: pt.Handle) -> http.Dialer {
 return {user = rawptr(h), dial = peer_dial}
}

@(private = "file")
peer_set_timeout :: proc(_: rawptr, budget: time.Duration) -> bool {
 peer.timeouts += 1
 return budget > 0 && peer.action != "reject-timeout"
}

@(private = "file")
peer_write :: proc(_: rawptr, bytes: []u8) -> (int, http.Io_Status) {
 peer.writes += 1
 peer.possible_write = true
 if peer.action == "partial-write" && peer.used > 0 { return 0, .Error }
 if len(bytes) > len(peer.sent) - peer.used { return 0, .Error }
 n := len(bytes)
 if peer.action == "partial-write" { n = min(n, 5) }
 copy(peer.sent[peer.used:], bytes[:n])
 peer.used += n
 return n, .Ok
}

@(private = "file")
peer_check_wire :: proc() -> bool {
 sent := string(peer.sent[:peer.used])
 at := strings.index(sent, "\r\n\r\n")
 if at < 0 || sent[at+4:] != string(peer.expected_body) { return false }
 actual, expected := sent[:at], string(peer.expected_head)
 line, valid := strings.split_iterator(&actual, "\r\n")
 wanted, present := strings.split_iterator(&expected, "\r\n")
 if !valid || !present || line != wanted { return false }

 // Verify the exact set of fields and their values without depending on
 // the order chosen by the real request builder.
 for header in strings.split_iterator(&actual, "\r\n") {
  colon := strings.index(header, ": ")
  if colon < 1 { return false }
  name := header[:colon]
  found := false
  want := expected
  for field in strings.split_iterator(&want, "\r\n") {
   split := strings.index(field, ": ")
   if split < 1 { return false }
   if strings.equal_fold(field[:split], name) && field[split:] == header[colon:] { found = true; break }
  }
  if !found { return false }
 }
 for field in strings.split_iterator(&expected, "\r\n") {
  split := strings.index(field, ": ")
  if split < 1 { return false }
  headers := sent[len(line)+2:at]
  matches := 0
  for header in strings.split_iterator(&headers, "\r\n") {
   colon := strings.index(header, ": ")
   if colon >= 1 && strings.equal_fold(header[:colon], field[:split]) { matches += 1 }
  }
  if matches != 1 { return false }
 }
 return true
}

@(private = "file")
peer_read :: proc(_: rawptr, bytes: []u8) -> (int, http.Io_Status) {
 peer.reads += 1
 if peer.reads == 1 {
  peer.wire_ok = peer_check_wire()
  if !peer.wire_ok { return 0, .Error }
 }
 if peer.action == "cancel-read" && peer.reads == 10 {
  _ = posix.kill(posix.getpid(), .SIGINT)
 }
 if peer.cursor == len(peer.reply) {
  if peer.action == "missing-eof" { return 0, .Error }
  return 0, .Eof
 }
 n := copy(bytes[:min(len(bytes), 7)], peer.reply[peer.cursor:])
 peer.cursor += n
 return n, .Ok
}

@(private = "file")
peer_close :: proc(_: rawptr) {
 peer.closes += 1
 if peer.action == "cancel-close" { _ = posix.kill(posix.getpid(), .SIGINT) }
}

@(private = "file")
peer_unreserve :: proc(_: pt.Handle) -> bool {
 peer.drops += 1
 return true
}

@(private = "file")
peer_inspect :: proc(_: pt.Handle) -> (pt.Result, bool) {
 facts := pt.Facts{cleanup_failed = peer.action == "unclean"}
 return {dest = peer.dest, dials = u8(peer.dials), writes = peer.writes,
         possible_write = peer.possible_write, facts = facts}, true
}

@(private = "file")
peer_release :: proc(h: ^pt.Handle) {
 peer.releases += 1
 h^ = nil
}

@(private = "file")
peer_supervise :: proc() -> bool {
 peer.supervises += 1
 return true
}

@(private)
typed_fixture_ops :: proc() -> Ops {
 return {peer_open, peer_reserve, peer_dialer, peer_unreserve, peer_inspect, peer_release, peer_supervise}
}
