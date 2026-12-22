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
 // Plan_1 runs also carry the immutable instance pin. Legacy runs never
 // touch it.
 has_pin: bool,
 pin_fd: i32,
 pin_bytes: [32]u8,
 // Derived children carry the pinned lineage manifest, absent otherwise. The
 // two are exclusive: a plan binding has a pin and no manifest, a derived
 // binding has a manifest and no pin.
 manifest: Pinned_Manifest,
 value: Binding_Check, // the shared hook result, set by session_pair_verified
}

// Rechecks the Plan_1 instance pin by descriptor and by name.
@(private)
instance_pin_final_ok :: proc(host, pin_fd: i32, device: u64, want: [32]u8) -> bool {
 _, _, _, ps, _, _, pok := fd_meta(pin_fd)
 got: [32]u8
 fd, r := session_open_file(host, INSTANCE_PIN_NAME, device, got[:])
 if fd >= 0 {close_fd(fd)}
 return pok && ps == 32 && r == .None && got == want &&
  file_binding_size_ok(host, INSTANCE_PIN_NAME, pin_fd, device, 32)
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
 pin_ok := !c.has_pin || instance_pin_final_ok(c.host, c.pin_fd, c.device, c.pin_bytes)
 return pin_ok && bok && rok && bs == c.binding_size && rs == c.receipt_size &&
  br == .None && rr == .None &&
  binding == c.binding_bytes && receipt == c.receipt_bytes &&
  getpath_equals(c.root, c.root_path) && host_dir_ok(c.root, c.host, c.host_name, c.device) &&
  file_binding_size_ok(c.host, "binding", c.binding, c.device, c.binding_size) &&
  file_binding_size_ok(c.host, "receipt", c.receipt, c.device, c.receipt_size) &&
  derived_manifest_unchanged(c.host, c.device, &c.manifest)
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

// The binding and receipt checks shared by status, comparison and the root
// result. Both files must decode, agree on the exact binding bytes and the
// requested ID, and the stored policy must verify for exactly one family:
//  - NOKODRV1 only through the shared derived_binding_check hook with its
//    pinned manifest, held open in `check.manifest`. The hook value lands in
//    `check.value`. Such a binding carries no plan pin.
//  - every other magic through verify_binding. A Plan_1 binding must carry its
//    committed pin, held open in `check` and rechecked by the final check.
//    Legacy bindings never touch the pin and never have a manifest.
// Callers release both with session_check_release.
@(private)
session_pair_verified :: proc(host: i32, device: u64, check: ^Session_Read_Check, id: u64) -> (receipt: Receipt_Data, info: Binding_Info, reason: st.Reason) {
 if binding_is_derived(check.binding_bytes[:]) {
  if mr := derived_manifest_open(host, device, &check.binding_bytes, &check.manifest); mr != .None {return {}, {}, mr}
  decoded, header, boot, fingerprint, value, ok := session_pair_valid(&check.binding_bytes, &check.receipt_bytes, derived_manifest_slice(&check.manifest), id)
  if !ok || value.kind != .Derived {
   session_check_release(check)
   return {}, {}, .Bad_Result
  }
  check.value = value
  return decoded, Binding_Info{header = header, boot = boot, fingerprint = fingerprint, kind = .Ordinary, version = .Legacy}, .None
 }
 decoded, valid := decode_receipt(check.receipt_bytes[:])
 if !valid {return {}, {}, .Bad_Result}
 binfo, pin, vr := verify_binding(host, device, check.binding_bytes[:])
 if vr != .None {return {}, {}, vr}
 if decoded.binding != check.binding_bytes || decoded.run_id != id || binfo.header.identity.run_id != id {return {}, {}, .Bad_Result}
 if binfo.version == .Plan_1 {
  want, has := pin.?
  if !has {return {}, {}, .Corrupt}
  pfd, pr := session_open_file(host, INSTANCE_PIN_NAME, device, check.pin_bytes[:])
  if pr != .None {return {}, {}, pr}
  check.pin_fd, check.has_pin = pfd, true
  if check.pin_bytes != want {
   session_check_release(check)
   return {}, {}, .Corrupt
  }
 }
 return decoded, binfo, .None
}

@(private)
session_check_release :: proc(check: ^Session_Read_Check) {
 if check.has_pin && check.pin_fd >= 0 {close_fd(check.pin_fd)}
 check.has_pin, check.pin_fd = false, -1
 derived_manifest_close(&check.manifest)
}

// The hook form for a caller that holds the manifest itself. The shared
// derived_binding_check hook must accept the
// binding with its manifest. The manifest is empty for a plain binding. The
// hook value carries the kind, base_used and verified manifest digest.
@(private)
session_pair_valid :: proc(binding: ^[BINDING_BYTES]u8, bytes: ^[RECEIPT_BYTES]u8, manifest: []u8, id: u64) -> (receipt: Receipt_Data, header: rs.Header, boot: [16]u8, fingerprint: [32]u8, value: Binding_Check, ok: bool) {
 decoded, valid := decode_receipt(bytes[:])
 h, b, fp, binding_valid := decode_binding(binding[:])
 if !valid || !binding_valid || decoded.binding != binding^ || decoded.run_id != id || h.identity.run_id != id {return}
 checked, hook_ok := derived_binding_check(binding[:], manifest, h.identity.definition, fp)
 if !hook_ok {return}
 return decoded, h, b, fp, checked, true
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
session_read_observed :: proc(root: string, id: u64, observe: st.Observer, observe_ctx: rawptr, typed := false) -> (projection: Receipt_Data, reason: st.Reason) {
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
 check := Session_Read_Check{root = root_fd, host = host, binding = bfd, receipt = rfd, device = device, root_path = root, host_name = host_name, binding_size = u64(len(binding)), receipt_size = u64(len(bytes)), binding_bytes = binding, receipt_bytes = bytes, pin_fd = -1}
 receipt, info, pair_reason := session_pair_verified(host, device, &check, id)
 if pair_reason != .None {return {}, pair_reason}
 defer session_check_release(&check)
 header := info.header
 selected, summary, status := st.committed(root_fd, id, session_read_final_check, &check, observe, observe_ctx)
 if status.reason != .None {return {}, status.reason}
 if !session_stream_matches(selected, summary, header, receipt) {
  if typed {
   // Distinct reasons for the read-only session views. The CLI collapses both.
   if selected != header || summary.identity != header.identity {return {}, .Identity_Mismatch}
   if summary.revision > receipt.revision {return {}, .Stale}
  }
  return {}, .Bad_Result
 }
 return receipt, .None
}
