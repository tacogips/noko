package runstore

import "core:sys/posix"

// The caller holds and revalidates the owner and run-directory bindings. A
// staging entry is disposable only after the selected image has passed the
// reopen barrier; it is never used as a recovery source.
@(private)
cleanup_pending :: proc(dir, selected: i32, device: u64, uid: u32, owner: ^Owner = nil, token: u64 = 0, run_id: u64 = 0, selected_validated := false, kind := Entry_Kind.Image) -> Reason {
 before: Metadata
 found := false
 for attempt in 0..=16 {
  s: posix.stat_t
  if sys_lstatat(posix.FD(dir), "pending", &s) == .OK {
   before, found = stat_metadata(s)
   if !found {return .Policy}
   break
  }
  err := io_errno()^
  if err == 2 {return .None}
  if err != 4 || attempt == 16 {return .IO}
 }
 if !found {return .IO}
 // A caller that already validated the pinned selected image in this
 // operation need not pay for a second full validation before unlinking.
 if !selected_validated {
  _, _, selected_reason := validate_selected(dir, selected, device, uid, 0, {})
  if selected_reason != .None {return selected_reason}
 }
 if !private_metadata(before, kind, device, uid, true) {return .Policy}
 fd := sys_openat(posix.FD(dir), "pending", {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
 if fd < 0 {return checked_open_error(io_errno()^, false)}
 // Pinned through the unlink and released before this returns: a failed
 // release stops the caller before it stages anything.
 reason := unlink_pinned_pending(dir, selected, i32(fd), before, device, uid, owner, token, run_id, kind)
 if !owner_close_fd(owner, i32(fd)) && reason == .None {return .IO}
 return reason
}

@(private = "file")
unlink_pinned_pending :: proc(dir, selected, fd: i32, before: Metadata, device: u64, uid: u32, owner: ^Owner, token, run_id: u64, kind: Entry_Kind) -> Reason {
 opened, ok := fd_metadata(fd)
 if !ok {return .IO}
 if !same_inode(before, opened) {return .Ownership_Lost}
 if binding_reason := named_binding_reason(dir, fd, "pending", kind, device, uid); binding_reason != .None {return binding_reason}
 if owner != nil {
  if reason := validate_owner_binding(owner, token); reason != .None {return reason}
  name, valid := run_name(run_id)
  if !valid {return .Invalid}
  raw: [17]u8
  copy(raw[:16], name[:])
  if !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, device, uid) ||
     !private_named_binding(dir, selected, "journal", kind, device, uid) ||
     !private_named_binding(dir, fd, "pending", kind, device, uid) {return .Ownership_Lost}
 }
 // The namespace is required to exclude uncooperative same-uid renamers.
 if posix.unlinkat(posix.FD(dir), "pending", {}) != .OK {return .IO}
 return .None
}
