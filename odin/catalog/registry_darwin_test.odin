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

// Counts releases whose size differs from the allocation, refuses once the
// budget is spent and tracks everything still held.
@(private = "file")
Sized :: struct {
 track: mem.Tracking_Allocator,
 left, wrong: int,
}

@(private = "file")
sized_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 s := cast(^Sized)data
 #partial switch mode {
 case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
  if s.left == 0 { return nil, .Out_Of_Memory }
  s.left -= 1
 case .Free:
  if old_memory != nil && old_size != 0 {
   if entry, found := s.track.allocation_map[old_memory]; found && entry.size != old_size { s.wrong += 1 }
  }
 }
 return mem.tracking_allocator_proc(&s.track, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
Read_Kind :: enum { Heads, Detail_Plain, Detail_Source, Summaries_Plain, Summaries_Source }

// Read through s, release a successful result and report whether it was empty on failure.
@(private = "file")
sized_read :: proc(t: ^testing.T, f: ^Registry_Fixture, kind: Read_Kind, s: ^Sized, rows: int) -> Error {
 a := mem.Allocator{sized_proc, s}
 switch kind {
 case .Heads:
  got, err := registry_heads(&f.owner, WRITER, a)
  if err == .None { testing.expect_value(t, len(got), rows) } else { testing.expect(t, got == nil) }
  release_registry_heads(got, a)
  return err
 case .Detail_Plain, .Detail_Source:
  got, err := registry_detail(&f.owner, WRITER, "demo", kind == .Detail_Source, a)
  if err == .None {
   testing.expect_value(t, got.head.id, "demo")
   testing.expect_value(t, got.bytes != nil, kind == .Detail_Source)
  } else {
   testing.expect(t, got.head.id == "" && got.bytes == nil)
  }
  release_registry_detail(&got, a)
  return err
 case .Summaries_Plain, .Summaries_Source:
  got, err := registry_summaries(&f.owner, WRITER, kind == .Summaries_Source, a)
  if err == .None {
   testing.expect_value(t, len(got), rows)
   for item in got { testing.expect_value(t, item.bytes != nil, kind == .Summaries_Source) }
  } else {
   testing.expect(t, got == nil)
  }
  release_registry_summaries(got, a)
  return err
 }
 return .Invalid_Input
}

@(private = "file")
sized_open :: proc(s: ^Sized, budget: int) {
 mem.tracking_allocator_init(&s.track, context.allocator)
 s.track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
 s.left, s.wrong = budget, 0
}

@(private = "file")
sized_check :: proc(t: ^testing.T, s: ^Sized) {
 testing.expect_value(t, len(s.track.allocation_map), 0)
 testing.expect_value(t, len(s.track.bad_free_array), 0)
 testing.expect_value(t, s.wrong, 0)
 mem.tracking_allocator_destroy(&s.track)
}

@(private = "file")
ROW_IDS := [3]string{"demo", "extra", "zulu"}

@(private = "file")
publish_rows :: proc(t: ^testing.T, f: ^Registry_Fixture, rows: int) {
 for id in ROW_IDS[:rows] {
  text, _ := strings.replace_all(string(document("one")), `"id":"demo"`, strings.concatenate({`"id":"`, id, `"`}, context.temp_allocator), context.temp_allocator)
  publish(t, f, WRITER, {operation = .Register, id = id, bytes = transmute([]u8)text}, .Publish)
 }
}

@(test)
registry_reads_release_exactly_what_they_allocate :: proc(t: ^testing.T) {
 for rows in ([3]int{0, 1, 3}) {
  f: Registry_Fixture
  if !registry_fixture_open(t, &f) { return }
  defer registry_fixture_close(&f)
  publish_rows(t, &f, rows)
  for kind in Read_Kind {
   if rows == 0 && (kind == .Detail_Plain || kind == .Detail_Source) { continue }
   completed := false
   for budget in 0 ..< 400 {
    s: Sized
    sized_open(&s, budget)
    err := sized_read(t, &f, kind, &s, rows)
    sized_check(t, &s)
    testing.expect(t, !f.owner.quarantined)
    if err == .None { completed = true; break }
    testing.expect(t, err != .Unknown)
   }
   testing.expectf(t, completed, "%v with %d rows never completed", kind, rows)
  }
 }
}

@(test)
registry_reads_return_nothing_when_rollback_fails :: proc(t: ^testing.T) {
 for kind in Read_Kind {
  // A complete read, then one refused part of the way.
  for budget in ([2]int{400, 2}) {
   f: Registry_Fixture
   if !registry_fixture_open(t, &f) { return }
   defer registry_fixture_close(&f)
   publish_rows(t, &f, 3)
   hits := 0
   testing.expect_value(t, sqlite3_set_authorizer(f.owner.db, refuse_registry_rollback, &hits), i32(0))
   s: Sized
   sized_open(&s, budget)
   err := sized_read(t, &f, kind, &s, 3)
   sized_check(t, &s)
   testing.expect_value(t, hits, 1)
   testing.expect_value(t, err, Error.Unknown)
   testing.expect(t, f.owner.quarantined)
   _ = sqlite3_set_authorizer(f.owner.db, nil, nil)
  }
 }
}

@(test)
registry_publication_reports_a_failed_rollback :: proc(t: ^testing.T) {
 register := Registry_Request{operation = .Register, id = "demo", bytes = document("one")}
 {
  f: Registry_Fixture
  if !registry_fixture_open(t, &f) { return }
  defer registry_fixture_close(&f)
  publish(t, &f, WRITER, register, .Publish)
  publish(t, &f, WRITER, register, .Duplicate)
  testing.expect_value(t, high_water(t, &f), i64(1))
  hits := 0
  testing.expect_value(t, sqlite3_set_authorizer(f.owner.db, refuse_registry_rollback, &hits), i32(0))
  // A commit owes no rollback.
  update := Registry_Request{operation = .Update, id = "demo", expected = {authority = f.owner.root.authority, id = "demo", sequence = 1}, bytes = document("two")}
  publish(t, &f, WRITER, update, .Publish)
  testing.expect_value(t, hits, 0)
  testing.expect(t, !f.owner.quarantined)
  sequence, outcome, err := registry_publish(&f.owner, WRITER, register, context.temp_allocator)
  testing.expect_value(t, hits, 1)
  testing.expect_value(t, err, Error.Unknown)
  testing.expect_value(t, outcome, Registry_Outcome.Publish)
  testing.expect_value(t, sequence, i64(0))
  testing.expect(t, f.owner.quarantined)
  _ = sqlite3_set_authorizer(f.owner.db, nil, nil)
 }
 {
  f: Registry_Fixture
  if !registry_fixture_open(t, &f) { return }
  defer registry_fixture_close(&f)
  publish(t, &f, WRITER, register, .Publish)
  update := Registry_Request{operation = .Update, id = "demo", expected = {authority = f.owner.root.authority, id = "demo", sequence = 1}, bytes = document("two")}
  backing: [1]u8
  empty: mem.Arena
  mem.arena_init(&empty, backing[:0])
  hits := 0
  testing.expect_value(t, sqlite3_set_authorizer(f.owner.db, refuse_registry_rollback, &hits), i32(0))
  sequence, _, err := registry_publish(&f.owner, WRITER, update, mem.arena_allocator(&empty))
  testing.expect_value(t, hits, 1)
  testing.expect_value(t, err, Error.Unknown)
  testing.expect_value(t, sequence, i64(0))
  testing.expect(t, f.owner.quarantined)
  _ = sqlite3_set_authorizer(f.owner.db, nil, nil)
 }
}

// Releases for real and then reports an error for the releases in failing.
@(private = "file")
Release_Fault :: struct {
 failing: bit_set[0 ..< 3],
 seen: [3]i32,
 calls: int,
}

@(private = "file")
faulty_release :: proc(fd: i32, data: rawptr) -> bool {
 f := cast(^Release_Fault)data
 index := f.calls
 f.calls += 1
 released := posix.close(posix.FD(fd)) == .OK
 if index >= len(f.seen) { return released }
 f.seen[index] = fd
 return released && index not_in f.failing
}

@(test)
close_consumes_the_owner_whatever_the_releases_report :: proc(t: ^testing.T) {
 for mask in 0 ..< 8 {
  f: Registry_Fixture
  if !registry_fixture_open(t, &f) { return }
  defer registry_fixture_close(&f)
  fault: Release_Fault
  for i in 0 ..< 3 { if mask & (1 << uint(i)) != 0 { fault.failing += {i} } }
  held := [3]i32{f.owner.candidate_fd, f.owner.writer_fd, f.owner.config_lock_fd}
  state, err := close_with(&f.owner, faulty_release, &fault)
  testing.expect_value(t, state, Close_State.Closed if mask == 0 else Close_State.Cleanup_Failed)
  testing.expect_value(t, err, Error.None if mask == 0 else Error.Write_Failed)
  testing.expect_value(t, fault.calls, 3)
  testing.expect_value(t, fault.seen, held)
  testing.expect(t, f.owner.db == nil && f.owner.writer_fd == -1 && f.owner.candidate_fd == -1)
  // Every fence is gone, so a new owner is admitted.
  reopened: Error
  f.owner, reopened = open(f.root, .Existing, context.allocator)
  testing.expect_value(t, reopened, Error.None)
 }
}

@(test)
close_retains_every_fence_while_sqlite_is_busy :: proc(t: ^testing.T) {
 f: Registry_Fixture
 if !registry_fixture_open(t, &f) { return }
 defer registry_fixture_close(&f)
 stmt, pe := sql_prepare(f.owner.db, "SELECT 1")
 testing.expect_value(t, pe, Error.None)
 before := f.owner
 fault: Release_Fault
 state, err := close_with(&f.owner, faulty_release, &fault)
 testing.expect_value(t, state, Close_State.Retained)
 testing.expect_value(t, err, Error.Busy)
 testing.expect_value(t, close(&f.owner), Error.Busy)
 testing.expect_value(t, fault.calls, 0)
 testing.expect(t, f.owner.db == before.db && f.owner.writer_fd == before.writer_fd && f.owner.candidate_fd == before.candidate_fd && f.owner.config_lock_fd == before.config_lock_fd)
 second, se := open(f.root, .Existing, context.temp_allocator)
 testing.expect(t, se == .Busy || se == .In_Use)
 if se == .None { _ = close(&second) }
 testing.expect_value(t, sql_finish(stmt), Error.None)
 state, err = close_with(&f.owner, faulty_release, &fault)
 testing.expect_value(t, state, Close_State.Closed)
 testing.expect_value(t, err, Error.None)
 testing.expect_value(t, fault.calls, 3)
 reopened: Error
 f.owner, reopened = open(f.root, .Existing, context.allocator)
 testing.expect_value(t, reopened, Error.None)
}
