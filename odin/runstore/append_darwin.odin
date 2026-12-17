package runstore

import rs "../runstate"
import "core:mem"
import "core:sys/posix"

// Append publishes only the exact transition recomputed from the live cursor.
// On an indeterminate selection the owner is poisoned; reopening is required.
append :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, binding: Binding, sample: rs.Sample, command: rs.Command, record: rs.Record, reader: Result_Reader, ctx: rawptr, scratch: ^rs.Workspace) -> (result: Commit_Result, successor: Stamp) {
 active: ^rs.Workspace
 if owner != nil {active = owner.workspace}
 defer if result.status.reason != .None && scratch != nil && scratch != current && scratch != active {mem.zero_explicit(scratch, size_of(rs.Workspace))}
 if command.event.op == .Recover || command.event.reason == .Exhausted {result.status = {reason = .Invalid, phase = .Validate}; return}
 return append_internal(owner, token, stamp, current, binding, sample, command, record, reader, ctx, scratch, false)
}

@(private)
append_internal :: proc(owner: ^Owner, token: u64, stamp: Stamp, current: ^rs.Workspace, binding: Binding, sample: rs.Sample, command: rs.Command, record: rs.Record, reader: Result_Reader, ctx: rawptr, scratch: ^rs.Workspace, recovery: bool) -> (result: Commit_Result, successor: Stamp) {
 result.status.phase = .Validate
 active: ^rs.Workspace
 if owner != nil {active = owner.workspace}
 defer if result.status.reason != .None {
  // A failure never publishes a successor, even when scratch aliases a
  // protected workspace and therefore must not be wiped.
  successor = {}
  if scratch != nil && scratch != current && scratch != active {mem.zero_explicit(scratch, size_of(rs.Workspace))}
 }
 if reason := validate_owner_binding(owner, token); reason != .None {result.status.reason = reason; return}
 if !cursor_valid(owner, token, i32(posix.getpid()), stamp, current) {result.status.reason = .Stale; return}
 if binding.plan == nil || binding.plan != owner.plan {result.status.reason = .Invalid; return}
 if owner.cursor == max(u64) {result.status.reason = .Limit; return}
 if owner.recovery_required && !recovery && !(command.event.op == .Stop && command.event.reason == .Clock_Lost) {result.status.reason = .Invalid; return}
 dir, opened := open_run_directory(owner, token, stamp.identity.run_id)
 if opened.reason != .None {result.status = opened; return}
 defer if result.status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
 defer posix.close(posix.FD(dir))
 source, reason := open_selected_image(dir, owner.root_device, owner.root_uid)
 if reason != .None {result.status.reason = reason; return}
 defer posix.close(posix.FD(source))
 header, selected, valid := validate_selected(dir, source, owner.root_device, owner.root_uid, 0, {})
 if valid != .None {result.status.reason = valid; return}
 if header != current.header {result.status.reason = .Identity_Mismatch; return}
 if reason = compare_head(stamp, selected); reason != .None {result.status.reason = reason; return}
 if reason = validate_append_transition(current, binding, sample, command, record, reader, ctx, scratch); reason != .None {result.status.reason = reason; return}
 meta, ok := fd_metadata(source)
 if !ok {result.status.reason = .IO; return}
 if reason = cleanup_pending(dir, source, owner.root_device, owner.root_uid, owner, token, stamp.identity.run_id); reason != .None {
  if reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
  result.status.reason = reason; return
 }
 result.status.phase = .Stage
 fd, created := create_pending(dir, owner.root_device, owner.root_uid)
 if created != .None {result.status.reason = created; return}
 writer_open := true
 defer if writer_open {posix.close(posix.FD(fd))}
 summary, staged := stage_append(source, fd, meta.size, selected, record, native_transfer)
 if staged != .None {result.status.reason = staged; return}
 result.revision, result.digest = summary.revision, summary.digest
 result.status.phase = .Sync
 if reason = prepare_pending(dir, fd, owner.root_device, owner.root_uid, header, summary); reason != .None {
  if reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
  result.status.reason = reason; return
 }
 candidate, found := fd_metadata(fd)
 if !found {result.status.reason = .IO; return}
 closed := posix.close(posix.FD(fd))
 writer_open = false
 if closed != .OK {result.status.reason = .IO; return}
 pinned, pin_reason := reopen_pending(dir)
 if pin_reason != .None {
  if pin_reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
  result.status.reason = pin_reason; return
 }
 defer posix.close(posix.FD(pinned))
 pinned_meta, pinned_ok := fd_metadata(i32(pinned))
 name, _ := run_name(stamp.identity.run_id)
 raw: [17]u8
 copy(raw[:16], name[:])
 if reason = validate_owner_binding(owner, token); reason != .None {
  owner.poisoned = true; invalidate_cursor(owner); result.status.reason = reason; return
 }
 if !cursor_valid(owner, token, i32(posix.getpid()), stamp, current) || !pinned_ok || !same_inode(candidate, pinned_meta) || candidate.size != pinned_meta.size ||
    !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
    !private_named_binding(dir, source, "journal", .Image, owner.root_device, owner.root_uid) ||
    !private_named_binding(dir, i32(pinned), "pending", .Image, owner.root_device, owner.root_uid) {
  owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Ownership_Lost; return
 }
 result.status.phase = .Select
 if posix.renameat(posix.FD(dir), "pending", posix.FD(dir), "journal") != .OK {
  owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return
 }
 if posix.fsync(posix.FD(dir)) != .OK || posix.fcntl(posix.FD(pinned), transmute(posix.FCNTL_Cmd)i32(51)) != 0 {
  owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return
 }
 result.status.phase = .Acknowledge
 successor, reason = install_cursor(owner, token, i32(posix.getpid()), scratch, summary)
 if reason != .None {owner.poisoned = true; invalidate_cursor(owner); result.status.reason = .Unknown_Commit; return}
 owner.plan = binding.plan
 result.status.revision = summary.revision
 return
}
