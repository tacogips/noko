package catalog

import "core:mem"
import "core:sys/posix"

// Read-only view of the published heads of one existing catalog. Nothing here
// creates, repairs, syncs or writes a store. See
// docs/migration/noko-specialist-catalog.md.

foreign import reader_sqlite "../../vendor/hako/.raven/libhako_sqlite.a"
foreign reader_sqlite {
 @(link_name="sqlite3_open_v2") reader_sqlite_open :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
}

Published_Entry :: struct {
 id: [MAX_ID_BYTES]u8,
 id_len: int,
 revision: Digest,
 sequence, commit: i64,
}

// entries is owned by allocator and ordered by binary ID.
Published_Set :: struct {
 entries: []Published_Entry,
 count: int,
 authority: [16]u8,
 commit: i64,
 allocator: mem.Allocator,
}

release_published :: proc(s: ^Published_Set) {
 if s == nil { return }
 if s.entries != nil { delete(s.entries, s.allocator) }
 s^ = {}
}

// Only a live, user-owned and unclaimed head may be published.
publishable :: proc(head: Head) -> bool {
 return head.live && head.user_owned && !head.claimed
}

// open_reader binds an initialized catalog for reading. Existing lock files are
// fenced shared, so writers are excluded until close. A leftover journal means
// recovery is required and returns Unknown. Release with close.
open_reader :: proc(root: Verified_Root, definition_layout := false) -> (Owner, Error) {
 result := Owner{writer_fd = -1, candidate_fd = -1, config_lock_fd = -1}
 binding, binding_valid := root_binding(root)
 if !binding_valid { return result, .Invalid_Input }
 config_lock, le := acquire_reader_fence(root.config_fd, "catalog.authority.lock")
 if le != .None { return result, le }
 success := false
 defer if !success { _ = posix.close(posix.FD(config_lock)) }
 writer, we := acquire_reader_fence(root.store_fd, "catalog.lock")
 if we != .None { return result, we }
 defer if !success { _ = posix.close(posix.FD(writer)) }
 if e := require_clean_journal(root.store_fd); e != .None { return result, e }
 candidate := Candidate{fd = i32(posix.openat(posix.FD(root.store_fd), "catalog.sqlite", {.NOFOLLOW, .CLOEXEC}, {}))}
 if candidate.fd < 0 { return result, .Missing }
 defer if !success { _ = posix.close(posix.FD(candidate.fd)) }
 identity, valid := validate_identity(root.store_fd, candidate.fd, "catalog.sqlite", false)
 if !valid { return result, .Corrupt }
 candidate.identity = identity
 if posix.fcntl(posix.FD(candidate.fd), posix.FCNTL_Cmd(F_GETPATH), rawptr(&candidate.path[0])) != 0 { return result, .Corrupt }
 record, reservation, re := read_authority_identity(root.config_fd, "catalog.authority")
 if re != .None { return result, re }
 if record.project_len != binding.project_len || record.store_len != binding.store_len || record.project != binding.project || record.store != binding.store { return result, .Corrupt }
 if record.identity != identity { return result, .Corrupt }
 db: rawptr
 rc := reader_sqlite_open(cstring(&candidate.path[0]), &db, SQLITE_OPEN_READONLY, nil)
 defer if !success && db != nil { _ = sql_close(db) }
 if rc != SQLITE_OK { return result, .Corrupt }
 after, still := validate_identity(root.store_fd, candidate.fd, "catalog.sqlite", false)
 if !still || after != identity { return result, .Corrupt }
 _ = sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 2*1024*1024)
 if sql_execute(db, "PRAGMA trusted_schema=OFF") != .None { return result, .Corrupt }
 if sql_execute(db, "BEGIN") != .None { return result, .Busy }
 schema_ok := sql_scalar(db, "PRAGMA application_id", 1313819467) == .None &&
  sql_check_authority(db, record.authority) == .None &&
  sql_scalar(db, "SELECT CASE WHEN high_water=(SELECT count(*) FROM receipts) AND high_water=coalesce((SELECT max(commit_id) FROM receipts),0) THEN 1 ELSE 0 END FROM meta WHERE singleton=1", 1) == .None
 if definition_layout {
  schema_ok = schema_ok && check_layout(db, record.authority) == .None
 } else {
  schema_ok = schema_ok &&
   sql_scalar(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('meta','heads','history','content','receipts','receipt_items')", 6) == .None &&
   sql_scalar(db, "SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','view') OR (type='table' AND name NOT IN ('meta','heads','history','content','receipts','receipt_items'))", 0) == .None
 }
 if sql_rollback(db) != .None || !schema_ok { return result, .Corrupt }
 bound := root
 bound.authority = record.authority
 success = true
 return Owner{db = db, writer_fd = writer, candidate_fd = candidate.fd, config_lock_fd = config_lock, root = bound, identity = identity, reservation = reservation}, .None
}

@(private)
require_clean_journal :: proc(store: i32) -> Error {
 for name in ([3]cstring{"catalog.sqlite-journal", "catalog.sqlite-wal", "catalog.sqlite-shm"}) {
  st: posix.stat_t
  if posix.fstatat(posix.FD(store), name, &st, {.SYMLINK_NOFOLLOW}) == .OK { return .Unknown }
  if posix.errno() != .ENOENT { return .Corrupt }
 }
 return .None
}

@(private)
acquire_reader_fence :: proc(parent: i32, name: cstring) -> (i32, Error) {
 fd := i32(posix.openat(posix.FD(parent), name, {.NOFOLLOW, .CLOEXEC}, {}))
 if fd < 0 { return -1, .Missing }
 _, ok := validate_identity(parent, fd, name, false)
 if !ok { _ = posix.close(posix.FD(fd)); return -1, .Invalid_Input }
 if flock(fd, LOCK_SH | LOCK_NB) != 0 { _ = posix.close(posix.FD(fd)); return -1, .Busy }
 return fd, .None
}

@(private)
read_integer :: proc(db: rawptr, query: cstring) -> (i64, Error) {
 stmt, err := sql_prepare(db, query)
 if err != .None { return 0, .Corrupt }
 defer _ = sql_finish(stmt)
 if sqlite3_step(stmt) != SQLITE_ROW || sqlite3_column_type(stmt, 0) != SQLITE_INTEGER { return 0, .Corrupt }
 value := sqlite3_column_int64(stmt, 0)
 if sqlite3_step(stmt) != SQLITE_DONE { return 0, .Corrupt }
 return value, .None
}

// enumerate_active returns every publishable head with a verified snapshot, or
// fails as a whole. Excluded heads are filtered before any content access.
enumerate_active :: proc(o: ^Owner, caller: Caller, a: mem.Allocator) -> (result: Published_Set, err: Error) {
 if !caller.read || !valid_principal(caller.principal) { return {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 identity, valid := validate_identity(o.root.store_fd, o.candidate_fd, "catalog.sqlite", false)
 if !valid || identity != o.identity { return {}, .Corrupt }
 record, re := read_authority(o.root.config_fd, "catalog.authority")
 if re != .None || record.authority != o.root.authority || record.identity != identity { return {}, .Corrupt }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return {}, e }
 local, failure := enumerate_active_in_transaction(o, a)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  release_published(&local)
  return {}, .Unknown
 }
 if failure != .None { release_published(&local); return {}, failure }
 return local, .None
}

@(private)
enumerate_active_in_transaction :: proc(o: ^Owner, a: mem.Allocator) -> (result: Published_Set, err: Error) {
 if e := sql_check_authority(o.db, o.root.authority); e != .None { return {}, e }
 commit, ce := read_integer(o.db, "SELECT high_water FROM meta WHERE singleton=1")
 if ce != .None { return {}, ce }
 // Malformed flags and any disagreement between heads and history refuse the
 // whole read, so a damaged row can never silently disappear.
 checks := [5]cstring{
  "SELECT count(*) FROM heads WHERE typeof(id)<>'text' OR typeof(live)<>'integer' OR live NOT IN (0,1) OR typeof(ownership)<>'integer' OR ownership NOT IN (0,1) OR typeof(claim)<>'integer' OR claim NOT IN (0,1)",
  "SELECT count(*) FROM heads h WHERE h.seq<>(SELECT coalesce(max(v.seq),0) FROM history v WHERE v.id=h.id)",
  "SELECT count(*) FROM history WHERE id NOT IN (SELECT id FROM heads)",
  "SELECT count(*) FROM heads h JOIN history v ON v.id=h.id AND v.seq=h.seq WHERE h.live<>(v.kind<>4)",
  "SELECT count(*) FROM history WHERE commit_id>(SELECT high_water FROM meta WHERE singleton=1)",
 }
 for check in checks {
  if sql_scalar(o.db, check, 0) != .None { return {}, .Corrupt }
 }
 live, le := read_integer(o.db, "SELECT count(*) FROM heads WHERE live=1")
 if le != .None { return {}, le }
 if live < 0 || live > MAX_IDS { return {}, .Corrupt }
 entries, alloc_err := make([]Published_Entry, int(live), a)
 if alloc_err != nil { return {}, .Out_Of_Memory }
 out := Published_Set{entries = entries, authority = o.root.authority, commit = commit, allocator = a}
 success := false
 defer if !success { release_published(&out) }
 cursor: Cursor
 seen := 0
 for {
  page, pe := list_page(o, Query{kind = .List, limit = MAX_PAGE_LIMIT, cursor = cursor}, commit, a)
  if pe != .None { return {}, pe }
  defer release_reply(&page)
  for index in 0..<page.count {
   entry := page.entries[index]
   id := string(entry.id[:entry.id_len])
   head, exists, he := query_head(o, id)
   if he != .None { return {}, he }
   if !exists || !head.live || head.key.sequence != entry.sequence || entry.kind == .Delete { return {}, .Corrupt }
   seen += 1
   if !publishable(head) { continue }
   snapshot, se := load_snapshot(o, head.key, a)
   if se != .None { return {}, se }
   revision, snapshot_commit := snapshot.revision, snapshot.commit
   release_snapshot(&snapshot)
   if snapshot_commit != entry.commit || out.count >= len(out.entries) { return {}, .Corrupt }
   out.entries[out.count] = {id = entry.id, id_len = entry.id_len, revision = revision, sequence = entry.sequence, commit = entry.commit}
   out.count += 1
  }
  cursor = page.next
  if cursor.id_len == 0 { break }
 }
 if i64(seen) != live { return {}, .Corrupt }
 success = true
 return out, .None
}
