#+test
package catalog

import "core:mem"
import "core:sys/posix"
import "core:strings"
import "core:testing"
import fp "../flowplan"

@(private = "file")
SOURCE := `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"a"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
EDITOR := Caller{principal = "alice", read = true, source = true, author = true}

@(private)
definition_fixture :: proc(t: ^testing.T) -> (Owner, i32, bool) {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return {}, -1, false }
 dir := string(tmp)
 path: [4096]u8
 suffix := "catalog-definition.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(path) { testing.expect(t, false); return {}, -1, false }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 if mkdtemp(&path[0]) == nil { testing.expect(t, false); return {}, -1, false }
 fd := i32(posix.open(cstring(&path[0]), {}))
 st: posix.stat_t
 if fd < 0 || posix.fstat(posix.FD(fd), &st) != {} { testing.expect(t, false); return {}, -1, false }
 owner, err := open(Verified_Root{store_fd = fd, config_fd = fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}, .Init, context.allocator)
 testing.expect_value(t, err, Error.None)
 if err != .None { return {}, fd, false }
 items := [1]Change_Item{{id = "demo", bytes = transmute([]u8)SOURCE}}
 receipt, apply_err := apply(&owner, EDITOR, Request_ID{0 = 1}, Change{intent = .Import, items = items[:], reason = "import"}, context.allocator)
 testing.expect_value(t, apply_err, Error.None)
 release_receipt(&receipt)
 return owner, fd, apply_err == .None
}

@(private = "file")
update_request :: proc(version, revision: i64, key: u8, text: string) -> Definition_Request {
 return {action = .Update, id = "demo", version = version, revision = revision, request = Request_ID{0 = key}, text = text, reason = "edit", actor = "test"}
}

@(private = "file")
move_request :: proc(undo: bool, version, revision: i64, key: u8) -> Definition_Request {
 req := Definition_Request{action = .Undo, id = "demo", version = version, revision = revision, request = Request_ID{0 = key}, reason = "move", actor = "test"}
 if !undo { req.action = .Redo }
 return req
}

@(private = "file")
expect_edit :: proc(t: ^testing.T, o: ^Owner, req: Definition_Request, version, revision: i64, replayed := false, loc := #caller_location) {
 result, err := edit_definition(o, EDITOR, req, context.allocator)
 testing.expect_value(t, err, Error.None, loc = loc)
 testing.expect_value(t, result.version, version, loc = loc)
 testing.expect_value(t, result.revision, revision, loc = loc)
 testing.expect_value(t, result.replayed, replayed, loc = loc)
 release_definition_result(&result)
}

@(private = "file")
expect_refusal :: proc(t: ^testing.T, o: ^Owner, caller: Caller, req: Definition_Request, want: Error, loc := #caller_location) {
 result, err := edit_definition(o, caller, req, context.allocator)
 testing.expect_value(t, err, want, loc = loc)
 release_definition_result(&result)
}

@(test)
definition_edit_moves_replays_and_replaces_the_redo_branch :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 expect_refusal(t, &owner, EDITOR, move_request(true, 1, 1, 2), .Invalid_Target)
 expect_edit(t, &owner, update_request(1, 1, 3, "b"), 2, 2)
 expect_edit(t, &owner, move_request(true, 2, 2, 4), 1, 3)
 // Version 1 is current again, the old revision still cannot be used.
 expect_refusal(t, &owner, EDITOR, update_request(1, 1, 5, "z"), .Conflict)
 expect_edit(t, &owner, move_request(false, 1, 3, 6), 2, 4)
 // An exact retry answers with the original result and does not move.
 expect_edit(t, &owner, update_request(1, 1, 3, "b"), 2, 2, true)
 expect_refusal(t, &owner, EDITOR, update_request(1, 1, 3, "other"), .Request_Conflict)
 expect_edit(t, &owner, move_request(true, 2, 4, 7), 1, 5)
 expect_edit(t, &owner, update_request(1, 5, 8, "c"), 6, 6)
 expect_refusal(t, &owner, EDITOR, move_request(false, 6, 6, 9), .Invalid_Target)
 revoked := EDITOR
 revoked.author = false
 expect_refusal(t, &owner, revoked, update_request(1, 1, 3, "b"), .Unauthorized)
 testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM history", 6) == .None)
 testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM definition_events", 5) == .None)
}

@(test)
definition_preview_and_refusals_write_nothing :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 preview, err := preview_definition(&owner, EDITOR, update_request(1, 1, 0, "b"), context.allocator)
 testing.expect_value(t, err, Error.None)
 testing.expect(t, preview.version == 2 && preview.revision == 2)
 release_definition_result(&preview)
 expect_refusal(t, &owner, EDITOR, update_request(1, 1, 2, "a"), .Invalid_Target)
 expect_refusal(t, &owner, EDITOR, update_request(2, 1, 2, "b"), .Conflict)
 expect_refusal(t, &owner, EDITOR, update_request(1, 2, 2, "b"), .Conflict)
 testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM history", 1) == .None)
 testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM receipts", 1) == .None)
 // No schema change happens before the first committed edit.
 testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM sqlite_master WHERE name='definition_events'", 0) == .None)
 testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM pragma_table_info('receipts')", 5) == .None)
 // A cancelled grant aborts before any write.
 stop: u32 = 1
 owner.cancel = &stop
 expect_refusal(t, &owner, EDITOR, update_request(1, 1, 2, "b"), .Cancelled)
 owner.cancel = nil
 testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM receipts", 1) == .None)
}

@(private = "file")
refuse_preview_rollback :: proc "c" (arg: rawptr, action: i32, first, second, database, trigger: cstring) -> i32 {
 if action == 22 && first != nil && string(first) == "ROLLBACK" {
  (^int)(arg)^ += 1
  return 1
 }
 return 0
}

@(test)
definition_preview_rollback_failure_returns_empty :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 req := update_request(1, 1, 0, "b")
 candidate, success := preview_definition(&owner, EDITOR, req, context.allocator)
 testing.expect_value(t, success, Error.None)
 testing.expect(t, candidate.version == 2 && candidate.revision == 2 && strings.contains(string(candidate.document), `"text":"b"`))
 release_definition_result(&candidate)
 hits := 0
 testing.expect_value(t, sqlite3_set_authorizer(owner.db, refuse_preview_rollback, &hits), i32(0))
 result, why := preview_definition(&owner, EDITOR, req, context.allocator)
 testing.expect_value(t, hits, 1)
 testing.expect_value(t, why, Error.Unknown)
 testing.expect(t, owner.quarantined && result.document == nil && result.version == 0 && result.revision == 0 && !result.replayed && result.allocator == mem.Allocator{})
 release_definition_result(&result)
 _ = sqlite3_set_authorizer(owner.db, nil, nil)
 root := owner.root
 testing.expect_value(t, close(&owner), Error.None)
 reopened, reopen_error := open(root, .Existing, context.allocator)
 testing.expect_value(t, reopen_error, Error.None)
 if reopen_error == .None {
  current, current_error := current_definition(&reopened, EDITOR, "demo", context.allocator)
  testing.expect_value(t, current_error, Error.None)
  testing.expect(t, current.version == 1 && current.revision == 1 && string(current.document) == SOURCE)
  release_definition_result(&current)
  testing.expect(t, sql_scalar(reopened.db, "SELECT count(*) FROM history", 1) == .None)
  testing.expect(t, sql_scalar(reopened.db, "SELECT count(*) FROM receipts", 1) == .None)
  testing.expect_value(t, close(&reopened), Error.None)
 }
}

@(test)
definition_edit_replay_rollback_failure_returns_empty :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 req := update_request(1, 1, 3, "b")
 expect_edit(t, &owner, req, 2, 2)
 hits := 0
 testing.expect_value(t, sqlite3_set_authorizer(owner.db, refuse_preview_rollback, &hits), i32(0))
 result, why := edit_definition(&owner, EDITOR, req, context.allocator)
 testing.expect_value(t, hits, 1)
 testing.expect_value(t, why, Error.Unknown)
 testing.expect(t, owner.quarantined && result.document == nil && result.version == 0 && result.revision == 0 && result.allocator == mem.Allocator{} && !result.replayed)
 release_definition_result(&result)
 _ = sqlite3_set_authorizer(owner.db, nil, nil)
}

@(test)
definition_ordinary_publication_starts_a_fresh_branch :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 expect_edit(t, &owner, update_request(1, 1, 2, "b"), 2, 2)
 items := [1]Change_Item{{id = "demo", expected = {authority = owner.root.authority, id = "demo", sequence = 2}, bytes = transmute([]u8)SOURCE}}
 receipt, err := apply(&owner, EDITOR, Request_ID{0 = 3}, Change{intent = .Update, items = items[:], reason = "external"}, context.allocator)
 testing.expect_value(t, err, Error.None)
 release_receipt(&receipt)
 current, read_err := current_definition(&owner, EDITOR, "demo", context.allocator)
 testing.expect_value(t, read_err, Error.None)
 testing.expect(t, current.version == 3 && current.revision == 3 && string(current.document) == SOURCE)
 release_definition_result(&current)
 expect_refusal(t, &owner, EDITOR, move_request(true, 3, 3, 4), .Invalid_Target)
}

@(private = "file")
OTHER_SOURCE := `{"format":"noko-local-v1","id":"other","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"a"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
expect_current :: proc(t: ^testing.T, o: ^Owner, id: string, version, revision: i64, loc := #caller_location) {
 result, err := current_definition(o, EDITOR, id, context.allocator)
 testing.expect_value(t, err, Error.None, loc = loc)
 testing.expect_value(t, result.version, version, loc = loc)
 testing.expect_value(t, result.revision, revision, loc = loc)
 release_definition_result(&result)
}

// An ordinary delete or restore of demo. A zero target means no restore source.
@(private = "file")
ordinary :: proc(t: ^testing.T, o: ^Owner, intent: Intent, key: u8, expected, target: i64, loc := #caller_location) {
 caller := EDITOR
 caller.delete = true
 items := [1]Change_Item{{id = "demo", expected = {authority = o.root.authority, id = "demo", sequence = expected}}}
 if target > 0 { items[0].target = {authority = o.root.authority, id = "demo", sequence = target} }
 receipt, err := apply(o, caller, Request_ID{0 = key}, Change{intent = intent, items = items[:], reason = "ordinary"}, context.allocator)
 testing.expect_value(t, err, Error.None, loc = loc)
 release_receipt(&receipt)
}

@(test)
definition_delete_and_restore_start_a_fresh_branch :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 expect_edit(t, &owner, update_request(1, 1, 2, "b"), 2, 2)
 ordinary(t, &owner, .Delete, 3, 2, 0)
 expect_refusal(t, &owner, EDITOR, move_request(true, 2, 3, 4), .Missing)
 gone, gone_err := current_definition(&owner, EDITOR, "demo", context.allocator)
 testing.expect_value(t, gone_err, Error.Missing)
 release_definition_result(&gone)
 // The earlier edit still replays and does not revive the definition.
 expect_edit(t, &owner, update_request(1, 1, 2, "b"), 2, 2, true)
 ordinary(t, &owner, .Restore, 5, 3, 2)
 expect_current(t, &owner, "demo", 4, 4)
 expect_refusal(t, &owner, EDITOR, move_request(true, 4, 4, 6), .Invalid_Target)
 expect_refusal(t, &owner, EDITOR, move_request(false, 4, 4, 6), .Invalid_Target)
 expect_edit(t, &owner, update_request(4, 4, 7, "c"), 5, 5)
 expect_edit(t, &owner, move_request(true, 5, 5, 8), 4, 6)
}

@(test)
definition_histories_and_request_keys_stay_independent :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 items := [1]Change_Item{{id = "other", bytes = transmute([]u8)OTHER_SOURCE}}
 receipt, err := apply(&owner, EDITOR, Request_ID{0 = 2}, Change{intent = .Import, items = items[:], reason = "import"}, context.allocator)
 testing.expect_value(t, err, Error.None)
 release_receipt(&receipt)
 // A definition edit cannot reuse the key of an ordinary publication.
 expect_refusal(t, &owner, EDITOR, update_request(1, 1, 1, "b"), .Request_Conflict)
 expect_edit(t, &owner, update_request(1, 1, 3, "b"), 2, 2)
 other := update_request(1, 1, 4, "b")
 other.id = "other"
 expect_edit(t, &owner, other, 2, 2)
 expect_edit(t, &owner, move_request(true, 2, 2, 5), 1, 3)
 expect_current(t, &owner, "other", 2, 2)
 // The same key under another principal is a new request, never a replay.
 bob := EDITOR
 bob.principal = "bob"
 result, bob_err := edit_definition(&owner, bob, update_request(1, 3, 3, "c"), context.allocator)
 testing.expect_value(t, bob_err, Error.None)
 testing.expect(t, !result.replayed && result.version == 4 && result.revision == 4)
 release_definition_result(&result)
 expect_current(t, &owner, "other", 2, 2)
}

@(test)
definition_damaged_history_fails_closed :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 expect_edit(t, &owner, update_request(1, 1, 2, "b"), 2, 2)
 // Each pair damages one event field and then repairs it.
 damage := [3][2]cstring{
  {"UPDATE definition_events SET prior_revision=prior_revision+1", "UPDATE definition_events SET prior_revision=prior_revision-1"},
  {"UPDATE definition_events SET version_seq=version_seq-1", "UPDATE definition_events SET version_seq=version_seq+1"},
  {"UPDATE definition_events SET operation=2", "UPDATE definition_events SET operation=1"},
 }
 for pair in damage {
  testing.expect_value(t, sql_execute(owner.db, pair[0]), Error.None)
  result, err := current_definition(&owner, EDITOR, "demo", context.allocator)
  testing.expect_value(t, err, Error.Corrupt)
  release_definition_result(&result)
  expect_refusal(t, &owner, EDITOR, move_request(true, 2, 2, 3), .Corrupt)
  testing.expect_value(t, sql_execute(owner.db, pair[1]), Error.None)
  expect_current(t, &owner, "demo", 2, 2)
 }
}

@(private)
Failing :: struct {
 backing: mem.Allocator,
 left: int,
}

@(private)
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
 failing := (^Failing)(data)
 #partial switch mode {
 case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
  if failing.left == 0 { return nil, .Out_Of_Memory }
  failing.left -= 1
 }
 return failing.backing.procedure(failing.backing.data, mode, size, alignment, old_memory, old_size, location)
}

// Fail each allocation of one update in turn until it succeeds.
@(test)
definition_allocation_failure_writes_nothing :: proc(t: ^testing.T) {
 owner, fd, ok := definition_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 failures := 0
 for allowed in 0..<4096 {
  failing := Failing{context.allocator, allowed}
  result, err := edit_definition(&owner, EDITOR, update_request(1, 1, 2, "b"), mem.Allocator{failing_proc, &failing})
  release_definition_result(&result)
  if err == .None { break }
  failures += 1
  testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM history", 1) == .None)
  testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM receipts", 1) == .None)
 }
 testing.expect(t, failures > 0)
 expect_current(t, &owner, "demo", 2, 2)
}

// Change only the selected row's content and matching digest/frame. Both
// snapshots still load independently, so the cursor must compare the tree.
@(private = "file")
replace_cursor_test_row :: proc(o: ^Owner, key: Snapshot, original: Loaded_Snapshot, tag: u8, body: []u8, a: mem.Allocator) -> Error {
 plan, _, err := compile_content(key.id,original.bytes,body,{},a)
 if err != .None { return err }
 defer fp.release(&plan)
 summary, ok := fp.summary(&plan)
 if !ok { return .Corrupt }
 revision, instance := content_digests(summary,body)
 stored := original.bytes
 frame: []u8
 if tag == 2 {
  frame, err = frame_bundle(key,original.commit,revision,instance,original.bytes,body,a)
  if err != .None { return err }
  stored = frame
 }
 defer wipe_bundle_bytes(frame,a)
 stmt := sql_prepare(o.db,"UPDATE content SET bytes=?1 WHERE id='demo' AND seq=4") or_return
 err = sql_bind_blob(stmt,1,stored)
 if err == .None { err = sql_error(sqlite3_step(stmt)) }
 finished := sql_finish(stmt)
 if err != .None { return err }
 if finished != .None { return finished }
 update := sql_prepare(o.db,"UPDATE history SET tag=?1,digest=?2,size=?3 WHERE id='demo' AND seq=4") or_return
 tags := [1]u8{tag}
 digest: [64]u8
 copy(digest[:32],revision[:])
 copy(digest[32:],instance[:])
 err = sql_bind_blob(update,1,tags[:])
 if err == .None { err = sql_bind_blob(update,2,digest[:]) }
 if err == .None { err = sql_error(sqlite3_bind_int64(update,3,i64(len(stored)))) }
 if err == .None { err = sql_error(sqlite3_step(update)) }
 finished = sql_finish(update)
 return err if err != .None else finished
}

@(test)
definition_cursor_checks_bundle_content_across_publications :: proc(t: ^testing.T) {
 a := context.allocator
 for tag in ([?]u8{2,1}) {
  owner, fd, ok := definition_fixture(t)
  defer if fd >= 0 { _ = test_close(fd) }
  if !ok { return }
  defer _ = close(&owner)
  body, be := bundle_test_body(SOURCE,"old")
  if !testing.expect_value(t,be,Error.None) { return }
  defer delete(body)
  old := Snapshot{authority = owner.root.authority,id = "demo",sequence = 1}
  candidate := Change_Item{id = "demo", expected = old, bytes = transmute([]u8)SOURCE, bundle_body = body}
  if !testing.expect_value(t,bundle_test_apply(&owner,.Update,candidate,55),Error.None) { return }
  expect_edit(t,&owner,update_request(2,2,56,"changed"),3,3)
  expect_edit(t,&owner,move_request(true,3,3,57),2,4)
  head := old
  head.sequence = 4
  original, oe := load_snapshot(&owner,head,a)
  defer release_snapshot(&original)
  if !testing.expect_value(t,oe,Error.None) { return }
  testing.expect(t,original.tag == 2 && string(original.body) == string(body))
  req := update_request(2,4,58,"next")
  positive, pe := preview_definition(&owner,EDITOR,req,a)
  testing.expect(t,pe == .None && positive.version == 5 && positive.revision == 5)
  release_definition_result(&positive)
  // Redo and editing publish the original assets under distinct headers.
  before, bro := read_snapshot(&owner,{authority = old.authority, id = old.id, sequence = 3},a)
  testing.expect(t,bro == .None && before.tag == 2 && string(before.body) != string(body))
  release_snapshot(&before)

  replacement: []u8
  if tag == 2 {
   var_err: Error
   replacement, var_err = bundle_test_body(SOURCE,"new")
   if !testing.expect_value(t,var_err,Error.None) { return }
  }
  defer delete(replacement)
  if !testing.expect_value(t,replace_cursor_test_row(&owner,head,original,tag,replacement,a),Error.None) { return }
  independent, valid := load_snapshot(&owner,head,a)
  testing.expect(t,valid == .None && independent.tag == tag && string(independent.bytes) == SOURCE)
  release_snapshot(&independent)
  before_preview, preview_error := preview_definition(&owner,EDITOR,req,a)
  testing.expect(t,preview_error == .Corrupt && before_preview.document == nil && before_preview.version == 0)
  release_definition_result(&before_preview)
  edit, edit_error := edit_definition(&owner,EDITOR,req,a)
  testing.expect(t,edit_error == .Corrupt && edit.document == nil && edit.version == 0)
  release_definition_result(&edit)
  history: Definition_History
  history_error := definition_history_body(&owner,"demo",100,&history,a,nil)
  testing.expect_value(t,history_error,Error.Corrupt)
  release_definition_history(&history)
  retention, retention_error := preview_retention(&owner,EDITOR,{operation = .Prune,id = "demo",keep = 1,has_fences = true,version = 2,revision = 4,reason = "test retention",actor = "test"},a)
  testing.expect(t,retention_error == .Corrupt && retention.targets == nil)
  release_retention_result(&retention)
  testing.expect_value(t,sql_scalar(owner.db,"SELECT seq FROM heads WHERE id='demo'",4),Error.None)
  testing.expect_value(t,sql_scalar(owner.db,"SELECT count(*) FROM history",4),Error.None)
  testing.expect_value(t,sql_scalar(owner.db,"SELECT count(*) FROM receipts",4),Error.None)
  testing.expect_value(t,sql_scalar(owner.db,"SELECT count(*) FROM definition_events",2),Error.None)
 }
}
