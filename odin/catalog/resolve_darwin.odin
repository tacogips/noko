package catalog

// Read only batch resolution of workflow ids against live heads.
//
// This path is independent from open(). It takes existing fence files with
// shared locks and never creates them. It opens SQLite read only and reads the
// whole batch in one transaction. It refuses a store that needs recovery. It
// never initializes, migrates, repairs or creates anything.

import "core:mem"
import "core:sys/posix"
import fp "../flowplan"

@(private)
SQLITE_OPEN_READONLY :: 1

// Unresolved is the zero value and is never a decision.
Reference_State :: enum u8 {
 Unresolved,
 Live,
 Absent,
 Deactivated,
 Refused, // live, but not admissible without inputs or grants
}

// Test hook for the package tests. Production passes the zero value.
@(private)
Resolve_Hooks :: struct {
 before_close: proc(db: rawptr, data: rawptr),
 data:         rawptr,
}

@(private)
read_fence :: proc(parent: i32, name: cstring) -> (i32, Error) {
 fd := i32(posix.openat(posix.FD(parent), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
 if fd < 0 { return -1, .Missing }
 _, ok := validate_identity(parent, fd, name, false)
 if !ok { _ = posix.close(posix.FD(fd)); return -1, .Corrupt }
 if flock(fd, LOCK_SH | LOCK_NB) != 0 { _ = posix.close(posix.FD(fd)); return -1, .Busy }
 return fd, .None
}

// A journal or a write ahead log means the database is not self contained.
@(private)
sidecars_absent :: proc(store: i32) -> bool {
 names := [3]cstring{"catalog.sqlite-journal", "catalog.sqlite-wal", "catalog.sqlite-shm"}
 for name in names {
  st: posix.stat_t
  if posix.fstatat(posix.FD(store), name, &st, {.SYMLINK_NOFOLLOW}) == {} { return false }
  if input_errno()^ != 2 { return false }
 }
 return true
}

// The header must declare the rollback journal format.
@(private)
rollback_format :: proc(fd: i32) -> bool {
 header: [20]u8
 used := 0
 for used < len(header) {
  left := len(header) - used
  n := posix.pread(posix.FD(fd), raw_data(header[used:]), uint(left), posix.off_t(used))
  if n <= 0 { return false }
  used += int(n)
 }
 return header[18] == 1 && header[19] == 1
}

@(private)
read_only_setup :: proc(db: rawptr, authority: [16]u8) -> Error {
 if sqlite3_db_readonly(db, "main") != 1 { return .Unsupported }
 if sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") != 1 {
  extension: i32
  if sqlite3_db_config(db, SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION, i32(0), &extension) != SQLITE_OK || extension != 0 { return .Unsupported }
 }
 defensive: i32
 if sqlite3_db_config(db, SQLITE_DBCONFIG_DEFENSIVE, i32(1), &defensive) != SQLITE_OK || defensive != 1 { return .Unsupported }
 _ = sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 2*1024*1024)
 if sqlite3_limit(db, SQLITE_LIMIT_LENGTH, -1) != 2*1024*1024 { return .Unsupported }
 settings := [3]cstring{"PRAGMA trusted_schema=OFF", "PRAGMA query_only=ON", "PRAGMA temp_store=MEMORY"}
 for setting in settings {
  if sql_execute(db, setting) != .None { return .Unsupported }
 }
 if sql_scalar(db, "PRAGMA trusted_schema", 0) != .None || sql_scalar(db, "PRAGMA query_only", 1) != .None { return .Corrupt }
 if sql_scalar(db, "PRAGMA busy_timeout=0", 0) != .None { return .Unsupported }
 if sql_execute(db, "BEGIN") != .None { return .Busy }
 if sql_scalar(db, "PRAGMA application_id", 1313819467) != .None { return .Corrupt }
 if e := sql_check_authority(db, authority); e != .None { return e }
 if sql_scalar(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('meta','heads','history','content','receipts','receipt_items')", 6) != .None { return .Corrupt }
 if sql_scalar(db, "SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','view') OR (type='table' AND name NOT IN ('meta','heads','history','content','receipts','receipt_items'))", 0) != .None { return .Corrupt }
 if sql_scalar(db, "SELECT CASE WHEN high_water=(SELECT count(*) FROM receipts) AND high_water=coalesce((SELECT max(commit_id) FROM receipts),0) THEN 1 ELSE 0 END FROM meta WHERE singleton=1", 1) != .None { return .Corrupt }
 return .None
}

@(private)
resolve_one :: proc(o: ^Owner, id: string, a: mem.Allocator) -> (Reference_State, Error) {
 // No head can exist under an id that the catalog cannot store.
 if !valid_id(id) { return .Absent, .None }
 head, exists, he := query_head(o, id)
 if he != .None { return .Unresolved, he }
 if !exists { return .Absent, .None }
 if !head.live { return .Deactivated, .None }
 plan: fp.Plan
 snapshot, e := load_snapshot(o, head.key, a, &plan)
 #partial switch e {
 case .None:
 case .Invalid_Input, .Unauthorized, .Unsupported, .Conflict:
  return .Refused, .None
 case .Missing:
  return .Unresolved, .Damaged_Snapshot
 case:
  return .Unresolved, e
 }
 defer release_snapshot(&snapshot)
 if snapshot.kind == .Delete { return .Unresolved, .Damaged_Snapshot }
 fp.release(&plan)
 return .Live, .None
}

@(private)
resolve_batch :: proc(o: ^Owner, ids: []string, states: []Reference_State, a: mem.Allocator) -> Error {
 for id, i in ids {
  state, e := resolve_one(o, id, a)
  if e != .None { return e }
  states[i] = state
 }
 return .None
}

// The caller holds the open database and closes it on every outcome.
@(private)
read_opened :: proc(db: rawptr, root: Verified_Root, authority: [16]u8, fd: i32, identity: File_Identity, ids: []string, states: []Reference_State, a: mem.Allocator) -> Error {
 after, still := validate_identity(root.store_fd, fd, "catalog.sqlite", false)
 if !still || after != identity { return .Corrupt }
 if e := read_only_setup(db, authority); e != .None { return e }
 bound := root
 bound.authority = authority
 owner := Owner{db = db, writer_fd = -1, candidate_fd = -1, config_lock_fd = -1, root = bound, identity = identity}
 batch := resolve_batch(&owner, ids, states, a)
 ended := sql_rollback(db)
 if batch != .None { return batch }
 if ended != .None { return .Unknown }
 after, still = validate_identity(root.store_fd, fd, "catalog.sqlite", false)
 if !still || after != identity || !sidecars_absent(root.store_fd) { return .Corrupt }
 return .None
}

@(private)
read_batch :: proc(root: Verified_Root, ids: []string, states: []Reference_State, a: mem.Allocator, hooks: Resolve_Hooks) -> Error {
 binding, valid := root_binding(root)
 if !valid { return .Invalid_Input }
 config_lock, le := read_fence(root.config_fd, "catalog.authority.lock")
 if le != .None { return le }
 defer _ = posix.close(posix.FD(config_lock))
 writer, we := read_fence(root.store_fd, "catalog.lock")
 if we != .None { return we }
 defer _ = posix.close(posix.FD(writer))
 record, re := read_authority(root.config_fd, "catalog.authority")
 if re != .None { return re }
 if record.project_len != binding.project_len || record.store_len != binding.store_len || record.project != binding.project || record.store != binding.store { return .Corrupt }
 if !sidecars_absent(root.store_fd) { return .Busy }

 candidate := Candidate{fd = -1}
 candidate.fd = i32(posix.openat(posix.FD(root.store_fd), "catalog.sqlite", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
 if candidate.fd < 0 { return .Missing }
 // The candidate stays open until SQLite has closed.
 keep_candidate := false
 defer if !keep_candidate { _ = posix.close(posix.FD(candidate.fd)) }
 identity, identified := validate_identity(root.store_fd, candidate.fd, "catalog.sqlite", false)
 if !identified || identity != record.identity { return .Corrupt }
 if posix.fcntl(posix.FD(candidate.fd), posix.FCNTL_Cmd(F_GETPATH), rawptr(&candidate.path[0])) != 0 { return .Invalid_Input }
 if !rollback_format(candidate.fd) { return .Unsupported }
 if sqlite3_libversion_number() < 3037000 { return .Unsupported }

 db: rawptr
 if sqlite3_open_v2(cstring(&candidate.path[0]), &db, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
  if db != nil { _ = sql_close(db) }
  return .Write_Failed
 }
 outcome := read_opened(db, root, record.authority, candidate.fd, identity, ids, states, a)
 if hooks.before_close != nil { hooks.before_close(db, hooks.data) }
 if sql_close(db) != .None {
  keep_candidate = true
  return .Write_Failed
 }
 return outcome
}

@(private)
resolve_references_with :: proc(root: Verified_Root, ids: []string, states: []Reference_State, a: mem.Allocator, hooks: Resolve_Hooks) -> Error {
 if len(ids) != len(states) { return .Invalid_Input }
 mem.zero_slice(states)
 e := read_batch(root, ids, states, a, hooks)
 // A failed batch publishes no state, whatever failed.
 if e != .None { mem.zero_slice(states) }
 return e
}

// states[i] receives the state of ids[i]. Every entry is resolved in order,
// including repeated ids. On any error every entry is Unresolved. The caller
// holds read authority established by the root.
resolve_references :: proc(root: Verified_Root, ids: []string, states: []Reference_State, a: mem.Allocator) -> Error {
 return resolve_references_with(root, ids, states, a, {})
}
