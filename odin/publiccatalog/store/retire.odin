// The two consolidations odin/catalog has no transaction for: DELETE mode and a
// DEACTIVATE of exactly one source. Each commits the replacement, every
// retirement and one receipt together or nothing at all. The rows follow the
// stored layout of odin/catalog and change no schema.
//
// History rows are ordinary publications and tombstones, so no activation role
// or layout upgrade to consolidation facts is needed. The receipt key is random
// and is never replayed.
package publicstore

import "core:crypto"
import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import pc "../../publiccatalog"
import catalog "../../catalog"
import fp "../../flowplan"
import host "../../planhost"

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign sqlite {
 sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
 sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
 sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
 sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
 sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
 sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
 sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
 sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
 sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
 sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
}

foreign import pin_system "system:System"
foreign pin_system {
 flock :: proc "c" (fd: i32, operation: i32) -> i32 ---
}

@(private="file") SQLITE_OK :: 0
@(private="file") SQLITE_ROW :: 100
@(private="file") SQLITE_DONE :: 101
@(private="file") LOCK_EX :: i32(2)
@(private="file") LOCK_NB :: i32(4)

// Stored history kinds are the catalog intent ordinal plus one.
@(private="file") KIND_IMPORT :: i64(catalog.Intent.Import) + 1
@(private="file") KIND_DELETE :: i64(catalog.Intent.Delete) + 1

@(private="file")
Argument :: union { i64, string, []u8 }

// Prepare one fixed statement and bind its arguments. The caller finalizes it.
@(private="file")
prepare :: proc(db: rawptr, sql: cstring, arguments: []Argument) -> (rawptr, bool) {
 stmt: rawptr
 if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { return nil, false }
 // SQLITE_TRANSIENT copies the bytes before the bind returns.
 transient := rawptr(uintptr(max(uint)))
 // A non-nil pointer distinguishes empty content from SQL NULL.
 @(static) empty: u8
 for argument, i in arguments {
  index := i32(i + 1)
  rc: i32
  switch value in argument {
  case i64: rc = sqlite3_bind_int64(stmt, index, value)
  case string:
   data := rawptr(&empty)
   if len(value) > 0 { data = raw_data(value) }
   rc = sqlite3_bind_text(stmt, index, data, i32(len(value)), transient)
  case []u8:
   data := rawptr(&empty)
   if len(value) > 0 { data = raw_data(value) }
   rc = sqlite3_bind_blob(stmt, index, data, i32(len(value)), transient)
  }
  if rc != SQLITE_OK { _ = sqlite3_finalize(stmt); return nil, false }
 }
 return stmt, true
}

// A write that must change exactly `changes` rows. A negative count means that
// the statement controls a transaction and changes none.
@(private="file")
write :: proc(db: rawptr, sql: cstring, changes: int, arguments: ..Argument) -> bool {
 stmt, ok := prepare(db, sql, arguments)
 if !ok { return false }
 done := sqlite3_step(stmt) == SQLITE_DONE
 changed := int(sqlite3_changes(db))
 finished := sqlite3_finalize(stmt) == SQLITE_OK
 return done && finished && (changes < 0 || changed == changes)
}

// Exactly one row of integers.
@(private="file")
read :: proc(db: rawptr, sql: cstring, out: []i64, arguments: ..Argument) -> bool {
 stmt, ok := prepare(db, sql, arguments)
 if !ok { return false }
 found := sqlite3_step(stmt) == SQLITE_ROW
 if found {
  for &value, i in out { value = sqlite3_column_int64(stmt, i32(i)) }
  found = sqlite3_step(stmt) == SQLITE_DONE
 }
 return sqlite3_finalize(stmt) == SQLITE_OK && found
}

@(private="file")
authority_matches :: proc(db: rawptr, expected: [16]u8) -> bool {
 stmt, ok := prepare(db, "SELECT authority FROM meta WHERE singleton=1", nil)
 if !ok { return false }
 expected := expected
 matched := sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_bytes(stmt, 0) == len(expected)
 if matched { matched = mem.compare_ptrs(sqlite3_column_blob(stmt, 0), &expected[0], len(expected)) == 0 }
 return sqlite3_finalize(stmt) == SQLITE_OK && matched
}

// The exclusive fence a delete takes, so a pinned workflow is never removed.
@(private="file")
fence :: proc(store_fd: i32, ordinal: i64) -> (i32, pc.Code) {
 if ordinal < 1 || ordinal > i64(catalog.default_limits().max_ids) { return -1, .Registry_Io_Failure }
 name: [5]u8
 rest := ordinal
 for i in 0..<4 { name[3-i] = u8(rest % 10) + '0'; rest /= 10 }
 leaf := cstring(&name[0])
 mode := transmute(posix.mode_t)u16(0o600)
 flags := posix.O_Flags{.RDWR, .NOFOLLOW, .CLOEXEC}
 fd := i32(posix.openat(posix.FD(store_fd), leaf, flags, mode))
 if fd < 0 { fd = i32(posix.openat(posix.FD(store_fd), leaf, flags + {.CREAT, .EXCL}, mode)) }
 if fd < 0 { return -1, .Registry_Io_Failure }
 st: posix.stat_t
 if posix.fstat(posix.FD(fd), &st) != .OK || !posix.S_ISREG(st.st_mode) || st.st_uid != posix.geteuid() || st.st_nlink != 1 || transmute(u16)st.st_mode & 0o7777 != 0o600 {
  _ = posix.close(posix.FD(fd))
  return -1, .Registry_Io_Failure
 }
 if flock(fd, LOCK_EX | LOCK_NB) != 0 { _ = posix.close(posix.FD(fd)); return -1, .Workflow_Registry_Unavailable }
 return fd, .None
}

// The toggle upgrade of odin/catalog, statement for statement, because its
// layout check compares the stored text. The caller owns the transaction. A
// store with another extension becomes joint.
@(private="file")
upgrade_toggle :: proc(db: rawptr, authority: [16]u8, facts, definitions: bool, version: i64) -> bool {
 joint := facts || definitions
 if joint && !definitions {
  if !write(db, "CREATE TABLE definition_events (commit_id INTEGER PRIMARY KEY, id TEXT NOT NULL, seq INTEGER NOT NULL CHECK(seq>1), operation INTEGER NOT NULL CHECK(operation BETWEEN 1 AND 3), prior_seq INTEGER NOT NULL CHECK(prior_seq>0), version_seq INTEGER NOT NULL CHECK(version_seq>0), prior_revision INTEGER NOT NULL CHECK(prior_revision>0), principal TEXT NOT NULL, actor TEXT NOT NULL, annotation TEXT NOT NULL, UNIQUE(id,seq), FOREIGN KEY(commit_id) REFERENCES receipts(commit_id), FOREIGN KEY(id,seq) REFERENCES history(id,seq)) STRICT", -1) { return false }
  if !write(db, "ALTER TABLE receipts ADD COLUMN definition INTEGER CHECK(definition IS NULL OR definition=1)", -1) { return false }
 }
 if !write(db, "ALTER TABLE heads ADD COLUMN active INTEGER NOT NULL DEFAULT 1 CHECK(active IN (0,1))", -1) { return false }
 if !write(db, "CREATE TABLE activation_format (singleton INTEGER PRIMARY KEY CHECK(singleton=1), format INTEGER NOT NULL CHECK(format=1), authority BLOB NOT NULL CHECK(length(authority)=16)) STRICT", -1) { return false }
 bound := authority
 if !write(db, "INSERT INTO activation_format VALUES(1,1,?1)", 1, bound[:]) { return false }
 if facts && !write(db, "UPDATE heads SET active=(SELECT a.active FROM activation a WHERE a.id=heads.id AND a.seq=heads.seq)", -1) { return false }
 if joint && !facts {
  if !write(db, "CREATE TABLE activation (id TEXT NOT NULL, seq INTEGER NOT NULL, active INTEGER NOT NULL CHECK(active IN (0,1)), role INTEGER NOT NULL CHECK(role BETWEEN 0 AND 2), commit_id INTEGER NOT NULL CHECK(commit_id>0), PRIMARY KEY(id,seq), FOREIGN KEY(id,seq) REFERENCES history(id,seq)) STRICT", -1) { return false }
  if !write(db, "INSERT INTO activation(id,seq,active,role,commit_id) SELECT id,seq,1,0,commit_id FROM history", -1) { return false }
 }
 if joint && version != 3 {
  statements := [4]cstring{
   "CREATE TABLE meta_next (singleton INTEGER PRIMARY KEY CHECK(singleton=1), authority BLOB NOT NULL CHECK(length(authority)=16), version INTEGER NOT NULL CHECK(version=3), high_water INTEGER NOT NULL CHECK(high_water>=0)) STRICT",
   "INSERT INTO meta_next SELECT singleton, authority, 3, high_water FROM meta",
   "DROP TABLE meta",
   "ALTER TABLE meta_next RENAME TO meta",
  }
  for statement in statements {
   if !write(db, statement, -1) { return false }
  }
 }
 return true
}

// The receipt and publication rows share one commit number.
@(private="file")
append_item :: proc(db: rawptr, commit, position: i64, id: string, sequence: i64) -> bool {
 return write(db, "INSERT INTO receipt_items(commit_id,position,id,seq) VALUES(?1,?2,?3,?4)", 1, commit, position, id, sequence)
}

// sources carry the heads the caller observed. The caller has admitted the
// rights, the targets and the count with pc.consolidate_admit, and has read the
// store through odin/catalog, which checked the stored layout under this owner.
@(private)
retire_together :: proc(c: ^Catalog, mode: pc.Retire_Mode, sources: []catalog.Consolidate_Source, replacement_id: string, definition: []u8, activate: bool, arena: mem.Allocator) -> (sequence: i64, code: pc.Code) {
 o := c.user
 if o.db == nil || o.quarantined || len(sources) < 1 || len(sources) > pc.SOURCES_CEILING { return 0, .Workflow_Registry_Unavailable }

 // The replacement is admitted exactly as a registration is.
 revision, instance: [32]u8
 {
  plan, _, err := catalog.compile_candidate(replacement_id, definition, host.definition_caps(), arena)
  if err != .None { return 0, error_code(err) }
  defer fp.release(&plan)
  summary, ok := fp.summary(&plan)
  if !ok { return 0, .Invalid_Workflow }
  revision, instance = summary.revision, summary.instance
 }

 fences: [pc.SOURCES_CEILING]i32
 for &fd in fences { fd = -1 }
 defer for fd in fences { if fd >= 0 { _ = posix.close(posix.FD(fd)) } }

 db := o.db
 if !write(db, "BEGIN IMMEDIATE", -1) { return 0, .Workflow_Registry_Unavailable }
 open := true
 defer if open {
  if !write(db, "ROLLBACK", -1) { o.quarantined = true; code = .Uncertain }
 }
 if !authority_matches(db, o.root.authority) { return 0, .Registry_Io_Failure }

 layout: [5]i64
 if !read(db, "SELECT (SELECT high_water FROM meta WHERE singleton=1), (SELECT count(*) FROM sqlite_master WHERE name='activation_format'), (SELECT count(*) FROM sqlite_master WHERE name='activation'), (SELECT count(*) FROM sqlite_master WHERE name='definition_events'), (SELECT version FROM meta WHERE singleton=1)", layout[:]) { return 0, .Registry_Io_Failure }
 high_water, marker, facts := layout[0], layout[1] == 1, layout[2] == 1

 taken: [1]i64
 if !read(db, "SELECT count(*) FROM heads WHERE id=?1", taken[:], replacement_id) { return 0, .Registry_Io_Failure }
 if taken[0] != 0 { return 0, .Duplicate_Workflow }

 totals: [3]i64
 if !read(db, "SELECT (SELECT count(*) FROM history), (SELECT coalesce(max(ordinal),0) FROM heads), (SELECT count(*) FROM heads)", totals[:]) { return 0, .Registry_Io_Failure }
 added := 1 + (i64(len(sources)) if mode == .Delete else 0)
 limits := catalog.default_limits()
 history_bound, id_bound := i64(limits.max_history), i64(limits.max_ids)
 if totals[0] > history_bound - added || totals[1] >= id_bound || totals[2] >= id_bound { return 0, .Workflow_Registry_Unavailable }

 // Every source is checked and fenced before any row changes.
 for source, i in sources {
  head: [5]i64
  if !read(db, "SELECT count(*), coalesce(max(seq),0), coalesce(max(ordinal),0), coalesce(max(live AND ownership),0), coalesce(max(claim),0) FROM heads WHERE id=?1", head[:], source.id) { return 0, .Registry_Io_Failure }
  if head[0] != 1 || head[3] != 1 { return 0, .Workflow_Not_Found }
  if head[4] != 0 || head[1] != source.expected.sequence { return 0, .Registry_Conflict }
  if mode == .Delete {
   refused: pc.Code
   fences[i], refused = fence(o.root.store_fd, head[2])
   if refused != .None { return 0, refused }
  }
 }

 // Every refusal above leaves the layout untouched. Retiring to an inactive
 // state needs the activation column.
 if !marker && (mode == .Deactivate || !activate) {
  definitions := layout[3] == 1
  if !upgrade_toggle(db, o.root.authority, facts, definitions, layout[4]) { return 0, .Registry_Io_Failure }
  marker, facts = true, facts || definitions
 }

 commit := high_water + 1
 digest: [64]u8
 copy(digest[:32], revision[:])
 copy(digest[32:], instance[:])
 tag := [1]u8{1}
 size := i64(len(definition))
 if !write(db, "INSERT INTO heads(id,seq,ordinal,live,ownership,claim) VALUES(?1,1,?2,1,1,0)", 1, replacement_id, totals[1] + 1) { return 0, .Registry_Io_Failure }
 if !write(db, "INSERT INTO history(id,seq,parent,kind,restore_seq,commit_id,tag,digest,size) VALUES(?1,1,NULL,?2,NULL,?3,?4,?5,?6)", 1, replacement_id, KIND_IMPORT, commit, tag[:], digest[:], size) { return 0, .Registry_Io_Failure }
 if !write(db, "INSERT INTO content(id,seq,bytes) VALUES(?1,1,?2)", 1, replacement_id, definition) { return 0, .Registry_Io_Failure }
 if facts && !write(db, "INSERT INTO activation(id,seq,active,role,commit_id) VALUES(?1,1,?2,0,?3)", 1, replacement_id, i64(int(activate)), commit) { return 0, .Registry_Io_Failure }
 if marker && !write(db, "UPDATE heads SET active=?2 WHERE id=?1", 1, replacement_id, i64(int(activate))) { return 0, .Registry_Io_Failure }

 // A tombstone has no content and an empty digest.
 none: [64]u8
 for source in sources {
  if mode == .Deactivate {
   if !write(db, "UPDATE heads SET active=0 WHERE id=?1 AND seq=?2", 1, source.id, source.expected.sequence) { return 0, .Registry_Io_Failure }
   continue
  }
  next := source.expected.sequence + 1
  if !write(db, "UPDATE heads SET seq=?2, live=0 WHERE id=?1 AND seq=?3", 1, source.id, next, source.expected.sequence) { return 0, .Registry_Io_Failure }
  if !write(db, "INSERT INTO history(id,seq,parent,kind,restore_seq,commit_id,tag,digest,size) VALUES(?1,?2,?3,?4,NULL,?5,?6,?7,0)", 1, source.id, next, source.expected.sequence, KIND_DELETE, commit, tag[:], none[:]) { return 0, .Registry_Io_Failure }
  if facts {
   carried: cstring = "INSERT INTO activation(id,seq,active,role,commit_id) SELECT id,?2,active,0,?3 FROM activation WHERE id=?1 AND seq=?2-1"
   if marker { carried = "INSERT INTO activation(id,seq,active,role,commit_id) SELECT id,?2,active,0,?3 FROM heads WHERE id=?1" }
   if !write(db, carried, 1, source.id, next, commit) { return 0, .Registry_Io_Failure }
  }
 }

 if !write(db, "UPDATE meta SET high_water=?1 WHERE singleton=1 AND high_water=?2", 1, commit, high_water) { return 0, .Registry_Io_Failure }

 key: catalog.Request_ID
 crypto.rand_bytes(key[:])
 fingerprint: [32]u8
 hashed: sha2.Context_256
 sha2.init_256(&hashed)
 sha2.update(&hashed, key[:])
 sha2.update(&hashed, definition)
 sha2.final(&hashed, fingerprint[:])
 if !write(db, "INSERT INTO receipts(principal,request,fingerprint,reason,commit_id) VALUES(?1,?2,?3,?4,?5)", 1, c.caller.principal, key[:], fingerprint[:], string(catalog.CONSOLIDATE_REASON), commit) { return 0, .Registry_Io_Failure }
 // Every history row of the commit is named, the replacement first.
 if !append_item(db, commit, 0, replacement_id, 1) { return 0, .Registry_Io_Failure }
 if mode == .Delete {
  for source, i in sources {
   if !append_item(db, commit, i64(i) + 1, source.id, source.expected.sequence + 1) { return 0, .Registry_Io_Failure }
  }
 }

 open = false
 if !write(db, "COMMIT", -1) {
  o.quarantined = true
  _ = write(db, "ROLLBACK", -1)
  return 0, .Uncertain
 }
 if marker { o.activation = true }
 return 1, .None
}
