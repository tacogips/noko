package catalog

// Local definition history cleanup: prune and purge-history remove membership
// from the live definition branch only. Snapshots, content, receipts,
// activation facts and events stay immutable and readable. See
// docs/migration/noko-definition-retention.md.

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import dr "../definitionretention"

Retention_Operation :: enum u8 { Prune, Purge }

// Strings are borrowed for the call. all selects every active user workflow
// and excludes id. version and revision fence a named workflow. plan is the
// digest of an earlier preview.
Retention_Request :: struct {
 operation: Retention_Operation,
 id: string,
 all: bool,
 keep: int,
 has_fences: bool,
 version, revision: i64,
 request: Request_ID,
 has_plan: bool,
 plan: Digest,
 reason, actor, actor_kind, evidence: string,
}

// removed lists content sequences in branch order.
Retention_Target :: struct { id: string, removed: []i64 }

// targets are sorted by ID and owned by allocator.
Retention_Result :: struct {
 targets: []Retention_Target,
 plan: Digest,
 replayed: bool,
 allocator: mem.Allocator,
}

release_retention_result :: proc(r: ^Retention_Result) {
 if r == nil { return }
 for target in r.targets {
  if len(target.id) > 0 { delete(target.id, r.allocator) }
  if target.removed != nil { delete(target.removed, r.allocator) }
 }
 if r.targets != nil { delete(r.targets, r.allocator) }
 r^ = {}
}

@(private)
retention_schema := [8]cstring {
 "CREATE TEMP TABLE definition_events_carry AS SELECT * FROM definition_events",
 "DROP TABLE definition_events",
 RETENTION_EVENTS_SQL,
 "INSERT INTO definition_events SELECT * FROM definition_events_carry",
 "DROP TABLE definition_events_carry",
 "CREATE TABLE retention_requests (retention_id INTEGER PRIMARY KEY, principal TEXT NOT NULL, request BLOB NOT NULL CHECK(length(request)=16), fingerprint BLOB NOT NULL CHECK(length(fingerprint)=32), plan BLOB NOT NULL CHECK(length(plan)=32), operation INTEGER NOT NULL CHECK(operation IN (1,2)), keep INTEGER NOT NULL CHECK(keep>=0), all_workflows INTEGER NOT NULL CHECK(all_workflows IN (0,1)), reason TEXT NOT NULL, actor TEXT NOT NULL, actor_kind TEXT NOT NULL, annotation TEXT NOT NULL, targets INTEGER NOT NULL CHECK(targets>0), UNIQUE(principal,request)) STRICT",
 "CREATE TABLE retention_targets (retention_id INTEGER NOT NULL, position INTEGER NOT NULL CHECK(position>=0), id TEXT NOT NULL, revision INTEGER NOT NULL CHECK(revision>0), version INTEGER NOT NULL CHECK(version>0), commit_id INTEGER UNIQUE, removed INTEGER NOT NULL CHECK(removed>=0), branch BLOB NOT NULL CHECK(length(branch)=32), PRIMARY KEY(retention_id,position), UNIQUE(retention_id,id), FOREIGN KEY(retention_id) REFERENCES retention_requests(retention_id), FOREIGN KEY(commit_id) REFERENCES receipts(commit_id)) STRICT",
 "CREATE TABLE retention_removed (retention_id INTEGER NOT NULL, position INTEGER NOT NULL, id TEXT NOT NULL, seq INTEGER NOT NULL CHECK(seq>0), PRIMARY KEY(retention_id,position,seq), FOREIGN KEY(retention_id,position) REFERENCES retention_targets(retention_id,position), FOREIGN KEY(id,seq) REFERENCES history(id,seq)) STRICT",
}

@(private)
META_V4_SCHEMA :: "CREATE TABLE meta_next (singleton INTEGER PRIMARY KEY CHECK(singleton=1), authority BLOB NOT NULL CHECK(length(authority)=16), version INTEGER NOT NULL CHECK(version=4), high_water INTEGER NOT NULL CHECK(high_water>=0)) STRICT"

// Every retention row must be explained in both directions.
@(private)
check_retention_records :: proc(db: rawptr) -> Error {
 checks := [6]cstring {
  "SELECT count(*) FROM retention_requests q WHERE q.targets<>(SELECT count(*) FROM retention_targets t WHERE t.retention_id=q.retention_id) OR q.targets<>(SELECT coalesce(max(t.position),-1)+1 FROM retention_targets t WHERE t.retention_id=q.retention_id) OR NOT EXISTS (SELECT 1 FROM retention_targets t WHERE t.retention_id=q.retention_id AND t.commit_id IS NOT NULL)",
  "SELECT count(*) FROM retention_targets t WHERE t.removed<>(SELECT count(*) FROM retention_removed x WHERE x.retention_id=t.retention_id AND x.position=t.position) OR (t.commit_id IS NULL)<>(t.removed=0)",
  "SELECT count(*) FROM retention_targets t WHERE t.commit_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM definition_events e JOIN receipts r ON r.commit_id=e.commit_id JOIN retention_requests q ON q.retention_id=t.retention_id WHERE e.commit_id=t.commit_id AND e.operation=4 AND e.id=t.id AND e.prior_revision=t.revision AND e.prior_seq=t.version AND e.version_seq=t.version AND e.principal=q.principal AND r.principal=q.principal AND r.definition=1)",
  "SELECT count(*) FROM definition_events e WHERE e.operation=4 AND NOT EXISTS (SELECT 1 FROM retention_targets t WHERE t.commit_id=e.commit_id)",
  "SELECT count(*) FROM retention_removed x JOIN retention_targets t ON t.retention_id=x.retention_id AND t.position=x.position WHERE x.id<>t.id",
  "SELECT count(*) FROM retention_requests q JOIN receipts r ON r.principal=q.principal AND r.request=q.request",
 }
 for check in checks {
  if sql_scalar(db, check, 0) != .None { return .Corrupt }
 }
 return .None
}

@(private)
keyed_count :: proc(db: rawptr, query: cstring, principal: string, request: Request_ID) -> (count: i64, err: Error) {
 stmt := sql_prepare_checked(db, query) or_return
 defer _ = sql_finish(stmt)
 key := request
 sql_bind_text(stmt, 1, principal) or_return
 sql_bind_blob(stmt, 2, key[:]) or_return
 if sqlite3_step(stmt) != SQLITE_ROW || sqlite3_column_type(stmt, 0) != SQLITE_INTEGER { err = .Corrupt; return }
 count = sqlite3_column_int64(stmt, 0)
 return
}

// External cleanup keys share the principal scope of publication receipts.
@(private)
retention_key_used :: proc(db: rawptr, principal: string, request: Request_ID) -> (used: bool, err: Error) {
 layout := layout_of(db) or_return
 if !layout.retention { return }
 count := keyed_count(db, "SELECT count(*) FROM retention_requests WHERE principal=?1 AND request=?2", principal, request) or_return
 return count != 0, .None
}

@(private)
branch_digest :: proc(entries: []i64) -> Digest {
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx, transmute([]u8)string("noko-definition-retention-branch-1"))
 hash_u64(&ctx, u64(len(entries)))
 for sequence in entries { hash_u64(&ctx, u64(sequence)) }
 out: Digest
 sha2.final(&ctx, out[:])
 return out
}

// Ascending removed sequences of one stored target. out must have its exact
// recorded size.
@(private)
load_removed :: proc(db: rawptr, retention_id, position: i64, out: []i64) -> (err: Error) {
 stmt := sql_prepare_checked(db, "SELECT seq FROM retention_removed WHERE retention_id=?1 AND position=?2 ORDER BY seq") or_return
 defer _ = sql_finish(stmt)
 sql_error(sqlite3_bind_int64(stmt, 1, retention_id)) or_return
 sql_error(sqlite3_bind_int64(stmt, 2, position)) or_return
 for &value in out {
  if sqlite3_step(stmt) != SQLITE_ROW || sqlite3_column_type(stmt, 0) != SQLITE_INTEGER { return .Corrupt }
  value = sqlite3_column_int64(stmt, 0)
 }
 if sqlite3_step(stmt) != SQLITE_DONE { return .Corrupt }
 return .None
}

// Filter the reconstructed branch by the record of one cleanup publication.
// The recorded prior branch, cursor and removal set must match exactly.
@(private)
apply_recorded_retention :: proc(o: ^Owner, commit: i64, id: string, entries: []i64, index: int, revision: i64, a: mem.Allocator) -> (count, cursor: int, err: Error) {
 stmt := sql_prepare_checked(o.db, "SELECT retention_id, position, revision, version, removed, branch FROM retention_targets WHERE commit_id=?1 AND id=?2") or_return
 defer _ = sql_finish(stmt)
 sql_error(sqlite3_bind_int64(stmt, 1, commit)) or_return
 sql_bind_text(stmt, 2, id) or_return
 if sqlite3_step(stmt) != SQLITE_ROW { err = .Corrupt; return }
 numbers: [5]i64
 for &value, i in numbers {
  if sqlite3_column_type(stmt, i32(i)) != SQLITE_INTEGER { err = .Corrupt; return }
  value = sqlite3_column_int64(stmt, i32(i))
 }
 stored: Digest
 n := sql_column_blob(stmt, 5, stored[:]) or_return
 total := numbers[4]
 if n != len(stored) || numbers[2] != revision || numbers[3] != entries[index] || total < 1 || total >= i64(len(entries)) || stored != branch_digest(entries) { err = .Corrupt; return }
 removed, allocation_error := make([]i64, int(total), a)
 if allocation_error != nil { err = .Out_Of_Memory; return }
 defer delete(removed, a)
 load_removed(o.db, numbers[0], numbers[1], removed) or_return
 ok: bool
 count, cursor, ok = dr.remove(entries, index, removed)
 if !ok { err = .Corrupt }
 return
}

// Read only binding of one existing catalog for previews. Lock files are
// fenced shared and never created. Nothing is initialized, migrated, recovered
// or written. Release with close.
open_retention_reader :: proc(root: Verified_Root) -> (Owner, Error) {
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
 record, re := read_authority(root.config_fd, "catalog.authority")
 if re != .None { return result, re }
 if record.project_len != binding.project_len || record.store_len != binding.store_len || record.project != binding.project || record.store != binding.store { return result, .Corrupt }
 if !sidecars_absent(root.store_fd) { return result, .Busy }
 candidate := Candidate{fd = i32(posix.openat(posix.FD(root.store_fd), "catalog.sqlite", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))}
 if candidate.fd < 0 { return result, .Missing }
 defer if !success { _ = posix.close(posix.FD(candidate.fd)) }
 identity, identified := validate_identity(root.store_fd, candidate.fd, "catalog.sqlite", false)
 if !identified || identity != record.identity { return result, .Corrupt }
 if posix.fcntl(posix.FD(candidate.fd), posix.FCNTL_Cmd(F_GETPATH), rawptr(&candidate.path[0])) != 0 { return result, .Invalid_Input }
 if !rollback_format(candidate.fd) || sqlite3_libversion_number() < 3037000 { return result, .Unsupported }
 db: rawptr
 rc := sqlite3_open_v2(cstring(&candidate.path[0]), &db, SQLITE_OPEN_READONLY, nil)
 defer if !success && db != nil { _ = sql_close(db) }
 if rc != SQLITE_OK { return result, .Write_Failed }
 if sqlite3_db_readonly(db, "main") != 1 { return result, .Unsupported }
 _ = sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 2*1024*1024)
 for setting in ([3]cstring{"PRAGMA trusted_schema=OFF", "PRAGMA query_only=ON", "PRAGMA temp_store=MEMORY"}) {
  if sql_execute(db, setting) != .None { return result, .Unsupported }
 }
 after, still := validate_identity(root.store_fd, candidate.fd, "catalog.sqlite", false)
 if !still || after != identity { return result, .Corrupt }
 bound := root
 bound.authority = record.authority
 layout, layout_error := layout_of(db)
 if layout_error != .None { return result, layout_error }
 success = true
 return Owner{db = db, writer_fd = writer, candidate_fd = candidate.fd, config_lock_fd = config_lock, root = bound, identity = identity, activation = layout.marker}, .None
}

// Test an existing selection fence without creating one. An absent fence was
// never selected, because selection creates it under writer serialization.
@(private)
check_fence :: proc(o: ^Owner, ordinal: i64) -> Error {
 name := pin_name(ordinal)
 leaf := cstring(&name[0])
 fd := i32(posix.openat(posix.FD(o.root.store_fd), leaf, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
 if fd < 0 {
  if posix.errno() == .ENOENT { return .None }
  return .Corrupt
 }
 defer _ = posix.close(posix.FD(fd))
 if _, ok := validate_identity(o.root.store_fd, fd, leaf, false); !ok { return .Corrupt }
 if flock(fd, LOCK_EX | LOCK_NB) != 0 { return .In_Use }
 return .None
}

// Rights and bounded syntax, checked before any lookup or effect.
@(private)
check_retention_request :: proc(caller: Caller, req: Retention_Request, write: bool) -> Error {
 if !valid_principal(caller.principal) || !caller.read || !caller.author { return .Unauthorized }
 if req.all {
  if req.id != "" || req.has_fences { return .Invalid_Input }
 } else if !valid_id(req.id) { return .Invalid_Input }
 if req.keep < 0 || (req.operation == .Purge && req.keep != 0) { return .Invalid_Input }
 if req.has_fences && (req.version <= 0 || req.revision <= 0) { return .Invalid_Input }
 if !valid_edit_labels(req.reason, req.actor, req.actor_kind, req.evidence) { return .Invalid_Input }
 if write {
  if req.request == (Request_ID{}) { return .Invalid_Input }
  // A named write is fenced by its pair and a batch by its exact plan.
  if (!req.all && !req.has_fences) || (req.all && !req.has_plan) { return .Invalid_Input }
 }
 return .None
}

@(private)
retention_fingerprint :: proc(authority: [16]u8, caller: Caller, req: Retention_Request) -> Digest {
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx, transmute([]u8)string("noko-definition-retention-1"))
 authority_copy := authority
 sha2.update(&ctx, authority_copy[:])
 for part in ([6]string{caller.principal, req.id, req.reason, req.actor, req.actor_kind, req.evidence}) {
  hash_bytes(&ctx, transmute([]u8)part)
 }
 flags := [4]u8{u8(req.operation) + 1, u8(int(req.all)), u8(int(req.has_fences)), u8(int(req.has_plan))}
 sha2.update(&ctx, flags[:])
 hash_u64(&ctx, u64(req.keep))
 if req.has_fences { hash_u64(&ctx, u64(req.version)); hash_u64(&ctx, u64(req.revision)) }
 plan := req.plan
 if req.has_plan { sha2.update(&ctx, plan[:]) }
 out: Digest
 sha2.final(&ctx, out[:])
 return out
}

// id and entries are owned. head borrows id.
@(private)
Retention_Item :: struct {
 id: string,
 head: Head,
 entries: []i64,
 count, index: int,
 decision: dr.Decision,
}

@(private)
release_retention_items :: proc(items: []Retention_Item, a: mem.Allocator) {
 for &item in items {
  dr.release(&item.decision)
  if item.entries != nil { delete(item.entries, a) }
  if len(item.id) > 0 { delete(item.id, a) }
 }
 delete(items, a)
}

// Every branch member and head snapshot stays linked to its own receipt.
@(private)
check_member_receipt :: proc(db: rawptr, id: string, sequence: i64) -> (err: Error) {
 stmt := sql_prepare_checked(db, "SELECT count(*) FROM history h JOIN receipts r ON r.commit_id=h.commit_id JOIN receipt_items i ON i.commit_id=h.commit_id AND i.id=h.id AND i.seq=h.seq WHERE h.id=?1 AND h.seq=?2") or_return
 defer _ = sql_finish(stmt)
 sql_bind_text(stmt, 1, id) or_return
 sql_error(sqlite3_bind_int64(stmt, 2, sequence)) or_return
 if sqlite3_step(stmt) != SQLITE_ROW || sqlite3_column_type(stmt, 0) != SQLITE_INTEGER || sqlite3_column_int64(stmt, 0) != 1 { return .Corrupt }
 return .None
}

// Verify one selected workflow completely, decide its cleanup and frame every
// trusted fact into the plan digest.
@(private)
plan_retention_item :: proc(o: ^Owner, item: ^Retention_Item, req: Retention_Request, ctx: ^sha2.Context_256, a: mem.Allocator) -> (err: Error) {
 branch := load_branch(o, item.head, a) or_return
 item.entries, item.count, item.index = branch.entries, branch.count, branch.index
 entries := item.entries[:item.count]
 head := item.head
 hash_bytes(ctx, transmute([]u8)item.id)
 flags := [2]u8{u8(int(head.inactive)), u8(int(head.user_owned))}
 sha2.update(ctx, flags[:])
 for value in ([4]i64{head.key.sequence, head.ordinal, i64(item.index), i64(item.count)}) { hash_u64(ctx, u64(value)) }
 for sequence in entries {
  member := load_member(o, item.id, sequence, {}, a) or_return
  hash_u64(ctx, u64(sequence))
  sha2.update(ctx, member.revision[:])
  sha2.update(ctx, member.instance[:])
  release_snapshot(&member)
  check_member_receipt(o.db, item.id, sequence) or_return
 }
 current := load_member(o, item.id, head.key.sequence, {}, a) or_return
 defer release_snapshot(&current)
 selected := load_member(o, item.id, entries[item.index], {}, a) or_return
 defer release_snapshot(&selected)
 check_member_receipt(o.db, item.id, head.key.sequence) or_return
 if !same_content(current,selected) { return .Corrupt }
 expected := dr.Fence{entries[item.index], head.key.sequence}
 if req.has_fences { expected = {req.version, req.revision} }
 // Native storage keeps no per version pin. Selections fence the workflow.
 item.decision = dr.decide(entries, item.index, head.key.sequence, expected, nil, req.keep, a)
 switch item.decision.status {
 case .Applied, .Unchanged:
 case .Stale: return .Conflict
 case .Full: return .Full
 case .Out_Of_Memory: return .Out_Of_Memory
 case .Invalid: return .Corrupt
 }
 hash_u64(ctx, u64(len(item.decision.removed)))
 for sequence in item.decision.removed { hash_u64(ctx, u64(sequence)) }
 return .None
}

// Take the next item and own its ID. Out of scope workflows of a batch are
// skipped before any content access.
@(private)
select_retention_item :: proc(o: ^Owner, req: Retention_Request, id: string, items: []Retention_Item, used: ^int, ctx: ^sha2.Context_256, a: mem.Allocator) -> (err: Error) {
 owned, allocation_error := strings.clone(id, a)
 if allocation_error != nil { return .Out_Of_Memory }
 kept := false
 defer if !kept { delete(owned, a) }
 head, exists := query_head(o, owned) or_return
 excluded: Error
 switch {
 case !exists: excluded = .Missing
 case !head.user_owned || head.claimed: excluded = .Reserved
 case !head.live: excluded = .Missing
 case head.inactive: excluded = .Inactive
 }
 if excluded != .None {
  if req.all { return .None }
  return excluded
 }
 if used^ >= len(items) { return .Corrupt }
 item := &items[used^]
 item.id, item.head = owned, head
 kept = true
 used^ += 1
 return plan_retention_item(o, item, req, ctx, a)
}

// The caller holds a transaction. No writes. The result is released with
// release_retention_items.
@(private)
plan_retention :: proc(o: ^Owner, req: Retention_Request, a: mem.Allocator) -> (items: []Retention_Item, digest: Digest, err: Error) {
 total: [1]i64
 sql_row(o.db, "SELECT count(*) FROM heads", total[:]) or_return
 if total[0] < 0 || total[0] > MAX_IDS { err = .Corrupt; return }
 buffer, allocation_error := make([]Retention_Item, int(total[0]) if req.all else 1, a)
 if allocation_error != nil { err = .Out_Of_Memory; return }
 success := false
 defer if !success { release_retention_items(buffer, a) }
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx, transmute([]u8)string("noko-definition-retention-plan-1"))
 authority := o.root.authority
 sha2.update(&ctx, authority[:])
 flags := [2]u8{u8(req.operation) + 1, u8(int(req.all))}
 sha2.update(&ctx, flags[:])
 hash_u64(&ctx, u64(req.keep))
 used := 0
 if req.all {
  stmt := sql_prepare_checked(o.db, "SELECT id FROM heads ORDER BY id COLLATE BINARY") or_return
  defer _ = sql_finish(stmt)
  for {
   rc := sqlite3_step(stmt)
   if rc == SQLITE_DONE { break }
   if rc != SQLITE_ROW { err = sql_error(rc); return }
   name: [MAX_ID_BYTES]u8
   n := sql_column_text(stmt, 0, name[:]) or_return
   if !valid_id(string(name[:n])) { err = .Corrupt; return }
   select_retention_item(o, req, string(name[:n]), buffer, &used, &ctx, a) or_return
  }
 } else {
  select_retention_item(o, req, req.id, buffer, &used, &ctx, a) or_return
 }
 hash_u64(&ctx, u64(used))
 sha2.final(&ctx, digest[:])
 success = true
 items = buffer[:used]
 return
}

@(private)
changed_targets :: proc(items: []Retention_Item) -> (changed: i64) {
 for item in items { if item.decision.status == .Applied { changed += 1 } }
 return
}

// Copy the ordered outcome of a plan into caller owned memory.
@(private)
retention_result :: proc(items: []Retention_Item, digest: Digest, a: mem.Allocator) -> (result: Retention_Result, err: Error) {
 targets, allocation_error := make([]Retention_Target, len(items), a)
 if allocation_error != nil { return {}, .Out_Of_Memory }
 local := Retention_Result{targets = targets, plan = digest, allocator = a}
 success := false
 defer if !success { release_retention_result(&local) }
 for item, i in items {
  id, id_error := strings.clone(item.id, a)
  if id_error != nil { err = .Out_Of_Memory; return }
  local.targets[i].id = id
  removed, removed_error := make([]i64, len(item.decision.removed), a)
  if removed_error != nil { err = .Out_Of_Memory; return }
  copy(removed, item.decision.removed)
  local.targets[i].removed = removed
 }
 success = true
 return local, .None
}

// The same eligibility, integrity and limits as apply_retention on one
// consistent read. Nothing is written and no request key is reserved.
preview_retention :: proc(o: ^Owner, caller: Caller, req: Retention_Request, a: mem.Allocator) -> (Retention_Result, Error) {
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 if err := check_retention_request(caller, req, false); err != .None { return {}, err }
 if err := sql_execute(o.db, "BEGIN"); err != .None { return {}, err }
 local, err := preview_retention_in_transaction(o, req, a)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  release_retention_result(&local)
  return {}, .Unknown
 }
 if err != .None { release_retention_result(&local); return {}, err }
 return local, .None
}

@(private)
preview_retention_in_transaction :: proc(o: ^Owner, req: Retention_Request, a: mem.Allocator) -> (result: Retention_Result, err: Error) {
 sql_check_authority(o.db, o.root.authority) or_return
 check_layout(o.db, o.root.authority) or_return
 items, digest := plan_retention(o, req, a) or_return
 defer release_retention_items(items, a)
 for item in items { check_fence(o, item.head.ordinal) or_return }
 _ = load_limits(o.db, changed_targets(items), 0) or_return
 return retention_result(items, digest, a)
}

// The recorded outcome of an exact retry. found is false for a new key.
@(private)
replay_retention :: proc(o: ^Owner, principal: string, request: Request_ID, fingerprint: Digest, a: mem.Allocator) -> (result: Retention_Result, found: bool, err: Error) {
 published := keyed_count(o.db, "SELECT count(*) FROM receipts WHERE principal=?1 AND request=?2", principal, request) or_return
 if published != 0 { err = .Request_Conflict; return }
 layout := layout_of(o.db) or_return
 if !layout.retention { return }
 stmt := sql_prepare_checked(o.db, "SELECT retention_id, targets, fingerprint, plan FROM retention_requests WHERE principal=?1 AND request=?2") or_return
 defer _ = sql_finish(stmt)
 key := request
 sql_bind_text(stmt, 1, principal) or_return
 sql_bind_blob(stmt, 2, key[:]) or_return
 rc := sqlite3_step(stmt)
 if rc == SQLITE_DONE { return }
 if rc != SQLITE_ROW { err = sql_error(rc); return }
 if sqlite3_column_type(stmt, 0) != SQLITE_INTEGER || sqlite3_column_type(stmt, 1) != SQLITE_INTEGER { err = .Corrupt; return }
 retention_id := sqlite3_column_int64(stmt, 0)
 total := sqlite3_column_int64(stmt, 1)
 stored, plan: Digest
 n := sql_column_blob(stmt, 2, stored[:]) or_return
 m := sql_column_blob(stmt, 3, plan[:]) or_return
 if n != len(stored) || m != len(plan) || total < 1 || total > MAX_IDS { err = .Corrupt; return }
 if stored != fingerprint { err = .Request_Conflict; return }
 targets, allocation_error := make([]Retention_Target, int(total), a)
 if allocation_error != nil { err = .Out_Of_Memory; return }
 local := Retention_Result{targets = targets, plan = plan, replayed = true, allocator = a}
 success := false
 defer if !success { release_retention_result(&local) }
 rows := sql_prepare_checked(o.db, "SELECT id, removed FROM retention_targets WHERE retention_id=?1 ORDER BY position") or_return
 defer _ = sql_finish(rows)
 sql_error(sqlite3_bind_int64(rows, 1, retention_id)) or_return
 for &target, position in local.targets {
  if sqlite3_step(rows) != SQLITE_ROW || sqlite3_column_type(rows, 1) != SQLITE_INTEGER { err = .Corrupt; return }
  name: [MAX_ID_BYTES]u8
  size := sql_column_text(rows, 0, name[:]) or_return
  count := sqlite3_column_int64(rows, 1)
  if count < 0 || count > MAX_HISTORY { err = .Corrupt; return }
  id, id_error := strings.clone(string(name[:size]), a)
  if id_error != nil { err = .Out_Of_Memory; return }
  target.id = id
  removed, removed_error := make([]i64, int(count), a)
  if removed_error != nil { err = .Out_Of_Memory; return }
  target.removed = removed
  load_removed(o.db, retention_id, i64(position), target.removed) or_return
 }
 success = true
 return local, true, .None
}

// Fresh internal receipt key of one changed workflow.
@(private)
publication_key :: proc(authority: [16]u8, principal: string, request: Request_ID, position: int) -> (key: Request_ID) {
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx, transmute([]u8)string("noko-definition-retention-publication-1"))
 authority_copy := authority
 sha2.update(&ctx, authority_copy[:])
 hash_bytes(&ctx, transmute([]u8)principal)
 external := request
 sha2.update(&ctx, external[:])
 hash_u64(&ctx, u64(position))
 out: Digest
 sha2.final(&ctx, out[:])
 copy(key[:], out[:len(key)])
 return
}

// Publish one same content Restore of the cursor with its cleanup event. The
// head advances once while the selected version stays unchanged.
@(private)
publish_retention :: proc(o: ^Owner, caller: Caller, req: Retention_Request, item: ^Retention_Item, position: int, fingerprint: Digest, high_water: i64, a: mem.Allocator) -> (commit: i64, err: Error) {
 version := item.decision.version
 selected := load_member(o, item.id, version, {}, a) or_return
 defer release_snapshot(&selected)
 // bytes stays owned by selected.
 prepared := [1]Prepared_Revision{{head = item.head, restore = version, revision = selected.revision, instance = selected.instance, bytes = selected.bytes, body = selected.body, fence = -1, allocator = a}}
 prepared[0].head.key.sequence = item.decision.revision
 heads := [1]Head{prepared[0].head}
 key := publication_key(o.root.authority, caller.principal, req.request, position)
 receipt := receipt_from_heads(key, .Restore, high_water + 1, heads[:], a) or_return
 defer release_receipt(&receipt)
 items := [1]Change_Item{{id = item.id, expected = item.head.key, target = {authority = o.root.authority, id = item.id, sequence = version}}}
 change := Change{intent = .Restore, items = items[:], reason = req.reason}
 publish_prepared(o, caller, change, fingerprint, prepared[:], receipt, high_water) or_return
 insert_definition_event(o, {
  principal = caller.principal, actor = req.actor, actor_kind = req.actor_kind, annotation = req.evidence,
  id = item.id, commit = receipt.commit, sequence = item.decision.revision, operation = RETENTION_OPERATION,
  prior = version, version = version, prior_revision = item.head.key.sequence,
 }) or_return
 return receipt.commit, .None
}

// Run one prepared insert and release it.
@(private)
finish_insert :: proc(stmt: rawptr, bound: Error) -> Error {
 err := bound
 if err == .None { err = sql_error(sqlite3_step(stmt)) }
 finished := sql_finish(stmt)
 if err != .None { return err }
 return finished
}

@(private)
insert_retention_request :: proc(o: ^Owner, caller: Caller, req: Retention_Request, fingerprint, plan: Digest, targets: int) -> (retention_id: i64, err: Error) {
 next: [1]i64
 sql_row(o.db, "SELECT coalesce(max(retention_id),0)+1 FROM retention_requests", next[:]) or_return
 stmt := sql_prepare_checked(o.db, "INSERT INTO retention_requests(retention_id,principal,request,fingerprint,plan,operation,keep,all_workflows,reason,actor,actor_kind,annotation,targets) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13)") or_return
 key, print, digest := req.request, fingerprint, plan
 bound := Error.None
 numbers := [5][2]i64{{1, next[0]}, {6, i64(req.operation) + 1}, {7, i64(req.keep)}, {8, i64(int(req.all))}, {13, i64(targets)}}
 for pair in numbers { if bound == .None { bound = sql_error(sqlite3_bind_int64(stmt, i32(pair[0]), pair[1])) } }
 if bound == .None { bound = sql_bind_text(stmt, 2, caller.principal) }
 if bound == .None { bound = sql_bind_blob(stmt, 3, key[:]) }
 if bound == .None { bound = sql_bind_blob(stmt, 4, print[:]) }
 if bound == .None { bound = sql_bind_blob(stmt, 5, digest[:]) }
 for text, i in ([4]string{req.reason, req.actor, req.actor_kind, req.evidence}) {
  if bound == .None { bound = sql_bind_text(stmt, i32(9 + i), text) }
 }
 finish_insert(stmt, bound) or_return
 return next[0], .None
}

// commit is zero for an unchanged target.
@(private)
insert_retention_target :: proc(o: ^Owner, retention_id: i64, position: int, item: ^Retention_Item, commit: i64) -> (err: Error) {
 stmt := sql_prepare_checked(o.db, "INSERT INTO retention_targets(retention_id,position,id,revision,version,commit_id,removed,branch) VALUES(?1,?2,?3,?4,?5,NULLIF(?6,0),?7,?8)") or_return
 digest := branch_digest(item.entries[:item.count])
 bound := Error.None
 numbers := [6][2]i64{{1, retention_id}, {2, i64(position)}, {4, item.head.key.sequence}, {5, item.entries[item.index]}, {6, commit}, {7, i64(len(item.decision.removed))}}
 for pair in numbers { if bound == .None { bound = sql_error(sqlite3_bind_int64(stmt, i32(pair[0]), pair[1])) } }
 if bound == .None { bound = sql_bind_text(stmt, 3, item.id) }
 if bound == .None { bound = sql_bind_blob(stmt, 8, digest[:]) }
 finish_insert(stmt, bound) or_return
 for sequence in item.decision.removed {
  row := sql_prepare_checked(o.db, "INSERT INTO retention_removed(retention_id,position,id,seq) VALUES(?1,?2,?3,?4)") or_return
  row_bound := sql_error(sqlite3_bind_int64(row, 1, retention_id))
  if row_bound == .None { row_bound = sql_error(sqlite3_bind_int64(row, 2, i64(position))) }
  if row_bound == .None { row_bound = sql_bind_text(row, 3, item.id) }
  if row_bound == .None { row_bound = sql_error(sqlite3_bind_int64(row, 4, sequence)) }
  finish_insert(row, row_bound) or_return
 }
 return .None
}

// Read back every changed branch before commit.
@(private)
verify_retention :: proc(o: ^Owner, items: []Retention_Item, a: mem.Allocator) -> (err: Error) {
 for &item in items {
  if item.decision.status != .Applied { continue }
  head, exists := query_head(o, item.id) or_return
  if !exists || head.key.sequence != item.decision.revision { return .Corrupt }
  branch := load_branch(o, head, a) or_return
  defer delete(branch.entries, a)
  if branch.index != item.decision.index || branch.count != len(item.decision.survivors) { return .Corrupt }
  for sequence, i in item.decision.survivors { if branch.entries[i] != sequence { return .Corrupt } }
 }
 return .None
}

// Exclusive fences of the changed workflows in ordinal order, held by the
// caller through commit. Unchanged workflows are only checked. fences has one
// slot per item and starts closed.
@(private)
fence_retention :: proc(o: ^Owner, items: []Retention_Item, fences: []i32, a: mem.Allocator) -> (err: Error) {
 slots, allocation_error := make([]int, MAX_IDS + 1, a)
 if allocation_error != nil { return .Out_Of_Memory }
 defer delete(slots, a)
 for item, i in items {
  if item.head.ordinal < 1 || item.head.ordinal > MAX_IDS || slots[item.head.ordinal] != 0 { return .Corrupt }
  slots[item.head.ordinal] = i + 1
 }
 for slot in slots {
  if slot == 0 { continue }
  item := items[slot-1]
  if item.decision.status != .Applied {
   check_fence(o, item.head.ordinal) or_return
   continue
  }
  fences[slot-1] = acquire_pin(o.root.store_fd, File_Identity{device = o.root.device, inode = o.root.inode}, item.head.ordinal, true) or_return
 }
 return .None
}

// Plan on one read before the write lock, for a named write without a preview
// digest. A recorded retry wins over any planning.
@(private)
prepare_retention :: proc(o: ^Owner, caller: Caller, req: Retention_Request, fingerprint: Digest, a: mem.Allocator) -> (result: Retention_Result, found: bool, digest: Digest, err: Error) {
 sql_execute(o.db, "BEGIN") or_return
 local, matched, planned, failure := prepare_retention_in_transaction(o, caller, req, fingerprint, a)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  release_retention_result(&local)
  return {}, false, {}, .Unknown
 }
 if failure != .None { release_retention_result(&local); return {}, false, {}, failure }
 return local, matched, planned, .None
}

@(private)
prepare_retention_in_transaction :: proc(o: ^Owner, caller: Caller, req: Retention_Request, fingerprint: Digest, a: mem.Allocator) -> (result: Retention_Result, found: bool, digest: Digest, err: Error) {
 sql_check_authority(o.db, o.root.authority) or_return
 check_layout(o.db, o.root.authority) or_return
 result, found = replay_retention(o, caller.principal, req.request, fingerprint, a) or_return
 if found { return }
 items, planned := plan_retention(o, req, a) or_return
 release_retention_items(items, a)
 digest = planned
 return
}

// Apply one checked plan to every selected workflow in one transaction. An
// exact retry returns the recorded outcome. An empty change writes nothing.
apply_retention :: proc(o: ^Owner, caller: Caller, req: Retention_Request, a: mem.Allocator) -> (result: Retention_Result, err: Error) {
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 check_retention_request(caller, req, true) or_return
 fingerprint := retention_fingerprint(o.root.authority, caller, req)
 now := time.tick_now()
 guard := Operation_Guard{started = now, last = now, cancelled = o.cancel}
 guard_check(&guard) or_return
 identity, valid := validate_identity(o.root.store_fd, o.candidate_fd, "catalog.sqlite", false)
 if !valid || identity != o.identity { return {}, .Corrupt }
 expected := req.plan
 if !req.has_plan {
  prior, found, planned := prepare_retention(o, caller, req, fingerprint, a) or_return
  if found { return prior, .None }
  expected = planned
 }
 sql_execute(o.db, "BEGIN IMMEDIATE") or_return
 active := true
 candidate: Retention_Result
 fences: []i32
 failure := apply_retention_in_transaction(o, caller, req, fingerprint, expected, &guard, &active, &candidate, &fences, a)
 if active && sql_rollback(o.db) != .None {
  o.quarantined = true
  failure = .Unknown
 }
 for fd in fences { if fd >= 0 { _ = posix.close(posix.FD(fd)) } }
 delete(fences, a)
 if failure != .None {
  release_retention_result(&candidate)
  return {}, failure
 }
 return candidate, .None
}

// Holds acquired fences until the caller has completed the transaction.
@(private)
apply_retention_in_transaction :: proc(o: ^Owner, caller: Caller, req: Retention_Request, fingerprint, expected: Digest, guard: ^Operation_Guard, active: ^bool, candidate: ^Retention_Result, fences: ^[]i32, a: mem.Allocator) -> Error {
 sql_check_authority(o.db, o.root.authority) or_return
 check_layout(o.db, o.root.authority) or_return
 replay, found := replay_retention(o, caller.principal, req.request, fingerprint, a) or_return
 if found {
  candidate^ = replay
  return .None
 }
 items, digest := plan_retention(o, req, a) or_return
 defer release_retention_items(items, a)
 if digest != expected { return .Conflict }
 allocated_fences, fence_error := make([]i32, len(items), a)
 if fence_error != nil { return .Out_Of_Memory }
 fences^ = allocated_fences
 for &fd in fences^ { fd = -1 }
 fence_retention(o, items, fences^, a) or_return
 changed := changed_targets(items)
 limits := load_limits(o.db, changed, 0) or_return
 if limits.high_water > max(i64) - changed { return .Full }
 candidate^ = retention_result(items, digest, a) or_return
 // Nothing to remove reserves no key and keeps the schema.
 if changed == 0 {
  return .None
 }
 from := layout_of(o.db) or_return
 if !from.retention {
  upgrade_activation(o.db, o.root.authority, from, RETENTION_LAYOUT, true) or_return
 }
 retention_id := insert_retention_request(o, caller, req, fingerprint, digest, len(items)) or_return
 high_water := limits.high_water
 for &item, position in items {
  guard_check(guard) or_return
  commit: i64
  if item.decision.status == .Applied {
   commit = publish_retention(o, caller, req, &item, position, fingerprint, high_water, a) or_return
   high_water += 1
  }
  insert_retention_target(o, retention_id, position, &item, commit) or_return
 }
 check_layout(o.db, o.root.authority) or_return
 verify_retention(o, items, a) or_return
 after, still := validate_identity(o.root.store_fd, o.candidate_fd, "catalog.sqlite", false)
 if !still || after != o.identity { return .Corrupt }
 commit_publication(o, guard, active) or_return
 o.activation = true
 return .None
}
