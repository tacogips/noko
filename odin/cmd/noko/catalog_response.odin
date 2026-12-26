package main

import catalog "../../catalog"
import "core:fmt"
import pdfcli "../../pdfcli"

// Response storage is caller-owned and never grows beyond its supplied bound.
response_append :: proc(buf: []u8, used: ^int, part: string) -> bool {
 if len(part) > len(buf)-used^ { return false }
 copy(buf[used^:], part); used^ += len(part); return true
}

snapshot_token :: proc(buf: []u8, key: catalog.Snapshot) -> (string, bool) {
 if !catalog.valid_id(key.id) || key.sequence <= 0 || key.authority == ([16]u8{}) { return "", false }
 digits := "0123456789abcdef"
 if len(buf) < 32 { return "", false }
 for b, i in key.authority { buf[2*i] = digits[int(b>>4)]; buf[2*i+1] = digits[int(b&15)] }
 used := 32
 num: [32]u8
 if !response_append(buf, &used, "/") || !response_append(buf, &used, key.id) || !response_append(buf, &used, "/") || !response_append(buf, &used, fmt.bprintf(num[:], "%d", key.sequence)) { return "", false }
 return string(buf[:used]), true
}

receipt_json :: proc(buf: []u8, receipt: catalog.Receipt) -> (string, bool) {
 if len(receipt.items) > CATALOG_MAX_BATCH_ITEMS|| receipt.commit <= 0 { return "", false }
 used := 0
 num: [64]u8
 if !response_append(buf, &used, `{"commit":"`) || !response_append(buf, &used, fmt.bprintf(num[:], "%d", receipt.commit)) || !response_append(buf, &used, `","snapshots":[`) { return "", false }
 for item, i in receipt.items {
  token: [192]u8
  value, ok := snapshot_token(token[:], item.key); if !ok { return "", false }
  if i > 0 && !response_append(buf, &used, ",") { return "", false }
  if !response_append(buf, &used, `"`) || !response_append(buf, &used, value) || !response_append(buf, &used, `"`) { return "", false }
 }
 if !response_append(buf, &used, "]}\n") { return "", false }
 return string(buf[:used]), true
}

catalog_exit :: proc(err: catalog.Error) -> int {
 if err != .None {
  buf: [128]u8
  _ = pdfcli.write_all(.Err, catalog_error_line(buf[:], err))
 }
 return catalog_exit_status(err)
}

// The diagnostic line of a catalog error, in buf.
catalog_error_line :: proc(buf: []u8, err: catalog.Error) -> string {
 return fmt.bprintf(buf, "%v\n", err)
}

catalog_exit_status :: proc(err: catalog.Error) -> int {
 #partial switch err { case .None: return 0; case .Cancelled: return 130; case .Deadline: return 124; case: return 1 }
}

// Export is deliberately byte-for-byte, including any existing final newline.
raw_export :: proc(buf, source: []u8) -> ([]u8, bool) {
 if len(source) > len(buf) { return nil, false }
 copy(buf, source); return buf[:len(source)], true
}

pages_json :: proc(buf: []u8, reply: catalog.Reply, kind: catalog.Query_Kind) -> (string, bool) {
 if reply.count < 0 || reply.count > len(reply.entries) || reply.count > catalog.default_limits().max_page{ return "", false }
 used := 0
 if !response_append(buf, &used, `{"entries":[`) { return "", false }
 for entry_value, i in reply.entries[:reply.count] {
  entry := entry_value
  if entry.id_len < 1 || entry.id_len > 128 || !catalog.valid_id(string(entry.id[:entry.id_len])) || entry.sequence <= 0 || entry.commit <= 0 { return "", false }
  num: [256]u8
  part := fmt.bprintf(num[:], `"id":"%s","sequence":"%d","commit":"%d","kind":%d`, string(entry.id[:entry.id_len]), entry.sequence, entry.commit, int(entry.kind))
  if i > 0 && !response_append(buf, &used, ",") { return "", false }
  if !response_append(buf, &used, "{") || !response_append(buf, &used, part) || !response_append(buf, &used, "}") { return "", false }
 }
 if !response_append(buf, &used, `],"next":`) { return "", false }
 if reply.next.id_len == 0 { if !response_append(buf, &used, "null") { return "", false } } else {
  c := reply.next
  if c.id_len < 1 || c.id_len > 128 { return "", false }
  seq := c.commit; if kind == .Versions { seq = c.sequence }
  token_buf: [192]u8
  token, ok := snapshot_token(token_buf[:], catalog.Snapshot{authority=c.authority, id=string(c.id[:c.id_len]), sequence=seq})
  if !ok || !response_append(buf, &used, `"`) || !response_append(buf, &used, token) || !response_append(buf, &used, `"`) { return "", false }
 }
 if !response_append(buf, &used, "}\n") { return "", false }
 return string(buf[:used]), true
}

hex_digest :: proc(buf: []u8, digest: catalog.Digest) -> string {
 digits := "0123456789abcdef"
 for b, i in digest { buf[i*2] = digits[int(b>>4)]; buf[i*2+1] = digits[int(b&15)] }
 return string(buf[:64])
}

append_base64 :: proc(buf: []u8, used: ^int, src: []u8) -> bool {
 alphabet := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
 for i := 0; i < len(src); i += 3 {
  n := u32(src[i]) << 16
  if i+1 < len(src) { n |= u32(src[i+1]) << 8 }
  if i+2 < len(src) { n |= u32(src[i+2]) }
  out := [4]u8{alphabet[(n>>18)&63], alphabet[(n>>12)&63], '=', '='}
  if i+1 < len(src) { out[2] = alphabet[(n>>6)&63] }; if i+2 < len(src) { out[3] = alphabet[n&63] }
  if !response_append(buf, used, string(out[:])) { return false }
 }
 return true
}

comparison_json :: proc(buf: []u8, c: catalog.Comparison) -> (string, bool) {
 c := c
 used := 0
 tmp: [1024]u8
 h1, h2, h3, h4: [64]u8
 part := fmt.bprintf(
  tmp[:],
  `%s"id":"%s","left_sequence":"%d","right_sequence":"%d","left_revision":"%s","left_instance":"%s","right_revision":"%s","right_instance":"%s","prefix":%d,"suffix":%d,"removed":"`,
  "{",
  string(c.id[:c.id_len]),
  c.left_sequence,
  c.right_sequence,
  hex_digest(h1[:], c.left_revision),
  hex_digest(h2[:], c.left_instance),
  hex_digest(h3[:], c.right_revision),
  hex_digest(h4[:], c.right_instance),
  c.prefix,
  c.suffix,
 )
 if !response_append(buf, &used, part) { return "", false }
 if !append_base64(buf, &used, c.removed) { return "", false }
 if !response_append(buf, &used, `","inserted":"`) { return "", false }
 if !append_base64(buf, &used, c.inserted) { return "", false }
 if !response_append(buf, &used, "\"}\n") { return "", false }
 return string(buf[:used]), true
}

detail_json :: proc(buf: []u8, d: catalog.Detail) -> (string, bool) {
 d := d
 used := 0
 tmp: [1024]u8
 h1, h2: [64]u8
 tokenbuf: [192]u8
 key := catalog.Snapshot{authority = d.authority, id = string(d.id[:d.id_len]), sequence = d.sequence}
 token, ok := snapshot_token(tokenbuf[:], key)
 if !ok { return "", false }
 part := fmt.bprintf(
  tmp[:],
  `%s"id":"%s","snapshot":"%s","commit":"%d","parent":"%d","restore":"%d","kind":%d,"revision":"%s","instance":"%s","graph":%s"entry":%d,"max_issues":%d,"node_steps":[`,
  "{",
  string(d.id[:d.id_len]),
  token,
  d.commit,
  d.parent,
  d.restore,
  int(d.kind),
  hex_digest(h1[:], d.revision),
  hex_digest(h2[:], d.instance),
  "{",
  d.view.entry,
  d.view.max_issues,
 )
 if !response_append(buf, &used, part) { return "", false }
 for i in 0..<int(d.view.node_count) {
  if i > 0 && !response_append(buf, &used, ",") { return "", false }
  if !response_append(buf, &used, fmt.bprintf(tmp[:], "%d", d.view.node_steps[i])) { return "", false }
 }
 if !response_append(buf, &used, `],"step_node":[`) { return "", false }
 for i in 0..<int(d.view.step_count) {
  if i > 0 && !response_append(buf, &used, ",") { return "", false }
  if !response_append(buf, &used, fmt.bprintf(tmp[:], "%d", d.view.step_node[i])) { return "", false }
 }
 if !response_append(buf, &used, `],"edges":[`) { return "", false }
 for i in 0..<int(d.view.edge_count) {
  if i > 0 && !response_append(buf, &used, ",") { return "", false }
  if !response_append(buf, &used, fmt.bprintf(tmp[:], "[%d,%d]", d.view.edge_from[i], d.view.edge_to[i])) { return "", false }
 }
 if !response_append(buf, &used, "]}") { return "", false }
 // Present activation state is attached only to the current live head.
 if d.current {
  state := "ACTIVE" if d.active else "DEACTIVATED"
  if !response_append(buf, &used, `,"originId":"`) || !response_append(buf, &used, token[:32]) ||
     !response_append(buf, &used, "/") || !response_append(buf, &used, string(d.id[:d.id_len])) ||
     !response_append(buf, &used, `","activationState":"`) || !response_append(buf, &used, state) ||
     !response_append(buf, &used, `"`) { return "", false }
 }
 if !response_append(buf, &used, "}\n") { return "", false }
 return string(buf[:used]), true
}
