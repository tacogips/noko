package runstore

import rs "../runstate"
import "core:mem"
import "core:sys/posix"

// Create permanently reserves the ID before selecting its first sealed image.
// Any failure after rename is indeterminate and revokes the owner and cursor.
create :: proc(owner: ^Owner, token: u64, header: rs.Header, binding: Binding, out: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Commit_Result, stamp: Stamp) {
 return create_internal(owner, token, header, binding, out, cancel, cancel_ctx)
}

// Create a watch journal with its distinct wire format. The host must
// already have sealed and synced the corresponding watch inputs.
create_watch :: proc(owner: ^Owner, token: u64, header: rs.Header, binding: Binding, out: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (Commit_Result, Stamp) {
 return create_internal(owner, token, header, binding, out, cancel, cancel_ctx, watch = true)
}

// Create a derived run. The checked seed initializer replaces the ordinary
// entry state and every other step matches create. The seed input is
// borrowed for the call only.
create_derived :: proc(owner: ^Owner, token: u64, header: rs.Header, binding: Binding, seed: rs.Seed, out: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (result: Commit_Result, stamp: Stamp) {
 checked := seed
 return create_internal(owner, token, header, binding, out, cancel, cancel_ctx, nil, nil, &checked)
}

// Private publication core for create. Package tests inject sync/selection
// failures through the seams; external callers always get native barriers.
@(private)
create_internal :: proc(owner: ^Owner, token: u64, header: rs.Header, binding: Binding, out: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, select_fn: Select_Fn = nil, sync_fn: Sync_Fn = nil, seed: ^rs.Seed = nil, watch := false) -> (result: Commit_Result, stamp: Stamp) {
 result.status.phase = .Validate
 active: ^rs.Workspace
 if owner != nil {active = owner.workspace}
 // A rejected create must not expose stale provisional output. Preserve the
 // live head if a caller mistakenly supplies it as the output buffer.
 defer if result.status.reason != .None && out != nil && out != active {mem.zero_explicit(out, size_of(rs.Workspace))}
 if reason := validate_owner_binding(owner, token); reason != .None {result.status.reason = reason; return}
 if out != nil && out == active {result.status.reason = .Invalid; return}
 // Validate the explicit format before moving the cursor or reserving the ID.
 if watch != (header.watch != .Off) ||
    (watch && (!rs.header_valid(header) || binding.contract != .V1 ||
               binding.mode != (.Window if header.watch == .Window else Image_Mode.Normal) || seed != nil)) {
  result.status.reason = .Invalid; return
 }
 invalidate_cursor(owner)
 if out == nil || binding.plan == nil || binding.identity != header.identity {result.status.reason = .Invalid; return}
 // A successful selection must be installable. Refuse before reserving the
 // identifier or publishing an image when no fresh cursor can be issued.
 if owner.cursor == max(u64) {result.status.reason = .Limit; return}
 // Only the supported format rows exist. A derived seed is a plain version one
 // run, so it never mixes with version two or a window image.
 if !watch && (!format_valid(binding.contract, binding.mode, header.monitored, header.commands) || (seed != nil && (binding.contract != .V1 || binding.mode != .Normal))) {result.status.reason = .Invalid; return}
 created: bool
 if binding.contract == .V2 {
  created = rs.create_v2(out, binding.plan, header)
 } else if seed == nil {
  created = rs.create(out, binding.plan, header)
 } else {
  created = rs.create_derived(out, binding.plan, header, seed^)
 }
 if !created {result.status.reason = .Invalid; return}
 dir, reserved := reserve_directory(owner, token, header.identity.run_id)
 if reserved.reason != .None {result.status = reserved; return}
 defer owner_release_fd(owner, dir)
 result.status.phase = .Stage
 fd, reason := create_pending(dir, owner.root_device, owner.root_uid)
 if reason != .None {result.status.reason = reason; return}
 open := true
 defer if open {_ = owner_close_fd(owner, fd)}
 summary, staged := stage_initial(fd, header, native_transfer, binding.contract, binding.mode, watch)
 if staged != .None {result.status.reason = staged; return}
 result.revision, result.digest = summary.revision, summary.digest
 result.status.phase = .Sync
 if reason = prepare_pending(dir, fd, owner.root_device, owner.root_uid, header, summary, cancel, cancel_ctx, sync_fn); reason != .None {
  if reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
  result.status.reason = reason; return
 }
 meta, ok := fd_metadata(fd)
 if !ok {result.status.reason = .IO; return}
 // Close the writer exactly once; reopen and pin the same staged inode for
 // name validation and the post-selection volume flush.
 written := owner_close_fd(owner, fd)
 open = false
 if !written {result.status.reason = .IO; return}
 pinned, pin_reason := reopen_pending(dir)
 if pin_reason != .None {
  if pin_reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
  result.status.reason = pin_reason; return
 }
 defer owner_release_fd(owner, pinned)
 current, found := fd_metadata(i32(pinned))
 name, _ := run_name(header.identity.run_id)
 raw: [17]u8
 copy(raw[:16], name[:])
 if reason = validate_owner_binding(owner, token); reason != .None {
  owner.poisoned = true; invalidate_cursor(owner); result.status.reason = reason; return
 }
 if !found || !same_inode(meta, current) || meta.size != current.size ||
    !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
    !private_named_binding(dir, i32(pinned), "pending", .Watch_Image if watch else .Image, owner.root_device, owner.root_uid) {
  owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Ownership_Lost; return
 }
 journal_absent := false
 for attempt in 0..=16 {
  js: posix.stat_t
  if sys_lstatat(posix.FD(dir), "journal", &js) == .OK {result.status.reason = .Stale; return}
  err := io_errno()^
  if err == 2 {journal_absent = true; break}
  if err != 4 || attempt == 16 {result.status.reason = .IO; return}
 }
 if !journal_absent {result.status.reason = .IO; return}
 if cancel != nil && cancel(cancel_ctx) {result.status.phase = .Select; result.status.reason = .Cancelled; return}
 result.status.phase = .Select
 chosen := select_fn != nil ? select_fn : create_select_hook()
 select_reason := chosen != nil ? chosen(dir, i32(pinned)) : native_select(dir, i32(pinned))
 if select_reason != .None {
  owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return
 }
 result.status.phase = .Acknowledge
 stamp, reason = install_cursor(owner, token, i32(posix.getpid()), out, summary)
 if reason != .None {owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return}
 owner.plan = binding.plan
 owner.recovery_required = false
 owner.paused_uncertain = false
 result.status.revision = summary.revision
 return
}
