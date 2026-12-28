package catalog

// Read only audit history of one workflow definition. Every persisted event of
// the workflow is validated before the pure decision selects rows. Nothing is
// created, upgraded, repaired or written. See
// docs/migration/noko-definition-history-query.md.

import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"
import de "../definitionedit"

// actor keeps its kind prefix. Projection for a reader belongs to the host.
Definition_Audit_Entry :: struct {
 audit_id, version: i64,
 operation: de.History_Operation,
 actor, reason: string,
 // Empty for events stored before the audit layout.
 created_at: string,
 retained: bool,
}

// Newest first. Entries and their strings are owned by allocator.
Definition_History :: struct {
 entries: []Definition_Audit_Entry,
 allocator: mem.Allocator,
}

release_definition_history :: proc(h: ^Definition_History) {
 if h == nil { return }
 for entry in h.entries {
  delete(entry.actor, h.allocator)
  delete(entry.reason, h.allocator)
  delete(entry.created_at, h.allocator)
 }
 delete(h.entries, h.allocator)
 h^ = {}
}

@(private)
workflow_number :: proc(db: rawptr, query: cstring, id: string) -> (value: i64, err: Error) {
 stmt := sql_prepare_checked(db, query) or_return
 defer _ = sql_finish(stmt)
 sql_bind_text(stmt, 1, id) or_return
 if sqlite3_step(stmt) != SQLITE_ROW || sqlite3_column_type(stmt, 0) != SQLITE_INTEGER { err = .Corrupt; return }
 value = sqlite3_column_int64(stmt, 0)
 if sqlite3_step(stmt) != SQLITE_DONE { return 0, .Corrupt }
 return
}

// A publication event starts a branch. It must name the previous cursor and
// head, its own snapshot and the matching history kind.
@(private = "file")
check_branch_start :: proc(o: ^Owner, id: string, sequence, cursor: i64) -> (err: Error) {
 stmt := sql_prepare_checked(o.db, "SELECT e.operation, e.prior_seq, e.version_seq, e.prior_revision, h.kind, coalesce(h.restore_seq,0), h.commit_id-e.commit_id FROM definition_events e JOIN history h ON h.id=e.id AND h.seq=e.seq WHERE e.id=?1 AND e.seq=?2") or_return
 defer _ = sql_finish(stmt)
 sql_bind_text(stmt, 1, id) or_return
 sql_error(sqlite3_bind_int64(stmt, 2, sequence)) or_return
 if sqlite3_step(stmt) != SQLITE_ROW { return .Corrupt }
 row: [7]i64
 for &value, i in row {
  if sqlite3_column_type(stmt, i32(i)) != SQLITE_INTEGER { return .Corrupt }
  value = sqlite3_column_int64(stmt, i32(i))
 }
 operation, prior, version, prior_revision, kind, restored := row[0], row[1], row[2], row[3], row[4], row[5]
 if version != sequence || row[6] != 0 { return .Corrupt }
 switch operation {
 case SEED_OPERATION:
  if sequence != 1 || prior != 0 || prior_revision != 0 || kind != i64(Intent.Import) + 1 || restored != 0 { return .Corrupt }
  return .None
 case PATCH_OPERATION, FORCE_OPERATION:
  if kind != i64(Intent.Update) + 1 || restored != 0 { return .Corrupt }
 case RESTORE_OPERATION:
  if kind != i64(Intent.Restore) + 1 || restored < 1 || restored >= sequence { return .Corrupt }
 case:
  return .Corrupt
 }
 if prior != cursor || prior_revision != sequence - 1 { return .Corrupt }
 return .None
}

// Fold every branch segment between ordinary or branch starting publications,
// including those before the last reset. Returns the live branch of the last
// segment and the number of events that the folds explained.
@(private = "file")
fold_segments :: proc(o: ^Owner, head: Head, layout: Layout, guard: ^Operation_Guard, a: mem.Allocator) -> (live: Definition_Branch, explained: i64, err: Error) {
 stmt := sql_prepare_checked(o.db, "SELECT h.seq, r.definition IS NOT NULL FROM history h JOIN receipts r ON r.commit_id=h.commit_id LEFT JOIN definition_events e ON e.id=h.id AND e.seq=h.seq WHERE h.id=?1 AND (r.definition IS NULL OR e.operation>=5) ORDER BY h.seq") or_return
 defer _ = sql_finish(stmt)
 sql_bind_text(stmt, 1, head.key.id) or_return
 previous: i64
 for {
  guard_check(guard) or_return
  rc := sqlite3_step(stmt)
  if rc == SQLITE_DONE { break }
  if rc != SQLITE_ROW { err = sql_error(rc); return }
  if sqlite3_column_type(stmt, 0) != SQLITE_INTEGER || sqlite3_column_type(stmt, 1) != SQLITE_INTEGER { err = .Corrupt; return }
  base := sqlite3_column_int64(stmt, 0)
  marked := sqlite3_column_int64(stmt, 1) != 0
  if base <= previous || base > head.key.sequence || (marked && !layout.audit) { err = .Corrupt; return }
  cursor: i64
  if previous > 0 {
   segment := fold_branch(o, head.key.id, previous, base - 1, base - 1, true, a) or_return
   cursor = segment.entries[segment.index]
   delete(segment.entries, a)
   explained += base - 1 - previous
  }
  if marked {
   check_branch_start(o, head.key.id, base, cursor) or_return
   explained += 1
  }
  previous = base
 }
 if previous == 0 { err = .Corrupt; return }
 live = load_branch(o, head, a) or_return
 explained += head.key.sequence - previous
 return
}

// Stored codes one to eight as audit vocabulary. A patch is an edit.
@(private = "file")
STORED_OPERATIONS := [FORCE_OPERATION]de.History_Operation{.Edit, .Undo, .Redo, .Retention, .Seed, .Edit, .Restore, .Force}

// Check the stored facts of one event row and return its decision input.
@(private = "file")
audit_event :: proc(stmt: rawptr, head: Head) -> (event: de.History_Event, err: Error) {
 numbers: [3]i64
 for &value, i in numbers {
  if sqlite3_column_type(stmt, i32(i)) != SQLITE_INTEGER { err = .Corrupt; return }
  value = sqlite3_column_int64(stmt, i32(i))
 }
 commit, version, operation := numbers[0], numbers[1], numbers[2]
 if commit <= 0 || version <= 0 || version > head.key.sequence || operation < 1 || operation > FORCE_OPERATION { err = .Corrupt; return }
 principal, receipt_principal: [MAX_PRINCIPAL_BYTES]u8
 actor: [MAX_PRINCIPAL_BYTES + 1]u8
 annotation, reason: [MAX_REASON_BYTES]u8
 principal_size := sql_column_text(stmt, 3, principal[:]) or_return
 actor_size := sql_column_text(stmt, 4, actor[:]) or_return
 annotation_size := sql_column_text(stmt, 5, annotation[:]) or_return
 receipt_size := sql_column_text(stmt, 6, receipt_principal[:]) or_return
 reason_size := sql_column_text(stmt, 7, reason[:]) or_return
 if !valid_principal(string(principal[:principal_size])) || string(principal[:principal_size]) != string(receipt_principal[:receipt_size]) { err = .Corrupt; return }
 if !valid_label(string(actor[:actor_size]), len(actor)) || !valid_label(string(annotation[:annotation_size]), len(annotation)) { err = .Corrupt; return }
 if len(strings.trim_space(string(reason[:reason_size]))) == 0 || !valid_label(string(reason[:reason_size]), len(reason)) { err = .Corrupt; return }
 if sqlite3_column_type(stmt, 8) != SQLITE_NULL {
  stamp: [TIMESTAMP_BYTES]u8
  stamp_size := sql_column_text(stmt, 8, stamp[:]) or_return
  if !valid_timestamp(string(stamp[:stamp_size])) { err = .Corrupt; return }
 }
 event = {key = head.key.id, audit_id = commit, version = version, operation = STORED_OPERATIONS[operation - 1]}
 return
}

// Every selected version must still hold intact content.
@(private = "file")
check_selected_content :: proc(o: ^Owner, id: string, sequence: i64, a: mem.Allocator) -> Error {
 snapshot, err := read_snapshot(o, {authority = o.root.authority, id = id, sequence = sequence}, a)
 if err == .Missing { return .Corrupt }
 if err != .None { return err }
 defer release_snapshot(&snapshot)
 if snapshot.kind == .Delete { return .Corrupt }
 return .None
}

// The stored labels of one selected event, cloned for the caller.
@(private = "file")
audit_labels :: proc(o: ^Owner, layout: Layout, commit: i64, entry: ^Definition_Audit_Entry, a: mem.Allocator) -> (err: Error) {
 query: cstring = "SELECT e.actor, r.reason, NULL FROM definition_events e JOIN receipts r ON r.commit_id=e.commit_id WHERE e.commit_id=?1"
 if layout.audit { query = "SELECT e.actor, r.reason, e.created_at FROM definition_events e JOIN receipts r ON r.commit_id=e.commit_id WHERE e.commit_id=?1" }
 stmt := sql_prepare_checked(o.db, query) or_return
 defer _ = sql_finish(stmt)
 sql_error(sqlite3_bind_int64(stmt, 1, commit)) or_return
 if sqlite3_step(stmt) != SQLITE_ROW { return .Corrupt }
 actor: [MAX_PRINCIPAL_BYTES + 1]u8
 reason: [MAX_REASON_BYTES]u8
 actor_size := sql_column_text(stmt, 0, actor[:]) or_return
 reason_size := sql_column_text(stmt, 1, reason[:]) or_return
 actor_copy, actor_error := strings.clone(string(actor[:actor_size]), a)
 if actor_error != nil { return .Out_Of_Memory }
 entry.actor = actor_copy
 reason_copy, reason_error := strings.clone(string(reason[:reason_size]), a)
 if reason_error != nil { return .Out_Of_Memory }
 entry.reason = reason_copy
 if sqlite3_column_type(stmt, 2) != SQLITE_NULL {
  stamp: [TIMESTAMP_BYTES]u8
  stamp_size := sql_column_text(stmt, 2, stamp[:]) or_return
  stamp_copy, stamp_error := strings.clone(string(stamp[:stamp_size]), a)
  if stamp_error != nil { return .Out_Of_Memory }
  entry.created_at = stamp_copy
 }
 return .None
}

// The caller holds a read transaction over a checked layout.
@(private = "file")
collect_history :: proc(o: ^Owner, id: string, limit: int, result: ^Definition_History, guard: ^Operation_Guard, a: mem.Allocator) -> (err: Error) {
 layout := layout_of(o.db) or_return
 head, exists := query_head(o, id) or_return
 stored := workflow_number(o.db, "SELECT count(*) FROM history WHERE id=?1", id) or_return
 if !exists { return .None if stored == 0 else .Corrupt }
 if head.key.sequence > MAX_HISTORY { return .Corrupt }
 newest := workflow_number(o.db, "SELECT coalesce(max(seq),0) FROM history WHERE id=?1", id) or_return
 unlinked := workflow_number(o.db, "SELECT count(*) FROM history h WHERE h.id=?1 AND (SELECT count(*) FROM receipt_items i JOIN receipts r ON r.commit_id=i.commit_id WHERE i.commit_id=h.commit_id AND i.id=h.id AND i.seq=h.seq)<>1", id) or_return
 if newest != head.key.sequence || unlinked != 0 { return .Corrupt }
 if !layout.definitions { return .None }
 total := workflow_number(o.db, "SELECT count(*) FROM definition_events WHERE id=?1", id) or_return
 if total < 0 || total > MAX_HISTORY { return .Corrupt }

 branch, explained := fold_segments(o, head, layout, guard, a) or_return
 defer delete(branch.entries, a)
 if explained != total { return .Corrupt }
 members: []i64
 index := 0
 if head.live {
  members, index = branch.entries[:branch.count], branch.index
  // The head must publish the bytes at the cursor.
  check_selected_content(o, id, head.key.sequence, a) or_return
  check_selected_content(o, id, members[index], a) or_return
  head_snapshot := read_snapshot(o, head.key, a) or_return
  defer release_snapshot(&head_snapshot)
  cursor := read_snapshot(o, {authority = o.root.authority, id = id, sequence = members[index]}, a) or_return
  defer release_snapshot(&cursor)
  if !same_content(head_snapshot,cursor) { return .Corrupt }
 }

 events, events_error := make([]de.History_Event, int(total), a)
 if events_error != nil { return .Out_Of_Memory }
 defer delete(events, a)
 checked, checked_error := make([]bool, int(head.key.sequence) + 1, a)
 if checked_error != nil { return .Out_Of_Memory }
 defer delete(checked, a)
 query: cstring = "SELECT e.commit_id, e.version_seq, e.operation, e.principal, e.actor, e.annotation, r.principal, r.reason, NULL FROM definition_events e JOIN receipts r ON r.commit_id=e.commit_id WHERE e.id=?1 ORDER BY e.commit_id DESC"
 if layout.audit { query = "SELECT e.commit_id, e.version_seq, e.operation, e.principal, e.actor, e.annotation, r.principal, r.reason, e.created_at FROM definition_events e JOIN receipts r ON r.commit_id=e.commit_id WHERE e.id=?1 ORDER BY e.commit_id DESC" }
 stmt := sql_prepare_checked(o.db, query) or_return
 defer _ = sql_finish(stmt)
 sql_bind_text(stmt, 1, id) or_return
 for &event in events {
  guard_check(guard) or_return
  if sqlite3_step(stmt) != SQLITE_ROW { return .Corrupt }
  event = audit_event(stmt, head) or_return
  if !checked[event.version] {
   check_selected_content(o, id, event.version, a) or_return
   checked[event.version] = true
  }
 }
 if sqlite3_step(stmt) != SQLITE_DONE { return .Corrupt }

 rows, rows_error := make([]de.History_Row, min(limit, int(total)), a)
 if rows_error != nil { return .Out_Of_Memory }
 defer delete(rows, a)
 count, status := de.select_history(id, events, members, index, limit, rows)
 if status != .Selected { return .Corrupt }
 entries, entries_error := make([]Definition_Audit_Entry, count, a)
 if entries_error != nil { return .Out_Of_Memory }
 result.entries = entries
 for row, i in rows[:count] {
  guard_check(guard) or_return
  entry := &result.entries[i]
  entry.audit_id, entry.version, entry.operation, entry.retained = row.audit_id, row.version, row.operation, row.retained
  audit_labels(o, layout, row.audit_id, entry, a) or_return
 }
 return .None
}

// The newest limit audit events of one workflow from one read transaction. A
// healthy store with no event for id answers with no entries. Any failure
// returns no entries. The result is released with release_definition_history.
definition_history :: proc(root: Verified_Root, caller: Caller, id: string, limit: int, a: mem.Allocator, cancelled: ^u32 = nil) -> (result: Definition_History, err: Error) {
 return definition_history_with_hook(root, caller, id, limit, a, cancelled, nil, nil)
}

@(private)
definition_history_with_hook :: proc(root: Verified_Root, caller: Caller, id: string, limit: int, a: mem.Allocator, cancelled: ^u32, hook: proc(^Owner, rawptr), hook_data: rawptr) -> (result: Definition_History, err: Error) {
 if !valid_principal(caller.principal) || !caller.read { return {}, .Unauthorized }
 if !valid_id(id) || limit < 0 || limit > de.HISTORY_LIMIT { return {}, .Invalid_Input }
 // Reserve the single allocation-free quarantine slot before opening a reader.
 // Readers serialize so a failed close can never overwrite a live owner.
 sync.mutex_lock(&history_reader_mutex)
 defer sync.mutex_unlock(&history_reader_mutex)
 if history_reader_pending {
  if close(&history_reader_owner) != .None { return {}, .Unknown }
  history_reader_pending = false
 }
 owner, open_error := open_retention_reader(root)
 if open_error != .None { return {}, open_error }
 if hook != nil { hook(&owner, hook_data) }
 local := Definition_History{allocator = a}
 err = sql_execute(owner.db, "BEGIN")
 begun := err == .None
 if begun { err = definition_history_body(&owner, id, limit, &local, a, cancelled) }
 rollback_error := Error.None
 if begun { rollback_error = sql_rollback(owner.db) }
 close_error := close(&owner)
 if close_error != .None {
  owner.quarantined = true
  history_reader_owner = owner
  history_reader_pending = true
 }
 if rollback_error != .None || close_error != .None { err = .Unknown }
 if err != .None {
  release_definition_history(&local)
  return {}, err
 }
 return local, .None
}

@(private = "file")
history_reader_mutex: sync.Mutex
@(private = "file")
history_reader_pending: bool
@(private = "file")
history_reader_owner: Owner

@(private)
definition_history_body :: proc(owner: ^Owner, id: string, limit: int, result: ^Definition_History, a: mem.Allocator, cancelled: ^u32) -> (err: Error) {
 sql_check_authority(owner.db, owner.root.authority) or_return
 check_layout(owner.db, owner.root.authority) or_return
 now := time.tick_now()
 guard := Operation_Guard{started = now, last = now, cancelled = cancelled}
 guard_check(&guard) or_return
 return collect_history(owner, id, limit, result, &guard, a)
}
