package catalog

import "core:sys/posix"

Copy_State :: enum u8 {Invalid, Absent, Live}

// The snapshot borrows the exact ID supplied by the caller.
Copy_Observation :: struct {
 state: Copy_State,
 key: Snapshot,
 commit: i64,
 revision, instance: Digest,
 active: bool,
}

copy_authority :: proc(o: ^Owner, role: Copy_Role, caller: Caller) -> Error {
 if !caller.read || !caller.source || !valid_principal(caller.principal) { return .Unauthorized }
 if o == nil || o.db == nil || o.quarantined { return .Invalid_Input }
 if o.root.authority == ([16]u8{}) { return .Corrupt }
 if o.copy_role != role { return .Unsupported }
 if role == .User && (caller.principal != LOCAL_COPY_PRINCIPAL || o.copy_uid != u64(posix.geteuid())) { return .Unauthorized }
 binding, valid := root_binding(o.root)
 if !valid { return .Corrupt }
 id, database := validate_identity(o.root.store_fd, o.candidate_fd, "catalog.sqlite", false)
 _, store_lock := validate_identity(o.root.store_fd, o.writer_fd, "catalog.lock", false)
 _, config_lock := validate_identity(o.root.config_fd, o.config_lock_fd, "catalog.authority.lock", false)
 if !database || id != o.identity || !store_lock || !config_lock { return .Corrupt }
 binding.identity, binding.authority = id, o.root.authority
 binding.role, binding.uid = o.copy_role, o.copy_uid
 record, reservation, err := read_authority_identity(o.root.config_fd, "catalog.authority")
 if err != .None || record != binding || reservation != o.reservation { return .Corrupt }
 return .None
}

observe_copy :: proc(o: ^Owner, role: Copy_Role, caller: Caller, id: string) -> (Copy_Observation, Error) {
 if !valid_id(id) { return {}, .Invalid_Input }
 if e := copy_authority(o, role, caller); e != .None { return {}, e }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return {}, e }
 observed, err := observe_copy_transaction(o, role, caller, id)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  return {}, .Unknown
 }
 if err != .None { return {}, err }
 return observed, .None
}

@(private)
observe_copy_transaction :: proc(o: ^Owner, role: Copy_Role, caller: Caller, id: string) -> (result: Copy_Observation, err: Error) {
 sql_check_authority(o.db, o.root.authority) or_return
 check_layout(o.db, o.root.authority) or_return
 head, exists := query_head(o, id) or_return
 if !exists {
  count := workflow_number(o.db, "SELECT count(*) FROM history WHERE id=?1", id) or_return
  if count != 0 { return {}, .Corrupt }
  return {state = .Absent}, .None
 }
 latest := workflow_number(o.db, "SELECT coalesce(max(seq),0) FROM history WHERE id=?1", id) or_return
 if latest != head.key.sequence || latest > MAX_HISTORY { return {}, .Corrupt }
 if !head.user_owned || head.claimed { return {}, .Unauthorized }
 high := read_integer(o.db, "SELECT high_water FROM meta WHERE singleton=1") or_return
 row := copy_revision(o, head.key, high) or_return
 if (row.kind != .Delete) != head.live { return {}, .Corrupt }
 if role == .User {
  first := Snapshot{authority = head.key.authority, id = id, sequence = 1}
  imported := copy_revision(o, first, high) or_return
  if imported.kind != .Import { return {}, .Corrupt }
  copy_receipt(o.db, first, imported.commit, caller.principal) or_return
  if latest != 1 { copy_receipt_chain(o, head.key, row, high, caller.principal) or_return }
 }
 if !head.live {
  // A tombstone must have a valid frame and no content.
  removed := read_snapshot(o, head.key, context.allocator) or_return
  release_snapshot(&removed)
  return {state = .Absent}, .None
 }
 return {state = .Live, key = head.key, commit = row.commit, revision = row.revision,
         instance = row.instance, active = !head.inactive}, .None
}

@(private)
Copy_Revision :: struct {
 kind: Intent,
 commit, restore: i64,
 revision, instance: Digest,
}

// Read the revision's metadata without loading or compiling its definition.
@(private)
copy_revision :: proc(o: ^Owner, key: Snapshot, high: i64) -> (row: Copy_Revision, err: Error) {
 stmt := sql_prepare_checked(o.db, "SELECT kind, commit_id, coalesce(restore_seq,0), coalesce(parent,0), digest FROM history WHERE id=?1 AND seq=?2") or_return
 defer _ = sql_finish(stmt)
 sql_bind_text(stmt, 1, key.id) or_return
 sql_error(sqlite3_bind_int64(stmt, 2, key.sequence)) or_return
 if sqlite3_step(stmt) != SQLITE_ROW { return {}, .Corrupt }
 for i in i32(0)..<i32(4) {
  if sqlite3_column_type(stmt, i) != SQLITE_INTEGER { return {}, .Corrupt }
 }
 kind := sqlite3_column_int64(stmt, 0)
 commit := sqlite3_column_int64(stmt, 1)
 restore := sqlite3_column_int64(stmt, 2)
 parent := sqlite3_column_int64(stmt, 3)
 if kind < 1 || kind > 5 || commit <= 0 || commit > high || parent != key.sequence-1 ||
    (kind == 1) != (key.sequence == 1) || (kind == 3 && (restore < 1 || restore >= key.sequence)) ||
    (kind != 3 && restore != 0) { return {}, .Corrupt }
 digest: [64]u8
 n := sql_column_blob(stmt, 4, digest[:]) or_return
 if n != len(digest) || sqlite3_step(stmt) != SQLITE_DONE { return {}, .Corrupt }
 row.kind, row.commit, row.restore = Intent(kind-1), commit, restore
 copy(row.revision[:], digest[:32])
 copy(row.instance[:], digest[32:])
 return row, .None
}

@(private)
copy_receipt :: proc(db: rawptr, key: Snapshot, commit: i64, principal: string) -> (err: Error) {
 stmt := sql_prepare_checked(db, "SELECT r.principal FROM history h JOIN receipt_items i ON i.id=h.id AND i.seq=h.seq AND i.commit_id=h.commit_id JOIN receipts r ON r.commit_id=i.commit_id WHERE h.id=?1 AND h.seq=?2 AND h.commit_id=?3") or_return
 defer _ = sql_finish(stmt)
 sql_bind_text(stmt, 1, key.id) or_return
 sql_error(sqlite3_bind_int64(stmt, 2, key.sequence)) or_return
 sql_error(sqlite3_bind_int64(stmt, 3, commit)) or_return
 if sqlite3_step(stmt) != SQLITE_ROW { return .Corrupt }
 name: [MAX_PRINCIPAL_BYTES]u8
 n := sql_column_text(stmt, 0, name[:]) or_return
 if sqlite3_step(stmt) != SQLITE_DONE { return .Corrupt }
 return .None if string(name[:n]) == principal else .Unauthorized
}

@(private)
copy_receipt_chain :: proc(o: ^Owner, key: Snapshot, row: Copy_Revision, high: i64, principal: string) -> (err: Error) {
 revision, current := key, row
 for {
  copy_receipt(o.db, revision, current.commit, principal) or_return
  if current.kind != .Restore { return .None }
  revision.sequence = current.restore
  target := copy_revision(o, revision, high) or_return
  if target.kind == .Delete || target.commit >= current.commit || target.revision != current.revision ||
     target.instance != current.instance { return .Corrupt }
  current = target
 }
}

// The overwrite proof may only use an authorized historical revision.
check_copy_history :: proc(o: ^Owner, caller: Caller, key: Snapshot, commit: i64) -> Error {
 if e := copy_authority(o, .User, caller); e != .None { return e }
 if key.authority != o.root.authority || !valid_id(key.id) || key.sequence < 1 || key.sequence > MAX_HISTORY { return .Invalid_Input }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return e }
 err := check_copy_history_transaction(o, caller, key, commit)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  return .Unknown
 }
 return err
}

@(private)
check_copy_history_transaction :: proc(o: ^Owner, caller: Caller, key: Snapshot, commit: i64) -> (err: Error) {
 sql_check_authority(o.db, key.authority) or_return
 check_layout(o.db, key.authority) or_return
 high := read_integer(o.db, "SELECT high_water FROM meta WHERE singleton=1") or_return
 row := copy_revision(o, key, high) or_return
 if row.commit != commit || row.kind == .Delete { return .Corrupt }
 return copy_receipt_chain(o, key, row, high, caller.principal)
}
