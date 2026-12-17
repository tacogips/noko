package runstore

import rs "../runstate"
import "core:sys/posix"

// Inspect returns structural metadata only; it never grants a replay cursor.
// A zero checkpoint revision disables the optional checkpoint comparison.
inspect :: proc(owner: ^Owner, token: u64, identity: rs.Identity, checkpoint_revision: u64, checkpoint: Digest, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (summary: Summary, status: Status) {
 status.phase = .Read
 dir, opened := open_run_directory(owner, token, identity.run_id)
 if opened.reason != .None {return {}, opened}
 defer if status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
 defer posix.close(posix.FD(dir))
 fd, reason := open_selected_image(dir, owner.root_device, owner.root_uid)
 if reason != .None {status.reason = reason; return}
 defer posix.close(posix.FD(fd))
 status.phase = .Validate
 header, result, valid := validate_selected(dir, fd, owner.root_device, owner.root_uid, checkpoint_revision, checkpoint, cancel, cancel_ctx)
 if valid != .None {status.reason = valid; return}
 if header.identity != identity {status.reason = .Identity_Mismatch; return}
 if reason = validate_owner_binding(owner, token); reason != .None {status.reason = reason; return}
 name, _ := run_name(identity.run_id)
 raw: [17]u8
 copy(raw[:16], name[:])
 if !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
    !private_named_binding(dir, fd, "journal", .Image, owner.root_device, owner.root_uid) {
  status.reason = .Ownership_Lost
  return
 }
 if cancel != nil && cancel(cancel_ctx) {status.reason = .Cancelled; return}
 summary = result
 status.revision = result.revision
 return
}
