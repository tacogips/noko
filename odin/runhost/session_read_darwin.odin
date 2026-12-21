#+build darwin
package runhost

import rs "../runstate"
import st "../runstore"
import "base:runtime"
import "core:sys/posix"

Session_Read_Check :: struct {
 root, host, binding, receipt: i32,
 device: u64,
 root_path, host_name: string,
 binding_size, receipt_size: u64,
 binding_bytes: [BINDING_BYTES]u8,
 receipt_bytes: [RECEIPT_BYTES]u8,
}

@(private)
session_read_final_check :: proc "contextless" (ctx: rawptr) -> bool {
 context = runtime.default_context()
 c := (^Session_Read_Check)(ctx)
 if c == nil {return false}
 _, _, _, bs, _, _, bok := fd_meta(c.binding)
 _, _, _, rs, _, _, rok := fd_meta(c.receipt)
 binding: [BINDING_BYTES]u8
 receipt: [RECEIPT_BYTES]u8
 bfd, br := session_open_file(c.host, "binding", c.device, binding[:])
 if bfd >= 0 {close_fd(bfd)}
 rfd, rr := session_open_file(c.host, "receipt", c.device, receipt[:])
 if rfd >= 0 {close_fd(rfd)}
 return bok && rok && bs == c.binding_size && rs == c.receipt_size &&
  br == .None && rr == .None &&
  binding == c.binding_bytes && receipt == c.receipt_bytes &&
  getpath_equals(c.root, c.root_path) && host_dir_ok(c.root, c.host, c.host_name, c.device) &&
  file_binding_size_ok(c.host, "binding", c.binding, c.device, c.binding_size) &&
  file_binding_size_ok(c.host, "receipt", c.receipt, c.device, c.receipt_size)
}

@(private)
session_open_file :: proc(dir: i32, name: string, device: u64, dst: []u8) -> (fd: i32, reason: st.Reason) {
 buf, valid := name_buffer(name)
 if !valid {return -1, .Invalid}
 fd = i32(posix.openat(posix.FD(dir), cname_of(&buf), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
 if fd < 0 {
  if rh_errno()^ == ENOENT {return -1, .Missing}
  return -1, .Policy
 }
 keep := false
 defer if !keep {posix.close(posix.FD(fd))}
 if !file_binding_ok(dir, name, fd, device) {return -1, .Policy}
 _, _, _, size, _, _, ok := fd_meta(fd)
 if !ok || size != u64(len(dst)) {return -1, .Bad_Result}
 n, read_ok := read_exact_fd(fd, dst)
 if !read_ok || n != len(dst) {return -1, .IO}
 _, _, _, final_size, _, _, final_ok := fd_meta(fd)
 _, _, _, named_size, _, _, named_ok, found := named_meta(dir, cname_of(&buf))
 if !final_ok || !named_ok || !found || final_size != u64(len(dst)) || named_size != final_size || !file_binding_ok(dir, name, fd, device) {return -1, .Policy}
 keep = true
 return fd, .None
}

// The confirmed-receipt decision shared by `noko session status` and the
// runtime GraphQL host: a receipt is confirmed only when session_read accepts
// it, and this projection is the only data either surface derives from it.
// `terminal` is false for a confirmed nonterminal head; otherwise `cause` is
// the static CLI cause name. Nothing here depends on request or store bytes.
Session_Status :: struct {
 session_id, revision: u64,
 terminal: bool,
 cause: string,
}

session_status :: proc(receipt: Receipt_Data) -> Session_Status {
 status := Session_Status{session_id = receipt.run_id, revision = receipt.revision}
 if receipt.terminal.cause != .None {
  status.terminal = true
  status.cause = cause_name(receipt.terminal.cause)
 }
 return status
}

// The binding and receipt checks shared by status and comparison. Both files
// must decode, agree on the exact binding bytes and the requested ID, and the
// stored policy digest must equal the recomputed one.
@(private)
session_pair_valid :: proc(binding: ^[BINDING_BYTES]u8, bytes: ^[RECEIPT_BYTES]u8, id: u64) -> (receipt: Receipt_Data, header: rs.Header, boot: [16]u8, fingerprint: [32]u8, ok: bool) {
 decoded, valid := decode_receipt(bytes[:])
 h, b, fp, binding_valid := decode_binding(binding[:])
 if !valid || !binding_valid || decoded.binding != binding^ || decoded.run_id != id || h.identity.run_id != id {return}
 if policy_digest(fp, b, h.limit, h.start_ms, h.deadline_ms, h.stall_ms) != h.identity.policy {return}
 return decoded, h, b, fp, true
}

// The selected stream must be exactly the one the receipt and binding name.
@(private)
session_stream_matches :: proc(selected: rs.Header, summary: st.Summary, header: rs.Header, receipt: Receipt_Data) -> bool {
 return selected == header && summary.identity == header.identity && summary.revision == receipt.revision && summary.digest == receipt.chain && summary.terminal == receipt.terminal
}

// Read a receipt only when it identifies the selected committed journal.
session_read :: proc(root: string, id: u64) -> (projection: Receipt_Data, reason: st.Reason) {
 return session_read_observed(root, id, nil, nil)
}

// The one confirmed read. The optional observer is private and synchronous. It
// sees each validated frame and its data counts only when this returns None.
@(private)
session_read_observed :: proc(root: string, id: u64, observe: st.Observer, observe_ctx: rawptr) -> (projection: Receipt_Data, reason: st.Reason) {
 if id == 0 {return {}, .Invalid}
 root_fd, device, _, rr := walk_root(root)
 if rr != .None {return {}, rr}
 defer close_fd(root_fd)
 name: [18]u8
 copy(name[:2], "h-")
 hex := id_hex(id)
 copy(name[2:], hex[:])
 host_name := string(name[:])
 host, hr := open_named_dir(root_fd, host_name)
 if hr != .None {return {}, hr}
 defer close_fd(host)
 binding: [BINDING_BYTES]u8
 bfd, br := session_open_file(host, "binding", device, binding[:])
 if br != .None {return {}, br}
 defer close_fd(bfd)
 bytes: [RECEIPT_BYTES]u8
 rfd, er := session_open_file(host, "receipt", device, bytes[:])
 if er != .None {return {}, er}
 defer close_fd(rfd)
 receipt, header, _, _, valid := session_pair_valid(&binding, &bytes, id)
 if !valid {return {}, .Bad_Result}
 check := Session_Read_Check{root = root_fd, host = host, binding = bfd, receipt = rfd, device = device, root_path = root, host_name = host_name, binding_size = u64(len(binding)), receipt_size = u64(len(bytes)), binding_bytes = binding, receipt_bytes = bytes}
 selected, summary, status := st.committed(root_fd, id, session_read_final_check, &check, observe, observe_ctx)
 if status.reason != .None {return {}, status.reason}
 if !session_stream_matches(selected, summary, header, receipt) {return {}, .Bad_Result}
 return receipt, .None
}
