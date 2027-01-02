#+test
package flowcore
import "core:testing"

@(test)
review_wire_vectors :: proc(t: ^testing.T) {
 id := Review_Identity{ticket = Ticket{run_id = 1, serial = 2, step = 3}, role = .Review, device = 4, inode = 5, revision = 6}
 b: [REVIEW_REQUEST_BYTES]u8
 input := [2]u8{'o', 'k'}
 n, ok := review_encode_request(b[:], id, input[:])
 testing.expect(t, ok && n == 62)
 expected := [62]u8{0='N', 1='R', 2='W', 3=1, 4=1, 5=1, 8=1, 16=2, 20=3, 32=4, 40=5, 48=6, 56=2, 60='o', 61='k'}
 for i in 0..<n { testing.expect(t, b[i] == expected[i]) }
 _, _, echo := review_decode_reply(b[:n], id)
 testing.expect(t, !echo)
 b[4] = 2; b[6] = u8(Review_Verdict.Rejected)
 v, body, good := review_decode_reply(b[:n], id)
 testing.expect(t, good && v == .Rejected && len(body) == 2)
 for pos in ([?]int{8,16,20,24,28,32,40,48}) {
  b[pos] = b[pos] ~ 1
  _, _, valid := review_decode_reply(b[:n], id)
  testing.expect(t, !valid)
  b[pos] = b[pos] ~ 1
 }
 _, _, short := review_decode_reply(b[:n-1], id)
 _, _, extra := review_decode_reply(b[:n+1], id)
 testing.expect(t, !short && !extra)
}

@(test)
review_wire_boundaries_and_tags :: proc(t: ^testing.T) {
 id := Review_Identity{ticket = Ticket{run_id = 1, serial = 1}, role = .Verify}
 request: [REVIEW_REQUEST_BYTES+1]u8
 payload: [MAX_JOINED_BYTES+1]u8
 for i in 0..<len(payload) { payload[i] = 'a' }
 n, ok := review_encode_request(request[:], id, payload[:MAX_JOINED_BYTES])
 testing.expect(t, ok && n == REVIEW_REQUEST_BYTES)
 testing.expect(t, request[56] == 0x19 && request[57] == 0x00 && request[58] == 0x03 && request[59] == 0)
 n, ok = review_encode_request(request[:], id, nil)
 testing.expect(t, ok && n == REVIEW_HEADER_BYTES && request[56] == 0 && request[57] == 0 && request[58] == 0 && request[59] == 0)
 _, ok = review_encode_request(request[:], id, payload[:])
 testing.expect(t, !ok)
 _, ok = review_encode_request(request[:REVIEW_HEADER_BYTES-1], id, nil)
 testing.expect(t, !ok)
 payload[0] = 0
 _, ok = review_encode_request(request[:], id, payload[:1])
 testing.expect(t, !ok)
 payload[0] = 0xff
 _, ok = review_encode_request(request[:], id, payload[:1])
 testing.expect(t, !ok)
 reply: [REVIEW_REPLY_BYTES+1]u8
 rw_header(reply[:], id, 2, u8(Review_Verdict.Passed), MAX_TEXT_BYTES)
 rw_put(reply[:], 56, 4, MAX_TEXT_BYTES)
 for i in REVIEW_HEADER_BYTES..<REVIEW_REPLY_BYTES { reply[i] = 'a' }
 _, body, good := review_decode_reply(reply[:REVIEW_REPLY_BYTES], id)
 testing.expect(t, good && len(body) == MAX_TEXT_BYTES)
 rw_put(reply[:], 56, 4, MAX_TEXT_BYTES+1)
 _, _, good = review_decode_reply(reply[:], id)
 testing.expect(t, !good)
 rw_put(reply[:], 56, 4, 1)
 for bad in ([?]u8{0, 0xff}) {
  reply[60] = bad
  _, _, good = review_decode_reply(reply[:61], id)
  testing.expect(t, !good)
 }
 reply[60] = 'a'
 for pos in ([?]int{0,1,2,3,4,5,7}) {
  reply[pos] = reply[pos] ~ 0x80
  _, _, good = review_decode_reply(reply[:61], id)
  testing.expect(t, !good)
  reply[pos] = reply[pos] ~ 0x80
 }
 for role in 0..<4 {
  id.role = Review_Role(role)
  reply[5] = u8(role)
  for verdict in 0..<6 {
   reply[6] = u8(verdict)
   _, _, good = review_decode_reply(reply[:61], id)
   allowed := (role == 0 && verdict == 1) || (role == 1 && (verdict == 1 || verdict == 2)) || (role == 2 && verdict == 3) || (role == 3 && verdict == 4)
   testing.expect(t, good == allowed)
  }
 }
 id.role = .Verify
 for field in 0..<6 {
  bad := id
  switch field {
  case 0: bad.ticket.run_id = 0
  case 1: bad.ticket.serial = 0
  case 2: bad.ticket.step = MAX_STEPS
  case 3: bad.ticket.wave = 1
  case 4: bad.ticket.item = 1
  case 5: bad.role = Review_Role(255)
  }
  _, ok = review_encode_request(request[:], bad, nil)
  testing.expect(t, !ok)
  rw_header(reply[:], bad, 2, u8(Review_Verdict.Passed), 1)
  rw_put(reply[:], 56, 4, 1)
  _, _, good = review_decode_reply(reply[:61], bad)
  testing.expect(t, !good)
 }
}

@(test)
review_wire_independent_reply :: proc(t: ^testing.T) {
 id := Review_Identity{ticket = Ticket{run_id = 0x0102030405060708, serial = 0x01020304, step = 1}, role = .Review, device = 0x1112131415161718, inode = 0x2122232425262728, revision = 0x3132333435363738}
 frame := [62]u8{0='N', 1='R', 2='W', 3=1, 4=2, 5=1, 6=2, 8=8, 9=7, 10=6, 11=5, 12=4, 13=3, 14=2, 15=1, 16=4, 17=3, 18=2, 19=1, 20=1, 32=0x18, 33=0x17, 34=0x16, 35=0x15, 36=0x14, 37=0x13, 38=0x12, 39=0x11, 40=0x28, 41=0x27, 42=0x26, 43=0x25, 44=0x24, 45=0x23, 46=0x22, 47=0x21, 48=0x38, 49=0x37, 50=0x36, 51=0x35, 52=0x34, 53=0x33, 54=0x32, 55=0x31, 56=2, 60='o', 61='k'}
 v, body, ok := review_decode_reply(frame[:], id)
 testing.expect(t, ok && v == .Rejected && string(body) == "ok")
 frame[4] = 1
 _, _, ok = review_decode_reply(frame[:], id)
 testing.expect(t, !ok)
 frame[4] = 2; frame[6] = 0
 _, _, ok = review_decode_reply(frame[:], id)
 testing.expect(t, !ok)
 frame[6] = 2; frame[56] = 0
 v, body, ok = review_decode_reply(frame[:60], id)
 testing.expect(t, ok && v == .Rejected && len(body) == 0)
}

@(test)
review_wire_body_does_not_select_verdict :: proc(t: ^testing.T) {
 id := Review_Identity{ticket = Ticket{run_id = 1, serial = 1}, role = .Review}
 frame := [66]u8{0='N', 1='R', 2='W', 3=1, 4=2, 5=1, 6=2, 8=1, 16=1, 56=6, 60='P', 61='a', 62='s', 63='s', 64='e', 65='d'}
 verdict, body, ok := review_decode_reply(frame[:], id)
 testing.expect(t, ok && verdict == .Rejected && string(body) == "Passed")
 frame[6] = 0
 _, _, ok = review_decode_reply(frame[:], id)
 testing.expect(t, !ok)
}
