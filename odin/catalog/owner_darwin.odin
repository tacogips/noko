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
 copy_role: Copy_Role,
 copy_uid: u64,
 reservation: File_Identity,
}

open :: proc(root: Verified_Root, mode: Open_Mode, a: mem.Allocator) -> (Owner, Error) {
 _ = a
 return open_owner(root, mode, .Project, false)
}

init_user :: proc(root: Verified_Root) -> (Owner, Error) {
 return open_owner(root, .Init, .User, false)
}

// Copy opens only existing lock entries and takes the writer fences without
// waiting, creating lock files, or syncing directories.
open_copy :: proc(root: Verified_Root) -> (Owner, Error) {
 return open_owner(root, .Existing, .Project, true)
}

@(private)
open_owner :: proc(root: Verified_Root, mode: Open_Mode, role: Copy_Role, copy_read: bool) -> (Owner, Error) {
 result := Owner{writer_fd = -1, candidate_fd = -1, config_lock_fd = -1}
 binding, binding_valid := root_binding(root)
 if !binding_valid { return result, .Invalid_Input }
 acquire := acquire_existing_writer if copy_read else acquire_writer
 config_lock, le := acquire(root.config_fd, "catalog.authority.lock")
 if le != .None { return result, le }
 writer, err := acquire(root.store_fd, "catalog.lock")
 if err != .None { return result, failed_open(err, {config_lock}) }
 owner, opened := open_fenced_owner(root, binding, mode, role, copy_read, writer, config_lock)
 if opened != .None { return result, failed_open(opened, {writer, config_lock}) }
 return owner, .None
}

@(private)
failed_open :: proc(err: Error, release: []i32) -> Error {
 closed := true
 for fd in release {
  if posix.close(posix.FD(fd)) != .OK { closed = false }
 }
 return err if closed else .Write_Failed
}

@(private)
open_fenced_owner :: proc(root: Verified_Root, binding: Authority_Record, mode: Open_Mode,
                          role: Copy_Role, copy_read: bool, writer, config_lock: i32) -> (Owner, Error) {
 if mode == .Init {
  st: posix.stat_t
  status := posix.fstatat(posix.FD(root.config_fd), "catalog.authority", &st, {.SYMLINK_NOFOLLOW})
  if status == {} { return {}, .Invalid_Input }
  absent_errno := input_errno()^
  ENOENT :: 2
  if i32(status) != -1 || absent_errno != ENOENT { return {}, .Invalid_Input }
 }
 if copy_read {
  if e := require_clean_journal(root.store_fd); e != .None { return {}, e }
 }
 candidate, ce := open_candidate(root.store_fd, "catalog.sqlite", mode == .Init)
 if ce != .None { return {}, ce }
 owner, err := open_bound_owner(root, binding, mode, role, copy_read, writer, config_lock, &candidate)
 if err != .None { return {}, failed_open(err, {candidate.fd}) }
 return owner, .None
}

@(private)
open_bound_owner :: proc(root: Verified_Root, binding: Authority_Record, mode: Open_Mode,
                         role: Copy_Role, copy_read: bool, writer, config_lock: i32, candidate: ^Candidate) -> (Owner, Error) {
 record: Authority_Record
 err: Error
 if mode == .Init {
  record = binding
  record.identity = candidate.identity
  record.role = role
  if role == .User { record.uid = u64(posix.geteuid()) }
  record, err = publish_authority(root.config_fd, "catalog.authority", record)
  if err != .None { return {}, err }
 }
 stored, reservation_id, reservation_error := read_authority_identity(root.config_fd, "catalog.authority")
 if reservation_error != .None { return {}, reservation_error }
 if mode == .Init && stored != record { return {}, .Corrupt }
 record = stored
 if record.project_len != binding.project_len || record.store_len != binding.store_len || record.project != binding.project || record.store != binding.store { return {}, .Corrupt }
 if record.identity != candidate.identity { return {}, .Corrupt }
 if mode == .Init { _ = durability_fault("reservation-durable-v1") }
 db, de := sql_open_private(root.store_fd, "catalog.sqlite", candidate, record.authority, mode, copy_read)
 if de != .None { return {}, de }
 id, valid := validate_identity(root.store_fd, candidate.fd, "catalog.sqlite", false)
 if !valid || id != candidate.identity {
  closed := sql_close(db)
  return {}, .Corrupt if closed == .None else closed
 }
 layout, layout_error := layout_of(db)
 if layout_error != .None {
  closed := sql_close(db)
  return {}, layout_error if closed == .None else closed
 }
 // Retain the trusted binding used to validate SQLite for later transactions.
 bound_root := root
 bound_root.authority = record.authority
 return Owner{db = db, writer_fd = writer, candidate_fd = candidate.fd, config_lock_fd = config_lock, root = bound_root, identity = id, activation = layout.marker, copy_role = record.role, copy_uid = record.uid, reservation = reservation_id}, .None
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
