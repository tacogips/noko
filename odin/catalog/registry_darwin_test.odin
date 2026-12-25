#+test
package catalog

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private="file")
Registry_Fixture :: struct { path: [256]u8, root: Verified_Root, owner: Owner }

@(private="file")
WRITER :: Caller{principal = "local", read = true, source = true, author = true, delete = true}

@(private="file")
document :: proc(text: string) -> []u8 {
 joined := strings.concatenate({`{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"`, text, `"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`}, context.temp_allocator)
 return transmute([]u8)joined
}

@(private="file")
registry_fixture_open :: proc(t: ^testing.T, f: ^Registry_Fixture) -> bool {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return false }
 dir := string(tmp)
 suffix := "catalog-registry.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(f.path) { testing.expect(t, false); return false }
 copy(f.path[:], transmute([]u8)dir)
 f.path[len(dir)] = '/'
 copy(f.path[len(dir)+1:], transmute([]u8)suffix)
 if mkdtemp(&f.path[0]) == nil { testing.expect(t, false); return false }
 fd := i32(posix.open(cstring(&f.path[0]), {}))
 if fd < 0 { testing.expect(t, false); return false }
 st: posix.stat_t
 if posix.fstat(posix.FD(fd), &st) != {} { testing.expect(t, false); return false }
 f.root = Verified_Root{store_fd = fd, config_fd = fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
 err: Error
 f.owner, err = open(f.root, .Init, context.allocator)
 testing.expect_value(t, err, Error.None)
 return err == .None
}

@(private="file")
high_water :: proc(t: ^testing.T, f: ^Registry_Fixture) -> i64 {
 value, err := read_integer(f.owner.db, "SELECT high_water FROM meta WHERE singleton=1")
 testing.expect_value(t, err, Error.None)
 return value
}

@(private="file")
publish :: proc(t: ^testing.T, f: ^Registry_Fixture, caller: Caller, request: Registry_Request, outcome: Registry_Outcome) {
 before := high_water(t, f)
 _, got, err := registry_publish(&f.owner, caller, request, context.temp_allocator)
 testing.expect_value(t, err, Error.None)
 testing.expect_value(t, got, outcome)
 // Only a publication advances the durable commit counter.
 testing.expect_value(t, high_water(t, f), before + (1 if outcome == .Publish else 0))
}

@(test)
registry_publication_is_fenced_atomic_and_durable :: proc(t: ^testing.T) {
 f: Registry_Fixture
 if !registry_fixture_open(t, &f) { return }
 defer {
  if f.owner.db != nil { _ = close(&f.owner) }
  _ = posix.close(posix.FD(f.root.store_fd))
 }
 register := Registry_Request{operation = .Register, id = "demo", bytes = document("one")}
 denied := WRITER
 denied.author = false
 publish(t, &f, denied, register, .Forbidden)
 publish(t, &f, WRITER, register, .Publish)
 publish(t, &f, WRITER, register, .Duplicate)
 // Registration without active admission is inactive in the same commit.
 detail, err := registry_detail(&f.owner, WRITER, "demo", true, context.temp_allocator)
 testing.expect_value(t, err, Error.None)
 testing.expect(t, !detail.head.active && detail.head.sequence == 1 && string(detail.bytes) == string(document("one")))
 first := Snapshot{authority = f.owner.root.authority, id = "demo", sequence = 1}
 update := Registry_Request{operation = .Update, id = "demo", expected = first, bytes = document("two")}
 publish(t, &f, WRITER, update, .Publish)
 // The same bytes and token are stale once the generation moved.
 publish(t, &f, WRITER, update, .Conflict)
 keeper := WRITER
 keeper.delete = false
 second := first
 second.sequence = 2
 remove := Registry_Request{operation = .Delete, id = "demo", expected = second}
 publish(t, &f, keeper, remove, .Forbidden)
 stale := remove
 stale.expected = first
 publish(t, &f, WRITER, stale, .Conflict)
 testing.expect_value(t, close(&f.owner), Error.None)
 reopened: Error
 f.owner, reopened = open(f.root, .Existing, context.allocator)
 testing.expect_value(t, reopened, Error.None)
 if reopened != .None { return }
 publish(t, &f, WRITER, remove, .Publish)
 publish(t, &f, WRITER, register, .Duplicate)
 heads, he := registry_heads(&f.owner, WRITER, context.temp_allocator)
 testing.expect_value(t, he, Error.None)
 testing.expect_value(t, len(heads), 0)
}

@(test)
registry_decision_orders_refusals :: proc(t: ^testing.T) {
 authority: [16]u8
 authority[0] = 1
 key := Snapshot{authority = authority, id = "demo", sequence = 3}
 base := Registry_Facts{operation = .Delete, live_principal = true, author = true, delete = true, input_valid = true, capacity = true, exists = true, head = {key = key, ordinal = 1, live = true, user_owned = true}, expected = key, exclusive_fence = true}
 testing.expect_value(t, registry_decide(base).outcome, Registry_Outcome.Publish)
 facts := base
 facts.live_principal = false
 testing.expect_value(t, registry_decide(facts).outcome, Registry_Outcome.Forbidden)
 facts = base
 facts.expected.sequence = 2
 testing.expect_value(t, registry_decide(facts).outcome, Registry_Outcome.Conflict)
 facts = base
 facts.head.claimed = true
 testing.expect_value(t, registry_decide(facts).outcome, Registry_Outcome.Reserved)
 facts = base
 facts.exclusive_fence = false
 testing.expect_value(t, registry_decide(facts).outcome, Registry_Outcome.Pinned)
 facts = base
 facts.capacity = false
 testing.expect_value(t, registry_decide(facts).outcome, Registry_Outcome.Full)
}

@(private="file")
registry_fixture_close :: proc(f: ^Registry_Fixture) {
 if f.owner.db != nil { _ = close(&f.owner) }
 _ = posix.close(posix.FD(f.root.store_fd))
}

// A failed publication returns an error, keeps the owner usable and commits nothing.
@(private="file")
refused_without_write :: proc(t: ^testing.T, f: ^Registry_Fixture, request: Registry_Request, a := context.temp_allocator) -> Error {
 before := high_water(t, f)
 _, _, err := registry_publish(&f.owner, WRITER, request, a)
 testing.expect(t, err != .None && err != .Unknown)
 testing.expect(t, !f.owner.quarantined)
 testing.expect_value(t, high_water(t, f), before)
 return err
}

@(test)
registry_faults_refuse_with_zero_writes :: proc(t: ^testing.T) {
 f: Registry_Fixture
 if !registry_fixture_open(t, &f) { return }
 defer registry_fixture_close(&f)
 publish(t, &f, WRITER, {operation = .Register, id = "demo", bytes = document("one")}, .Publish)
 update := Registry_Request{operation = .Update, id = "demo", expected = {authority = f.owner.root.authority, id = "demo", sequence = 1}, bytes = document("two")}

 // The writer lock admits no concurrent second owner.
 second, se := open(f.root, .Existing, context.temp_allocator)
 testing.expect(t, se == .Busy || se == .In_Use)
 if se == .None { _ = close(&second) }

 // Exhausted memory fails closed. The backing is zero length but not nil,
 // because a nil backing panics as uninitialized instead of refusing.
 backing: [1]u8
 empty: mem.Arena
 mem.arena_init(&empty, backing[:0])
 _, he := registry_heads(&f.owner, WRITER, mem.arena_allocator(&empty))
 testing.expect_value(t, he, Error.Out_Of_Memory)
 _ = refused_without_write(t, &f, update, mem.arena_allocator(&empty))

 // A failure after earlier rows were inserted rolls the publication back.
 testing.expect_value(t, sql_execute(f.owner.db, "CREATE TEMP TRIGGER registry_fault BEFORE INSERT ON receipts BEGIN SELECT RAISE(ABORT, 'fault'); END"), Error.None)
 _ = refused_without_write(t, &f, update)
 testing.expect_value(t, sql_execute(f.owner.db, "DROP TRIGGER registry_fault"), Error.None)
 heads, err := registry_heads(&f.owner, WRITER, context.temp_allocator)
 testing.expect_value(t, err, Error.None)
 testing.expect(t, len(heads) == 1 && heads[0].sequence == 1)

 // A substituted database file is not the owned store.
 base := string(cstring(&f.path[0]))
 live := strings.clone_to_cstring(strings.concatenate({base, "/catalog.sqlite"}, context.temp_allocator), context.temp_allocator)
 held := strings.clone_to_cstring(strings.concatenate({base, "/held.sqlite"}, context.temp_allocator), context.temp_allocator)
 testing.expect(t, posix.rename(live, held) == 0)
 other := posix.open(live, {.CREAT, .EXCL}, {.IRUSR, .IWUSR})
 testing.expect(t, i32(other) >= 0)
 _ = posix.close(other)
 testing.expect_value(t, refused_without_write(t, &f, update), Error.Corrupt)
 testing.expect(t, posix.rename(held, live) == 0)

 // The same request publishes once every fault is gone.
 publish(t, &f, WRITER, update, .Publish)
}

@(test)
registry_reads_need_rights_and_refuse_damage :: proc(t: ^testing.T) {
 f: Registry_Fixture
 if !registry_fixture_open(t, &f) { return }
 defer registry_fixture_close(&f)
 publish(t, &f, WRITER, {operation = .Register, id = "demo", bytes = document("one")}, .Publish)
 blind := WRITER
 blind.read = false
 _, err := registry_heads(&f.owner, blind, context.temp_allocator)
 testing.expect_value(t, err, Error.Unauthorized)
 sourceless := WRITER
 sourceless.source = false
 _, err = registry_detail(&f.owner, sourceless, "demo", true, context.temp_allocator)
 testing.expect_value(t, err, Error.Unauthorized)

 testing.expect_value(t, sql_execute(f.owner.db, "UPDATE content SET bytes=X'00'"), Error.None)
 damaged: Registry_Detail
 damaged, err = registry_detail(&f.owner, WRITER, "demo", true, context.temp_allocator)
 testing.expect_value(t, err, Error.Damaged_Snapshot)
 testing.expect(t, damaged.bytes == nil)

 testing.expect_value(t, sql_execute(f.owner.db, "PRAGMA ignore_check_constraints=ON"), Error.None)
 testing.expect_value(t, sql_execute(f.owner.db, "UPDATE heads SET ordinal=0"), Error.None)
 _, err = registry_heads(&f.owner, WRITER, context.temp_allocator)
 testing.expect_value(t, err, Error.Corrupt)
 remove := Registry_Request{operation = .Delete, id = "demo", expected = {authority = f.owner.root.authority, id = "demo", sequence = 1}}
 testing.expect_value(t, refused_without_write(t, &f, remove), Error.Corrupt)
}

@(test)
registry_summaries_carry_verified_digests_and_guard_source :: proc(t: ^testing.T) {
 f: Registry_Fixture
 if !registry_fixture_open(t, &f) { return }
 defer registry_fixture_close(&f)
 empty, err := registry_summaries(&f.owner, WRITER, false, context.temp_allocator)
 testing.expect_value(t, err, Error.None)
 testing.expect_value(t, len(empty), 0)
 publish(t, &f, WRITER, {operation = .Register, id = "demo", bytes = document("one")}, .Publish)

 sourceless := WRITER
 sourceless.source = false
 plain: []Registry_Summary
 plain, err = registry_summaries(&f.owner, sourceless, false, context.temp_allocator)
 testing.expect_value(t, err, Error.None)
 testing.expect(t, len(plain) == 1 && plain[0].head.id == "demo" && plain[0].head.sequence == 1 && plain[0].bytes == nil)
 _, err = registry_summaries(&f.owner, sourceless, true, context.temp_allocator)
 testing.expect_value(t, err, Error.Unauthorized)

 full: []Registry_Summary
 full, err = registry_summaries(&f.owner, WRITER, true, context.temp_allocator)
 testing.expect_value(t, err, Error.None)
 testing.expect(t, len(full) == 1 && string(full[0].bytes) == string(document("one")))
 testing.expect(t, len(full) == 1 && len(plain) == 1 && full[0].revision == plain[0].revision && full[0].revision != (Digest{}))

 testing.expect_value(t, sql_execute(f.owner.db, "UPDATE content SET bytes=X'00'"), Error.None)
 _, err = registry_summaries(&f.owner, WRITER, false, context.temp_allocator)
 testing.expect_value(t, err, Error.Damaged_Snapshot)
}

@(private = "file")
refuse_registry_rollback :: proc "c" (arg: rawptr, action: i32, first, second, database, trigger: cstring) -> i32 {
 if action == 22 && first != nil && string(first) == "ROLLBACK" {
  (^int)(arg)^ += 1
  return 1
 }
 return 0
}

@(test)
registry_summaries_rollback_returns_empty :: proc(t: ^testing.T) {
 modes := [2]bool{false, true}
 for with_source in modes {
  f: Registry_Fixture
  if !registry_fixture_open(t, &f) { return }
  publish(t, &f, WRITER, {operation = .Register, id = "demo", bytes = document("one")}, .Publish)
  good, ge := registry_summaries(&f.owner, WRITER, with_source, context.allocator)
  testing.expect_value(t, ge, Error.None)
  testing.expect(t, len(good) == 1 && good[0].head.id == "demo" && good[0].revision != (Digest{}))
  if with_source && len(good) == 1 { testing.expect(t, string(good[0].bytes) == string(document("one"))) }
  release_registry_summaries(good, context.allocator)
  hits := 0
  testing.expect_value(t, sqlite3_set_authorizer(f.owner.db, refuse_registry_rollback, &hits), i32(0))
  failed, why := registry_summaries(&f.owner, WRITER, with_source, context.allocator)
  testing.expect_value(t, hits, 1)
  testing.expect_value(t, why, Error.Unknown)
  testing.expect(t, f.owner.quarantined && failed == nil && len(failed) == 0)
  release_registry_summaries(failed, context.allocator)
  _ = sqlite3_set_authorizer(f.owner.db, nil, nil)
  registry_fixture_close(&f)
 }
}
