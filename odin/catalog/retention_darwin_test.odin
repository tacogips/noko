#+test
package catalog

import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:testing"

@(private = "file")
KEEPER := Caller{principal = "local", read = true, source = true, author = true}

@(private = "file")
Store :: struct {
 owner: Owner,
 root: Verified_Root,
 fd: i32,
}

@(private = "file")
store_close :: proc(s: ^Store) {
 if s.owner.db != nil { _ = close(&s.owner) }
 if s.fd >= 0 { _ = test_close(s.fd) }
}

@(private = "file")
import_workflow :: proc(t: ^testing.T, o: ^Owner, id: string, key: u8) -> bool {
 buffer: [512]u8
 source := fmt.bprintf(buffer[:], `{{"format":"noko-local-v1","id":"%s","entryStepId":"s","nodes":[{{"id":"n","kind":"literal","text":"a"}}],"steps":[{{"id":"s","nodeId":"n"}}],"transitions":[]}}`, id)
 items := [1]Change_Item{{id = id, bytes = transmute([]u8)source}}
 receipt, err := apply(o, KEEPER, Request_ID{0 = key, 1 = 1}, Change{intent = .Import, items = items[:], reason = "import"}, context.allocator)
 testing.expect_value(t, err, Error.None)
 release_receipt(&receipt)
 return err == .None
}

@(private = "file")
store_fixture :: proc(t: ^testing.T, ids: []string) -> (s: Store, ok: bool) {
 s.fd = -1
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return }
 dir := string(tmp)
 path: [4096]u8
 suffix := "catalog-retention.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(path) { testing.expect(t, false); return }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 if mkdtemp(&path[0]) == nil { testing.expect(t, false); return }
 s.fd = i32(posix.open(cstring(&path[0]), {}))
 st: posix.stat_t
 if s.fd < 0 || posix.fstat(posix.FD(s.fd), &st) != {} { testing.expect(t, false); return }
 s.root = {store_fd = s.fd, config_fd = s.fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
 owner, err := open(s.root, .Init, context.allocator)
 testing.expect_value(t, err, Error.None)
 if err != .None { return }
 s.owner = owner
 for id, i in ids { if !import_workflow(t, &s.owner, id, u8(i+1)) { return } }
 return s, true
}

// Each update appends one branch entry after the cursor.
@(private = "file")
update :: proc(t: ^testing.T, o: ^Owner, id: string, version, revision: i64, key: u8, text: string, loc := #caller_location) {
 req := Definition_Request{action = .Update, id = id, version = version, revision = revision, request = Request_ID{0 = key, 1 = 2}, text = text, reason = "edit", actor = "test"}
 result, err := edit_definition(o, KEEPER, req, context.allocator)
 testing.expect_value(t, err, Error.None, loc = loc)
 release_definition_result(&result)
}

@(private = "file")
move :: proc(t: ^testing.T, o: ^Owner, id: string, undo: bool, version, revision: i64, key: u8, want_version: i64, want: Error = .None, loc := #caller_location) {
 req := Definition_Request{action = .Undo, id = id, version = version, revision = revision, request = Request_ID{0 = key, 1 = 3}, reason = "move", actor = "test"}
 if !undo { req.action = .Redo }
 result, err := edit_definition(o, KEEPER, req, context.allocator)
 testing.expect_value(t, err, want, loc = loc)
 testing.expect_value(t, result.version, want_version, loc = loc)
 release_definition_result(&result)
}

@(private = "file")
purge_named :: proc(version, revision: i64, key: u8) -> Retention_Request {
 return {operation = .Purge, id = "demo", has_fences = true, version = version, revision = revision, request = Request_ID{0 = key, 1 = 4}, reason = "cleanup", actor = "test"}
}

@(private = "file")
same_removed :: proc(t: ^testing.T, result: Retention_Result, target: int, want: []i64, loc := #caller_location) {
 if !testing.expect(t, target < len(result.targets), loc = loc) { return }
 removed := result.targets[target].removed
 testing.expect_value(t, len(removed), len(want), loc = loc)
 if len(removed) != len(want) { return }
 for value, i in want { testing.expect_value(t, removed[i], value, loc = loc) }
}

@(private = "file")
expect_apply :: proc(t: ^testing.T, o: ^Owner, caller: Caller, req: Retention_Request, want: Error, loc := #caller_location) {
 result, err := apply_retention(o, caller, req, context.allocator)
 testing.expect_value(t, err, want, loc = loc)
 release_retention_result(&result)
}

@(private = "file")
rows :: proc(t: ^testing.T, o: ^Owner, history, receipts: i64, loc := #caller_location) {
 testing.expect_value(t, sql_scalar(o.db, "SELECT count(*) FROM history", history), Error.None, loc = loc)
 testing.expect_value(t, sql_scalar(o.db, "SELECT count(*) FROM content", history), Error.None, loc = loc)
 testing.expect_value(t, sql_scalar(o.db, "SELECT count(*) FROM receipts", receipts), Error.None, loc = loc)
}

@(test)
retention_prune_keeps_base_cursor_and_recent_entries :: proc(t: ^testing.T) {
 s, ok := store_fixture(t, {"demo"})
 defer store_close(&s)
 if !ok { return }
 for text, i in ([4]string{"b", "c", "d", "e"}) { update(t, &s.owner, "demo", i64(i+1), i64(i+1), u8(i+10), text) }
 req := Retention_Request{operation = .Prune, id = "demo", keep = 2, reason = "cleanup", actor = "test"}

 // The preview binds the store read only and writes nothing.
 testing.expect_value(t, close(&s.owner), Error.None)
 reader, open_err := open_retention_reader(s.root)
 testing.expect_value(t, open_err, Error.None)
 if open_err != .None { return }
 preview, preview_err := preview_retention(&reader, KEEPER, req, context.allocator)
 testing.expect_value(t, preview_err, Error.None)
 same_removed(t, preview, 0, {2, 3})
 testing.expect_value(t, close(&reader), Error.None)
 owner, err := open(s.root, .Existing, context.allocator)
 testing.expect_value(t, err, Error.None)
 if err != .None { release_retention_result(&preview); return }
 s.owner = owner
 rows(t, &s.owner, 5, 5)
 testing.expect_value(t, sql_scalar(s.owner.db, "SELECT count(*) FROM sqlite_master WHERE name='retention_requests'", 0), Error.None)

 req.has_fences, req.version, req.revision = true, 5, 5
 req.request = Request_ID{0 = 30}
 req.has_plan, req.plan = true, preview.plan
 release_retention_result(&preview)
 // The plan digest frames trusted facts, so added fences keep it stable.
 applied, apply_err := apply_retention(&s.owner, KEEPER, req, context.allocator)
 testing.expect_value(t, apply_err, Error.None)
 same_removed(t, applied, 0, {2, 3})
 release_retention_result(&applied)
 rows(t, &s.owner, 6, 6)
 testing.expect_value(t, sql_scalar(s.owner.db, "SELECT version FROM meta", 4), Error.None)

 // Reopen, then navigate across the removed neighbors in both directions.
 testing.expect_value(t, close(&s.owner), Error.None)
 again, again_err := open(s.root, .Existing, context.allocator)
 testing.expect_value(t, again_err, Error.None)
 if again_err != .None { return }
 s.owner = again
 move(t, &s.owner, "demo", true, 5, 6, 31, 4)
 move(t, &s.owner, "demo", true, 4, 7, 32, 1)
 move(t, &s.owner, "demo", false, 1, 8, 33, 4)
 move(t, &s.owner, "demo", false, 4, 9, 34, 5)

 // An exact retry answers with the recorded outcome after later edits.
 retry, retry_err := apply_retention(&s.owner, KEEPER, req, context.allocator)
 testing.expect_value(t, retry_err, Error.None)
 testing.expect(t, retry.replayed)
 same_removed(t, retry, 0, {2, 3})
 release_retention_result(&retry)
 changed := req
 changed.keep = 1
 expect_apply(t, &s.owner, KEEPER, changed, .Request_Conflict)

 // The key stays claimed for every other operation of this principal.
 edit := Definition_Request{action = .Undo, id = "demo", version = 5, revision = 10, request = req.request, reason = "move", actor = "test"}
 moved, move_err := edit_definition(&s.owner, KEEPER, edit, context.allocator)
 testing.expect_value(t, move_err, Error.Request_Conflict)
 release_definition_result(&moved)
 items := [1]Change_Item{{id = "other", bytes = transmute([]u8)string("x")}}
 receipt, publish_err := apply(&s.owner, KEEPER, req.request, Change{intent = .Import, items = items[:], reason = "import"}, context.allocator)
 testing.expect_value(t, publish_err, Error.Request_Conflict)
 release_receipt(&receipt)
}

@(test)
retention_purge_removes_redo_and_refuses_without_effects :: proc(t: ^testing.T) {
 s, ok := store_fixture(t, {"demo"})
 defer store_close(&s)
 if !ok { return }
 update(t, &s.owner, "demo", 1, 1, 10, "b")
 update(t, &s.owner, "demo", 2, 2, 11, "c")
 move(t, &s.owner, "demo", true, 3, 3, 12, 2)

 expect_apply(t, &s.owner, KEEPER, purge_named(2, 3, 20), .Conflict)
 expect_apply(t, &s.owner, KEEPER, purge_named(3, 4, 20), .Conflict)
 reader := KEEPER
 reader.author = false
 expect_apply(t, &s.owner, reader, purge_named(2, 4, 20), .Unauthorized)
 missing := purge_named(2, 4, 20)
 missing.id = "absent"
 expect_apply(t, &s.owner, KEEPER, missing, .Missing)
 wrong_plan := purge_named(2, 4, 20)
 wrong_plan.has_plan = true
 wrong_plan.plan[0] = 1
 expect_apply(t, &s.owner, KEEPER, wrong_plan, .Conflict)
 keep := purge_named(2, 4, 20)
 keep.keep = 1
 expect_apply(t, &s.owner, KEEPER, keep, .Invalid_Input)

 // A live selection fences the whole workflow.
 fd, pin_err := acquire_pin(s.owner.root.store_fd, File_Identity{device = s.owner.root.device, inode = s.owner.root.inode}, 1, false)
 testing.expect_value(t, pin_err, Error.None)
 expect_apply(t, &s.owner, KEEPER, purge_named(2, 4, 20), .In_Use)
 busy, busy_err := preview_retention(&s.owner, KEEPER, purge_named(2, 4, 20), context.allocator)
 testing.expect_value(t, busy_err, Error.In_Use)
 release_retention_result(&busy)
 if fd >= 0 { _ = posix.close(posix.FD(fd)) }

 stop: u32 = 1
 s.owner.cancel = &stop
 expect_apply(t, &s.owner, KEEPER, purge_named(2, 4, 20), .Cancelled)
 s.owner.cancel = nil
 rows(t, &s.owner, 4, 4)
 testing.expect_value(t, sql_scalar(s.owner.db, "SELECT count(*) FROM sqlite_master WHERE name='retention_requests'", 0), Error.None)

 expect_apply(t, &s.owner, KEEPER, purge_named(2, 4, 20), .None)
 rows(t, &s.owner, 5, 5)
 move(t, &s.owner, "demo", false, 2, 5, 21, 0, .Invalid_Target)
 // Cleanup advances the revision, so the older fences stay stale.
 move(t, &s.owner, "demo", true, 2, 4, 22, 0, .Conflict)

 // An empty change writes nothing and reserves no key.
 empty, empty_err := apply_retention(&s.owner, KEEPER, purge_named(2, 5, 23), context.allocator)
 testing.expect_value(t, empty_err, Error.None)
 same_removed(t, empty, 0, {})
 release_retention_result(&empty)
 rows(t, &s.owner, 5, 5)
 testing.expect_value(t, sql_scalar(s.owner.db, "SELECT count(*) FROM retention_requests", 1), Error.None)

 // A later edit replaces nothing that was already removed.
 update(t, &s.owner, "demo", 2, 5, 24, "d")
 move(t, &s.owner, "demo", true, 6, 6, 25, 2)
}

@(test)
retention_batch_selects_active_workflows_atomically :: proc(t: ^testing.T) {
 s, ok := store_fixture(t, {"b", "a", "off"})
 defer store_close(&s)
 if !ok { return }
 for id, i in ([3]string{"b", "a", "off"}) {
  base := u8(40 + 4*i)
  update(t, &s.owner, id, 1, 1, base, "b")
  update(t, &s.owner, id, 2, 2, base+1, "c")
  move(t, &s.owner, id, true, 3, 3, base+2, 2)
 }
 owner_grant := Caller{principal = ACTIVATION_OWNER, read = true, deactivate = true, activate = true}
 _, toggle_err := set_activation(&s.owner, owner_grant, {id = "off", active = false}, context.allocator)
 testing.expect_value(t, toggle_err, Error.None)
 named := purge_named(2, 4, 60)
 named.id = "off"
 expect_apply(t, &s.owner, KEEPER, named, .Inactive)

 req := Retention_Request{operation = .Purge, all = true, reason = "cleanup", actor = "test"}
 preview, preview_err := preview_retention(&s.owner, KEEPER, req, context.allocator)
 testing.expect_value(t, preview_err, Error.None)
 testing.expect(t, len(preview.targets) == 2 && preview.targets[0].id == "a" && preview.targets[1].id == "b")
 same_removed(t, preview, 0, {3})
 same_removed(t, preview, 1, {3})
 req.request = Request_ID{0 = 61}
 req.has_plan, req.plan = true, preview.plan
 release_retention_result(&preview)

 // The later target in ordinal order is busy, so no target changes.
 fd, pin_err := acquire_pin(s.owner.root.store_fd, File_Identity{device = s.owner.root.device, inode = s.owner.root.inode}, 2, false)
 testing.expect_value(t, pin_err, Error.None)
 expect_apply(t, &s.owner, KEEPER, req, .In_Use)
 if fd >= 0 { _ = posix.close(posix.FD(fd)) }
 rows(t, &s.owner, 12, 12)

 expect_apply(t, &s.owner, KEEPER, req, .None)
 rows(t, &s.owner, 14, 14)
 testing.expect_value(t, sql_scalar(s.owner.db, "SELECT count(*) FROM retention_targets", 2), Error.None)
 move(t, &s.owner, "a", false, 2, 5, 62, 0, .Invalid_Target)
 move(t, &s.owner, "b", false, 2, 5, 63, 0, .Invalid_Target)
 move(t, &s.owner, "off", false, 2, 4, 64, 3)

 // Every other write keeps the retention layout.
 _, toggle_err = set_activation(&s.owner, owner_grant, {id = "off", active = true}, context.allocator)
 testing.expect_value(t, toggle_err, Error.None)
 testing.expect_value(t, sql_scalar(s.owner.db, "SELECT version FROM meta", 4), Error.None)
 testing.expect_value(t, check_layout(s.owner.db, s.owner.root.authority), Error.None)

 // Unexplained retention rows fail closed.
 testing.expect_value(t, sql_execute(s.owner.db, "UPDATE retention_removed SET seq=2 WHERE position=0"), Error.None)
 damaged, damaged_err := current_definition(&s.owner, KEEPER, "a", context.allocator)
 testing.expect_value(t, damaged_err, Error.Corrupt)
 release_definition_result(&damaged)
 testing.expect_value(t, sql_execute(s.owner.db, "DELETE FROM retention_removed WHERE position=0"), Error.None)
 testing.expect_value(t, check_layout(s.owner.db, s.owner.root.authority), Error.Corrupt)
}

// Fail each allocation of one cleanup in turn until it succeeds.
@(test)
retention_allocation_failure_writes_nothing :: proc(t: ^testing.T) {
 s, ok := store_fixture(t, {"demo"})
 defer store_close(&s)
 if !ok { return }
 update(t, &s.owner, "demo", 1, 1, 10, "b")
 move(t, &s.owner, "demo", true, 2, 2, 11, 1)
 failures := 0
 succeeded := false
 for allowed in 0..<4096 {
  failing := Failing{context.allocator, allowed}
  result, err := apply_retention(&s.owner, KEEPER, purge_named(1, 3, 20), mem.Allocator{failing_proc, &failing})
  release_retention_result(&result)
  if err == .None { succeeded = true; break }
  failures += 1
  rows(t, &s.owner, 3, 3)
 }
 testing.expect(t, failures > 0 && succeeded)
 rows(t, &s.owner, 4, 4)
}

// An ordinary restore starts a fresh branch. Abandoned entries stay stored and
// are never counted as removals.
@(test)
retention_after_ordinary_restore_sees_only_the_fresh_branch :: proc(t: ^testing.T) {
 s, ok := store_fixture(t, {"demo"})
 defer store_close(&s)
 if !ok { return }
 update(t, &s.owner, "demo", 1, 1, 10, "b")
 update(t, &s.owner, "demo", 2, 2, 11, "c")
 restorer := KEEPER
 restorer.delete = true
 items := [1]Change_Item{{id = "demo", expected = {authority = s.owner.root.authority, id = "demo", sequence = 3}, target = {authority = s.owner.root.authority, id = "demo", sequence = 1}}}
 receipt, err := apply(&s.owner, restorer, Request_ID{0 = 12}, Change{intent = .Restore, items = items[:], reason = "restore"}, context.allocator)
 testing.expect_value(t, err, Error.None)
 release_receipt(&receipt)

 fresh, fresh_err := preview_retention(&s.owner, KEEPER, purge_named(4, 4, 20), context.allocator)
 testing.expect_value(t, fresh_err, Error.None)
 same_removed(t, fresh, 0, {})
 release_retention_result(&fresh)

 update(t, &s.owner, "demo", 4, 4, 13, "d")
 update(t, &s.owner, "demo", 5, 5, 14, "e")
 move(t, &s.owner, "demo", true, 6, 6, 15, 5)
 applied, apply_err := apply_retention(&s.owner, KEEPER, purge_named(5, 7, 21), context.allocator)
 testing.expect_value(t, apply_err, Error.None)
 same_removed(t, applied, 0, {6})
 release_retention_result(&applied)
 rows(t, &s.owner, 8, 8)
 move(t, &s.owner, "demo", true, 5, 8, 16, 4)
 move(t, &s.owner, "demo", true, 4, 9, 17, 0, .Invalid_Target)
}

// Retired consolidation sources are inactive and stay outside every batch.
@(test)
retention_batch_skips_consolidated_sources :: proc(t: ^testing.T) {
 s, ok := store_fixture(t, {"a", "b", "c"})
 defer store_close(&s)
 if !ok { return }
 update(t, &s.owner, "a", 1, 1, 10, "b")
 update(t, &s.owner, "c", 1, 1, 11, "b")
 move(t, &s.owner, "c", true, 2, 2, 12, 1)
 merger := KEEPER
 merger.consolidate = true
 sources := [2]Consolidate_Source{
  {id = "a", expected = {authority = s.owner.root.authority, id = "a"}},
  {id = "b", expected = {authority = s.owner.root.authority, id = "b"}},
 }
 merged := `{"format":"noko-local-v1","id":"merged","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"m"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
 receipt, err := consolidate(&s.owner, merger, Request_ID{0 = 13}, {sources = sources[:], bytes = transmute([]u8)string(merged), activate = true}, context.allocator)
 testing.expect_value(t, err, Error.None)
 release_receipt(&receipt)

 named := purge_named(2, 3, 20)
 named.id = "a"
 expect_apply(t, &s.owner, KEEPER, named, .Inactive)
 req := Retention_Request{operation = .Purge, all = true, reason = "cleanup", actor = "test"}
 preview, preview_err := preview_retention(&s.owner, KEEPER, req, context.allocator)
 testing.expect_value(t, preview_err, Error.None)
 if !testing.expect(t, len(preview.targets) == 2 && preview.targets[0].id == "c" && preview.targets[1].id == "merged") {
  release_retention_result(&preview)
  return
 }
 same_removed(t, preview, 0, {2})
 same_removed(t, preview, 1, {})
 req.request = Request_ID{0 = 21}
 req.has_plan, req.plan = true, preview.plan
 release_retention_result(&preview)
 before: [1]i64
 testing.expect_value(t, sql_row(s.owner.db, "SELECT count(*) FROM history", before[:]), Error.None)
 expect_apply(t, &s.owner, KEEPER, req, .None)
 rows(t, &s.owner, before[0] + 1, before[0])
 testing.expect_value(t, check_layout(s.owner.db, s.owner.root.authority), Error.None)
}

// Sequences past nine stay in numeric branch order and keep bounds are exact.
@(test)
retention_keep_bounds_hold_past_nine_versions :: proc(t: ^testing.T) {
 s, ok := store_fixture(t, {"demo"})
 defer store_close(&s)
 if !ok { return }
 for text, i in ([10]string{"b", "c", "d", "e", "f", "g", "h", "i", "j", "k"}) { update(t, &s.owner, "demo", i64(i+1), i64(i+1), u8(i+10), text) }
 move(t, &s.owner, "demo", true, 11, 11, 40, 10)
 Case :: struct { keep: int, removed: []i64 }
 for c in ([]Case{{11, {}}, {10, {}}, {9, {2}}, {2, {2, 3, 4, 5, 6, 7, 8, 9}}}) {
  req := Retention_Request{operation = .Prune, id = "demo", keep = c.keep, reason = "cleanup", actor = "test"}
  preview, preview_err := preview_retention(&s.owner, KEEPER, req, context.allocator)
  testing.expect_value(t, preview_err, Error.None)
  same_removed(t, preview, 0, c.removed)
  release_retention_result(&preview)
 }
 applied, apply_err := apply_retention(&s.owner, KEEPER, purge_named(10, 12, 41), context.allocator)
 testing.expect_value(t, apply_err, Error.None)
 same_removed(t, applied, 0, {2, 3, 4, 5, 6, 7, 8, 9, 11})
 release_retention_result(&applied)
 rows(t, &s.owner, 13, 13)

 testing.expect_value(t, close(&s.owner), Error.None)
 again, again_err := open(s.root, .Existing, context.allocator)
 testing.expect_value(t, again_err, Error.None)
 if again_err != .None { return }
 s.owner = again
 move(t, &s.owner, "demo", true, 10, 13, 42, 1)
 move(t, &s.owner, "demo", false, 1, 14, 43, 10)
 move(t, &s.owner, "demo", false, 10, 15, 44, 0, .Invalid_Target)
}

// A real selection fences the workflow, equal bytes confer no protection and a
// retry needs the same grants as the first apply.
@(test)
retention_respects_selections_and_current_grants :: proc(t: ^testing.T) {
 s, ok := store_fixture(t, {"demo"})
 defer store_close(&s)
 if !ok { return }
 update(t, &s.owner, "demo", 1, 1, 10, "b")
 update(t, &s.owner, "demo", 2, 2, 11, "a")
 update(t, &s.owner, "demo", 3, 3, 12, "c")

 selection, selection_err := select_head_plan(&s.owner, KEEPER, {authority = s.owner.root.authority, id = "demo", sequence = 4}, context.allocator)
 testing.expect_value(t, selection_err, Error.None)
 if selection_err != .None { return }
 expect_apply(t, &s.owner, KEEPER, purge_named(4, 4, 20), .In_Use)
 rows(t, &s.owner, 4, 4)
 testing.expect_value(t, finish(&selection), Error.None)

 applied, apply_err := apply_retention(&s.owner, KEEPER, purge_named(4, 4, 20), context.allocator)
 testing.expect_value(t, apply_err, Error.None)
 // The removed third entry holds the same bytes as the protected base.
 same_removed(t, applied, 0, {2, 3})
 release_retention_result(&applied)

 revoked := KEEPER
 revoked.author = false
 expect_apply(t, &s.owner, revoked, purge_named(4, 4, 20), .Unauthorized)
 revoked = KEEPER
 revoked.read = false
 expect_apply(t, &s.owner, revoked, purge_named(4, 4, 20), .Unauthorized)
 retry, retry_err := apply_retention(&s.owner, KEEPER, purge_named(4, 4, 20), context.allocator)
 testing.expect_value(t, retry_err, Error.None)
 testing.expect(t, retry.replayed)
 release_retention_result(&retry)
 rows(t, &s.owner, 5, 5)
}

// History that no longer explains its own cursor is refused before any effect.
@(test)
retention_damaged_history_fails_closed :: proc(t: ^testing.T) {
 s, ok := store_fixture(t, {"demo"})
 defer store_close(&s)
 if !ok { return }
 update(t, &s.owner, "demo", 1, 1, 10, "b")
 update(t, &s.owner, "demo", 2, 2, 11, "c")
 testing.expect_value(t, sql_execute(s.owner.db, "UPDATE definition_events SET prior_seq=1 WHERE seq=3"), Error.None)
 preview, preview_err := preview_retention(&s.owner, KEEPER, purge_named(3, 3, 20), context.allocator)
 testing.expect_value(t, preview_err, Error.Corrupt)
 release_retention_result(&preview)
 expect_apply(t, &s.owner, KEEPER, purge_named(3, 3, 20), .Corrupt)
 rows(t, &s.owner, 3, 3)
 testing.expect_value(t, sql_scalar(s.owner.db, "SELECT count(*) FROM sqlite_master WHERE name='retention_requests'", 0), Error.None)
}
