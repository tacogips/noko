#+build darwin
package runhost

import rs "../runstate"
import st "../runstore"
import sd "../sessiondiff"
import ss "../sessionstatus"
import "base:runtime"
import "core:sys/posix"
import "core:mem"
import fr "../flowrun"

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
 // Kept only by the CLI status and launch receipt read. The ordinary
 // session reader still refuses catalog bindings.
 catalog_snapshot: [CATALOG_SNAPSHOT_MAX]u8,
 catalog_n: int,
 catalog_revision: [32]u8,
 // Derived children carry the pinned lineage manifest, absent otherwise. The
 // two are exclusive: a plan binding has a pin and no manifest, a derived
 // binding has a manifest and no pin.
 manifest: Pinned_Manifest,
 value: Binding_Check, // the shared hook result, set by session_pair_verified
 // Durable framing contract from the hashed binding header, set by
 // session_pair_verified. Zero is version one.
 contract: st.Contract,
}

// Rechecks the Plan_1 instance pin by descriptor and by name.
@(private)
instance_pin_final_ok :: proc(host, pin_fd: i32, device: u64, want: [32]u8, checked_close := false) -> bool {
 _, _, _, ps, _, _, pok := fd_meta(pin_fd)
 got: [32]u8
 fd, r := session_open_file(host, INSTANCE_PIN_NAME, device, got[:])
 closed := release_slot({}, &fd)
 return (!checked_close || closed) && pok && ps == 32 && r == .None && got == want &&
  file_binding_size_ok(host, INSTANCE_PIN_NAME, pin_fd, device, 32)
}

@(private)
session_catalog_material_unchanged :: proc(c: ^Session_Read_Check) -> bool {
 if c.catalog_n == 0 {return true}
 snapshot: [CATALOG_SNAPSHOT_MAX]u8
 sfd, n, reason := open_private_file(c.host, SNAPSHOT_FILE_NAME, snapshot[:], c.catalog_n, c.device)
 if reason != .None {return false}
 snapshot_closed := posix.close(posix.FD(sfd)) == .OK
 if !snapshot_closed || n != c.catalog_n || snapshot != c.catalog_snapshot {return false}
 a := context.allocator
 source, err := make([]u8, fr.MAX_INPUT_BYTES, a)
 if err != nil {return false}
 defer {
  mem.zero_slice(source)
  delete(source, a)
 }
 fd, used, source_reason := open_private_file(c.host, "source", source, 0, c.device)
 if source_reason != .None {return false}
 source_closed := posix.close(posix.FD(fd)) == .OK
 return source_closed && used > 0 && sha256(source[:used]) == c.catalog_revision
}

@(private)
session_read_final_check :: proc "contextless" (ctx: rawptr) -> bool {
 context = runtime.default_context()
 c := (^Session_Read_Check)(ctx)
 return session_read_final(c)
}

@(private)
session_read_final :: proc(c: ^Session_Read_Check, checked_close := false) -> bool {
 if c == nil {return false}
 _, _, _, bs, _, _, bok := fd_meta(c.binding)
 _, _, _, rs, _, _, rok := fd_meta(c.receipt)
 binding: [BINDING_BYTES]u8
 receipt: [RECEIPT_BYTES]u8
 bfd, br := session_open_file(c.host, "binding", c.device, binding[:])
 binding_closed := release_slot({}, &bfd)
 rfd, rr := session_open_file(c.host, "receipt", c.device, receipt[:])
 receipt_closed := release_slot({}, &rfd)
 pin_ok := !c.has_pin || instance_pin_final_ok(c.host, c.pin_fd, c.device, c.pin_bytes, checked_close)
 return (!checked_close || (binding_closed && receipt_closed)) && pin_ok && session_catalog_material_unchanged(c) && bok && rok && bs == c.binding_size && rs == c.receipt_size &&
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
 // Owned apart from the result, which every refusal overwrites with -1.
 opened := i32(sys_openat(posix.FD(dir), cname_of(&buf), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
 if opened < 0 {
  if rh_errno()^ == ENOENT {return -1, .Missing}
  return -1, .Policy
 }
 keep := false
 defer if !keep {posix.close(posix.FD(opened))}
 if !file_binding_ok(dir, name, opened, device) {return -1, .Policy}
 _, _, _, size, _, _, ok := fd_meta(opened)
 if !ok || size != u64(len(dst)) {return -1, .Bad_Result}
 n, read_ok := read_exact_fd(opened, dst)
 if !read_ok || n != len(dst) {return -1, .IO}
 _, _, _, final_size, _, _, final_ok := fd_meta(opened)
 _, _, _, named_size, _, _, named_ok, found := named_meta(dir, cname_of(&buf))
 if !final_ok || !named_ok || !found || final_size != u64(len(dst)) || named_size != final_size || !file_binding_ok(dir, name, opened, device) {return -1, .Policy}
 keep = true
 return opened, .None
}

// The confirmed-receipt decision shared by `noko session status` and the
// runtime GraphQL host: a receipt is confirmed only when session_read accepts
// it, and this projection is the only data either surface derives from it.
// `terminal` is false for a confirmed nonterminal head; otherwise `cause` is
// the static CLI cause name. Nothing here depends on request or store bytes.
Session_Status :: ss.Session_Status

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
session_pair_verified :: proc(host: i32, device: u64, check: ^Session_Read_Check, id: u64, allow_catalog := false, checked_close := false) -> (receipt: Receipt_Data, info: Binding_Info, reason: st.Reason) {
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
 binfo: Binding_Info
 pin: Maybe([32]u8)
 if allow_catalog && catalog_binding_kind(check.binding_bytes[:]) != .Invalid {
  bound, instance, n, vr := read_catalog_binding(host, device, check.binding_bytes[:], &check.catalog_snapshot, checked_close)
  if vr != .None {return {}, {}, vr}
  binfo, pin = bound, instance
  check.catalog_n, check.catalog_revision = n, bound.header.identity.definition
  check.contract = .V1
 } else {
  vr: st.Reason
  binfo, pin, vr = verify_binding(host, device, check.binding_bytes[:])
  if vr != .None {return {}, {}, vr}
  // Only the plain legacy binding carries the version two contract.
  _, _, _, contract, contract_ok := decode_binding_contract(check.binding_bytes[:])
  if !contract_ok || (contract == .V2 && !contract_v2_binding_ok(binfo)) {return {}, {}, .Bad_Result}
  check.contract = contract
 }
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

// Version two pairs only with the plain legacy binding. Plan, derived, model,
// profile and monitored bindings never carry it.
@(private)
contract_v2_binding_ok :: proc(info: Binding_Info) -> bool {
 return info.kind == .Ordinary && info.version == .Legacy && !info.header.monitored
}

// The hook form for a caller that holds the manifest itself. The shared
// derived_binding_check hook must accept the
// binding with its manifest. The manifest is empty for a plain binding. The
// hook value carries the kind, base_used and verified manifest digest. A
// derived child is always version one.
@(private)
session_pair_valid_hook :: proc(binding: ^[BINDING_BYTES]u8, bytes: ^[RECEIPT_BYTES]u8, manifest: []u8, id: u64) -> (receipt: Receipt_Data, header: rs.Header, boot: [16]u8, fingerprint: [32]u8, value: Binding_Check, ok: bool) {
 decoded, valid := decode_receipt(bytes[:])
 h, b, fp, c, binding_valid := decode_binding_contract(binding[:])
 if !valid || !binding_valid || decoded.binding != binding^ || decoded.run_id != id || h.identity.run_id != id {return}
 if c != .V1 {return}
 checked, hook_ok := derived_binding_check(binding[:], manifest, h.identity.definition, fp)
 if !hook_ok {return}
 return decoded, h, b, fp, checked, true
}

// The legacy form that also reports the contract. The contract comes from the
// hashed header. Version two never pairs with any binding but the plain one.
@(private)
session_pair_valid_contract :: proc(binding: ^[BINDING_BYTES]u8, bytes: ^[RECEIPT_BYTES]u8, id: u64) -> (receipt: Receipt_Data, header: rs.Header, boot: [16]u8, fingerprint: [32]u8, contract: st.Contract, ok: bool) {
 decoded, valid := decode_receipt(bytes[:])
 h, b, fp, c, binding_valid := decode_binding_contract(binding[:])
 if !valid || !binding_valid || decoded.binding != binding^ || decoded.run_id != id || h.identity.run_id != id {return}
 kind, version := binding_class(binding[:])
 if c == .V2 && (kind != .Ordinary || version != .Legacy || h.monitored) {return}
 // A dynamic fan-out binding carries the plan policy and never pairs as legacy.
 if h.dynamic_items {return}
 if _, matched := policy_rule(h.identity.policy, fp, b, h.limit, h.start_ms, h.deadline_ms, h.stall_ms); !matched {return}
 return decoded, h, b, fp, c, true
}

// Two explicit forms. The manifest form has four arguments, the contract form
// has three.
session_pair_valid :: proc{session_pair_valid_hook, session_pair_valid_contract}

// The selected stream must be exactly the one the receipt and binding name,
// framed under the contract the authenticated binding declares.
@(private)
session_stream_matches_contract :: proc(selected: rs.Header, summary: st.Summary, header: rs.Header, receipt: Receipt_Data, contract: st.Contract) -> bool {
 return selected == header && summary.identity == header.identity && summary.revision == receipt.revision && summary.digest == receipt.chain && summary.terminal == receipt.terminal && summary.contract == contract && summary.mode == .Normal
}

// Version one form for callers that only handle legacy framing.
@(private)
session_stream_matches_v1 :: proc(selected: rs.Header, summary: st.Summary, header: rs.Header, receipt: Receipt_Data) -> bool {
 return session_stream_matches_contract(selected, summary, header, receipt, .V1)
}

session_stream_matches :: proc{session_stream_matches_contract, session_stream_matches_v1}

// Provisional checked fold shared by status and event reads. It sees every
// record, also outside a requested page, then forwards to the caller.
@(private)
Read_Fold :: struct {
 fold: sd.Fold,
 next: st.Observer,
 ctx: rawptr,
}

@(private)
read_fold_observe :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
 r := (^Read_Fold)(ctx)
 if r == nil {return}
 _ = sd.fold_step(&r.fold, revision, record)
 if r.next != nil {r.next(r.ctx, revision, digest, record)}
}

// Read a receipt only when it identifies the selected committed journal.
session_read :: proc(root: string, id: u64) -> (projection: Receipt_Data, reason: st.Reason) {
 return session_read_observed(root, id, nil, nil)
}

// Confirmed stream walks of this thread, for tests.
when ODIN_TEST {
 @(private, thread_local)
 session_stream_walks: int
}

// The one confirmed read. The optional observer is private and synchronous. It
// sees each validated frame and its data counts only when this returns None.
@(private)
session_read_observed :: proc(root: string, id: u64, observe: st.Observer, observe_ctx: rawptr, typed := false, allow_catalog := false, exact_catalog: ^Desktop_Catalog_Pin = nil, instance_parent: Instance_Root_Pin = {}) -> (projection: Receipt_Data, reason: st.Reason) {
 if id == 0 {return {}, .Invalid}
 root_fd, device, inode, rr := walk_instance_root(root, instance_parent)
 if rr != .None {return {}, rr}
 defer close_fd(root_fd)
 if exact_catalog != nil && (exact_catalog.device != device || exact_catalog.inode != inode) {return {}, .Identity_Mismatch}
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
 if watch_binding_mode(binding[:]) != .Off {
  read := Watch_Readback{check = &check, observe = observe, observe_ctx = observe_ctx}
  r := watch_read_projection(&read, id, context.allocator)
  return read.receipt, r
 }
 receipt, info, pair_reason := session_pair_verified(host, device, &check, id, allow_catalog)
 if pair_reason != .None {return {}, pair_reason}
 defer session_check_release(&check)
 if exact_catalog != nil {
  key, decoded := catalog_snapshot_decode(check.catalog_snapshot[:check.catalog_n])
  if !decoded || key != exact_catalog.key || check.catalog_revision != exact_catalog.plan.revision ||
     check.pin_bytes != exact_catalog.plan.instance {return {}, .Identity_Mismatch}
 }
 header := info.header
 contract := check.contract
 fingerprint := info.fingerprint
 // A derived child folds by its verified manifest, which covers its grant.
 if check.value.kind == .Derived {fingerprint = check.value.manifest}
 // A monitored run is version one only and may carry Replace_Reserve, which
 // the checked fold refuses. It reads without the fold, as before the join.
 if header.monitored {
  if contract == .V2 {return {}, .Bad_Result}
  when ODIN_TEST {session_stream_walks += 1}
  selected, summary, status := st.committed(root_fd, id, session_read_final_check, &check, observe, observe_ctx)
  if status.reason != .None {return {}, status.reason}
  if !session_stream_matches(selected, summary, header, receipt, contract) {return {}, session_mismatch_reason(selected, summary, header, receipt, typed)}
  return receipt, .None
 }
 tracker, tracker_err := new(Read_Fold)
 if tracker_err != nil {return {}, .IO}
 defer free(tracker)
 kind := u8(info.kind) if check.catalog_n != 0 else binding_kind(&binding)
 policy := sd.Policy{kind = kind, fingerprint = fingerprint, limit = header.limit, deadline_ms = header.deadline_ms, stall_ms = header.stall_ms}
 if !sd.fold_init_contract(&tracker.fold, header, policy, contract == .V2, check.value.base_used) {return {}, .Bad_Result}
 tracker.next, tracker.ctx = observe, observe_ctx
 when ODIN_TEST {session_stream_walks += 1}
 selected, summary, status := st.committed(root_fd, id, session_read_final_check, &check, read_fold_observe, tracker)
 if status.reason != .None {return {}, status.reason}
 if !session_stream_matches(selected, summary, header, receipt, contract) {return {}, session_mismatch_reason(selected, summary, header, receipt, typed)}
 if _, folded := sd.fold_finish(&tracker.fold, summary.terminal, summary.revision); !folded {return {}, .Bad_Result}
 return receipt, .None
}

// Distinct reasons for the read-only session views. The CLI collapses both.
@(private)
session_mismatch_reason :: proc(selected: rs.Header, summary: st.Summary, header: rs.Header, receipt: Receipt_Data, typed: bool) -> st.Reason {
 if typed {
  if selected != header || summary.identity != header.identity {return .Identity_Mismatch}
  if summary.revision > receipt.revision {return .Stale}
 }
 return .Bad_Result
}

// The exact binding of a reserved default desktop run. Recovery never infers
// ownership from the default run number on its own.
Desktop_Catalog_Pin :: struct {
 device, inode: u64,
 key: Catalog_Coord,
 plan: Plan_Pin,
}

desktop_catalog_receipt :: proc(root: string, id: u64, pin: Desktop_Catalog_Pin) -> (Pinned_Terminal, bool) {
 pin := pin
 receipt, reason := session_read_observed(root, id, nil, nil, allow_catalog = true, exact_catalog = &pin)
 if reason != .None {return {end = .Unconfirmed}, false}
 return {pinned_end(receipt.terminal.cause), receipt.terminal.cause, receipt.revision, receipt.chain}, true
}
