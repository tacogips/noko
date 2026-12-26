#+test
package catalog

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import dc "../definitioncli"
import de "../definitionedit"

@(private = "file")
OWNER_CALLER := Caller{principal = "alice", read = true, source = true, author = true}

@(private = "file")
source_of :: proc(id, text: string) -> string {
 return fmt.tprintf(`{{"format":"noko-local-v1","id":"%s","entryStepId":"s","nodes":[{{"id":"n","kind":"literal","text":"%s"}}],"steps":[{{"id":"s","nodeId":"n"}}],"transitions":[]}}`, id, text)
}

@(private = "file")
publish_fixture :: proc(t: ^testing.T) -> (Owner, i32, bool) {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return {}, -1, false }
 // The trailing zero terminates the template.
 pattern := strings.concatenate({string(tmp), "/catalog-definition-cli.XXXXXX\x00"}, context.temp_allocator)
 if mkdtemp(raw_data(pattern)) == nil { testing.expect(t, false); return {}, -1, false }
 fd := i32(posix.open(cstring(raw_data(pattern)), {}))
 st: posix.stat_t
 if fd < 0 || posix.fstat(posix.FD(fd), &st) != {} { testing.expect(t, false); return {}, -1, false }
 owner, err := open(Verified_Root{store_fd = fd, config_fd = fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}, .Init, context.allocator)
 testing.expect_value(t, err, Error.None)
 if err != .None { return {}, fd, false }
 alpha, beta := source_of("alpha", "a"), source_of("beta", "a")
 items := [2]Change_Item{{id = "alpha", bytes = transmute([]u8)alpha}, {id = "beta", bytes = transmute([]u8)beta}}
 receipt, apply_error := apply(&owner, OWNER_CALLER, Request_ID{0 = 1}, Change{intent = .Import, items = items[:], reason = "import"}, context.allocator)
 testing.expect_value(t, apply_error, Error.None)
 release_receipt(&receipt)
 return owner, fd, apply_error == .None
}

@(private = "file")
publication :: proc(id, text: string, version, revision: i64, key: u8) -> Publish_Request {
 source := source_of(id, text)
 return {id = id, operation = "update", input = text, version = version, revision = revision, request = Request_ID{0 = key}, bytes = transmute([]u8)source, reason = "edit", actor = "test"}
}

@(private = "file")
expect_published :: proc(t: ^testing.T, o: ^Owner, req: Publish_Request, version: i64, replayed := false, loc := #caller_location) {
 result, err := publish_definition_cli(o, OWNER_CALLER, req, context.allocator)
 testing.expect_value(t, err, Error.None, loc = loc)
 testing.expect_value(t, result.version, version, loc = loc)
 testing.expect_value(t, result.replayed, replayed, loc = loc)
}

@(private = "file")
expect_versions :: proc(t: ^testing.T, o: ^Owner, id: string, want: []i64, cursor, revision: i64, loc := #caller_location) {
 history, err := definition_cli_history(o, OWNER_CALLER, id, context.allocator)
 testing.expect_value(t, err, Error.None, loc = loc)
 defer release_definition_cli_history(&history)
 out: [16]i64
 count, _ := dc.page(history.rows[:], id, 0, out[:])
 testing.expectf(t, count == len(want), "%s lists %v", id, out[:count], loc = loc)
 if count == len(want) {
  for value, i in want { testing.expect_value(t, out[i], value, loc = loc) }
 }
 testing.expect_value(t, history.cursor, cursor, loc = loc)
 testing.expect_value(t, history.revision, revision, loc = loc)
}

@(private = "file")
expect_content :: proc(t: ^testing.T, o: ^Owner, id: string, sequence: i64, text: string, loc := #caller_location) {
 bytes, _, err := definition_content(o, OWNER_CALLER, id, sequence, context.allocator)
 testing.expect_value(t, err, Error.None, loc = loc)
 testing.expect_value(t, string(bytes), source_of(id, text), loc = loc)
 delete(bytes)
}

@(test)
definition_cli_history_spans_edits_navigation_and_ordinary_publications :: proc(t: ^testing.T) {
 owner, fd, ok := publish_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 expect_published(t, &owner, publication("alpha", "b", 1, 1, 2), 2)
 expect_published(t, &owner, publication("alpha", "c", 2, 2, 3), 3)
 // An exact retry does not append again, a changed one conflicts.
 expect_published(t, &owner, publication("alpha", "b", 1, 1, 2), 2, true)
 _, changed := publish_definition_cli(&owner,OWNER_CALLER, publication("alpha", "x", 1, 1, 2), context.allocator)
 testing.expect_value(t, changed, Error.Request_Conflict)
 undo, undo_error := edit_definition(&owner, OWNER_CALLER, {action = .Undo, id = "alpha", version = 3, revision = 3, request = Request_ID{0 = 4}, reason = "move", actor = "test"}, context.allocator)
 testing.expect_value(t, undo_error, Error.None)
 release_definition_result(&undo)
 // The redo entry stays listed and navigation adds no version.
 expect_versions(t, &owner, "alpha", {3, 2, 1}, 2, 4)
 expect_published(t, &owner, publication("alpha", "d", 2, 4, 5), 5)
 expect_versions(t, &owner, "alpha", {5, 2, 1}, 5, 5)
 // The replaced redo entry is still an owned revision for show and restore.
 expect_content(t, &owner, "alpha", 3, "c")
 // An ordinary catalog update starts a fresh undo branch and keeps the list.
 source := source_of("alpha", "e")
 items := [1]Change_Item{{id = "alpha", bytes = transmute([]u8)source, expected = {owner.root.authority, "alpha", 5}}}
 receipt, apply_error := apply(&owner, OWNER_CALLER, Request_ID{0 = 6}, {intent = .Update, items = items[:], reason = "ordinary"}, context.allocator)
 testing.expect_value(t, apply_error, Error.None)
 release_receipt(&receipt)
 expect_versions(t, &owner, "alpha", {6, 5, 2, 1}, 6, 6)
 expect_versions(t, &owner, "beta", {1}, 1, 1)
 expect_content(t, &owner, "beta", 1, "a")
}

@(test)
definition_cli_retention_records_one_or_two_revisions :: proc(t: ^testing.T) {
 owner, fd, ok := publish_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 keep_all := publication("alpha", "b", 1, 1, 2)
 keep_all.has_keep, keep_all.keep = true, 5
 expect_published(t, &owner, keep_all, 2)
 expect_versions(t, &owner, "alpha", {2, 1}, 2, 2)
 expect_published(t, &owner, publication("alpha", "c", 2, 2, 3), 3)
 trim := publication("alpha", "d", 3, 3, 4)
 trim.has_keep, trim.keep = true, 1
 // The base and the cursor survive. The head advances twice, the version once.
 expect_published(t, &owner, trim, 4)
 expect_versions(t, &owner, "alpha", {4, 1}, 4, 5)
 expect_published(t, &owner, trim, 4, true)
 expect_versions(t, &owner, "alpha", {4, 1}, 4, 5)
 expect_content(t, &owner, "alpha", 2, "b")
 testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM retention_requests", 1) == .None)
 expect_versions(t, &owner, "beta", {1}, 1, 1)
}

@(test)
definition_cli_previews_and_refusals_write_nothing :: proc(t: ^testing.T) {
 owner, fd, ok := publish_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 preview, preview_error := preview_publication(&owner, OWNER_CALLER, publication("alpha", "b", 1, 1, 2), context.allocator)
 testing.expect_value(t, preview_error, Error.None)
 testing.expect_value(t, preview.version, i64(2))
 wrong_identity := publication("alpha", "b", 1, 1, 3)
 other := source_of("beta", "b")
 wrong_identity.bytes = transmute([]u8)other
 reader := OWNER_CALLER
 reader.author = false
 for row in ([]struct { caller: Caller, req: Publish_Request, want: Error }{
  {OWNER_CALLER, publication("alpha", "b", 1, 2, 4), .Conflict},
  {OWNER_CALLER, publication("alpha", "b", 2, 1, 5), .Conflict},
  {OWNER_CALLER, wrong_identity, .Invalid_Input},
  {OWNER_CALLER, publication("gamma", "b", 1, 1, 6), .Missing},
  {reader, publication("alpha", "b", 1, 1, 7), .Unauthorized},
 }) {
  _, err := publish_definition_cli(&owner, row.caller, row.req, context.allocator)
  testing.expect_value(t, err, row.want)
 }
 testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM history", 2) == .None)
 testing.expect(t, sql_scalar(owner.db, "SELECT count(*) FROM receipts", 1) == .None)
 expect_versions(t, &owner, "alpha", {1}, 1, 1)
 _, missing := definition_cli_history(&owner,OWNER_CALLER, "gamma", context.allocator)
 testing.expect_value(t, missing, Error.Missing)
}

// Durable rows of the whole catalog, used to show that a refusal wrote nothing.
@(private = "file")
expect_rows :: proc(t: ^testing.T, o: ^Owner, history, receipts: i64, loc := #caller_location) {
 testing.expect_value(t, sql_scalar(o.db, "SELECT count(*) FROM history", history), Error.None, loc = loc)
 testing.expect_value(t, sql_scalar(o.db, "SELECT count(*) FROM receipts", receipts), Error.None, loc = loc)
}

@(private = "file")
expect_unpublished :: proc(t: ^testing.T, o: ^Owner, req: Publish_Request, want: Error, loc := #caller_location) {
 _, preview_error := preview_publication(o, OWNER_CALLER, req, context.allocator)
 testing.expect_value(t, preview_error, want, loc = loc)
 _, publish_error := publish_definition_cli(o,OWNER_CALLER, req, context.allocator)
 testing.expect_value(t, publish_error, want, loc = loc)
}

// Fail each allocation in turn until the publication succeeds. Every failure
// must leave the durable rows alone.
@(private = "file")
publish_under_exhaustion :: proc(t: ^testing.T, o: ^Owner, req: Publish_Request, history, receipts: i64, loc := #caller_location) {
 failures := 0
 published := false
 for allowed in 0..<4096 {
  failing := Failing{context.allocator, allowed}
  _, err := publish_definition_cli(o, OWNER_CALLER, req, mem.Allocator{failing_proc, &failing})
  if err == .None { published = true; break }
  failures += 1
  expect_rows(t, o, history, receipts, loc = loc)
 }
 testing.expect(t, published && failures > 0, loc = loc)
}

@(test)
definition_cli_allocation_failure_writes_nothing :: proc(t: ^testing.T) {
 owner, fd, ok := publish_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 publish_under_exhaustion(t, &owner, publication("alpha", "b", 1, 1, 2), 2, 1)
 expect_versions(t, &owner, "alpha", {2, 1}, 2, 2)
 expect_published(t, &owner, publication("alpha", "c", 2, 2, 3), 3)
 // The trimming publication adds content and cleanup together or not at all.
 trim := publication("alpha", "d", 3, 3, 4)
 trim.has_keep, trim.keep = true, 1
 publish_under_exhaustion(t, &owner, trim, 4, 3)
 expect_versions(t, &owner, "alpha", {4, 1}, 4, 5)
 expect_content(t, &owner, "alpha", 4, "d")
 expect_versions(t, &owner, "beta", {1}, 1, 1)
}

@(test)
definition_cli_history_reports_exhausted_memory :: proc(t: ^testing.T) {
 owner, fd, ok := publish_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 failing := Failing{context.allocator, 0}
 history, err := definition_cli_history(&owner, OWNER_CALLER, "alpha", mem.Allocator{failing_proc, &failing})
 release_definition_cli_history(&history)
 // Exhaustion is not damaged storage.
 testing.expect_value(t, err, Error.Out_Of_Memory)
 expect_versions(t, &owner, "alpha", {1}, 1, 1)
}

@(test)
definition_cli_ownership_activation_and_deletion_are_enforced :: proc(t: ^testing.T) {
 owner, fd, ok := publish_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)

 // A claimed or foreign owned head refuses both preview and publication.
 testing.expect_value(t, sql_execute(owner.db, "UPDATE heads SET claim=1 WHERE id='beta'"), Error.None)
 expect_unpublished(t, &owner, publication("beta", "b", 1, 1, 2), .Reserved)
 testing.expect_value(t, sql_execute(owner.db, "UPDATE heads SET claim=0, ownership=0 WHERE id='beta'"), Error.None)
 expect_unpublished(t, &owner, publication("beta", "b", 1, 1, 3), .Reserved)
 testing.expect_value(t, sql_execute(owner.db, "UPDATE heads SET ownership=1 WHERE id='beta'"), Error.None)
 expect_rows(t, &owner, 2, 1)

 // Deactivation survives an edit and the cleanup revision behind it.
 _, activation_error := set_activation(&owner, {principal = "local", deactivate = true}, {id = "alpha"}, context.allocator)
 testing.expect_value(t, activation_error, Error.None)
 expect_published(t, &owner, publication("alpha", "b", 1, 1, 4), 2)
 expect_published(t, &owner, publication("alpha", "c", 2, 2, 5), 3)
 trim := publication("alpha", "d", 3, 3, 6)
 trim.has_keep, trim.keep = true, 1
 expect_published(t, &owner, trim, 4)
 expect_versions(t, &owner, "alpha", {4, 1}, 4, 5)
 head, exists, head_error := query_head(&owner, "alpha")
 testing.expect(t, head_error == .None && exists && head.inactive)

 // History stops at a deletion and starts again at the restore.
 operator := OWNER_CALLER
 operator.delete = true
 removal := [1]Change_Item{{id = "beta", expected = {owner.root.authority, "beta", 1}}}
 removed, remove_error := apply(&owner, operator, Request_ID{0 = 20}, {intent = .Delete, items = removal[:], reason = "delete"}, context.allocator)
 testing.expect_value(t, remove_error, Error.None)
 release_receipt(&removed)
 _, gone := definition_cli_history(&owner,OWNER_CALLER, "beta", context.allocator)
 testing.expect_value(t, gone, Error.Missing)
 expect_unpublished(t, &owner, publication("beta", "b", 2, 2, 7), .Missing)
 revival := [1]Change_Item{{id = "beta", expected = {owner.root.authority, "beta", 2}, target = {owner.root.authority, "beta", 1}}}
 revived, revive_error := apply(&owner, operator, Request_ID{0 = 21}, {intent = .Restore, items = revival[:], reason = "restore"}, context.allocator)
 testing.expect_value(t, revive_error, Error.None)
 release_receipt(&revived)
 expect_versions(t, &owner, "beta", {3}, 3, 3)
 expect_published(t, &owner, publication("beta", "b", 3, 3, 8), 4)
 expect_versions(t, &owner, "beta", {4, 3}, 4, 4)
}

// A live selection shares the workflow pin, so no retained entry may leave.
@(test)
definition_cli_live_selection_fences_the_trimming_publish :: proc(t: ^testing.T) {
 owner, fd, ok := publish_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 expect_published(t, &owner, publication("alpha", "b", 1, 1, 2), 2)
 expect_published(t, &owner, publication("alpha", "c", 2, 2, 3), 3)
 head, exists, head_error := query_head(&owner, "alpha")
 testing.expect(t, head_error == .None && exists)
 pin, pin_error := acquire_pin(owner.root.store_fd, File_Identity{device = owner.root.device, inode = owner.root.inode}, head.ordinal, false)
 testing.expect_value(t, pin_error, Error.None)
 trim := publication("alpha", "d", 3, 3, 4)
 trim.has_keep, trim.keep = true, 1
 _, busy := publish_definition_cli(&owner,OWNER_CALLER, trim, context.allocator)
 testing.expect_value(t, busy, Error.In_Use)
 // The content append rolls back with the refused cleanup.
 expect_rows(t, &owner, 4, 3)
 expect_versions(t, &owner, "alpha", {3, 2, 1}, 3, 3)
 if pin >= 0 { _ = posix.close(posix.FD(pin)) }
 expect_published(t, &owner, trim, 4)
 expect_versions(t, &owner, "alpha", {4, 1}, 4, 5)
}

@(private = "file")
expect_audited :: proc(t: ^testing.T, o: ^Owner, req: Definition_Publication, version: i64, loc := #caller_location) {
 result, err := publish_definition(o, OWNER_CALLER, req, context.allocator)
 testing.expect_value(t, err, Error.None, loc = loc)
 testing.expect_value(t, result.version, version, loc = loc)
 release_definition_result(&result)
}

// Both history families read and extend one audit layout store.
@(test)
definition_cli_and_audited_publications_coexist :: proc(t: ^testing.T) {
 owner, fd, ok := publish_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 open_owner := true
 defer if open_owner { _ = close(&owner) }
 seed, patch, force := source_of("gamma", "a"), source_of("gamma", "b"), source_of("gamma", "d")
 expect_audited(t, &owner, {kind = .Seed, id = "gamma", request = Request_ID{0 = 30}, document = transmute([]u8)seed, reason = "seed", actor = "graphql"}, 1)
 expect_audited(t, &owner, {kind = .Patch, id = "gamma", version = 1, revision = 1, request = Request_ID{0 = 31}, document = transmute([]u8)patch, reason = "patch", actor = "graphql"}, 2)
 expect_audited(t, &owner, {kind = .Restore, id = "gamma", version = 2, revision = 2, target = 1, request = Request_ID{0 = 32}, reason = "restore", actor = "graphql"}, 3)
 expect_audited(t, &owner, {kind = .Force, id = "gamma", version = 3, revision = 3, request = Request_ID{0 = 33}, document = transmute([]u8)force, reason = "force", actor = "graphql"}, 4)
 expect_versions(t, &owner, "gamma", {4, 3, 2, 1}, 4, 4)
 expect_content(t, &owner, "gamma", 3, "a")

 expect_published(t, &owner, publication("gamma", "e", 4, 4, 34), 5)
 keep_all := publication("gamma", "f", 5, 5, 35)
 keep_all.has_keep, keep_all.keep = true, 5
 expect_published(t, &owner, keep_all, 6)
 trim := publication("gamma", "g", 6, 6, 36)
 trim.has_keep, trim.keep = true, 1
 expect_published(t, &owner, trim, 7)
 expect_published(t, &owner, trim, 7, true)
 // A request key spent by one family conflicts in the other.
 _, cli_reuse := publish_definition_cli(&owner, OWNER_CALLER, publication("gamma", "h", 7, 8, 30), context.allocator)
 testing.expect_value(t, cli_reuse, Error.Request_Conflict)
 reused, audit_reuse := publish_definition(&owner, OWNER_CALLER, {kind = .Patch, id = "gamma", version = 7, revision = 8, request = Request_ID{0 = 34}, document = transmute([]u8)patch, reason = "patch", actor = "graphql"}, context.allocator)
 release_definition_result(&reused)
 testing.expect_value(t, audit_reuse, Error.Request_Conflict)
 // The last branch start and the cursor survive the cleanup.
 expect_versions(t, &owner, "gamma", {7, 4, 3, 2, 1}, 7, 8)
 expect_content(t, &owner, "gamma", 7, "g")
 layout, layout_error := layout_of(owner.db)
 testing.expect_value(t, layout_error, Error.None)
 testing.expect_value(t, layout, AUDIT_LAYOUT)

 // The audit reader needs the writer closed.
 root := owner.root
 testing.expect_value(t, close(&owner), Error.None)
 open_owner = false
 history, history_error := definition_history(root, OWNER_CALLER, "gamma", 100, context.allocator)
 defer release_definition_history(&history)
 testing.expect_value(t, history_error, Error.None)
 Row :: struct { version: i64, operation: de.History_Operation, retained: bool }
 want := [8]Row{{7, .Retention, true}, {7, .Edit, true}, {6, .Edit, false}, {5, .Edit, false}, {4, .Force, true}, {3, .Restore, false}, {2, .Edit, false}, {1, .Seed, false}}
 testing.expect_value(t, len(history.entries), len(want))
 if len(history.entries) != len(want) { return }
 for entry, i in history.entries {
  testing.expect_value(t, Row{entry.version, entry.operation, entry.retained}, want[i])
 }
}

@(private = "file")
refuse_cli_rollback :: proc "c" (arg: rawptr, action: i32, first, second, database, trigger: cstring) -> i32 {
 if action == 22 && first != nil && string(first) == "ROLLBACK" {
  (^int)(arg)^ += 1
  return 1
 }
 return 0
}

@(test)
definition_content_rollback_failure_returns_no_owned_data :: proc(t: ^testing.T) {
 owner, fd, ok := publish_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 expect_content(t, &owner, "alpha", 1, "a")
 hits := 0
 testing.expect_value(t, sqlite3_set_authorizer(owner.db, refuse_cli_rollback, &hits), i32(0))
 bytes, digest, why := definition_content(&owner, OWNER_CALLER, "alpha", 1, context.allocator)
 testing.expect_value(t, hits, 1)
 testing.expect_value(t, why, Error.Unknown)
 testing.expect(t, owner.quarantined && bytes == nil && digest == Digest{})
 delete(bytes)
 _ = sqlite3_set_authorizer(owner.db, nil, nil)
}

@(test)
definition_cli_history_rollback_failure_returns_empty :: proc(t: ^testing.T) {
 owner, fd, ok := publish_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 expect_versions(t, &owner, "alpha", {1}, 1, 1)
 hits := 0
 testing.expect_value(t, sqlite3_set_authorizer(owner.db, refuse_cli_rollback, &hits), i32(0))
 history, why := definition_cli_history(&owner, OWNER_CALLER, "alpha", context.allocator)
 testing.expect_value(t, hits, 1)
 testing.expect_value(t, why, Error.Unknown)
 testing.expect(t, owner.quarantined && len(history.rows) == 0 && raw_data(history.rows) == nil && history.cursor == 0 && history.revision == 0)
 release_definition_cli_history(&history)
 _ = sqlite3_set_authorizer(owner.db, nil, nil)
}

@(test)
published_set_rollback_failure_returns_empty :: proc(t: ^testing.T) {
 owner, fd, ok := publish_fixture(t)
 defer if fd >= 0 { _ = test_close(fd) }
 if !ok { return }
 defer _ = close(&owner)
 initial, initial_error := enumerate_active(&owner, OWNER_CALLER, context.allocator)
 testing.expect_value(t, initial_error, Error.None)
 testing.expect(t, initial.count > 0)
 release_published(&initial)
 hits := 0
 testing.expect_value(t, sqlite3_set_authorizer(owner.db, refuse_cli_rollback, &hits), i32(0))
 result, why := enumerate_active(&owner, OWNER_CALLER, context.allocator)
 testing.expect_value(t, hits, 1)
 testing.expect_value(t, why, Error.Unknown)
 testing.expect(t, owner.quarantined && result.entries == nil && result.count == 0 && result.commit == 0 && result.authority == {} && result.allocator == mem.Allocator{})
 release_published(&result)
 _ = sqlite3_set_authorizer(owner.db, nil, nil)
}
