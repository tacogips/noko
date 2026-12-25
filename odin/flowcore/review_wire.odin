package flowcore

import "core:unicode/utf8"

Review_Identity :: struct {ticket: Ticket, role: Review_Role, device, inode, revision: u64}
REVIEW_HEADER_BYTES :: 60
REVIEW_REQUEST_BYTES :: REVIEW_HEADER_BYTES + MAX_JOINED_BYTES
REVIEW_REPLY_BYTES :: REVIEW_HEADER_BYTES + MAX_TEXT_BYTES

@(private)
rw_put :: proc "contextless" (b: []u8, off, n: int, v: u64) {
 for i in 0..<n { b[off+i] = u8((v >> uint(8*i)) & 255) }
}
@(private)
rw_get :: proc "contextless" (b: []u8, off, n: int) -> u64 {
 v: u64
 for i in 0..<n { v |= u64(b[off+i]) << uint(8*i) }
 return v
}
@(private)
rw_identity_valid :: proc "contextless" (id: Review_Identity) -> bool {
 t := id.ticket
 return t.run_id > 0 && t.serial > 0 && t.step < MAX_STEPS && t.wave == 0 && t.item == 0 && u8(id.role) <= u8(Review_Role.Accept)
}
@(private)
rw_text :: proc "contextless" (b: []u8) -> bool {
 for c in b { if c == 0 { return false } }
 return utf8.valid_string(string(b))
}
@(private)
rw_header :: proc "contextless" (b: []u8, id: Review_Identity, tag, verdict: u8, n: int) {
 b[0] = 'N'; b[1] = 'R'; b[2] = 'W'; b[3] = 1
 b[4] = tag; b[5] = u8(id.role); b[6] = verdict; b[7] = 0
 rw_put(b, 8, 8, id.ticket.run_id); rw_put(b, 16, 4, u64(id.ticket.serial))
 rw_put(b, 20, 4, u64(id.ticket.step)); rw_put(b, 24, 4, u64(id.ticket.wave)); rw_put(b, 28, 4, u64(id.ticket.item))
 rw_put(b, 32, 8, id.device); rw_put(b, 40, 8, id.inode); rw_put(b, 48, 8, id.revision)
 rw_put(b, 56, 2, u64(n))
}
// Request length uses four bytes, stored after the shared identity.
review_encode_request :: proc "contextless" (dst: []u8, id: Review_Identity, input: []u8) -> (int, bool) {
 if !rw_identity_valid(id) || len(input) > MAX_JOINED_BYTES || len(dst) < REVIEW_HEADER_BYTES + len(input) || !rw_text(input) { return 0, false }
 rw_header(dst, id, 1, 0, len(input))
 rw_put(dst, 56, 4, u64(len(input)))
 copy(dst[60:], input)
 return 60 + len(input), true
}
review_decode_reply :: proc "contextless" (src: []u8, expected: Review_Identity) -> (Review_Verdict, []u8, bool) {
 if !rw_identity_valid(expected) || len(src) < 60 { return .Invalid, nil, false }
 if src[0] != 'N' || src[1] != 'R' || src[2] != 'W' || src[3] != 1 || src[4] != 2 || src[7] != 0 || src[5] != u8(expected.role) { return .Invalid, nil, false }
 t := expected.ticket
 if rw_get(src,8,8) != t.run_id || rw_get(src,16,4) != u64(t.serial) || rw_get(src,20,4) != u64(t.step) || rw_get(src,24,4) != u64(t.wave) || rw_get(src,28,4) != u64(t.item) || rw_get(src,32,8) != expected.device || rw_get(src,40,8) != expected.inode || rw_get(src,48,8) != expected.revision { return .Invalid, nil, false }
 n := int(rw_get(src,56,4))
 if n > MAX_TEXT_BYTES || len(src) != 60+n || !rw_text(src[60:]) { return .Invalid, nil, false }
 v := Review_Verdict(src[6])
 switch expected.role {
 case .Verify: if v != .Passed { return .Invalid, nil, false }
 case .Review: if v != .Passed && v != .Rejected { return .Invalid, nil, false }
 case .Repair: if v != .Repaired { return .Invalid, nil, false }
 case .Accept: if v != .Accepted { return .Invalid, nil, false }
 }
 return v, src[60:], true
}
