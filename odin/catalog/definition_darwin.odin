package catalog

// Typed local definition edits: literal text update, undo and redo over the
// immutable history. One transaction owns the cursor move and the publication.

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import de "../definitionedit"
import fp "../flowplan"
import host "../planhost"

// All strings and inputs are borrowed for the call. version is the content
// sequence at the cursor and revision is the live head sequence.
Definition_Request :: struct {
 action: de.Action,
 id: string,
 version, revision: i64,
 request: Request_ID,
 node, text: string,
 reason, actor, actor_kind, evidence: string,
 inputs: host.Inputs,
}

// document is present only for a caller with the source right.
Definition_Result :: struct {
 version, revision: i64,
 replayed: bool,
 document: []u8,
 allocator: mem.Allocator,
}

release_definition_result :: proc(r: ^Definition_Result) {
 if r == nil { return }
 if r.document != nil { mem.zero_slice(r.document); delete(r.document, r.allocator) }
 r^ = {}
}

@(private)
DEFINITION_EVENTS_SQL :: "CREATE TABLE definition_events (commit_id INTEGER PRIMARY KEY, id TEXT NOT NULL, seq INTEGER NOT NULL CHECK(seq>1), operation INTEGER NOT NULL CHECK(operation BETWEEN 1 AND 3), prior_seq INTEGER NOT NULL CHECK(prior_seq>0), version_seq INTEGER NOT NULL CHECK(version_seq>0), prior_revision INTEGER NOT NULL CHECK(prior_revision>0), principal TEXT NOT NULL, actor TEXT NOT NULL, annotation TEXT NOT NULL, UNIQUE(id,seq), FOREIGN KEY(commit_id) REFERENCES receipts(commit_id), FOREIGN KEY(id,seq) REFERENCES history(id,seq)) STRICT"

// The retention layout admits one more event operation.
@(private)
RETENTION_EVENTS_SQL :: "CREATE TABLE definition_events (commit_id INTEGER PRIMARY KEY, id TEXT NOT NULL, seq INTEGER NOT NULL CHECK(seq>1), operation INTEGER NOT NULL CHECK(operation BETWEEN 1 AND 4), prior_seq INTEGER NOT NULL CHECK(prior_seq>0), version_seq INTEGER NOT NULL CHECK(version_seq>0), prior_revision INTEGER NOT NULL CHECK(prior_revision>0), principal TEXT NOT NULL, actor TEXT NOT NULL, annotation TEXT NOT NULL, UNIQUE(id,seq), FOREIGN KEY(commit_id) REFERENCES receipts(commit_id), FOREIGN KEY(id,seq) REFERENCES history(id,seq)) STRICT"

// The audit layout adds a nullable timestamp and the publication operations. Only
// a seed has no prior branch.
@(private)
AUDIT_EVENTS_SQL :: "CREATE TABLE definition_events (commit_id INTEGER PRIMARY KEY, id TEXT NOT NULL, seq INTEGER NOT NULL CHECK(seq>=1), operation INTEGER NOT NULL CHECK(operation BETWEEN 1 AND 8), prior_seq INTEGER NOT NULL, version_seq INTEGER NOT NULL CHECK(version_seq>0), prior_revision INTEGER NOT NULL, principal TEXT NOT NULL, actor TEXT NOT NULL, annotation TEXT NOT NULL, created_at TEXT, CHECK(CASE WHEN operation=5 THEN seq=1 AND prior_seq=0 AND prior_revision=0 ELSE seq>1 AND prior_seq>0 AND prior_revision>0 END), UNIQUE(id,seq), FOREIGN KEY(commit_id) REFERENCES receipts(commit_id), FOREIGN KEY(id,seq) REFERENCES history(id,seq)) STRICT"

@(private)
META_V5_SCHEMA :: "CREATE TABLE meta_next (singleton INTEGER PRIMARY KEY CHECK(singleton=1), authority BLOB NOT NULL CHECK(length(authority)=16), version INTEGER NOT NULL CHECK(version=5), high_water INTEGER NOT NULL CHECK(high_water>=0)) STRICT"

@(private)
audit_schema := [5]cstring {
 "CREATE TEMP TABLE definition_events_carry AS SELECT * FROM definition_events",
 "DROP TABLE definition_events",
 AUDIT_EVENTS_SQL,
 "INSERT INTO definition_events(commit_id,id,seq,operation,prior_seq,version_seq,prior_revision,principal,actor,annotation) SELECT commit_id,id,seq,operation,prior_seq,version_seq,prior_revision,principal,actor,annotation FROM definition_events_carry",
 "DROP TABLE definition_events_carry",
}

// Stored event operations one to three follow de.Action. Five to eight record
// publications that start a new branch.
@(private)
RETENTION_OPERATION :: 4
@(private)
SEED_OPERATION :: 5
@(private)
PATCH_OPERATION :: 6
@(private)
RESTORE_OPERATION :: 7
@(private)
FORCE_OPERATION :: 8

@(private)
sql_row :: proc(db: rawptr, query: cstring, out: []i64) -> Error {
 stmt, err := sql_prepare(db, query)
 if err != .None { return .Corrupt }
 defer _ = sql_finish(stmt)
 if sqlite3_step(stmt) != SQLITE_ROW { return .Corrupt }
 for &v, i in out {
  if sqlite3_column_type(stmt, i32(i)) != SQLITE_INTEGER { return .Corrupt }
  v = sqlite3_column_int64(stmt, i32(i))
 }
 if sqlite3_step(stmt) != SQLITE_DONE { return .Corrupt }
 return .None
}

// false for an unchanged store, true for the complete extension. Anything in
// between is corrupt. The caller holds a transaction.
@(private)
definition_schema_state :: proc(db: rawptr) -> (bool, Error) {
 shape: [3]i64
 if sql_row(db, "SELECT (SELECT count(*) FROM sqlite_master WHERE name='definition_events'), (SELECT count(*) FROM pragma_table_info('receipts')), (SELECT count(*) FROM pragma_table_info('receipts') WHERE name='definition' AND type='INTEGER' AND \"notnull\"=0 AND pk=0)", shape[:]) != .None { return false, .Corrupt }
 if shape == ([3]i64{0, 5, 0}) { return false, .None }
 if shape != ([3]i64{1, 6, 1}) { return false, .Corrupt }
 stmt, err := sql_prepare(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='definition_events' AND sql=(CASE (SELECT version FROM meta WHERE singleton=1) WHEN 5 THEN ?3 WHEN 4 THEN ?2 ELSE ?1 END)")
 if err != .None { return false, .Corrupt }
 defer _ = sql_finish(stmt)
 if sql_bind_text(stmt, 1, DEFINITION_EVENTS_SQL) != .None || sql_bind_text(stmt, 2, RETENTION_EVENTS_SQL) != .None || sql_bind_text(stmt, 3, AUDIT_EVENTS_SQL) != .None { return false, .Corrupt }
 if sqlite3_step(stmt) != SQLITE_ROW || sqlite3_column_int64(stmt, 0) != 1 || sqlite3_step(stmt) != SQLITE_DONE { return false, .Corrupt }
 // Every marked receipt has exactly one event with its one matching item.
 if sql_scalar(db, "SELECT CASE WHEN (SELECT count(*) FROM receipts WHERE definition=1)=(SELECT count(*) FROM definition_events) AND (SELECT count(*) FROM definition_events e JOIN receipts r ON r.commit_id=e.commit_id JOIN receipt_items i ON i.commit_id=e.commit_id AND i.position=0 AND i.id=e.id AND i.seq=e.seq WHERE r.definition=1)=(SELECT count(*) FROM definition_events) AND NOT EXISTS (SELECT 1 FROM receipt_items i JOIN definition_events e ON e.commit_id=i.commit_id WHERE i.position<>0) THEN 1 ELSE 0 END", 1) != .None { return false, .Corrupt }
 return true, .None
}

@(private)
valid_label :: proc(value: string, limit: int) -> bool {
 if len(value) > limit || !utf8.valid_string(value) { return false }
 for c in value { if c < 32 || (c >= 127 && c <= 159) { return false } }
 return true
}

// The bounded audit labels shared by local definition operations.
@(private)
valid_edit_labels :: proc(reason, actor, actor_kind, evidence: string) -> bool {
 if len(strings.trim_space(reason)) == 0 || !valid_label(reason, MAX_REASON_BYTES) || !valid_label(evidence, MAX_REASON_BYTES - len(reason)) { return false }
 return valid_label(actor, MAX_PRINCIPAL_BYTES) && valid_label(actor_kind, MAX_PRINCIPAL_BYTES - len(actor))
}

// Rights and bounded syntax, checked before any lookup or effect.
@(private)
check_definition_request :: proc(caller: Caller, req: Definition_Request, write: bool) -> Error {
 if !valid_principal(caller.principal) || !caller.read || !caller.author { return .Unauthorized }
 if !valid_id(req.id) || req.version <= 0 || req.revision <= 0 { return .Invalid_Input }
 if write && req.request == (Request_ID{}) { return .Invalid_Input }
 if !valid_edit_labels(req.reason, req.actor, req.actor_kind, req.evidence) { return .Invalid_Input }
 if req.action == .Update {
  if len(req.text) == 0 || len(req.text) > fp.TEXT_EDIT_MAX_BYTES || len(req.node) > MAX_ID_BYTES { return .Invalid_Input }
 } else if req.text != "" || req.node != "" { return .Invalid_Input }
 if host.check_inputs(req.inputs) != .None { return .Invalid_Input }
 return .None
}

@(private)
definition_fingerprint :: proc(authority: [16]u8, caller: Caller, req: Definition_Request) -> Digest {
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx, transmute([]u8)string("noko-definition-edit-1"))
 authority_copy := authority
 sha2.update(&ctx, authority_copy[:])
 op := [1]u8{u8(req.action) + 1}
 sha2.update(&ctx, op[:])
 for part in ([8]string{caller.principal, req.id, req.node, req.text, req.reason, req.actor, req.actor_kind, req.evidence}) {
  hash_bytes(&ctx, transmute([]u8)part)
 }
 hash_u64(&ctx, u64(req.version)); hash_u64(&ctx, u64(req.revision))
 items := [1]Change_Item{{id = req.id, inputs = req.inputs}}
 hash_inputs(&ctx, Change{items = items[:]})
 out: Digest
 sha2.final(&ctx, out[:])
 return out
}

@(private)
Definition_Branch :: struct {
 entries: []i64, // one spare slot beyond the events
 count, index: int,
 upgraded: bool,
}

// Rebuild the branch from the last ordinary or branch starting publication.
// Every later head must have exactly one event that the pure decision accepts.
@(private)
load_branch :: proc(o: ^Owner, head: Head, a: mem.Allocator) -> (result: Definition_Branch, err: Error) {
 upgraded := definition_schema_state(o.db) or_return
 base := head.key.sequence
 if upgraded {
  stmt := sql_prepare_checked(o.db, "SELECT coalesce(max(h.seq),0) FROM history h JOIN receipts r ON r.commit_id=h.commit_id LEFT JOIN definition_events e ON e.id=h.id AND e.seq=h.seq WHERE h.id=?1 AND (r.definition IS NULL OR e.operation>=5)") or_return
  defer _ = sql_finish(stmt)
  sql_bind_text(stmt, 1, head.key.id) or_return
  if sqlite3_step(stmt) != SQLITE_ROW || sqlite3_column_type(stmt, 0) != SQLITE_INTEGER { return {}, .Corrupt }
  base = sqlite3_column_int64(stmt, 0)
 }
 return fold_branch(o, head.key.id, base, max(i64), head.key.sequence, upgraded, a)
}

// Fold the events after one ordinary publication at base, up to sequence bound.
// The folded branch must reach exactly end.
@(private)
fold_branch :: proc(o: ^Owner, id: string, base, bound, end: i64, upgraded: bool, a: mem.Allocator) -> (result: Definition_Branch, err: Error) {
 span := end - base
 if base < 1 || span < 0 || span > MAX_HISTORY { return {}, .Corrupt }
 entries, alloc_err := make([]i64, int(span) + 2, a)
 if alloc_err != nil { return {}, .Out_Of_Memory }
 success := false
 defer if !success { delete(entries, a) }
 entries[0] = base
 count, index := 1, 0
 revision := base
 if span > 0 {
  stmt := sql_prepare_checked(o.db, "SELECT e.seq, e.operation, e.prior_seq, e.version_seq, e.prior_revision, h.kind, coalesce(h.restore_seq,0), h.commit_id-e.commit_id, e.commit_id FROM definition_events e JOIN history h ON h.id=e.id AND h.seq=e.seq WHERE e.id=?1 AND e.seq>?2 AND e.seq<=?3 ORDER BY e.seq") or_return
  defer _ = sql_finish(stmt)
  sql_bind_text(stmt, 1, id) or_return
  sql_error(sqlite3_bind_int64(stmt, 2, base)) or_return
  sql_error(sqlite3_bind_int64(stmt, 3, bound)) or_return
  for {
   rc := sqlite3_step(stmt)
   if rc == SQLITE_DONE { break }
   if rc != SQLITE_ROW { return {}, sql_error(rc) }
   row: [9]i64
   for &v, i in row {
    if sqlite3_column_type(stmt, i32(i)) != SQLITE_INTEGER { return {}, .Corrupt }
    v = sqlite3_column_int64(stmt, i32(i))
   }
   seq, operation, prior, version, prior_revision := row[0], row[1], row[2], row[3], row[4]
   if seq != revision + 1 || prior_revision != revision || operation < 1 || operation > RETENTION_OPERATION || row[7] != 0 { return {}, .Corrupt }
   // A recorded cleanup filters the branch at its own revision only.
   if operation == RETENTION_OPERATION {
    if prior != entries[index] || version != entries[index] || row[5] != i64(Intent.Restore) + 1 || row[6] != version { return {}, .Corrupt }
    count, index = apply_recorded_retention(o, row[8], id, entries[:count], index, revision, a) or_return
    revision = seq
    continue
   }
   action := de.Action(operation - 1)
   d := de.decide(entries[:count], index, revision, action, {prior, prior_revision})
   if d.status != .Applied || d.version != version { return {}, .Corrupt }
   if action == .Update {
    if row[5] != i64(Intent.Update) + 1 || row[6] != 0 { return {}, .Corrupt }
    entries[d.index] = d.version
   } else if row[5] != i64(Intent.Restore) + 1 || row[6] != version {
    return {}, .Corrupt
   }
   count, index, revision = d.count, d.index, d.revision
  }
 }
 if revision != end { return {}, .Corrupt }
 success = true
 return {entries, count, index, upgraded}, .None
}

@(private)
sql_prepare_checked :: proc(db: rawptr, query: cstring) -> (rawptr, Error) {
 stmt, err := sql_prepare(db, query)
 if err != .None { return nil, .Corrupt }
 return stmt, .None
}

// A branch member that cannot load is damage, not a caller error.
@(private)
load_member :: proc(o: ^Owner, id: string, sequence: i64, inputs: host.Inputs, a: mem.Allocator) -> (Loaded_Snapshot, Error) {
 loaded, err := load_snapshot(o, {authority = o.root.authority, id = id, sequence = sequence}, a, nil, inputs)
 if err == .Missing { return {}, .Corrupt }
 if err != .None { return {}, err }
 if loaded.kind == .Delete { release_snapshot(&loaded); return {}, .Corrupt }
 return loaded, .None
}

@(private)
text_error :: proc(e: fp.Text_Edit_Error) -> Error {
 switch e {
 case .None: return .None
 case .Invalid_Source, .Invalid_Text: return .Invalid_Input
 case .Missing_Node: return .Missing
 case .Ambiguous_Node, .Unchanged: return .Invalid_Target
 case .Unsupported_Node: return .Unsupported
 case .Too_Large: return .Full
 case .Out_Of_Memory: return .Out_Of_Memory
 }
 return .Corrupt
}

// Decide and compile one edit inside the caller's transaction. No writes. The
// caller releases prepared with release_prepared.
@(private)
plan_definition :: proc(o: ^Owner, req: Definition_Request, prepared: ^Prepared_Revision, a: mem.Allocator) -> (decision: de.Decision, head: Head, upgraded: bool, err: Error) {
 exists: bool
 head, exists = query_head(o, req.id) or_return
 if !exists { err = .Missing; return }
 if !head.user_owned || head.claimed { err = .Reserved; return }
 if !head.live { err = .Missing; return }
 // The head borrows the request ID, which outlives the transaction.
 branch := load_branch(o, head, a) or_return
 defer delete(branch.entries, a)
 upgraded = branch.upgraded
 decision = de.decide(branch.entries[:branch.count], branch.index, head.key.sequence, req.action, {req.version, req.revision})
 switch decision.status {
 case .Applied:
 case .Stale: err = .Conflict; return
 case .Empty: err = .Invalid_Target; return
 case .Full: err = .Full; return
 case .Invalid: err = .Corrupt; return
 }
 current := load_member(o, req.id, head.key.sequence, req.inputs, a) or_return
 defer release_snapshot(&current)
 content := load_member(o, req.id, branch.entries[branch.index], req.inputs, a) or_return
 defer release_snapshot(&content)
 if string(current.bytes) != string(content.bytes) { err = .Corrupt; return }
 prepared.head = head
 prepared.head.key.sequence = decision.revision
 if req.action == .Update {
  bytes, text_err := fp.replace_literal_text(current.bytes, req.inputs.bindings, req.node, req.text, a)
  if text_err != .None { err = text_error(text_err); return }
  prepared.bytes = bytes
  plan, diagnostic, compile_err := compile_candidate_inputs(req.id, bytes, req.inputs, candidate_caps(), a)
  if compile_err != .None {
   err = .Out_Of_Memory if diagnostic.code == .Out_Of_Memory else compile_err
   return
  }
  summary, ok := fp.summary(&plan)
  if ok { prepared.revision, prepared.instance = summary.revision, summary.instance }
  fp.release(&plan)
  if !ok { err = .Invalid_Input; return }
 } else {
  selected := load_member(o, req.id, decision.version, req.inputs, a) or_return
  defer release_snapshot(&selected)
  prepared.bytes = selected.bytes
  selected.bytes = nil
  prepared.revision, prepared.instance = selected.revision, selected.instance
  prepared.restore = decision.version
 }
 return
}

@(private)
copy_document :: proc(result: ^Definition_Result, caller: Caller, bytes: []u8, a: mem.Allocator) -> Error {
 result.allocator = a
 if !caller.source { return .None }
 out, err := make([]u8, len(bytes), a)
 if err != nil { return .Out_Of_Memory }
 copy(out, bytes)
 result.document = out
 return .None
}

// Exact retry of an earlier edit. found is false when the request is new.
@(private)
replay_definition :: proc(o: ^Owner, caller: Caller, req: Definition_Request, fingerprint: Digest, a: mem.Allocator) -> (result: Definition_Result, found: bool, err: Error) {
 result.version, result.revision, found = replay_event(o, caller.principal, req.request, fingerprint) or_return
 if !found { return }
 result.replayed = true
 content := load_member(o, req.id, result.version, req.inputs, a) or_return
 defer release_snapshot(&content)
 copy_document(&result, caller, content.bytes, a) or_return
 return
}

// The recorded outcome of an exact retry. A key that names other work or a
// cleanup is a conflict.
@(private)
replay_event :: proc(o: ^Owner, principal: string, key: Request_ID, fingerprint: Digest) -> (version, revision: i64, found: bool, err: Error) {
 stmt := sql_prepare_checked(o.db, "SELECT fingerprint, commit_id FROM receipts WHERE principal=?1 AND request=?2") or_return
 defer _ = sql_finish(stmt)
 request := key
 sql_bind_text(stmt, 1, principal) or_return
 sql_bind_blob(stmt, 2, request[:]) or_return
 rc := sqlite3_step(stmt)
 if rc == SQLITE_DONE {
  used := retention_key_used(o.db, principal, request) or_return
  if used { err = .Request_Conflict }
  return
 }
 if rc != SQLITE_ROW { err = sql_error(rc); return }
 stored: Digest
 n, blob_err := sql_column_blob(stmt, 0, stored[:])
 if blob_err != .None || n != len(stored) || sqlite3_column_type(stmt, 1) != SQLITE_INTEGER { err = .Corrupt; return }
 if stored != fingerprint { err = .Request_Conflict; return }
 commit := sqlite3_column_int64(stmt, 1)
 event := sql_prepare_checked(o.db, "SELECT seq, version_seq FROM definition_events WHERE commit_id=?1") or_return
 defer _ = sql_finish(event)
 sql_error(sqlite3_bind_int64(event, 1, commit)) or_return
 if sqlite3_step(event) != SQLITE_ROW || sqlite3_column_type(event, 0) != SQLITE_INTEGER || sqlite3_column_type(event, 1) != SQLITE_INTEGER { err = .Corrupt; return }
 revision = sqlite3_column_int64(event, 0)
 version = sqlite3_column_int64(event, 1)
 found = true
 return
}

@(private)
record_definition :: proc(o: ^Owner, caller: Caller, req: Definition_Request, commit: i64, decision: de.Decision, upgraded: bool) -> Error {
 if !upgraded {
  from := layout_of(o.db) or_return
  target := from
  target.definitions = true
  upgrade_activation(o.db, o.root.authority, from, target, true) or_return
 }
 return insert_definition_event(o, {
  principal = caller.principal, actor = req.actor, actor_kind = req.actor_kind, annotation = req.evidence,
  id = req.id, commit = commit, sequence = decision.revision, operation = i64(req.action) + 1,
  prior = req.version, version = decision.version, prior_revision = req.revision,
 })
}

// Strings are borrowed for the call.
@(private)
Definition_Event :: struct {
 principal, actor, actor_kind, annotation, id: string,
 commit, sequence, operation, prior, version, prior_revision: i64,
}

// Mark the receipt of one publication and record its event. The layout
// already carries the definition extension and the caller owns the
// transaction.
@(private)
insert_definition_event :: proc(o: ^Owner, record: Definition_Event) -> Error {
 commit := record.commit
 mark := sql_prepare_checked(o.db, "UPDATE receipts SET definition=1 WHERE commit_id=?1") or_return
 err := sql_error(sqlite3_bind_int64(mark, 1, commit))
 if err == .None { err = sql_error(sqlite3_step(mark)) }
 changed := sqlite3_changes(o.db)
 finished := sql_finish(mark)
 if err != .None { return err }
 if finished != .None { return finished }
 if changed != 1 { return .Corrupt }
 // actor is stored as kind:actor. Labels never grant rights.
 actor: [MAX_PRINCIPAL_BYTES + 1]u8
 used := copy(actor[:], record.actor_kind)
 if used > 0 { actor[used] = ':'; used += 1 }
 used += copy(actor[used:], record.actor)
 layout := layout_of(o.db) or_return
 query: cstring = "INSERT INTO definition_events(commit_id,id,seq,operation,prior_seq,version_seq,prior_revision,principal,actor,annotation) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)"
 if layout.audit { query = "INSERT INTO definition_events(commit_id,id,seq,operation,prior_seq,version_seq,prior_revision,principal,actor,annotation,created_at) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)" }
 stamp: [TIMESTAMP_BYTES]u8
 event := sql_prepare_checked(o.db, query) or_return
 numbers := [6][2]i64{{1, commit}, {3, record.sequence}, {4, record.operation}, {5, record.prior}, {6, record.version}, {7, record.prior_revision}}
 for pair in numbers { if err == .None { err = sql_error(sqlite3_bind_int64(event, i32(pair[0]), pair[1])) } }
 if err == .None { err = sql_bind_text(event, 2, record.id) }
 if err == .None { err = sql_bind_text(event, 8, record.principal) }
 if err == .None { err = sql_bind_text(event, 9, string(actor[:used])) }
 if err == .None { err = sql_bind_text(event, 10, record.annotation) }
 if err == .None && layout.audit { err = sql_bind_text(event, 11, utc_timestamp(stamp[:], time.now())) }
 if err == .None { err = sql_error(sqlite3_step(event)) }
 finished = sql_finish(event)
 if err != .None { return err }
 return finished
}

// Apply one edit and return the selected version at its fresh revision. An
// exact retry returns the original result without moving again.
edit_definition :: proc(o: ^Owner, caller: Caller, req: Definition_Request, a: mem.Allocator) -> (result: Definition_Result, err: Error) {
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 check_definition_request(caller, req, true) or_return
 fingerprint := definition_fingerprint(o.root.authority, caller, req)
 now := time.tick_now()
 guard := Operation_Guard{started = now, last = now, cancelled = o.cancel}
 guard_check(&guard) or_return
 identity, valid := validate_identity(o.root.store_fd, o.candidate_fd, "catalog.sqlite", false)
 if !valid || identity != o.identity { return {}, .Corrupt }
 sql_execute(o.db, "BEGIN IMMEDIATE") or_return
 active := true
 prepared := [1]Prepared_Revision{{fence = -1, allocator = a}}
 candidate, failure := edit_definition_in_transaction(o, caller, req, a, fingerprint, &guard, &active, prepared[:])
 completion := Error.None
 if active { completion = sql_rollback(o.db) }
 release_prepared(prepared[:])
 if completion != .None {
  o.quarantined = true
  release_definition_result(&candidate)
  return {}, .Unknown
 }
 if failure != .None { release_definition_result(&candidate); return {}, failure }
 return candidate, .None
}

@(private)
edit_definition_in_transaction :: proc(o: ^Owner, caller: Caller, req: Definition_Request, a: mem.Allocator, fingerprint: Digest, guard: ^Operation_Guard, active: ^bool, prepared: []Prepared_Revision) -> (result: Definition_Result, err: Error) {
 sql_check_authority(o.db, o.root.authority) or_return
 check_layout(o.db, o.root.authority) or_return
 replay, found := replay_definition(o, caller, req, fingerprint, a) or_return
 if found {
  result = replay
  return result, .None
 }
 decision, head, upgraded := plan_definition(o, req, &prepared[0], a) or_return
 limits := load_limits(o.db, 1, 0) or_return
 // A store with another extension needs the joint layout for its first edit.
 from := layout_of(o.db) or_return
 target := layout_after(from, .Edit)
 joint := !from.definitions && target.marker
 if joint {
  upgrade_activation(o.db, o.root.authority, from, target, true) or_return
  upgraded = true
 }
 heads := [1]Head{prepared[0].head}
 intent: Intent = .Update if req.action == .Update else .Restore
 receipt := receipt_from_heads(req.request, intent, limits.high_water + 1, heads[:], a) or_return
 defer release_receipt(&receipt)
 items := [1]Change_Item{{id = req.id, expected = head.key}}
 if req.action == .Update {
  items[0].bytes = prepared[0].bytes
 } else {
  items[0].target = {authority = o.root.authority, id = req.id, sequence = decision.version}
 }
 change := Change{intent = intent, items = items[:], reason = req.reason}
 result.version, result.revision = decision.version, decision.revision
 copy_document(&result, caller, prepared[0].bytes, a) or_return
 publish_prepared(o, caller, change, fingerprint, prepared[:], receipt, limits.high_water) or_return
 record_definition(o, caller, req, receipt.commit, decision, upgraded) or_return
 if joint { check_layout(o.db, o.root.authority) or_return }
 commit_publication(o, guard, active) or_return
 if joint { o.activation = true }
 return result, .None
}

// The same decision, limits and compilation as edit_definition on one
// consistent read. Nothing is written and no request ID is reserved. The
// result holds prospective values only.
preview_definition :: proc(o: ^Owner, caller: Caller, req: Definition_Request, a: mem.Allocator) -> (result: Definition_Result, err: Error) {
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 check_definition_request(caller, req, false) or_return
 sql_execute(o.db, "BEGIN") or_return
 prepared := [1]Prepared_Revision{{fence = -1, allocator = a}}
 candidate, failure := preview_definition_in_transaction(o, caller, req, a, prepared[:])
 completion := sql_rollback(o.db)
 release_prepared(prepared[:])
 if completion != .None {
  o.quarantined = true
  release_definition_result(&candidate)
  return {}, .Unknown
 }
 if failure != .None { release_definition_result(&candidate); return {}, failure }
 return candidate, .None
}

@(private)
preview_definition_in_transaction :: proc(o: ^Owner, caller: Caller, req: Definition_Request, a: mem.Allocator, prepared: []Prepared_Revision) -> (result: Definition_Result, err: Error) {
 sql_check_authority(o.db, o.root.authority) or_return
 decision, _, _ := plan_definition(o, req, &prepared[0], a) or_return
 _ = load_limits(o.db, 1, 0) or_return
 result.version, result.revision = decision.version, decision.revision
 copy_document(&result, caller, prepared[0].bytes, a) or_return
 return
}

// Current cursor version and revision of one live definition.
current_definition :: proc(o: ^Owner, caller: Caller, id: string, a: mem.Allocator) -> (result: Definition_Result, err: Error) {
 if !valid_principal(caller.principal) || !caller.read { return {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined || !valid_id(id) { return {}, .Invalid_Input }
 sql_execute(o.db, "BEGIN") or_return
 local, failure := current_definition_in_transaction(o, caller, id, a)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  release_definition_result(&local)
  return {}, .Unknown
 }
 if failure != .None { release_definition_result(&local); return {}, failure }
 return local, .None
}

@(private)
current_definition_in_transaction :: proc(o: ^Owner, caller: Caller, id: string, a: mem.Allocator) -> (result: Definition_Result, err: Error) {
 sql_check_authority(o.db, o.root.authority) or_return
 head, exists := query_head(o, id) or_return
 if !exists || !head.live { return {}, .Missing }
 branch := load_branch(o, head, a) or_return
 defer delete(branch.entries, a)
 content := load_member(o, id, head.key.sequence, {}, a) or_return
 defer release_snapshot(&content)
 result.version, result.revision = branch.entries[branch.index], head.key.sequence
 copy_document(&result, caller, content.bytes, a) or_return
 return
}
