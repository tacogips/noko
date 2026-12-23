package catalog

import "core:mem"
import "core:time"
import "core:sys/posix"

// set_activation is the only activation transition. It holds the writer lock,
// one immediate transaction and the exclusive ordinal fence through commit.
set_activation :: proc(o: ^Owner, caller: Caller, request: Activation_Request, a: mem.Allocator) -> (result: Activation_Result, err: Error) {
 if !valid_id(request.id) { return {}, .Invalid_Input }
 if request.has_expected && (request.expected.id != request.id || request.expected.sequence <= 0) { return {}, .Invalid_Input }
 if caller.principal != ACTIVATION_OWNER { return {}, .Unauthorized }
 if request.active { if !caller.activate { return {}, .Unauthorized } } else if !caller.deactivate { return {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 now := time.tick_now()
 guard := Operation_Guard{started = now, last = now, cancelled = o.cancel}
 if e := guard_check(&guard); e != .None { return {}, e }
 identity, valid := validate_identity(o.root.store_fd, o.candidate_fd, "catalog.sqlite", false)
 if !valid || identity != o.identity { return {}, .Corrupt }
 _ = durability_fault("activation-before-begin-v1")
 if e := sql_execute(o.db, "BEGIN IMMEDIATE"); e != .None { return {}, e }
 active := true
 defer if active {
  if sql_rollback(o.db) != .None {
   o.quarantined = true
   result = {}
   err = .Unknown
  }
 }
 if e := sql_check_authority(o.db, o.root.authority); e != .None { return {}, e }
 if e := check_layout(o.db, o.root.authority); e != .None { return {}, e }
 // Foreign authority or a mismatched origin is refused before any lookup.
 if request.has_origin && (request.origin.authority != o.root.authority || request.origin.id != request.id) { return {}, .Invalid_Target }
 if request.has_expected && request.expected.authority != o.root.authority { return {}, .Invalid_Target }
 sqlite3_progress_handler(o.db, 1000, sql_progress, &guard)
 defer sqlite3_progress_handler(o.db, 0, nil, nil)
 head, exists, he := query_head(o, request.id)
 if he != .None { return {}, he }
 switch activation_target(head, exists) {
 case .None:
 case .Missing: return {}, .Missing
 case .Reserved: return {}, .Reserved
 case .Conflict, .Pinned: return {}, .Corrupt
 }
 // Stored framing, length and source hash are checked without any binding.
 snapshot, se := read_snapshot(o, head.key, a)
 if se == .Missing { return {}, .Damaged_Snapshot }
 if se != .None { return {}, se }
 deleted := snapshot.kind == .Delete
 release_snapshot(&snapshot)
 if deleted { return {}, .Damaged_Snapshot }
 expected := head.key
 if request.has_expected { expected = request.expected }
 expected_active := !head.inactive
 if request.has_expected_active { expected_active = request.expected_active }
 fence, fe := acquire_pin(o.root.store_fd, File_Identity{device = o.root.device, inode = o.root.inode}, head.ordinal, true)
 if fe != .None && fe != .In_Use { return {}, fe }
 defer if fence >= 0 { _ = posix.close(posix.FD(fence)) }
 decision := decide_activation(head, exists, expected, expected_active, request.active, fe == .None)
 switch decision.error {
 case .None:
 case .Missing: return {}, .Missing
 case .Reserved: return {}, .Reserved
 case .Conflict: return {}, .Conflict
 case .Pinned: return {}, .In_Use
 }
 key := Snapshot{authority = o.root.authority, id = request.id, sequence = head.key.sequence}
 // A matching state succeeds without any write.
 if !decision.write { return Activation_Result{key = key, active = request.active}, .None }
 marked, we := write_activation(o, head, request.active)
 if we != .None { return {}, we }
 if e := guard_check(&guard); e != .None { return {}, e }
 identity, valid = validate_identity(o.root.store_fd, o.candidate_fd, "catalog.sqlite", false)
 if !valid || identity != o.identity { return {}, .Corrupt }
 if e := sql_check_authority(o.db, o.root.authority); e != .None { return {}, e }
 _ = sqlite3_commit_hook(o.db, sql_commit_hook, &guard)
 defer _ = sqlite3_commit_hook(o.db, nil, nil)
 _ = durability_fault("activation-before-commit-v1")
 if sql_execute(o.db, "COMMIT") != .None {
  o.quarantined = true
  _ = sql_rollback(o.db)
  active = false
  return {}, .Unknown
 }
 active = false
 o.activation = marked
 _ = durability_fault("activation-after-commit-v1")
 return Activation_Result{key = key, active = request.active, changed = true}, .None
}

// Caller owns the immediate transaction. The first effective change of an
// unmarked store adds the marker. A store with another extension becomes joint.
// marked reports that the pending layout carries the marker.
@(private)
write_activation :: proc(o: ^Owner, head: Head, desired: bool) -> (marked: bool, err: Error) {
 from := layout_of(o.db) or_return
 if !from.marker {
  upgrade_activation(o.db, o.root.authority, from, layout_after(from, .Toggle), true) or_return
 }
 stmt := sql_prepare(o.db, "UPDATE heads SET active=?3 WHERE id=?1 AND seq=?2 AND active=?4 AND live=1") or_return
 e := sql_bind_text(stmt, 1, head.key.id)
 if e == .None { e = sql_error(sqlite3_bind_int64(stmt, 2, head.key.sequence)) }
 if e == .None { e = sql_error(sqlite3_bind_int64(stmt, 3, i64(int(desired)))) }
 if e == .None { e = sql_error(sqlite3_bind_int64(stmt, 4, i64(int(!head.inactive)))) }
 if e == .None { e = sql_error(sqlite3_step(stmt)) }
 changed := sqlite3_changes(o.db)
 finished := sql_finish(stmt)
 if e != .None { return false, e }
 if finished != .None { return false, finished }
 if changed != 1 { return false, .Conflict }
 _ = durability_fault("activation-after-update-v1")
 check := sql_prepare(o.db, "SELECT count(*) FROM heads WHERE id=?1 AND seq=?2 AND active=?3 AND live=1") or_return
 ce := sql_bind_text(check, 1, head.key.id)
 if ce == .None { ce = sql_error(sqlite3_bind_int64(check, 2, head.key.sequence)) }
 if ce == .None { ce = sql_error(sqlite3_bind_int64(check, 3, i64(int(desired)))) }
 matched := ce == .None && sqlite3_step(check) == SQLITE_ROW && sqlite3_column_int64(check, 0) == 1
 finished = sql_finish(check)
 if ce != .None { return false, ce }
 if finished != .None { return false, finished }
 if !matched { return false, .Corrupt }
 // The complete destination is validated before commit.
 if !from.marker { check_layout(o.db, o.root.authority) or_return }
 return true, .None
}

// Revision facts are immutable. Every history row of a version 2 or joint store
// has exactly one row. Older stores have none and all their revisions are active.

Consolidation_Role :: enum { Ordinary, Replacement, Retired }

// Committed facts of one revision. retired is the role in that commit. The
// revision stays live and readable.
Revision_Facts :: struct {
 active: bool,
 role: Consolidation_Role,
 commit: i64,
 revision, instance: Digest,
}

// Table and backfill of the revision facts.
@(private)
activation_facts_schema := [2]cstring {
 "CREATE TABLE activation (id TEXT NOT NULL, seq INTEGER NOT NULL, active INTEGER NOT NULL CHECK(active IN (0,1)), role INTEGER NOT NULL CHECK(role BETWEEN 0 AND 2), commit_id INTEGER NOT NULL CHECK(commit_id>0), PRIMARY KEY(id,seq), FOREIGN KEY(id,seq) REFERENCES history(id,seq)) STRICT",
 "INSERT INTO activation(id,seq,active,role,commit_id) SELECT id,seq,1,0,commit_id FROM history",
}

@(private)
META_V2_SCHEMA :: "CREATE TABLE meta_next (singleton INTEGER PRIMARY KEY CHECK(singleton=1), authority BLOB NOT NULL CHECK(length(authority)=16), version INTEGER NOT NULL CHECK(version=2), high_water INTEGER NOT NULL CHECK(high_water>=0)) STRICT"
@(private)
META_V3_SCHEMA :: "CREATE TABLE meta_next (singleton INTEGER PRIMARY KEY CHECK(singleton=1), authority BLOB NOT NULL CHECK(length(authority)=16), version INTEGER NOT NULL CHECK(version=3), high_water INTEGER NOT NULL CHECK(high_water>=0)) STRICT"

// Reject a store whose required facts are missing or contradictory.
@(private)
check_activation :: proc(db: rawptr) -> Error {
 return sql_scalar(db, "SELECT count(*) FROM history h LEFT JOIN activation a ON a.id=h.id AND a.seq=h.seq WHERE a.id IS NULL OR a.commit_id<>h.commit_id OR (h.kind=5)<>(a.role<>0) OR (a.role=1 AND (h.seq<>1 OR h.kind<>5)) OR (a.role=2 AND a.active<>0)", 0)
}

@(private)
insert_activation :: proc(db: rawptr, id: string, sequence: i64, active: bool, role: Consolidation_Role, commit: i64) -> Error {
 stmt, err := sql_prepare(db, "INSERT INTO activation(id,seq,active,role,commit_id) VALUES(?1,?2,?3,?4,?5)")
 if err != .None { return err }
 err = sql_bind_text(stmt, 1, id)
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 2, sequence)) }
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 3, i64(int(active)))) }
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 4, i64(role))) }
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 5, commit)) }
 if err == .None { err = sql_error(sqlite3_step(stmt)) }
 finished := sql_finish(stmt)
 if err != .None { return err }
 return finished
}

// The mutable launch bit of a marked store.
@(private)
set_head_active :: proc(db: rawptr, id: string, active: bool) -> Error {
 stmt, err := sql_prepare(db, "UPDATE heads SET active=?2 WHERE id=?1")
 if err != .None { return err }
 err = sql_bind_text(stmt, 1, id)
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 2, i64(int(active)))) }
 if err == .None { err = sql_error(sqlite3_step(stmt)) }
 changed := sqlite3_changes(db)
 finished := sql_finish(stmt)
 if err != .None { return err }
 if finished != .None { return finished }
 if changed != 1 { return .Corrupt }
 return .None
}

// An ordinary edit records the current activation of its workflow. The head row
// is already written.
@(private)
carry_activation :: proc(db: rawptr, id: string, sequence, commit: i64) -> Error {
 layout := layout_of(db) or_return
 if !layout.facts { return .None }
 query: cstring = "INSERT INTO activation(id,seq,active,role,commit_id) SELECT id,?2,active,0,?3 FROM activation WHERE id=?1 AND seq=?2-1"
 if layout.marker {
  query = "INSERT INTO activation(id,seq,active,role,commit_id) SELECT id,?2,active,0,?3 FROM heads WHERE id=?1"
 } else if sequence == 1 {
  return insert_activation(db, id, sequence, true, .Ordinary, commit)
 }
 stmt, err := sql_prepare(db, query)
 if err != .None { return err }
 err = sql_bind_text(stmt, 1, id)
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 2, sequence)) }
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 3, commit)) }
 if err == .None { err = sql_error(sqlite3_step(stmt)) }
 changed := sqlite3_changes(db)
 finished := sql_finish(stmt)
 if err != .None { return err }
 if finished != .None { return finished }
 if changed != 1 { return .Corrupt }
 return .None
}

// The caller holds a transaction or the writer and has checked authority.
@(private)
load_facts :: proc(db: rawptr, id: string, sequence: i64) -> (Revision_Facts, Error) {
 layout, le := layout_of(db)
 if le != .None { return {}, le }
 query: cstring = "SELECT 1, 0, h.commit_id, h.digest FROM history h WHERE h.id=?1 AND h.seq=?2"
 if layout.facts { query = "SELECT a.active, a.role, h.commit_id, h.digest FROM history h LEFT JOIN activation a ON a.id=h.id AND a.seq=h.seq AND a.commit_id=h.commit_id WHERE h.id=?1 AND h.seq=?2" }
 stmt, err := sql_prepare(db, query)
 if err != .None { return {}, err }
 defer _ = sql_finish(stmt)
 err = sql_bind_text(stmt, 1, id)
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 2, sequence)) }
 if err != .None { return {}, err }
 rc := sqlite3_step(stmt)
 if rc == SQLITE_DONE { return {}, .Missing }
 if rc != SQLITE_ROW { return {}, sql_error(rc) }
 for col in i32(0)..=i32(2) { if sqlite3_column_type(stmt, col) != SQLITE_INTEGER { return {}, .Corrupt } }
 active := sqlite3_column_int64(stmt, 0)
 role := sqlite3_column_int64(stmt, 1)
 commit := sqlite3_column_int64(stmt, 2)
 digests: [64]u8
 n, de := sql_column_blob(stmt, 3, digests[:])
 if de != .None || n != 64 || active < 0 || active > 1 || role < 0 || role > 2 || commit <= 0 || sqlite3_step(stmt) != SQLITE_DONE { return {}, .Corrupt }
 facts := Revision_Facts{active = active == 1, role = Consolidation_Role(role), commit = commit}
 copy(facts.revision[:], digests[:32]); copy(facts.instance[:], digests[32:])
 return facts, .None
}

// Public durable readback. Read authority precedes every lookup.
revision_facts :: proc(o: ^Owner, caller: Caller, key: Snapshot) -> (result: Revision_Facts, err: Error) {
 if !caller.read || !valid_principal(caller.principal) { return {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined || key.authority != o.root.authority || !valid_id(key.id) || key.sequence <= 0 { return {}, .Invalid_Input }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return {}, e }
 defer if sql_rollback(o.db) != .None { o.quarantined = true; result = {}; err = .Unknown }
 if e := sql_check_authority(o.db, o.root.authority); e != .None { return {}, e }
 return load_facts(o.db, key.id, key.sequence)
}
