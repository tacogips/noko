package catalog

import "core:mem"
import "core:sys/posix"

// Owner holds the writer fence and candidate descriptor until SQLite closes.
Owner :: struct {
 db: rawptr,
 quarantined: bool,
 cancel: ^u32,
 writer_fd, candidate_fd, config_lock_fd: i32,
 root: Verified_Root,
 identity: File_Identity,
 // True once the store carries the activation column and marker.
 activation: bool,
}

open :: proc(root: Verified_Root, mode: Open_Mode, a: mem.Allocator) -> (Owner, Error) {
 _ = a
 result := Owner{writer_fd = -1, candidate_fd = -1}
 binding, binding_valid := root_binding(root)
 if !binding_valid { return result, .Invalid_Input }
 config_lock, le := acquire_writer(root.config_fd, "catalog.authority.lock")
 if le != .None { return result, le }
 success := false
 defer if !success { _ = posix.close(posix.FD(config_lock)) }
 writer, err := acquire_writer(root.store_fd, "catalog.lock")
 if err != .None { return result, err }
 defer if !success { _ = posix.close(posix.FD(writer)) }
 if mode == .Init {
  st: posix.stat_t
  status := posix.fstatat(posix.FD(root.config_fd), "catalog.authority", &st, {.SYMLINK_NOFOLLOW})
  if status == {} { return result, .Invalid_Input }
  absent_errno := input_errno()^
  ENOENT :: 2
  if i32(status) != -1 || absent_errno != ENOENT { return result, .Invalid_Input }
 }
 candidate, ce := open_candidate(root.store_fd, "catalog.sqlite", mode == .Init)
 if ce != .None { return result, ce }
 defer if !success { _ = posix.close(posix.FD(candidate.fd)) }
 record: Authority_Record
 if mode == .Init {
  record = binding
  record.identity = candidate.identity
  record, err = publish_authority(root.config_fd, "catalog.authority", record)
 } else {
  record, err = read_authority(root.config_fd, "catalog.authority")
 }
 if err != .None { return result, err }
 if record.project_len != binding.project_len || record.store_len != binding.store_len || record.project != binding.project || record.store != binding.store { return result, .Corrupt }
 if record.identity != candidate.identity { return result, .Corrupt }
 if mode == .Init { _ = durability_fault("reservation-durable-v1") }
 db, de := sql_open_private(root.store_fd, "catalog.sqlite", &candidate, record.authority, mode)
 if de != .None { return result, de }
 id, valid := validate_identity(root.store_fd, candidate.fd, "catalog.sqlite", false)
 if !valid || id != candidate.identity { _ = sql_close(db); return result, .Corrupt }
 layout, layout_error := layout_of(db)
 if layout_error != .None { _ = sql_close(db); return result, layout_error }
 // Retain the trusted binding used to validate SQLite for later transactions.
 bound_root := root
 bound_root.authority = record.authority
 success = true
 return Owner{db = db, writer_fd = writer, candidate_fd = candidate.fd, config_lock_fd = config_lock, root = bound_root, identity = id, activation = layout.marker}, .None
}

// What a checked close left behind. The zero value keeps the owner.
Close_State :: enum u8 {
 Retained, // SQLite is still open and every descriptor is still held
 Cleanup_Failed, // the owner is consumed, a descriptor release reported an error
 Closed,
}

// Closes SQLite, then releases the candidate and both lock descriptors. The
// owner is consumed unless the state is Retained, which a caller may retry.
close_checked :: proc(o: ^Owner) -> (state: Close_State, err: Error) {
 return close_with(o, release_descriptor, nil)
}

// Fails only while the owner is retained. A descriptor error after SQLite has
// closed leaves nothing to retry, so callers that need it use close_checked.
close :: proc(o: ^Owner) -> Error {
 state, err := close_checked(o)
 return err if state == .Retained else .None
}

@(private)
release_descriptor :: proc(fd: i32, data: rawptr) -> bool {
 return posix.close(posix.FD(fd)) == .OK
}

// release is the seam of the tests. It is called once per descriptor.
@(private)
close_with :: proc(o: ^Owner, release: proc(fd: i32, data: rawptr) -> bool, data: rawptr) -> (state: Close_State, err: Error) {
 if o == nil || o.db == nil { return .Retained, .Invalid_Input }
 if e := sql_close(o.db); e != .None { return .Retained, e }
 // SQLite is gone: every fence is released, whatever the earlier ones report.
 candidate := release(o.candidate_fd, data)
 writer := release(o.writer_fd, data)
 config_lock := release(o.config_lock_fd, data)
 o^ = Owner{writer_fd = -1, candidate_fd = -1}
 if !candidate || !writer || !config_lock { return .Cleanup_Failed, .Write_Failed }
 return .Closed, .None
}
