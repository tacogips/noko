package runstore

import "core:sys/posix"

// A successful reservation permanently fences the ID. The returned directory
// descriptor belongs to the caller. Failure after mkdir also leaves the name in
// place: it must never be removed or reused to recover from an interrupted create.
@(private)
reserve_directory :: proc(owner: ^Owner, token, id: u64) -> (fd: i32, status: Status) {
 fd = -1
 status.phase = .Reserve
 name, ok := run_name(id)
 if !ok {status.reason = .Invalid; return}
 if reason := validate_owner_binding(owner, token); reason != .None {status.reason = reason; return}
 raw: [17]u8
 copy(raw[:16], name[:])
 path := cstring(&raw[0])
 if posix.mkdirat(posix.FD(owner.root_fd), path, transmute(posix.mode_t)u16(0o700)) != .OK {
  if io_errno()^ == 17 {status.reason = .Stale} else {status.reason = .IO}
  return
 }
 // Sync the reservation before any journal can be selected. An error is not
 // permission to remove the entry or try the same ID again.
 synced := posix.fsync(posix.FD(owner.root_fd)) == .OK
 when RUNHOST_DRIVER {
  if probe_fault("run_sync") {synced = false}
 }
 if !synced {status.reason = .IO; return}
 when RUNHOST_DRIVER {probe_cut("synced_run")}
 dir := sys_openat(posix.FD(owner.root_fd), path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
 if dir < 0 {status.reason = .IO; return}
 keep := false
 defer if !keep {posix.close(dir)}
 if !private_named_binding(owner.root_fd, i32(dir), path, .Directory, owner.root_device, owner.root_uid) {
  status.reason = .Policy; return
 }
 if reason := validate_owner_binding(owner, token); reason != .None {status.reason = reason; return}
 fd = i32(dir)
 keep = true
 return
}
