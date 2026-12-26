#+test
package catalog

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import de "../definitionedit"

@(private = "file")
HISTORY_DEMO_SOURCE := `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"a"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
HISTORY_OTHER_SOURCE := `{"format":"noko-local-v1","id":"other","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
HISTORY_WRITER := Caller{principal = "alice", read = true, source = true, author = true, delete = true}

@(private = "file")
HISTORY_READER := Caller{principal = "bob", read = true}

// The reader needs the writer closed, so tests close and reopen around reads.
@(private = "file")
History_Store :: struct {
 owner: Owner,
 root: Verified_Root,
 fd: i32,
 keys: u16,
}

@(private = "file")
history_next_key :: proc(s: ^History_Store) -> Request_ID {
 s.keys += 1
 return Request_ID{0 = u8(s.keys), 1 = u8(s.keys >> 8), 2 = 0x5a}
}

@(private = "file")
history_publish :: proc(t: ^testing.T, s: ^History_Store, intent: Intent, id: string, sequence: i64, bytes: string) {
 items := [1]Change_Item{{id = id}}
 if sequence > 0 { items[0].expected = {authority = s.owner.root.authority, id = id, sequence = sequence} }
 if bytes != "" { items[0].bytes = transmute([]u8)bytes }
 receipt, err := apply(&s.owner, HISTORY_WRITER, history_next_key(s), Change{intent = intent, items = items[:], reason = "publish"}, context.allocator)
 testing.expect_value(t, err, Error.None)
 release_receipt(&receipt)
}

@(private = "file")
history_open :: proc(t: ^testing.T, s: ^History_Store) -> bool {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return false }
 dir := string(tmp)
 path: [4096]u8
 suffix := "catalog-history.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(path) { testing.expect(t, false); return false }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 if mkdtemp(&path[0]) == nil { testing.expect(t, false); return false }
 s.fd = i32(posix.open(cstring(&path[0]), {}))
 st: posix.stat_t
 if s.fd < 0 || posix.fstat(posix.FD(s.fd), &st) != {} { testing.expect(t, false); return false }
 s.root = {store_fd = s.fd, config_fd = s.fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
 owner, err := open(s.root, .Init, context.allocator)
 testing.expect_value(t, err, Error.None)
 if err != .None { return false }
 s.owner = owner
 history_publish(t, s, .Import, "demo", 0, HISTORY_DEMO_SOURCE)
 history_publish(t, s, .Import, "other", 0, HISTORY_OTHER_SOURCE)
 return true
}

@(private = "file")
history_shut :: proc(t: ^testing.T, s: ^History_Store) {
 testing.expect_value(t, close(&s.owner), Error.None)
}

@(private = "file")
history_reopen :: proc(t: ^testing.T, s: ^History_Store) -> bool {
 owner, err := open(s.root, .Existing, context.allocator)
 testing.expect_value(t, err, Error.None)
 s.owner = owner
 return err == .None
}

@(private = "file")
history_edit :: proc(t: ^testing.T, s: ^History_Store, action: de.Action, version, revision: i64, text := "", id := "demo") {
 request := Definition_Request{action = action, id = id, version = version, revision = revision, request = history_next_key(s), text = text, reason = "move", actor = "test"}
 if action == .Update { request.reason = "edit" }
 result, err := edit_definition(&s.owner, HISTORY_WRITER, request, context.allocator)
 testing.expect_value(t, err, Error.None)
 release_definition_result(&result)
}

// Versions 1, 2, 3 of demo, then undo to 2 and redo to 3 at revision 5.
@(private = "file")
history_moved :: proc(t: ^testing.T, s: ^History_Store) -> bool {
 if !history_open(t, s) { return false }
 history_edit(t, s, .Update, 1, 1, "b")
 history_edit(t, s, .Update, 1, 1, "x2", "other")
 history_edit(t, s, .Update, 2, 2, "c")
 history_edit(t, s, .Undo, 3, 3)
 history_edit(t, s, .Redo, 2, 4)
 return true
}

@(private = "file")
Expected_Entry :: struct { version: i64, operation: de.History_Operation, retained: bool }

@(private = "file")
expect_history :: proc(t: ^testing.T, s: ^History_Store, id: string, limit: int, want: []Expected_Entry, loc := #caller_location) {
 history, err := definition_history(s.root, HISTORY_READER, id, limit, context.allocator)
 defer release_definition_history(&history)
 testing.expect_value(t, err, Error.None, loc = loc)
 testing.expect_value(t, len(history.entries), len(want), loc = loc)
 if len(history.entries) != len(want) { return }
 previous := max(i64)
 for entry, i in history.entries {
  testing.expect_value(t, Expected_Entry{entry.version, entry.operation, entry.retained}, want[i], loc = loc)
  testing.expect(t, entry.audit_id < previous, loc = loc)
  previous = entry.audit_id
 }
}

@(private = "file")
expect_history_error :: proc(t: ^testing.T, s: ^History_Store, caller: Caller, id: string, limit: int, want: Error, loc := #caller_location) {
 history, err := definition_history(s.root, caller, id, limit, context.allocator)
 testing.expect_value(t, err, want, loc = loc)
 testing.expect_value(t, len(history.entries), 0, loc = loc)
 release_definition_history(&history)
}

@(test)
definition_history_orders_movement_and_resets :: proc(t: ^testing.T) {
 s: History_Store
 if !history_open(t, &s) { return }
 defer _ = test_close(s.fd)
 // A store without the definition extension is a valid empty history.
 history_shut(t, &s)
 expect_history(t, &s, "demo", 100, {})
 if !history_reopen(t, &s) { return }
 history_edit(t, &s, .Update, 1, 1, "b")
 history_edit(t, &s, .Update, 1, 1, "x2", "other")
 history_edit(t, &s, .Update, 2, 2, "c")
 history_edit(t, &s, .Undo, 3, 3)
 history_edit(t, &s, .Redo, 2, 4)
 history_shut(t, &s)
 moved := []Expected_Entry{{3, .Redo, true}, {2, .Undo, true}, {3, .Edit, true}, {2, .Edit, true}}
 expect_history(t, &s, "demo", 100, moved)
 expect_history(t, &s, "demo", 1000, moved)
 expect_history(t, &s, "demo", 1, moved[:1])
 expect_history(t, &s, "demo", 0, {})
 expect_history(t, &s, "other", 100, {{2, .Edit, true}})
 expect_history(t, &s, "absent", 100, {})

 history, err := definition_history(s.root, HISTORY_READER, "demo", 100, context.allocator)
 testing.expect_value(t, err, Error.None)
 if len(history.entries) == 4 {
  testing.expect(t, history.entries[0].actor == "test" && history.entries[0].reason == "move")
  testing.expect(t, history.entries[3].reason == "edit")
 }
 release_definition_history(&history)

 expect_history_error(t, &s, Caller{principal = "bob"}, "demo", 100, .Unauthorized)
 expect_history_error(t, &s, HISTORY_READER, "demo", -1, .Invalid_Input)
 expect_history_error(t, &s, HISTORY_READER, "demo", 1001, .Invalid_Input)
 expect_history_error(t, &s, HISTORY_READER, "bad name", 1, .Invalid_Input)
 cancelled: u32 = 1
 stopped, stop_error := definition_history(s.root, HISTORY_READER, "demo", 100, context.allocator, &cancelled)
 testing.expect_value(t, stop_error, Error.Cancelled)
 testing.expect(t, stopped.entries == nil && stopped.allocator == mem.Allocator{})
 release_definition_history(&stopped)

 // Redo membership covers the whole branch, not only the cursor.
 if !history_reopen(t, &s) { return }
 history_edit(t, &s, .Undo, 3, 5)
 history_shut(t, &s)
 expect_history(t, &s, "demo", 2, {{2, .Undo, true}, {3, .Redo, true}})

 // Replacing the redo branch abandons version 3.
 if !history_reopen(t, &s) { return }
 history_edit(t, &s, .Update, 2, 6, "d")
 history_shut(t, &s)
 expect_history(t, &s, "demo", 100, {{7, .Edit, true}, {2, .Undo, true}, {3, .Redo, false}, {2, .Undo, true}, {3, .Edit, false}, {2, .Edit, true}})

 // An ordinary publication starts a new branch and adds no event.
 if !history_reopen(t, &s) { return }
 history_publish(t, &s, .Update, "demo", 7, HISTORY_DEMO_SOURCE)
 history_shut(t, &s)
 expect_history(t, &s, "demo", 100, {{7, .Edit, false}, {2, .Undo, false}, {3, .Redo, false}, {2, .Undo, false}, {3, .Edit, false}, {2, .Edit, false}})
 expect_history(t, &s, "other", 100, {{2, .Edit, true}})
}

@(test)
definition_history_follows_cleanup_and_deletion :: proc(t: ^testing.T) {
 s: History_Store
 if !history_moved(t, &s) { return }
 defer _ = test_close(s.fd)
 request := Retention_Request{operation = .Purge, id = "demo", has_fences = true, version = 3, revision = 5, request = history_next_key(&s), reason = "purge", actor = "test"}
 result, err := apply_retention(&s.owner, HISTORY_WRITER, request, context.allocator)
 testing.expect_value(t, err, Error.None)
 release_retention_result(&result)
 history_shut(t, &s)
 expect_history(t, &s, "demo", 100, {{3, .Retention, true}, {3, .Redo, true}, {2, .Undo, false}, {3, .Edit, true}, {2, .Edit, false}})

 if !history_reopen(t, &s) { return }
 history_publish(t, &s, .Delete, "demo", 6, "")
 history_shut(t, &s)
 expect_history(t, &s, "demo", 100, {{3, .Retention, false}, {3, .Redo, false}, {2, .Undo, false}, {3, .Edit, false}, {2, .Edit, false}})
 expect_history(t, &s, "other", 100, {{2, .Edit, true}})
}

@(test)
definition_history_damaged_store_fails_closed :: proc(t: ^testing.T) {
 damages := [?]cstring {
  "DELETE FROM receipt_items WHERE id='demo' AND seq=1",
  "UPDATE definition_events SET id='ghost' WHERE id='demo' AND seq=2",
  "UPDATE definition_events SET actor=char(1) WHERE id='demo' AND seq=2",
  "UPDATE definition_events SET annotation=char(127) WHERE id='demo' AND seq=2",
  "UPDATE receipts SET reason='' WHERE commit_id=(SELECT commit_id FROM definition_events WHERE id='demo' AND seq=2)",
  "UPDATE definition_events SET principal='mallory' WHERE id='demo' AND seq=2",
  "UPDATE definition_events SET prior_seq=9 WHERE id='demo' AND seq=2",
  "DELETE FROM content WHERE id='demo' AND seq=2",
 }
 for damage in damages {
  // older puts the damaged event before the last ordinary publication.
  for older in ([2]bool{false, true}) {
   s: History_Store
   if !history_moved(t, &s) { return }
   if older { history_publish(t, &s, .Update, "demo", 5, HISTORY_DEMO_SOURCE) }
   history_shut(t, &s)
   history, healthy := definition_history(s.root, HISTORY_READER, "demo", 1, context.allocator)
   testing.expect_value(t, healthy, Error.None)
   release_definition_history(&history)
   if history_reopen(t, &s) {
    testing.expect_value(t, sql_execute(s.owner.db, "PRAGMA foreign_keys=OFF"), Error.None)
    testing.expect_value(t, sql_execute(s.owner.db, damage), Error.None)
    history_shut(t, &s)
    for limit in ([2]int{0, 100}) {
     broken, err := definition_history(s.root, HISTORY_READER, "demo", limit, context.allocator)
     testing.expectf(t, err != .None && len(broken.entries) == 0, "accepted %s older=%v limit=%d", damage, older, limit)
     release_definition_history(&broken)
    }
   }
   _ = test_close(s.fd)
  }
 }
}

@(private = "file")
History_Budget :: struct { backing: mem.Allocator, remaining: int }

@(private = "file")
history_budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 budget := cast(^History_Budget)data
 #partial switch mode {
 case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
  if budget.remaining == 0 { return nil, .Out_Of_Memory }
  budget.remaining -= 1
 }
 return budget.backing.procedure(budget.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
definition_history_allocation_failure_returns_nothing :: proc(t: ^testing.T) {
 s: History_Store
 if !history_moved(t, &s) { return }
 defer _ = test_close(s.fd)
 history_shut(t, &s)
 succeeded := false
 for allowed in 0 ..< 256 {
  budget := History_Budget{context.allocator, allowed}
  history, err := definition_history(s.root, HISTORY_READER, "demo", 100, mem.Allocator{history_budget_proc, &budget})
  if err == .None {
   testing.expect_value(t, len(history.entries), 4)
   release_definition_history(&history)
   succeeded = true
   break
  }
  testing.expect_value(t, err, Error.Out_Of_Memory)
  testing.expect(t, history.entries == nil && history.allocator == mem.Allocator{})
  release_definition_history(&history)
 }
 testing.expect(t, succeeded)
}

// More real events than the largest page. Undo and redo keep the branch small.
@(test)
definition_history_prefixes_over_the_largest_page :: proc(t: ^testing.T) {
 PAGE_EVENTS :: 1002
 s: History_Store
 if !history_open(t, &s) { return }
 defer _ = test_close(s.fd)
 history_edit(t, &s, .Update, 1, 1, "b")
 for i in 1 ..< PAGE_EVENTS {
  revision := i64(i) + 1
  if i % 2 == 1 { history_edit(t, &s, .Undo, 2, revision) } else { history_edit(t, &s, .Redo, 1, revision) }
 }
 history_shut(t, &s)
 for limit in ([4]int{0, 1, 100, 1000}) {
  history, err := definition_history(s.root, HISTORY_READER, "demo", limit, context.allocator)
  testing.expect_value(t, err, Error.None)
  testing.expect_value(t, len(history.entries), limit)
  for entry, i in history.entries {
   // The newest event is the last index of the loop above.
   index := PAGE_EVENTS - 1 - i
   want_operation: de.History_Operation = .Undo if index % 2 == 1 else .Redo
   want_version: i64 = 1 if index % 2 == 1 else 2
   testing.expect(t, entry.operation == want_operation && entry.version == want_version && entry.retained)
  }
  release_definition_history(&history)
 }
}

@(private = "file")
history_demo_with :: proc(text: string) -> string {
 quoted := strings.concatenate({"\"text\":\"", text, "\""}, context.temp_allocator)
 out, _ := strings.replace(HISTORY_DEMO_SOURCE, "\"text\":\"a\"", quoted, 1, context.temp_allocator)
 return out
}

@(private = "file")
history_publication :: proc(t: ^testing.T, s: ^History_Store, request: Definition_Publication, version: i64, loc := #caller_location) {
 result, err := publish_definition(&s.owner, HISTORY_WRITER, request, context.allocator)
 defer release_definition_result(&result)
 testing.expect_value(t, err, Error.None, loc = loc)
 testing.expect(t, result.version == version && result.revision == version && !result.replayed, loc = loc)
}

// Only the events stored before the audit layout may lack a timestamp.
@(private = "file")
expect_timestamps :: proc(t: ^testing.T, s: ^History_Store, id: string, legacy: int, loc := #caller_location) {
 history, err := definition_history(s.root, HISTORY_READER, id, 1000, context.allocator)
 defer release_definition_history(&history)
 testing.expect_value(t, err, Error.None, loc = loc)
 testing.expect(t, len(history.entries) >= legacy, loc = loc)
 for entry, i in history.entries {
  if i < len(history.entries) - legacy {
   testing.expect(t, valid_timestamp(entry.created_at), entry.created_at, loc = loc)
  } else {
   testing.expect_value(t, entry.created_at, "", loc = loc)
  }
 }
}

@(private = "file")
refuse_history_rollback :: proc "c" (arg: rawptr, action: i32, first, second, database, trigger: cstring) -> i32 {
 if action == 22 && first != nil && string(first) == "ROLLBACK" {
  (^int)(arg)^ += 1
  return 1
 }
 return 0
}

@(private = "file")
history_install_rollback_fault :: proc(o: ^Owner, data: rawptr) {
 _ = sqlite3_set_authorizer(o.db, refuse_history_rollback, data)
}

@(test)
definition_history_reader_rollback_failure_returns_empty :: proc(t: ^testing.T) {
 s: History_Store
 if !history_open(t, &s) { return }
 defer _ = test_close(s.fd)
 history_edit(t, &s, .Update, 1, 1, "b")
 history_shut(t, &s)
 hits := 0
 result, why := definition_history_with_hook(s.root, HISTORY_READER, "demo", 100, context.allocator, nil, history_install_rollback_fault, &hits)
 testing.expect_value(t, hits, 1)
 testing.expect_value(t, why, Error.Unknown)
 testing.expect(t, result.entries == nil && result.allocator == mem.Allocator{})
 release_definition_history(&result)
}

@(private = "file")
history_hold_reader_statement :: proc(o: ^Owner, data: rawptr) {
 stmt, err := sql_prepare_checked(o.db, "SELECT id FROM heads")
 if err == .None {
  _ = sqlite3_step(stmt)
  (^rawptr)(data)^ = stmt
 }
}

@(test)
definition_history_reader_busy_close_retains_fences :: proc(t: ^testing.T) {
 s: History_Store
 if !history_open(t, &s) { return }
 defer _ = test_close(s.fd)
 history_edit(t, &s, .Update, 1, 1, "b")
 history_shut(t, &s)
 held: rawptr
 result, why := definition_history_with_hook(s.root, HISTORY_READER, "demo", 100, context.allocator, nil, history_hold_reader_statement, &held)
 testing.expect(t, held != nil)
 testing.expect_value(t, why, Error.Unknown)
 testing.expect(t, result.entries == nil && result.allocator == mem.Allocator{})
 release_definition_history(&result)
 writer, writer_error := open(s.root, .Existing, context.allocator)
 testing.expect_value(t, writer_error, Error.Busy)
 if writer_error == .None { _ = close(&writer) }
 if held != nil { testing.expect_value(t, sql_finish(held), Error.None) }
 history, retry_error := definition_history(s.root, HISTORY_READER, "demo", 100, context.allocator)
 testing.expect_value(t, retry_error, Error.None)
 testing.expect_value(t, len(history.entries), 1)
 if len(history.entries) == 1 {
  testing.expect(t, history.entries[0].actor == "test" && history.entries[0].reason == "edit")
 }
 release_definition_history(&history)
 writer, writer_error = open(s.root, .Existing, context.allocator)
 testing.expect_value(t, writer_error, Error.None)
 if writer_error == .None { _ = close(&writer) }
}

@(test)
definition_publication_replay_rollback_failure_returns_empty :: proc(t: ^testing.T) {
 s: History_Store
 if !history_open(t, &s) { return }
 defer _ = test_close(s.fd)
 defer _ = close(&s.owner)
 history_edit(t, &s, .Update, 1, 1, "b")
 patch := Definition_Publication{kind = .Patch, id = "demo", version = 2, revision = 2, request = history_next_key(&s), document = transmute([]u8)history_demo_with("c"), reason = "patch", actor = "graphql"}
 history_publication(t, &s, patch, 3)
 hits := 0
 testing.expect_value(t, sqlite3_set_authorizer(s.owner.db, refuse_history_rollback, &hits), i32(0))
 result, why := publish_definition(&s.owner, HISTORY_WRITER, patch, context.allocator)
 testing.expect_value(t, hits, 1)
 testing.expect_value(t, why, Error.Unknown)
 testing.expect(t, s.owner.quarantined && result.document == nil && result.version == 0 && result.revision == 0 && !result.replayed && result.allocator == mem.Allocator{})
 release_definition_result(&result)
 _ = sqlite3_set_authorizer(s.owner.db, nil, nil)
}

@(test)
definition_publication_records_audited_branch_starts :: proc(t: ^testing.T) {
 s: History_Store
 if !history_open(t, &s) { return }
 defer _ = test_close(s.fd)
 history_edit(t, &s, .Update, 1, 1, "b")
 patch := Definition_Publication{kind = .Patch, id = "demo", version = 2, revision = 2, request = history_next_key(&s), document = transmute([]u8)history_demo_with("c"), reason = "patch", actor = "graphql"}
 history_publication(t, &s, patch, 3)
 layout, layout_error := layout_of(s.owner.db)
 testing.expect(t, layout_error == .None && layout.audit)

 replay, replay_error := publish_definition(&s.owner, HISTORY_WRITER, patch, context.allocator)
 testing.expect_value(t, replay_error, Error.None)
 testing.expect(t, replay.replayed && replay.version == 3 && replay.revision == 3)
 release_definition_result(&replay)
 changed := patch
 changed.reason = "another reason"
 _, conflict := publish_definition(&s.owner, HISTORY_WRITER, changed, context.allocator)
 testing.expect_value(t, conflict, Error.Request_Conflict)
 stale := patch
 stale.request, stale.revision = history_next_key(&s), 3
 _, fenced := publish_definition(&s.owner, HISTORY_WRITER, stale, context.allocator)
 testing.expect_value(t, fenced, Error.Conflict)
 _, denied := publish_definition(&s.owner, HISTORY_READER, stale, context.allocator)
 testing.expect_value(t, denied, Error.Unauthorized)

 history_edit(t, &s, .Update, 3, 3, "d")
 history_publication(t, &s, {kind = .Restore, id = "demo", version = 4, revision = 4, target = 1, request = history_next_key(&s), reason = "restore", actor = "graphql"}, 5)
 history_publication(t, &s, {kind = .Force, id = "demo", version = 5, revision = 5, request = history_next_key(&s), document = transmute([]u8)history_demo_with("e"), reason = "force", actor = "graphql"}, 6)
 fresh, _ := strings.replace(HISTORY_DEMO_SOURCE, "\"id\":\"demo\"", "\"id\":\"fresh\"", 1, context.temp_allocator)
 history_publication(t, &s, {kind = .Seed, id = "fresh", request = history_next_key(&s), document = transmute([]u8)fresh, reason = "seed", actor = "graphql"}, 1)
 history_shut(t, &s)
 expect_history(t, &s, "demo", 100, {{6, .Force, true}, {5, .Restore, false}, {4, .Edit, false}, {3, .Edit, false}, {2, .Edit, false}})
 expect_history(t, &s, "fresh", 100, {{1, .Seed, true}})
 expect_history(t, &s, "other", 100, {})
 expect_timestamps(t, &s, "demo", 1)

 // Edits fold on top of the last publication.
 if !history_reopen(t, &s) { return }
 history_edit(t, &s, .Update, 6, 6, "f")
 history_edit(t, &s, .Undo, 7, 7)
 history_shut(t, &s)
 expect_history(t, &s, "demo", 3, {{6, .Undo, true}, {7, .Edit, true}, {6, .Force, true}})
 expect_timestamps(t, &s, "demo", 1)
}

@(test)
definition_history_audit_upgrade_keeps_rows_and_fails_closed :: proc(t: ^testing.T) {
 // The first case is healthy. The patch below is at sequence 7.
 damages := [?]cstring {
  "",
  "UPDATE definition_events SET created_at='2026-13-01T00:00:00Z' WHERE id='demo' AND seq=7",
  "UPDATE definition_events SET created_at='yesterday' WHERE id='demo' AND seq=7",
  "UPDATE definition_events SET prior_seq=9 WHERE id='demo' AND seq=7",
  "UPDATE definition_events SET prior_revision=1 WHERE id='demo' AND seq=7",
  "UPDATE definition_events SET operation=7 WHERE id='demo' AND seq=7",
 }
 for damage in damages {
  s: History_Store
  if !history_moved(t, &s) { return }
  defer _ = test_close(s.fd)
  request := Retention_Request{operation = .Purge, id = "demo", has_fences = true, version = 3, revision = 5, request = history_next_key(&s), reason = "purge", actor = "test"}
  cleaned, clean_error := apply_retention(&s.owner, HISTORY_WRITER, request, context.allocator)
  testing.expect_value(t, clean_error, Error.None)
  release_retention_result(&cleaned)
  history_publication(t, &s, {kind = .Patch, id = "demo", version = 3, revision = 6, request = history_next_key(&s), document = transmute([]u8)history_demo_with("z"), reason = "patch", actor = "graphql"}, 7)
  if damage != "" {
   testing.expect_value(t, sql_execute(s.owner.db, "PRAGMA foreign_keys=OFF"), Error.None)
   testing.expect_value(t, sql_execute(s.owner.db, damage), Error.None)
  }
  history_shut(t, &s)
  if damage == "" {
   expect_history(t, &s, "demo", 100, {{7, .Edit, true}, {3, .Retention, false}, {3, .Redo, false}, {2, .Undo, false}, {3, .Edit, false}, {2, .Edit, false}})
   expect_timestamps(t, &s, "demo", 5)
  } else {
   history, err := definition_history(s.root, HISTORY_READER, "demo", 100, context.allocator)
   testing.expectf(t, err != .None && len(history.entries) == 0, "accepted %s", damage)
   release_definition_history(&history)
  }
 }
}

foreign import history_sqlite "../../vendor/hako/.raven/libhako_sqlite.a"
foreign history_sqlite {
 sqlite3_trace_v2 :: proc "c" (db: rawptr, mask: u32, callback: proc "c" (u32, rawptr, rawptr, rawptr) -> i32, arg: rawptr) -> i32 ---
}

@(private = "file")
History_Teardown :: struct {
 deny_begin, deny_rollback, hold: bool,
 begins, rollbacks, closes: int,
 statement: rawptr, // owned by the test, which finalizes it
}

@(private = "file")
watch_history_transaction :: proc "c" (arg: rawptr, action: i32, first, second, database, trigger: cstring) -> i32 {
 if action != 22 || first == nil { return 0 }
 watch := cast(^History_Teardown)arg
 switch string(first) {
 case "BEGIN":
  watch.begins += 1
  if watch.deny_begin { return 1 }
 case "ROLLBACK":
  watch.rollbacks += 1
  if watch.deny_rollback { return 1 }
 }
 return 0
}

// SQLite reports every close attempt, including one that answers busy.
@(private = "file")
count_history_close :: proc "c" (mask: u32, arg, db, unused: rawptr) -> i32 {
 (^History_Teardown)(arg).closes += 1
 return 0
}

@(private = "file")
history_watch_reader :: proc(o: ^Owner, data: rawptr) {
 watch := cast(^History_Teardown)data
 _ = sqlite3_trace_v2(o.db, 0x08, count_history_close, data)
 _ = sqlite3_set_authorizer(o.db, watch_history_transaction, data)
 if watch.hold { history_hold_reader_statement(o, &watch.statement) }
}

@(test)
definition_history_reader_teardown_matrix :: proc(t: ^testing.T) {
 Case :: struct { deny_begin, deny_rollback, hold: bool, want: Error, rollbacks: int }
 cases := [?]Case{
  {false, false, false, .None, 1},
  {true, false, false, .Write_Failed, 0},
  {true, false, true, .Unknown, 0},
  {false, true, false, .Unknown, 1},
  {false, false, true, .Unknown, 1},
  {false, true, true, .Unknown, 1},
 }
 s: History_Store
 if !history_open(t, &s) { return }
 defer _ = test_close(s.fd)
 history_edit(t, &s, .Update, 1, 1, "b")
 history_shut(t, &s)
 for c, index in cases {
  // Outlives the retained reader: it is closed by the public read below.
  watch := History_Teardown{deny_begin = c.deny_begin, deny_rollback = c.deny_rollback, hold = c.hold}
  result, why := definition_history_with_hook(s.root, HISTORY_READER, "demo", 100, context.allocator, nil, history_watch_reader, &watch)
  testing.expectf(t, why == c.want, "case %d gave %v", index, why)
  testing.expect_value(t, watch.begins, 1)
  testing.expect_value(t, watch.rollbacks, c.rollbacks)
  testing.expect_value(t, watch.closes, 1)
  if c.want == .None {
   testing.expect_value(t, len(result.entries), 1)
  } else {
   testing.expect(t, result.entries == nil && result.allocator == mem.Allocator{})
  }
  release_definition_history(&result)
  if c.hold {
   testing.expect(t, watch.statement != nil)
   writer, busy := open(s.root, .Existing, context.allocator)
   testing.expect_value(t, busy, Error.Busy)
   if busy == .None { _ = close(&writer) }
   if watch.statement != nil { testing.expect_value(t, sql_finish(watch.statement), Error.None) }
  }
  history, retry := definition_history(s.root, HISTORY_READER, "demo", 100, context.allocator)
  testing.expect_value(t, retry, Error.None)
  testing.expect(t, len(history.entries) == 1 && history.entries[0].actor == "test" && history.entries[0].reason == "edit")
  release_definition_history(&history)
  testing.expect_value(t, watch.closes, 2 if c.hold else 1)
  writer, writer_error := open(s.root, .Existing, context.allocator)
  testing.expect_value(t, writer_error, Error.None)
  if writer_error == .None { _ = close(&writer) }
 }
}

// Cancellation and every allocation failure keep their own error when the
// teardown is clean, and the reader still rolls back and closes once.
@(test)
definition_history_reader_failures_end_cleanly :: proc(t: ^testing.T) {
 s: History_Store
 if !history_moved(t, &s) { return }
 defer _ = test_close(s.fd)
 history_shut(t, &s)
 cancelled: u32 = 1
 watch: History_Teardown
 stopped, stop_error := definition_history_with_hook(s.root, HISTORY_READER, "demo", 100, context.allocator, &cancelled, history_watch_reader, &watch)
 testing.expect_value(t, stop_error, Error.Cancelled)
 testing.expect(t, stopped.entries == nil && stopped.allocator == mem.Allocator{})
 testing.expect(t, watch.begins == 1 && watch.rollbacks == 1 && watch.closes == 1)
 release_definition_history(&stopped)
 failures, completed := history_budget_sweep(t, s.root, 256, false)
 testing.expect(t, completed, "no budget let the history read succeed")
 // Four entries own labels, so several failures strike a partly labelled list.
 testing.expectf(t, failures > 8, "only %d allocation failures", failures)
 // Control: a budget that always refuses must fail the completion check above.
 refused, reached := history_budget_sweep(t, s.root, 16, true)
 testing.expect(t, refused == 16 && !reached, "an always-refusing budget looked complete")
}

// Reads with one more allowed allocation each time until a read succeeds.
// `completed` is true only after that read passed its checks and was released.
@(private = "file")
history_budget_sweep :: proc(t: ^testing.T, root: Verified_Root, attempts: int, refuse_all: bool) -> (failures: int, completed: bool) {
 for allowed in 0 ..< attempts {
  budget := History_Budget{context.allocator, 0 if refuse_all else allowed}
  counted: History_Teardown
  history, err := definition_history_with_hook(root, HISTORY_READER, "demo", 100, mem.Allocator{history_budget_proc, &budget}, nil, history_watch_reader, &counted)
  testing.expect(t, counted.begins == 1 && counted.rollbacks == 1 && counted.closes == 1)
  if err == .None {
   testing.expect_value(t, len(history.entries), 4)
   release_definition_history(&history)
   completed = true
   break
  }
  failures += 1
  testing.expect_value(t, err, Error.Out_Of_Memory)
  testing.expect(t, history.entries == nil && history.allocator == mem.Allocator{})
  release_definition_history(&history)
 }
 return
}

// Follows the copied document from allocation to its wiped release.
@(private = "file")
Wipe_Watch :: struct {
 backing: mem.Allocator,
 size: int, // length of the published document
 last, document: rawptr, // identities only, never read after release
 releases, unwiped: int,
 deny_insert, deny_commit, deny_rollback: bool,
 inserts, commits, rollbacks: int,
}

@(private = "file")
wipe_watch_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 watch := cast(^Wipe_Watch)data
 if mode == .Free && old_memory != nil && old_memory == watch.document {
  watch.releases += 1
  for value in mem.byte_slice(old_memory, old_size) { if value != 0 { watch.unwiped += 1; break } }
 }
 bytes, err := watch.backing.procedure(watch.backing.data, mode, size, alignment, old_memory, old_size, loc)
 if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == watch.size && err == nil { watch.last = raw_data(bytes) }
 return bytes, err
}

@(private = "file")
watch_late_failure :: proc "c" (arg: rawptr, action: i32, first, second, database, trigger: cstring) -> i32 {
 if first == nil { return 0 }
 watch := cast(^Wipe_Watch)arg
 // The event insert is prepared after the document copy.
 if action == 18 && string(first) == "definition_events" {
  watch.inserts += 1
  watch.document = watch.last
  if watch.deny_insert { return 1 }
 }
 if action == 22 && string(first) == "COMMIT" {
  watch.commits += 1
  if watch.deny_commit { return 1 }
 }
 if action == 22 && string(first) == "ROLLBACK" {
  watch.rollbacks += 1
  if watch.deny_rollback { return 1 }
 }
 return 0
}

// History rows, events, receipts and the demo head.
@(private = "file")
history_counts :: proc(t: ^testing.T, o: ^Owner) -> (counts: [4]i64) {
 testing.expect_value(t, sql_row(o.db, "SELECT (SELECT count(*) FROM history),(SELECT count(*) FROM definition_events),(SELECT count(*) FROM receipts),(SELECT seq FROM heads WHERE id='demo')", counts[:]), Error.None)
 return
}

@(private = "file")
history_write :: proc(o: ^Owner, patch: bool, key: Request_ID, a: mem.Allocator) -> (Definition_Result, Error) {
 if patch {
  return publish_definition(o, HISTORY_WRITER, {kind = .Patch, id = "demo", version = 3, revision = 3, request = key, document = transmute([]u8)history_demo_with("wiped-document-text"), reason = "patch", actor = "graphql"}, a)
 }
 return edit_definition(o, HISTORY_WRITER, {action = .Update, id = "demo", version = 3, revision = 3, request = key, text = "wiped-document-text", reason = "edit", actor = "test"}, a)
}

// A store whose audit layout already exists, so only the event row is new.
@(private = "file")
history_audited :: proc(t: ^testing.T, s: ^History_Store) -> bool {
 if !history_open(t, s) { return false }
 history_edit(t, s, .Update, 1, 1, "b")
 history_publication(t, s, {kind = .Patch, id = "demo", version = 2, revision = 2, request = history_next_key(s), document = transmute([]u8)history_demo_with("c"), reason = "patch", actor = "graphql"}, 3)
 return true
}

@(test)
definition_writes_failing_late_return_nothing :: proc(t: ^testing.T) {
 for patch in ([2]bool{false, true}) {
  control: History_Store
  if !history_audited(t, &control) { return }
  published, control_error := history_write(&control.owner, patch, history_next_key(&control), context.allocator)
  testing.expect_value(t, control_error, Error.None)
  size := len(published.document)
  release_definition_result(&published)
  history_shut(t, &control)
  _ = test_close(control.fd)
  if !testing.expect(t, size > 0) { return }

  for commit in ([2]bool{false, true}) {
   for deny_rollback in ([2]bool{false, true}) {
    s: History_Store
    if !history_audited(t, &s) { return }
    before := history_counts(t, &s.owner)
    key := history_next_key(&s)
    watch := Wipe_Watch{backing = context.allocator, size = size, deny_insert = !commit, deny_commit = commit, deny_rollback = deny_rollback}
    testing.expect_value(t, sqlite3_set_authorizer(s.owner.db, watch_late_failure, &watch), i32(0))
    result, why := history_write(&s.owner, patch, key, mem.Allocator{wipe_watch_proc, &watch})
    unknown := commit || deny_rollback
    // A refused prepare is the body's own error, which the clean unwind keeps.
    testing.expectf(t, why == (Error.Unknown if unknown else Error.Corrupt), "patch=%v commit=%v denied=%v gave %v", patch, commit, deny_rollback, why)
    testing.expect_value(t, s.owner.quarantined, unknown)
    testing.expect_value(t, watch.inserts, 1)
    testing.expect_value(t, watch.commits, 1 if commit else 0)
    testing.expect_value(t, watch.rollbacks, 1)
    testing.expect(t, watch.document != nil && watch.releases == 1 && watch.unwiped == 0)
    testing.expect(t, result.document == nil && result.version == 0 && result.revision == 0 && !result.replayed && result.allocator == mem.Allocator{})
    release_definition_result(&result)
    _ = sqlite3_set_authorizer(s.owner.db, nil, nil)
    history_shut(t, &s)
    if history_reopen(t, &s) {
     testing.expect_value(t, history_counts(t, &s.owner), before)
     applied, apply_error := history_write(&s.owner, patch, key, context.allocator)
     testing.expect_value(t, apply_error, Error.None)
     testing.expect(t, !applied.replayed && applied.version == 4 && applied.revision == 4 && strings.contains(string(applied.document), "wiped-document-text"))
     release_definition_result(&applied)
     after := history_counts(t, &s.owner)
     testing.expect_value(t, after, [4]i64{before[0] + 1, before[1] + 1, before[2] + 1, 4})
     replay, replay_error := history_write(&s.owner, patch, key, context.allocator)
     testing.expect_value(t, replay_error, Error.None)
     testing.expect(t, replay.replayed && replay.version == 4 && replay.revision == 4)
     release_definition_result(&replay)
     testing.expect_value(t, history_counts(t, &s.owner), after)
     history_shut(t, &s)
    }
    _ = test_close(s.fd)
   }
  }
 }
}
