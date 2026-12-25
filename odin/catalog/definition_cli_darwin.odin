package catalog

// Storage side of `noko workflow definition` and `workflow version`: one
// consistent history view, verified content reads and the publication of a
// whole edited document as a definition update. See
// docs/migration/noko-cli-workflow-definitions-and-versions.md.

import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import "core:time"
import dc "../definitioncli"
import de "../definitionedit"
import dr "../definitionretention"
import fp "../flowplan"

// rows hold every content revision since the latest deletion in ascending
// order. Their owner borrows the id of the call. cursor is the current version.
Definition_CLI_History :: struct {
 rows: [dynamic]dc.Row,
 cursor, revision: i64,
}

release_definition_cli_history :: proc(h: ^Definition_CLI_History) {
 if h == nil { return }
 if h.rows != nil { delete(h.rows) }
 h^ = {}
}

// Strings and bytes are borrowed for the call. version and revision are the
// fences the caller observed or named. Only named fences enter the request
// fingerprint, so an exact retry with defaults still matches. input is the
// operation argument that selected the new document.
Publish_Request :: struct {
 id, operation, input: string,
 version, revision: i64,
 named_version, named_revision: bool,
 request: Request_ID,
 bytes: []u8,
 reason, actor, actor_kind, evidence: string,
 has_keep: bool,
 keep: int,
}

Publish_Result :: struct {
 version, revision: i64,
 digest: Digest,
 replayed: bool,
}

// Domain separation of the derived cleanup key of one publication.
@(private)
PUBLISH_CLEANUP_POSITION :: 1

@(private)
apply_cleanup_record :: proc(o: ^Owner, commit: i64, id: string, rows: []dc.Row, cursor: i64, a: mem.Allocator) -> (err: Error) {
 stmt := sql_prepare_checked(o.db, "SELECT retention_id, position, removed FROM retention_targets WHERE commit_id=?1 AND id=?2") or_return
 defer _ = sql_finish(stmt)
 sql_error(sqlite3_bind_int64(stmt, 1, commit)) or_return
 sql_bind_text(stmt, 2, id) or_return
 if sqlite3_step(stmt) != SQLITE_ROW { return .Corrupt }
 numbers: [3]i64
 for &value, i in numbers {
  if sqlite3_column_type(stmt, i32(i)) != SQLITE_INTEGER { return .Corrupt }
  value = sqlite3_column_int64(stmt, i32(i))
 }
 if numbers[2] < 1 || numbers[2] > MAX_HISTORY { return .Corrupt }
 removed, allocation_error := make([]i64, int(numbers[2]), a)
 if allocation_error != nil { return .Out_Of_Memory }
 defer delete(removed, a)
 load_removed(o.db, numbers[0], numbers[1], removed) or_return
 for sequence in removed {
  if sequence == cursor || !dc.unlist(rows, id, sequence) { return .Corrupt }
 }
 return .None
}

@(private)
HISTORY_INITIAL_CAPACITY :: 8

// Append one content revision at the cursor. Room is reserved first, so
// exhaustion is reported as itself and a push refusal means damaged storage.
@(private)
push_version :: proc(history: ^Definition_CLI_History, id: string, sequence: i64) -> Error {
 if len(history.rows) == cap(history.rows) {
  if reserve(&history.rows, max(HISTORY_INITIAL_CAPACITY, 2 * cap(history.rows))) != nil { return .Out_Of_Memory }
 }
 if !dc.push(&history.rows, id, history.cursor, sequence) { return .Corrupt }
 history.cursor = sequence
 return .None
}

// Rebuild the listed versions from ordinary publications and definition
// events, then require the verified live branch to agree. The caller holds a
// transaction.
@(private)
walk_history :: proc(o: ^Owner, head: Head, a: mem.Allocator) -> (result: Definition_CLI_History, err: Error) {
 id := head.key.id
 upgraded := definition_schema_state(o.db) or_return
 query: cstring = "SELECT seq, kind, 0, 0, 0 FROM history WHERE id=?1 ORDER BY seq"
 if upgraded {
  query = "SELECT h.seq, h.kind, coalesce(e.operation,0), coalesce(e.version_seq,0), coalesce(e.commit_id,0) FROM history h LEFT JOIN definition_events e ON e.id=h.id AND e.seq=h.seq WHERE h.id=?1 ORDER BY h.seq"
 }
 stmt := sql_prepare_checked(o.db, query) or_return
 defer _ = sql_finish(stmt)
 sql_bind_text(stmt, 1, id) or_return
 history := Definition_CLI_History{rows = make([dynamic]dc.Row, a), revision = head.key.sequence}
 success := false
 defer if !success { release_definition_cli_history(&history) }
 for {
  rc := sqlite3_step(stmt)
  if rc == SQLITE_DONE { break }
  if rc != SQLITE_ROW { return {}, sql_error(rc) }
  row: [5]i64
  for &v, i in row {
   if sqlite3_column_type(stmt, i32(i)) != SQLITE_INTEGER { return {}, .Corrupt }
   v = sqlite3_column_int64(stmt, i32(i))
  }
  sequence, kind, operation, version, commit := row[0], row[1], row[2], row[3], row[4]
  if len(history.rows) >= MAX_HISTORY { return {}, .Full }
  switch {
  case kind == i64(Intent.Delete) + 1:
   clear(&history.rows)
   history.cursor = 0
  case operation >= SEED_OPERATION && operation <= FORCE_OPERATION:
   // An audited publication starts a branch at its own snapshot.
   if version != sequence { return {}, .Corrupt }
   push_version(&history, id, sequence) or_return
  case operation == 0 || operation == i64(de.Action.Update) + 1:
   push_version(&history, id, sequence) or_return
  case operation == i64(de.Action.Undo) + 1 || operation == i64(de.Action.Redo) + 1:
   if _, ok := dc.find(history.rows[:], id, version, .Listed); !ok { return {}, .Corrupt }
   history.cursor = version
  case operation == RETENTION_OPERATION:
   apply_cleanup_record(o, commit, id, history.rows[:], history.cursor, a) or_return
  case:
   return {}, .Corrupt
  }
 }
 branch := load_branch(o, head, a) or_return
 defer delete(branch.entries, a)
 for entry in branch.entries[:branch.count] {
  if _, ok := dc.find(history.rows[:], id, entry, .Listed); !ok { return {}, .Corrupt }
 }
 if history.cursor != branch.entries[branch.index] { return {}, .Corrupt }
 success = true
 return history, .None
}

// The history of one live definition. Release with release_definition_cli_history.
definition_cli_history :: proc(o: ^Owner, caller: Caller, id: string, a: mem.Allocator) -> (result: Definition_CLI_History, err: Error) {
 if !valid_principal(caller.principal) || !caller.read { return {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 if !valid_id(id) { return {}, .Missing }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return {}, e }
 local, failure := definition_cli_history_in_transaction(o, id, a)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  release_definition_cli_history(&local)
  return {}, .Unknown
 }
 if failure != .None { release_definition_cli_history(&local); return {}, failure }
 return local, .None
}

@(private)
definition_cli_history_in_transaction :: proc(o: ^Owner, id: string, a: mem.Allocator) -> (result: Definition_CLI_History, err: Error) {
 sql_check_authority(o.db, o.root.authority) or_return
 check_layout(o.db, o.root.authority) or_return
 head, exists := query_head(o, id) or_return
 if !exists || !head.live { return {}, .Missing }
 return walk_history(o, head, a)
}

// The verified source of one content revision. The bytes belong to the caller.
definition_content :: proc(o: ^Owner, caller: Caller, id: string, sequence: i64, a: mem.Allocator) -> (bytes: []u8, digest: Digest, err: Error) {
 if !valid_principal(caller.principal) || !caller.read || !caller.source { return nil, {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined || !valid_id(id) { return nil, {}, .Invalid_Input }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return nil, {}, e }
 loaded, failure := definition_content_in_transaction(o, id, sequence, a)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  release_snapshot(&loaded)
  return nil, {}, .Unknown
 }
 if failure != .None { release_snapshot(&loaded); return nil, {}, failure }
 defer release_snapshot(&loaded)
 bytes = loaded.bytes
 loaded.bytes = nil
 return bytes, loaded.revision, .None
}

@(private)
definition_content_in_transaction :: proc(o: ^Owner, id: string, sequence: i64, a: mem.Allocator) -> (Loaded_Snapshot, Error) {
 if e := sql_check_authority(o.db, o.root.authority); e != .None { return {}, e }
 return load_member(o, id, sequence, {}, a)
}

@(private)
publish_fingerprint :: proc(authority: [16]u8, caller: Caller, req: Publish_Request) -> Digest {
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx, transmute([]u8)string("noko-definition-cli-publish-1"))
 authority_copy := authority
 sha2.update(&ctx, authority_copy[:])
 for part in ([8]string{caller.principal, req.id, req.operation, req.input, req.reason, req.actor, req.actor_kind, req.evidence}) {
  hash_bytes(&ctx, transmute([]u8)part)
 }
 flags := [3]u8{u8(int(req.named_version)), u8(int(req.named_revision)), u8(int(req.has_keep))}
 sha2.update(&ctx, flags[:])
 if req.named_version { hash_u64(&ctx, u64(req.version)) }
 if req.named_revision { hash_u64(&ctx, u64(req.revision)) }
 if req.has_keep { hash_u64(&ctx, u64(req.keep)) }
 out: Digest
 sha2.final(&ctx, out[:])
 return out
}

@(private)
check_publish_request :: proc(caller: Caller, req: Publish_Request) -> Error {
 if !valid_principal(caller.principal) || !caller.read || !caller.source || !caller.author { return .Unauthorized }
 if !valid_id(req.id) || req.keep < 0 { return .Invalid_Input }
 if !valid_edit_labels(req.reason, req.actor, req.actor_kind, req.evidence) { return .Invalid_Input }
 return .None
}

// The recorded outcome of an exact retry. found is false for a new request.
@(private)
replay_publication :: proc(o: ^Owner, principal: string, id: string, request: Request_ID, fingerprint: Digest, a: mem.Allocator) -> (result: Publish_Result, found: bool, err: Error) {
 // The fingerprint domain differs from every other publication, so a key that
 // names other work conflicts before its event is read.
 result.version, result.revision, found = replay_event(o, principal, request, fingerprint) or_return
 if !found { return }
 result.replayed = true
 loaded := load_member(o, id, result.version, {}, a) or_return
 defer release_snapshot(&loaded)
 result.digest = loaded.revision
 return
}

// Look up an exact retry before the caller rebuilds its document.
replay_definition_publication :: proc(o: ^Owner, caller: Caller, req: Publish_Request, a: mem.Allocator) -> (result: Publish_Result, found: bool, err: Error) {
 if o == nil || o.db == nil || o.quarantined { return {}, false, .Invalid_Input }
 check_publish_request(caller, req) or_return
 if req.request == (Request_ID{}) { return {}, false, .Invalid_Input }
 sql_execute(o.db, "BEGIN") or_return
 defer if sql_rollback(o.db) != .None { o.quarantined = true; err = .Unknown }
 sql_check_authority(o.db, o.root.authority) or_return
 check_layout(o.db, o.root.authority) or_return
 return replay_publication(o, caller.principal, req.id, req.request, publish_fingerprint(o.root.authority, caller, req), a)
}

// Guards, fences, admission and compilation of one candidate. No writes. The
// caller releases prepared with release_prepared.
@(private)
plan_publication :: proc(o: ^Owner, req: Publish_Request, prepared: ^Prepared_Revision, a: mem.Allocator) -> (decision: de.Decision, head: Head, prior: i64, err: Error) {
 exists: bool
 head, exists = query_head(o, req.id) or_return
 if !exists { err = .Missing; return }
 if !head.user_owned || head.claimed { err = .Reserved; return }
 if !head.live { err = .Missing; return }
 branch := load_branch(o, head, a) or_return
 defer delete(branch.entries, a)
 prior = branch.entries[branch.index]
 if req.version != prior || req.revision != head.key.sequence { err = .Conflict; return }
 decision = de.decide(branch.entries[:branch.count], branch.index, head.key.sequence, .Update, {prior, head.key.sequence})
 switch decision.status {
 case .Applied:
 case .Stale: err = .Conflict; return
 case .Full: err = .Full; return
 case .Empty, .Invalid: err = .Corrupt; return
 }
 if len(req.bytes) == 0 || len(req.bytes) > MAX_ITEM_BYTES { err = .Invalid_Input; return }
 bytes, allocation_error := make([]u8, len(req.bytes), a)
 if allocation_error != nil { err = .Out_Of_Memory; return }
 copy(bytes, req.bytes)
 prepared.bytes = bytes
 prepared.head = head
 prepared.head.key.sequence = decision.revision
 plan, diagnostic, compile_error := compile_candidate_inputs(req.id, bytes, {}, candidate_caps(), a)
 if compile_error != .None {
  err = .Out_Of_Memory if diagnostic.code == .Out_Of_Memory else compile_error
  return
 }
 summary, ok := fp.summary(&plan)
 if ok { prepared.revision, prepared.instance = summary.revision, summary.instance }
 fp.release(&plan)
 if !ok { err = .Invalid_Input }
 return
}

// The same checks as publish_definition_cli on one consistent read. Nothing is
// written and no request key is reserved.
preview_publication :: proc(o: ^Owner, caller: Caller, req: Publish_Request, a: mem.Allocator) -> (result: Publish_Result, err: Error) {
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 check_publish_request(caller, req) or_return
 sql_execute(o.db, "BEGIN") or_return
 defer if sql_rollback(o.db) != .None { o.quarantined = true; err = .Unknown }
 sql_check_authority(o.db, o.root.authority) or_return
 check_layout(o.db, o.root.authority) or_return
 prepared := [1]Prepared_Revision{{fence = -1, allocator = a}}
 defer release_prepared(prepared[:])
 decision, _, _ := plan_publication(o, req, &prepared[0], a) or_return
 _ = load_limits(o.db, 1, 0) or_return
 return {version = decision.version, revision = decision.revision, digest = prepared[0].revision}, .None
}

// Cleanup of the branch that already holds the appended content, inside the
// same transaction. A second publication is recorded only when entries leave.
// fence stays held by the caller through commit. trimmed reports that entries
// left the branch.
@(private)
trim_after_publication :: proc(o: ^Owner, caller: Caller, req: Publish_Request, high_water: i64, fence: ^i32, a: mem.Allocator) -> (trimmed: bool, err: Error) {
 head, exists := query_head(o, req.id) or_return
 if !exists { return false, .Corrupt }
 branch := load_branch(o, head, a) or_return
 defer delete(branch.entries, a)
 entries := branch.entries[:branch.count]
 version := entries[branch.index]
 item := Retention_Item{id = req.id, head = head, entries = branch.entries, count = branch.count, index = branch.index}
 item.decision = dr.decide(entries, branch.index, head.key.sequence, {version, head.key.sequence}, nil, req.keep, a)
 defer dr.release(&item.decision)
 switch item.decision.status {
 case .Unchanged: return false, .None
 case .Applied:
 case .Full: return false, .Full
 case .Out_Of_Memory: return false, .Out_Of_Memory
 case .Stale, .Invalid: return false, .Corrupt
 }
 fence^ = acquire_pin(o.root.store_fd, File_Identity{device = o.root.device, inode = o.root.inode}, head.ordinal, true) or_return
 cleanup := Retention_Request{
  operation = .Prune, id = req.id, keep = req.keep, has_fences = true, version = version, revision = head.key.sequence,
  request = publication_key(o.root.authority, caller.principal, req.request, PUBLISH_CLEANUP_POSITION),
  reason = req.reason, actor = req.actor, actor_kind = req.actor_kind, evidence = req.evidence,
 }
 layout := layout_of(o.db) or_return
 if !layout.retention {
  upgrade_activation(o.db, o.root.authority, layout, RETENTION_LAYOUT, true) or_return
 }
 fingerprint := retention_fingerprint(o.root.authority, caller, cleanup)
 retention_id := insert_retention_request(o, caller, cleanup, fingerprint, branch_digest(entries), 1) or_return
 commit := publish_retention(o, caller, cleanup, &item, 0, fingerprint, high_water, a) or_return
 insert_retention_target(o, retention_id, 0, &item, commit) or_return
 check_layout(o.db, o.root.authority) or_return
 items := [1]Retention_Item{item}
 verify_retention(o, items[:], a) or_return
 return true, .None
}

// Append one edited document as a fresh version in one transaction. An exact
// retry returns the recorded outcome without writing.
publish_definition_cli :: proc(o: ^Owner, caller: Caller, req: Publish_Request, a: mem.Allocator) -> (result: Publish_Result, err: Error) {
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 check_publish_request(caller, req) or_return
 if req.request == (Request_ID{}) { return {}, .Invalid_Input }
 fingerprint := publish_fingerprint(o.root.authority, caller, req)
 now := time.tick_now()
 guard := Operation_Guard{started = now, last = now, cancelled = o.cancel}
 guard_check(&guard) or_return
 identity, valid := validate_identity(o.root.store_fd, o.candidate_fd, "catalog.sqlite", false)
 if !valid || identity != o.identity { return {}, .Corrupt }
 sql_execute(o.db, "BEGIN IMMEDIATE") or_return
 active := true
 fence := i32(-1)
 defer if fence >= 0 { _ = posix.close(posix.FD(fence)) }
 defer if active { if sql_rollback(o.db) != .None { o.quarantined = true } }
 sql_check_authority(o.db, o.root.authority) or_return
 check_layout(o.db, o.root.authority) or_return
 replay, found := replay_publication(o, caller.principal, req.id, req.request, fingerprint, a) or_return
 if found { return replay, .None }
 prepared := [1]Prepared_Revision{{fence = -1, allocator = a}}
 defer release_prepared(prepared[:])
 decision, head, prior := plan_publication(o, req, &prepared[0], a) or_return
 limits := load_limits(o.db, 2 if req.has_keep else 1, 0) or_return
 upgraded := definition_schema_state(o.db) or_return
 // A store with another extension needs the joint layout for its first edit.
 from := layout_of(o.db) or_return
 target := layout_after(from, .Edit)
 joint := !from.definitions && target.marker
 if joint {
  upgrade_activation(o.db, o.root.authority, from, target, true) or_return
  upgraded = true
 }
 heads := [1]Head{prepared[0].head}
 receipt := receipt_from_heads(req.request, .Update, limits.high_water + 1, heads[:], a) or_return
 defer release_receipt(&receipt)
 items := [1]Change_Item{{id = req.id, expected = head.key, bytes = prepared[0].bytes}}
 change := Change{intent = .Update, items = items[:], reason = req.reason}
 publish_prepared(o, caller, change, fingerprint, prepared[:], receipt, limits.high_water) or_return
 record_definition(o, caller, {
  action = .Update, id = req.id, version = prior, revision = head.key.sequence,
  reason = req.reason, actor = req.actor, actor_kind = req.actor_kind, evidence = req.evidence,
 }, receipt.commit, decision, upgraded) or_return
 trimmed := false
 if req.has_keep {
  trimmed = trim_after_publication(o, caller, req, receipt.commit, &fence, a) or_return
 }
 check_layout(o.db, o.root.authority) or_return
 digest := prepared[0].revision
 commit_publication(o, &guard, &active) or_return
 if joint || trimmed { o.activation = true }
 return {version = decision.version, revision = decision.revision, digest = digest}, .None
}
