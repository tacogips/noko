#+test
package publicstore

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import pc "../../publiccatalog"
import catalog "../../catalog"

@(private="file")
Fixture :: struct {
 path: [256]u8,
 fd: i32,
 owner: catalog.Owner,
}

@(private="file")
OPERATOR :: catalog.Caller{principal = "local", read = true, source = true, author = true, delete = true, activate = true, deactivate = true, consolidate = true}

@(private="file")
document :: proc(id, text: string) -> []u8 {
 joined := strings.concatenate({`{"format":"noko-local-v1","id":"`, id, `","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"`, text, `"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`}, context.temp_allocator)
 return transmute([]u8)joined
}

@(private="file")
fixture_open :: proc(t: ^testing.T, f: ^Fixture) -> bool {
 f.fd = -1
 tmp := posix.getenv("TMPDIR")
 if !testing.expect(t, tmp != nil) { return false }
 dir := string(tmp)
 suffix := "/public-catalog.XXXXXX"
 if !testing.expect(t, len(dir) + len(suffix) < len(f.path)) { return false }
 copy(f.path[:], dir)
 copy(f.path[len(dir):], suffix)
 if !testing.expect(t, posix.mkdtemp(raw_data(f.path[:])) != nil) { return false }
 f.fd = i32(posix.open(cstring(raw_data(f.path[:])), {}))
 if !testing.expect(t, f.fd >= 0) { return false }
 st: posix.stat_t
 if !testing.expect(t, posix.fstat(posix.FD(f.fd), &st) == .OK) { return false }
 root := catalog.Verified_Root{store_fd = f.fd, config_fd = f.fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
 err: catalog.Error
 f.owner, err = catalog.open(root, .Init, context.allocator)
 return testing.expect_value(t, err, catalog.Error.None)
}

@(private="file")
fixture_close :: proc(f: ^Fixture) {
 if f.owner.db != nil { _ = catalog.close(&f.owner) }
 if f.fd >= 0 { _ = posix.close(posix.FD(f.fd)) }
}

@(private="file")
user_target :: proc(id: string) -> Target {
 return {workflow_id = id, scope = .User}
}

@(test)
public_store_mutations_persist_and_refusals_write_nothing :: proc(t: ^testing.T) {
 f: Fixture
 defer fixture_close(&f)
 if !fixture_open(t, &f) { return }
 arena := context.temp_allocator
 defer free_all(context.temp_allocator)
 c := Catalog{user = &f.owner, caller = OPERATOR}

 first, overwritten, code := register(&c, "demo", document("demo", "one"), true, false, false, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect(t, !overwritten && first.facts.active)
 _, _, code = register(&c, "demo", document("demo", "two"), true, false, false, arena)
 testing.expect_value(t, code, pc.Code.Duplicate_Workflow)
 second: Entry
 second, overwritten, code = register(&c, "demo", document("demo", "two"), true, false, true, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect(t, overwritten && second.revision != first.revision)

 _, code = update(&c, user_target("demo"), {revision = first.revision, has_revision = true}, document("demo", "three"), arena)
 testing.expect_value(t, code, pc.Code.Registry_Conflict)
 live: Entry
 live, code = detail(&c, user_target("demo"), true, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect_value(t, live.revision, second.revision)
 testing.expect_value(t, string(live.definition), string(document("demo", "two")))

 off: Entry
 off, code = set_active(&c, user_target("demo"), {}, false, false, false, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect(t, !off.facts.active)
 _, code = set_active(&c, user_target("demo"), {}, false, true, true, arena)
 testing.expect_value(t, code, pc.Code.Registry_Conflict)

 keeper := c
 keeper.caller.delete = false
 testing.expect_value(t, remove(&keeper, user_target("demo"), {}, arena), pc.Code.Forbidden)
 testing.expect_value(t, remove(&c, user_target("demo"), {}, arena), pc.Code.None)
 entries: []Entry
 entries, code = list(&c, {}, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect_value(t, len(entries), 0)
}

@(test)
public_store_consolidation_is_all_or_nothing :: proc(t: ^testing.T) {
 f: Fixture
 defer fixture_close(&f)
 if !fixture_open(t, &f) { return }
 arena := context.temp_allocator
 defer free_all(context.temp_allocator)
 c := Catalog{user = &f.owner, caller = OPERATOR}
 for id in ([]string{"a", "b"}) {
  _, _, code := register(&c, id, document(id, id), true, false, false, arena)
  testing.expect_value(t, code, pc.Code.None)
 }
 targets := []Target{user_target("a"), user_target("b")}

 keeper := c
 keeper.caller.delete = false
 _, _, code := consolidate(&keeper, pc.DEFAULT_SOURCE_LIMITS, .Delete, targets, "merged", document("merged", "m"), true, arena)
 testing.expect_value(t, code, pc.Code.Forbidden)
 before, list_code := list(&c, {active = true, has_active = true}, arena)
 testing.expect_value(t, list_code, pc.Code.None)
 testing.expect_value(t, len(before), 2)

 replacement, retired, done := consolidate(&c, pc.DEFAULT_SOURCE_LIMITS, .Deactivate, targets, "merged", document("merged", "m"), true, arena)
 testing.expect_value(t, done, pc.Code.None)
 testing.expect_value(t, replacement.facts.workflow_id, "merged")
 testing.expect_value(t, len(retired), 2)
 for entry in retired { testing.expect(t, !entry.facts.active) }
 // A store holding consolidation facts upgrades inside the one transaction.
 _, _, single := consolidate(&c, {1, pc.SOURCES_CEILING}, .Deactivate, []Target{user_target("merged")}, "again", document("again", "a"), true, arena)
 testing.expect_value(t, single, pc.Code.None)
 after, after_code := list(&c, {active = true, has_active = true}, arena)
 testing.expect_value(t, after_code, pc.Code.None)
 testing.expect_value(t, len(after), 1)
}

@(test)
public_store_project_entries_take_precedence_and_stay_read_only :: proc(t: ^testing.T) {
 user, project: Fixture
 defer fixture_close(&user)
 defer fixture_close(&project)
 if !fixture_open(t, &user) || !fixture_open(t, &project) { return }
 arena := context.temp_allocator
 defer free_all(context.temp_allocator)
 // Only the fixture publishes into the project partition.
 for owner in ([]^catalog.Owner{&user.owner, &project.owner}) {
  _, outcome, err := catalog.registry_publish(owner, OPERATOR, {operation = .Register, id = "demo", bytes = document("demo", "seed"), active = true}, arena)
  testing.expect_value(t, err, catalog.Error.None)
  testing.expect_value(t, outcome, catalog.Registry_Outcome.Publish)
 }
 c := Catalog{user = &user.owner, project = &project.owner, caller = OPERATOR}

 auto := Target{workflow_id = "demo", scope = .Auto}
 shadow, code := detail(&c, auto, false, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect(t, shadow.facts.partition == .Project && shadow.facts.provenance == .Immutable && !shadow.facts.mutable)
 own: Entry
 own, code = detail(&c, user_target("demo"), false, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect(t, own.facts.partition == .User && own.facts.origin_id != shadow.facts.origin_id)
 pinned: Entry
 pinned, code = detail(&c, {workflow_id = "demo", scope = .Auto, origin_id = own.facts.origin_id, has_origin = true}, false, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect_value(t, pinned.revision, own.revision)

 _, code = update(&c, auto, {}, document("demo", "changed"), arena)
 testing.expect_value(t, code, pc.Code.Immutable_Workflow)
 testing.expect_value(t, remove(&c, auto, {}, arena), pc.Code.Immutable_Workflow)
 _, code = set_active(&c, auto, {}, false, false, false, arena)
 testing.expect_value(t, code, pc.Code.Immutable_Workflow)
 _, _, code = register(&c, "demo", document("demo", "changed"), true, false, true, arena)
 testing.expect_value(t, code, pc.Code.Immutable_Workflow)

 entries: []Entry
 entries, code = list(&c, {}, arena)
 testing.expect_value(t, code, pc.Code.None)
 if !testing.expect_value(t, len(entries), 2) { return }
 testing.expect(t, entries[0].facts.partition == .Project && entries[0].facts.active)
 testing.expect(t, entries[1].facts.partition == .User && entries[1].facts.active)
 after: Entry
 after, code = detail(&c, auto, false, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect_value(t, after.revision, shadow.revision)
 after, code = detail(&c, user_target("demo"), false, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect_value(t, after.revision, own.revision)
}

@(test)
public_store_outcomes_survive_reopen_and_retired_ids_stay_retired :: proc(t: ^testing.T) {
 f: Fixture
 defer fixture_close(&f)
 if !fixture_open(t, &f) { return }
 arena := context.temp_allocator
 defer free_all(context.temp_allocator)
 c := Catalog{user = &f.owner, caller = OPERATOR}
 for id in ([]string{"kept", "gone"}) {
  _, _, code := register(&c, id, document(id, id), true, false, false, arena)
  testing.expect_value(t, code, pc.Code.None)
 }
 off, code := set_active(&c, user_target("kept"), {}, false, false, false, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect_value(t, remove(&c, user_target("gone"), {}, arena), pc.Code.None)

 root := f.owner.root
 if !testing.expect_value(t, catalog.close(&f.owner), catalog.Error.None) { return }
 err: catalog.Error
 f.owner, err = catalog.open(root, .Existing, context.allocator)
 if !testing.expect_value(t, err, catalog.Error.None) { return }

 live: Entry
 live, code = detail(&c, user_target("kept"), false, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect_value(t, live.revision, off.revision)
 testing.expect(t, !live.facts.active)
 _, code = detail(&c, user_target("gone"), false, arena)
 testing.expect_value(t, code, pc.Code.Workflow_Not_Found)
 for overwrite in ([]bool{false, true}) {
  _, _, code = register(&c, "gone", document("gone", "again"), true, false, overwrite, arena)
  testing.expect_value(t, code, pc.Code.Duplicate_Workflow)
 }
 entries: []Entry
 entries, code = list(&c, {}, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect_value(t, len(entries), 1)
}

// The design requires both transactions that catalog.consolidate lacks.
@(test)
public_store_delete_and_single_source_consolidation_commit :: proc(t: ^testing.T) {
 f: Fixture
 defer fixture_close(&f)
 if !fixture_open(t, &f) { return }
 arena := context.temp_allocator
 defer free_all(context.temp_allocator)
 c := Catalog{user = &f.owner, caller = OPERATOR}
 for id in ([]string{"a", "b"}) {
  _, _, code := register(&c, id, document(id, id), true, false, false, arena)
  testing.expect_value(t, code, pc.Code.None)
 }
 _, retired, code := consolidate(&c, pc.DEFAULT_SOURCE_LIMITS, .Delete, []Target{user_target("a"), user_target("b")}, "merged", document("merged", "m"), true, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect_value(t, len(retired), 2)
 for id in ([]string{"a", "b"}) {
  _, gone := detail(&c, user_target(id), false, arena)
  testing.expect_value(t, gone, pc.Code.Workflow_Not_Found)
 }

 _, retired, code = consolidate(&c, {1, pc.SOURCES_CEILING}, .Deactivate, []Target{user_target("merged")}, "final", document("final", "f"), true, arena)
 testing.expect_value(t, code, pc.Code.None)
 testing.expect_value(t, len(retired), 1)
 source, found := detail(&c, user_target("merged"), false, arena)
 testing.expect_value(t, found, pc.Code.None)
 testing.expect(t, !source.facts.active)

 // Retired IDs stay reserved, and the rows pass the catalog checks on reopen.
 _, _, again := register(&c, "a", document("a", "again"), true, false, false, arena)
 testing.expect_value(t, again, pc.Code.Duplicate_Workflow)
 root := f.owner.root
 if !testing.expect_value(t, catalog.close(&f.owner), catalog.Error.None) { return }
 err: catalog.Error
 f.owner, err = catalog.open(root, .Existing, context.allocator)
 if !testing.expect_value(t, err, catalog.Error.None) { return }
 entries, listed := list(&c, {}, arena)
 testing.expect_value(t, listed, pc.Code.None)
 testing.expect_value(t, len(entries), 2)
}

// A held pin fence refuses the whole retirement, and the retry then commits.
@(test)
public_store_delete_consolidation_refuses_a_held_fence_and_recovers :: proc(t: ^testing.T) {
 f: Fixture
 defer fixture_close(&f)
 if !fixture_open(t, &f) { return }
 arena := context.temp_allocator
 defer free_all(context.temp_allocator)
 c := Catalog{user = &f.owner, caller = OPERATOR}
 for id in ([]string{"a", "b"}) {
  _, _, code := register(&c, id, document(id, id), true, false, false, arena)
  testing.expect_value(t, code, pc.Code.None)
 }
 // A fence is named by the workflow ordinal, so this one belongs to b.
 SECOND_FENCE :: "0002"
 EXCLUSIVE_NOWAIT :: i32(2 | 4)
 held := posix.openat(posix.FD(f.fd), SECOND_FENCE, posix.O_Flags{.RDWR, .CREAT, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, held >= 0) { return }
 defer if held >= 0 { _ = posix.close(held) }
 if !testing.expect_value(t, flock(i32(held), EXCLUSIVE_NOWAIT), i32(0)) { return }

 targets := []Target{user_target("a"), user_target("b")}
 // An inactive replacement needs a layout upgrade, which a refusal never leaves.
 _, _, code := consolidate(&c, pc.DEFAULT_SOURCE_LIMITS, .Delete, targets, "merged", document("merged", "m"), false, arena)
 testing.expect_value(t, code, pc.Code.Workflow_Registry_Unavailable)
 testing.expect(t, !f.owner.activation)
 entries, listed := list(&c, {}, arena)
 testing.expect_value(t, listed, pc.Code.None)
 testing.expect_value(t, len(entries), 2)

 _ = posix.close(held)
 held = -1
 _, retired, done := consolidate(&c, pc.DEFAULT_SOURCE_LIMITS, .Delete, targets, "merged", document("merged", "m"), true, arena)
 testing.expect_value(t, done, pc.Code.None)
 testing.expect_value(t, len(retired), 2)
 entries, listed = list(&c, {}, arena)
 testing.expect_value(t, listed, pc.Code.None)
 testing.expect_value(t, len(entries), 1)
}

@(test)
public_store_registers_and_reopens_inbound_workers :: proc(t: ^testing.T) {
 f: Fixture
 defer fixture_close(&f)
 if !fixture_open(t,&f) { return }
 storage: mem.Dynamic_Arena
 mem.dynamic_arena_init(&storage)
 defer mem.dynamic_arena_destroy(&storage)
 arena := mem.dynamic_arena_allocator(&storage)
 c := Catalog{user = &f.owner, caller = OPERATOR}
 id :: "chat-test"
 original :: `{"id":"chat-test","nodes":[{"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker","version":"1","config":{"textTemplate":"Synthetic reply"}}],"steps":[{"id":"reply","nodeId":"reply"}]}`
 updated :: `{"id":"chat-test","nodes":[{"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker","config":{"textTemplate":"{{input.replyText}}"}},{"id":"prepare","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"replyText":"{{message}}"}}}],"steps":[{"id":"start","nodeId":"prepare"},{"id":"finish","nodeId":"reply"}],"transitions":[{"fromStepId":"start","toStepId":"finish"}]}`
 invalid :: `{"id":"chat-test","nodes":[{"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker","version":"2","config":{"textTemplate":"unavailable"}}],"steps":[{"id":"reply","nodeId":"reply"}]}`
 first, overwrote, code := register(&c,id,transmute([]u8)string(original),true,true,false,arena)
 if !testing.expect(t, code == .None && !overwrote && first.facts.active) { return }
 _, _, code = register(&c,id,transmute([]u8)string(invalid),true,true,true,arena)
 testing.expect_value(t,code,pc.Code.Invalid_Workflow)
 before, read_code := detail(&c,user_target(id),true,arena)
 testing.expect(t,read_code == .None && first.revision == before.revision && string(before.definition) == original)
 second, changed, update_code := register(&c,id,transmute([]u8)string(updated),false,false,true,arena)
 if !testing.expect(t,update_code == .None && changed && second.facts.active) { return }

 root := f.owner.root
 if !testing.expect_value(t,catalog.close(&f.owner),catalog.Error.None) { return }
 reopened: catalog.Error
 f.owner, reopened = catalog.open(root,.Existing,context.allocator)
 if !testing.expect_value(t,reopened,catalog.Error.None) { return }
 live, read_again := detail(&c,user_target(id),true,arena)
 testing.expect(t,read_again == .None && string(live.definition) == updated && live.revision == second.revision)
 stored, stored_error := catalog.registry_detail(&f.owner,OPERATOR,id,true,arena,require_complete_file = true)
 testing.expect(t,stored_error == .None && stored.content_kind == .Inbound_Worker && stored.head.sequence == 2)
 revision := public_test_hash(transmute([]u8)string(updated))
 frame: [len("noko/inbound-chat-reply/v1")+1+32]u8
 domain := copy(frame[:],"noko/inbound-chat-reply/v1")
 copy(frame[domain+1:],revision[:])
 testing.expect(t,stored.revision == revision && stored.instance == public_test_hash(frame[:]))
 buffer: [33+len(id)]u8
 formatted, valid := catalog.catalog_origin(root.authority,id,buffer[:])
 testing.expect(t,valid && live.facts.origin_id == formatted && strings.has_suffix(live.revision,"/2"))
}

@(private = "file")
public_test_hash :: proc(bytes: []u8) -> (digest: catalog.Digest) {
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx,bytes)
 sha2.final(&ctx,digest[:])
 return
}
